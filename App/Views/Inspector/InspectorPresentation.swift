import HermesKit
import SwiftUI

/// Where the Inspector shows (`docs/inspector.md` §1): over the chat on the Mac and iPad in
/// landscape, a two-height sheet on iPhone and iPad in portrait. It also tells the model whether
/// it's on screen, so Hermes's requests are answered only while the person can see them.
struct InspectorPresentation: ViewModifier {
    let conversation: ConversationModel
    let workspace: BotWorkspace
    /// A panel on Mac and wide iPad, a sheet on smaller screens.
    let usesPanel: Bool

    #if os(macOS)
    @Environment(WindowRouter.self) private var router: WindowRouter?
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage(PreferenceKey.inspectorPresentationMode) private var inspectorMode = InspectorPresentationMode.defaultMode
    #else
    private let inspectorMode = InspectorPresentationMode.panel
    #endif
    @State private var shownInspector: InspectorModel?
    @Environment(\.panelOverChat) private var panelOverChat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var inspector: InspectorModel { conversation.inspector }

    private var showsOverlay: Bool {
        InspectorWindowRouting.mainWindowReportsInspectorOpen(
            usesPanel: usesPanel, isPresented: inspector.isPresented, mode: inspectorMode
        )
    }

    func body(content: Content) -> some View {
        let inspector = inspector
        let showsOverlay = showsOverlay
        content
            .environment(\.panelOverChat, panelOverChat || showsOverlay)
            .overlay {
                ZStack(alignment: .trailing) {
                    if showsOverlay {
                        // Consume the dismissing click before it can reach an approval in the chat.
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { inspector.isPresented = false }
                            .accessibilityHidden(true)
                            .transition(.identity)
                        InspectorOverChat(inspector: inspector, conversation: conversation, workspace: workspace)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                    }
                }
                .animation(reduceMotion ? nil : Theme.snappy, value: showsOverlay)
            }
            #if os(macOS)
            // One panel covers the chat at a time: the sidebar coming over it puts this one away
            // (`WindowLayout.inspectorChanged` does the reverse).
            .onChange(of: router?.layout.showsSidebarOver ?? false) { _, shows in
                if shows, showsOverlay { inspector.isPresented = false }
            }
            .onChange(of: inspectorMode) { oldMode, newMode in
                handleModeSwitch(from: oldMode, to: newMode)
            }
            .onChange(of: InspectorWindowRouting.RequestSignal(
                chat: conversation.id,
                presentID: inspector.presentRequest?.id,
                hideCount: inspector.hideRequestCount
            )) { old, new in
                // Switching chats swaps the whole InspectorModel, so the next chat's pending request
                // differs from the previous one's without anyone asking: opening the window then
                // would pop it up on every switch to a chat that ever showed its Inspector.
                guard inspectorMode == .window,
                      InspectorWindowRouting.isNewRequest(from: old, to: new) else { return }
                if new.presentID != old.presentID, let request = inspector.presentRequest {
                    presentSeparateWindow(stealFocus: request.stealFocus)
                } else if new.hideCount != old.hideCount {
                    closeSeparateWindow()
                }
            }
            #elseif os(iOS)
            .sheet(isPresented: Binding(
                get: { !usesPanel && inspector.isPresented },
                set: { if !usesPanel { inspector.isPresented = $0 } }
            )) {
                InspectorSheet(inspector: inspector, conversation: conversation, workspace: workspace)
            }
            #endif
            .onChange(of: usesPanel) { _, panel in inspector.prefersPanel = panel }
            .onChange(of: inspector.isPresented) { _, _ in syncPlacement() }
            .onChange(of: ObjectIdentifier(conversation), initial: true) { _, _ in
                // Another chat in the same screen: the last one's Inspector is off screen now.
                if let shownInspector, shownInspector !== inspector { shownInspector.placement = .hidden }
                shownInspector = inspector
                inspector.prefersPanel = usesPanel
                syncPlacement()
            }
            .onDisappear {
                #if os(macOS)
                if inspectorMode == .panel || !isPopupWindowOpen {
                    inspector.placement = .hidden
                }
                router?.inspectorIsOpen = false
                #else
                inspector.placement = .hidden
                #endif
            }
            // The Team opens as a tab (`docs/helpers.md`: the Team inspector became the Team tab).
            .onChange(of: conversation.helpers.shownTeam) { old, new in
                if let new, inspector.selected?.id != "team:\(new)" {
                    inspector.openTeam(new)
                } else if new == nil, let old, inspector.tab("team:\(old)") != nil {
                    inspector.close("team:\(old)")
                }
            }
    }

    #if os(macOS)
    private var isPopupWindowOpen: Bool {
        guard let windowID = router?.windowID else { return false }
        return app.isInspectorWindowOpen(for: windowID)
    }

    private func presentSeparateWindow(stealFocus: Bool) {
        guard let windowID = router?.windowID else { return }
        if app.frontInspectorWindow(for: windowID, stealFocus: stealFocus) {
            return
        }
        if !stealFocus {
            app.preserveFocusBeforeInspectorOpen(for: windowID)
        }
        openWindow(value: InspectorPanelWindowRef(mainWindowID: windowID))
    }

    private func closeSeparateWindow() {
        guard let windowID = router?.windowID else { return }
        dismissWindow(value: InspectorPanelWindowRef(mainWindowID: windowID))
        app.closeInspectorWindow(for: windowID)
    }

    /// Switches between the overlay and separate window without restarting or losing tabs.
    private func handleModeSwitch(from oldMode: InspectorPresentationMode, to newMode: InspectorPresentationMode) {
        guard oldMode != newMode else { return }
        switch newMode {
        case .window:
            let wasOpen = inspector.isPresented
            router?.inspectorIsOpen = false
            if wasOpen {
                presentSeparateWindow(stealFocus: true)
            } else {
                inspector.placement = .hidden
            }
        case .panel:
            let wasOpen = isPopupWindowOpen
            closeSeparateWindow()
            inspector.isPresented = wasOpen
            syncPlacement()
        }
    }
    #endif

    private func syncPlacement() {
        #if os(macOS)
        router?.inspectorIsOpen = showsOverlay
        if inspectorMode == .panel {
            inspector.placement = showsOverlay ? .visible : .hidden
        } else if !isPopupWindowOpen {
            // While the separate window is open, `InspectorPanelWindow` owns `placement`.
            inspector.placement = .hidden
        }
        #else
        // On iPad the split view uses inspectorIsOpen to give up the sidebar's space.
        // Neither the overlay nor the sheet needs that space.
        inspector.placement = inspector.isPresented ? .visible : .hidden
        #endif
    }
}

extension EnvironmentValues {
    /// The window's width, measured around the split view's columns (`MainView`); 0 where unknown.
    @Entry var windowWidth: CGFloat = 0
    /// A panel shows over the chat (the Inspector or a narrow Mac window's sidebar) and answers Esc,
    /// so the chat's own Esc (an approval's Deny) steps aside while it does.
    @Entry var panelOverChat = false
}

/// The main window's panel uses the narrow Mac overlay's insets, corners and shadow.
private struct InspectorOverChat: View {
    let inspector: InspectorModel
    let conversation: ConversationModel
    let workspace: BotWorkspace

    @Environment(\.windowWidth) private var windowWidth
    @AccessibilityFocusState private var voiceOverInPanel: Bool

    var body: some View {
        let width = InspectorWindowRouting.overlayMaxWidth(windowWidth: windowWidth, isMac: Device.isMac)
        InspectorPanel(inspector: inspector, conversation: conversation, workspace: workspace, style: .panel)
            .frame(minWidth: 0, maxWidth: width, minHeight: 0, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
            .shadow(color: Theme.shadow, radius: 15, y: 8)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityLabel("Inspector")
            .accessibilityFocused($voiceOverInPanel)
            .background {
                // Esc closes it from anywhere in the window; the chat's own Esc (an approval's
                // Deny) steps aside while it shows (`panelOverChat`).
                Button("Hide Inspector") { inspector.isPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .padding([.horizontal, .bottom], 8)
            .onAppear {
                if inspector.presentRequest?.stealFocus != false { voiceOverInPanel = true }
            }
    }
}

#if os(iOS)
/// The iPhone sheet (`inspectorSheet`, `inspectorChanges`, `inspectorOpen`): medium keeps the end
/// of the chat and the composer in view and is glass, with the content in a solid card; large is
/// full height with a title bar.
private struct InspectorSheet: View {
    let inspector: InspectorModel
    let conversation: ConversationModel
    let workspace: BotWorkspace

    @State private var detent = PresentationDetent.medium
    @Environment(\.colorScheme) private var colorScheme

    private var isLarge: Bool { detent == .large }

    var body: some View {
        VStack(spacing: 0) {
            if isLarge || inspector.showsOpenGrid || inspector.tabs.isEmpty {
                header
            }
            if inspector.showsOpenGrid || inspector.tabs.isEmpty {
                InspectorOpenGrid(inspector: inspector)
            } else {
                InspectorTabStrip(inspector: inspector, style: .sheet)
                    .padding(.horizontal, 12)
                    .padding(.top, isLarge ? 0 : 14)
                    .padding(.bottom, 8)
                if let tab = inspector.selected {
                    if isLarge {
                        // Full height: the sheet's own solid fill, down to the bottom edge.
                        InspectorTabContent(tab: tab, inspector: inspector, conversation: conversation, workspace: workspace)
                            .id(tab.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        // Medium: the sheet is glass and the content sits in a solid card.
                        InspectorTabContent(tab: tab, inspector: inspector, conversation: conversation, workspace: workspace)
                            .id(tab.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .padding(.horizontal, 10)
                            .padding(.bottom, 10)
                    }
                }
            }
        }
        .environment(\.inspectorModel, nil)
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .presentationContentInteraction(.resizes)
        .presentationDragIndicator(.visible)
        .presentationBackground(isLarge ? AnyShapeStyle(Theme.sheetBackground) : AnyShapeStyle(.clear))
        .onChange(of: detent) { _, new in inspector.sheetHeight = new == .large ? .large : .medium }
        .onAppear { detent = inspector.sheetHeight == .large ? .large : .medium }
        .onChange(of: colorScheme, initial: true) { _, scheme in inspector.isDark = scheme == .dark }
        .alert("Open Address", isPresented: Binding(get: { inspector.showsAddressPrompt }, set: { inspector.showsAddressPrompt = $0 })) {
            SheetAddressPrompt(inspector: inspector)
        } message: {
            Text("A page, a localhost port on \(inspector.gatewayMachineName), or a file on it.")
        }
    }

    private var header: some View {
        HStack {
            Button {
                if inspector.showsOpenGrid, !inspector.tabs.isEmpty {
                    inspector.showsOpenGrid = false
                } else {
                    inspector.isPresented = false
                }
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel(inspector.showsOpenGrid && !inspector.tabs.isEmpty ? "Back" : "Close")
            Spacer()
            Text(inspector.showsOpenGrid || inspector.tabs.isEmpty ? "Open in Inspector" : "Inspector")
                .font(.headline)
                .foregroundStyle(Theme.primaryText)
            Spacer()
            Button {
                inspector.showsOpenGrid.toggle()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel("Open in Inspector")
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }
}

private struct SheetAddressPrompt: View {
    let inspector: InspectorModel
    @State private var address = ""

    var body: some View {
        TextField("localhost:5173", text: $address)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
        Button("Cancel", role: .cancel) {}
        Button("Open") {
            inspector.showsOpenGrid = false
            inspector.openAddress(address)
        }
    }
}
#endif

/// `inspectorPill` (iPhone, iPad portrait): the current tab, an ink dot while Hermes uses it, and
/// "+N" for the others. Tapping it opens the sheet.
struct InspectorPill: View {
    let inspector: InspectorModel

    var body: some View {
        if let tab = inspector.selected {
            Button {
                inspector.isPresented = true
            } label: {
                InspectorPillLabel(symbol: tab.symbol, title: tab.title, isUsedByHermes: inspector.isUsedByHermes(tab), others: inspector.tabs.count - 1)
            }
            .hermesTip(InspectorTip(), arrowEdge: .bottom)
            .buttonStyle(.plain)
            .accessibilityLabel(Text(pillLabel(tab)))
            .accessibilityHint(Text("Opens the Inspector"))
        }
    }

    private func pillLabel(_ tab: InspectorTab) -> String {
        var parts = [String(localized: "Inspector"), tab.title]
        if inspector.isUsedByHermes(tab) { parts.append(String(localized: "Hermes is using this")) }
        if inspector.tabs.count > 1 { parts.append(String(localized: "\(inspector.tabs.count - 1) more tabs")) }
        return parts.joined(separator: ", ")
    }
}

/// The pill itself: the tab's glyph and title, an ink dot while Hermes uses it, "+N" for the
/// others. Also the welcome tour's (`welcomeWork`).
struct InspectorPillLabel: View {
    let symbol: String
    let title: String
    var isUsedByHermes = false
    var others = 0

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
            Text(title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
            if isUsedByHermes {
                Circle().fill(Theme.ink).frame(width: 6, height: 6)
            }
            if others > 0 {
                Text("+\(others)")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .foregroundStyle(Theme.primaryText)
        .padding(.horizontal, 12)
        .frame(height: 36)
        // A material capsule, not glass: this pill shares its row with the in-flight chip,
        // inside the composer's glass container, where a glass capsule's glyphs get drawn into
        // the merged glass and come out soft (see `InflightChip.chipBackground`).
        .background {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().strokeBorder(.separator.opacity(0.45), lineWidth: 0.5))
        }
    }
}

/// The toolbar's Inspector button (Mac, iPad): the same glyph in both states. The panel or window
/// beside it is the state; a filled button here read as a second, unrelated control.
struct InspectorToolbarButton: View {
    let inspector: InspectorModel

    #if os(macOS)
    @Environment(AppModel.self) private var app
    @Environment(WindowRouter.self) private var router: WindowRouter?
    @Environment(\.openWindow) private var openWindow
    @AppStorage(PreferenceKey.inspectorPresentationMode) private var inspectorMode = InspectorPresentationMode.defaultMode
    #endif

    private var isOpen: Bool {
        #if os(macOS)
        if inspectorMode == .window {
            guard let windowID = router?.windowID else { return false }
            return app.isInspectorWindowOpen(for: windowID)
        }
        #endif
        return inspector.isPresented
    }

    private var accessibilityTitle: LocalizedStringKey {
        #if os(macOS)
        if inspectorMode == .window {
            return isOpen ? "Show Inspector Window" : "Show Inspector"
        }
        #endif
        return isOpen ? "Hide Inspector" : "Show Inspector"
    }

    private var helpText: LocalizedStringKey {
        #if os(macOS)
        if inspectorMode == .window {
            return isOpen ? "Bring Inspector to Front (⌥⌘I to hide)" : "Show Inspector (⌥⌘I)"
        }
        #endif
        return isOpen ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)"
    }

    var body: some View {
        Button {
            #if os(macOS)
            switch InspectorWindowRouting.route(.toolbarTap, mode: inspectorMode) {
            case .togglePanel:
                inspector.toggle()
            case .presentPanel:
                inspector.requestPresent(stealFocus: true)
            case .openOrCloseWindow:
                openOrFrontWindow(stealFocus: true)
            case .openAndFrontWindow(let stealFocus):
                openOrFrontWindow(stealFocus: stealFocus)
            }
            #else
            inspector.toggle()
            #endif
        } label: {
            Image(systemName: "sidebar.right")
        }
        .accessibilityLabel(accessibilityTitle)
        .help(helpText)
    }

    #if os(macOS)
    private func openOrFrontWindow(stealFocus: Bool) {
        guard let windowID = router?.windowID else { return }
        if inspector.tabs.isEmpty, !app.isInspectorWindowOpen(for: windowID) {
            inspector.showsOpenGrid = true
        }
        if !app.frontInspectorWindow(for: windowID, stealFocus: stealFocus) {
            openWindow(value: InspectorPanelWindowRef(mainWindowID: windowID))
        }
    }
    #endif
}
