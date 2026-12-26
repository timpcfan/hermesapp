import HermesKit
import SwiftUI
import UniformTypeIdentifiers

/// One conversation: transcript, composer, and the toolbar with the model picker.
struct ChatScreen: View {
    @Bindable var conversation: ConversationModel
    let workspace: BotWorkspace

    @Environment(AppModel.self) private var app
    /// The window's sheets: Stats opens from the in-flight list.
    @Environment(WindowRouter.self) private var router: WindowRouter?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(PreferenceKey.haptics) private var hapticsEnabled = true
    /// The in-flight list, from the count above the composer.
    @State private var showsInflight = false
    /// The request opened from that list, after the list has gone.
    @State private var selectedInflight: MonitoringFlight?
    /// Keeps the app's monitor session reading while a chat is on screen: the count must be live.
    @State private var inflightConsumerID = UUID()
    /// The bottom bar's glass: the approval card and error banner grow out of the composer's.
    @Namespace private var bottomGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// A Mac window under 700 pt: the Bot's toolbar drops Routines, still in its ··· menu
    /// (`docs/chat.md` §4).
    @Environment(\.windowIsNarrow) private var windowIsNarrow
    /// The sidebar is over the chat: the centered title steps aside so it never draws on the glass.
    @Environment(\.sidebarShowsOverChat) private var sidebarShowsOverChat
    // Heights for lifting the composer to the middle of an empty chat. Content plus bar is the
    // same however high the composer sits, so the lift never feeds back into itself.
    @State private var contentHeight: CGFloat = 0
    @State private var barHeight: CGFloat = 0
    #if os(macOS)
    @State private var titleBarHeight: CGFloat = 52
    @State private var isScrolledUnderTitleBar = false
    /// Reading column width inside the chat pane (capped at `Theme.readableWidth + 40`),
    /// so warm-switch lookup detects window/inspector resizes before frame 1.
    @State private var transcriptColumnWidth: CGFloat = 0
    #endif
    @State private var composerHeight: CGFloat = 0
    @State private var chipsHeight: CGFloat = 0
    @State private var lift: CGFloat = 0
    /// Where the top bar (and any banner under it) ends: menus above the composer stop there.
    @State private var ceiling: CGFloat?
    @State private var showsPermissions = false
    /// The card stepped aside for the dock (`docksWhileTyping`), changed with an animation.
    @State private var docksRequest = false
    /// The card's bottom edge in the window, which stays put however tall the card is, and the
    /// card's own height, for fitting it under the top bar (`dockRoom`).
    @State private var dockBottom: CGFloat?
    @State private var dockContentHeight: CGFloat = 0
    @State private var dockScroll = ScrollPosition(edge: .bottom)
    /// The person scrolled the overflowing card themselves, so a change in its room (the keyboard,
    /// a longer message) leaves it where they put it.
    @State private var dockScrolledByPerson = false
    /// The chat with its inspector, for choosing where the Team opens.
    @State private var screenSize: CGSize = .zero
    /// iPhone and Mac composer-collapse state (`ComposerCollapse`, `docs/chat.md` §4).
    @State private var isComposerCollapsed = false
    @State private var collapsedUnreadCount = 0
    @State private var collapsedJumpTrigger = 0
    @State private var collapseExpansion = ComposerCollapse.Expansion()
    @State private var composerPresentationActive = false
    @State private var expandedBarHeight: CGFloat = 0
    /// The collapsed buttons float over the chat, so the bar itself takes no room at the bottom.
    private let collapsedBarHeight: CGFloat = 0

    /// iPhone in compact width and Mac (`docs/chat.md` §4); iPad keeps the bar expanded.
    private var allowsComposerCollapse: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone && horizontalSizeClass == .compact
        #elseif os(macOS)
        true
        #else
        false
        #endif
    }

    private var isComposerInteracting: Bool {
        #if os(macOS)
        composerPresentationActive
            || conversation.showsFollowUpMenu
            || conversation.pendingAttachmentImports > 0
            || showsInflight
            || showsPermissions
            || conversation.quoteEdit != nil
        #else
        composerPresentationActive
            || conversation.showsFollowUpMenu
            || conversation.pendingAttachmentImports > 0
        #endif
    }

    private var composerFocused: Bool {
        get { collapseExpansion.composerFocused }
        nonmutating set { setComposerFocused(newValue) }
    }

    private func setComposerFocused(_ focused: Bool) {
        let active = isComposerInteracting
        if collapseExpansion.isInteracting != active {
            collapseExpansion.interactionChanged(active)
        }
        #if os(macOS)
        let effectiveFocused = focused
            && MacComposerFocusGate.allowsComposerFocusRequest(quoteEditActive: conversation.quoteEdit != nil)
        #else
        let effectiveFocused = focused
        #endif
        guard collapseExpansion.composerFocused != effectiveFocused else { return }
        collapseExpansion.focusChanged(effectiveFocused)
    }

    private var composerFocusedBinding: Binding<Bool> {
        Binding(
            get: { collapseExpansion.composerFocused },
            set: { setComposerFocused($0) }
        )
    }

    private var keyboardUp: Bool {
        #if os(macOS)
        collapseExpansion.isExplicitlyEditing
        #else
        collapseExpansion.keyboardUp
        #endif
    }

    private var hasBlockingCollapseCard: Bool {
        conversation.pendingApproval != nil || !conversation.requests.isEmpty
    }

    private var estimatedCollapseDelta: CGFloat {
        guard expandedBarHeight > 0 else { return 0 }
        return max(0, expandedBarHeight - collapsedBarHeight)
    }

    private var collapseAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : Theme.snappy
    }

    private var showsCollapsedBar: Bool {
        allowsComposerCollapse
            && isComposerCollapsed
            && !conversation.isEmpty
            && !keyboardUp
            && !hasBlockingCollapseCard
            && !ListenPlayer.shared.isActive
            && !conversation.isDictating
            && !conversation.isRecordingVoice
            && !collapseExpansion.userExpanded
            && !isComposerInteracting
    }

    private var collapseContext: ComposerCollapseContext {
        ComposerCollapseContext(
            isPhoneCompact: allowsComposerCollapse,
            keyboardUp: keyboardUp,
            hasBlockingCard: hasBlockingCollapseCard,
            isListening: ListenPlayer.shared.isActive,
            isDictatingOrRecording: conversation.isDictating || conversation.isRecordingVoice,
            userExpanded: collapseExpansion.userExpanded,
            isInteracting: isComposerInteracting,
            requiresUserScrollToCollapse: {
                #if os(macOS)
                true
                #else
                false
                #endif
            }(),
            collapseDelta: estimatedCollapseDelta
        )
    }

    private var collapsedBinding: Binding<Bool> {
        Binding(
            get: { showsCollapsedBar },
            set: { isComposerCollapsed = $0 }
        )
    }

    private func expandAndFocusComposer() {
        withAnimation(collapseAnimation) {
            #if os(macOS)
            if MacComposerFocusGate.allowsComposerFocusRequest(quoteEditActive: conversation.quoteEdit != nil) {
                collapseExpansion.expandAndFocus()
            } else {
                collapseExpansion.userExpanded = true
                collapseExpansion.focusChanged(false)
            }
            #else
            collapseExpansion.expandAndFocus()
            #endif
            isComposerCollapsed = false
        }
    }

    private var isWide: Bool {
        #if os(macOS)
        true
        #else
        horizontalSizeClass == .regular
        #endif
    }

    /// The Inspector sits beside the chat on the Mac and iPad in landscape; iPhone and iPad in
    /// portrait use its sheet (`docs/inspector.md` §1).
    private var usesInspectorPanel: Bool {
        #if os(macOS)
        true
        #else
        horizontalSizeClass == .regular && screenSize.width > screenSize.height && screenSize.width >= 700
        #endif
    }

    /// The Team opens in the Inspector's Team tab; on iPhone a helper still pushes its own page.
    private var helperNavigator: HelperNavigator {
        let store = conversation.helpers
        let inspector = conversation.inspector
        #if os(iOS)
        let helpersInInspector = UIDevice.current.userInterfaceIdiom != .phone
        #else
        let helpersInInspector = true
        #endif
        return HelperNavigator(
            openTeam: { id in
                store.pushedHelper = nil
                store.shownHelper = nil
                inspector.openTeam(id)
            },
            openHelper: { helperID, teamID in
                guard store.team(containing: helperID)?.id == teamID else { return }
                if helpersInInspector {
                    store.shownHelper = helperID
                    inspector.openTeam(teamID)
                } else {
                    if inspector.isPresented { inspector.hide() }
                    store.pushedHelper = helperID
                }
            }
        )
    }

    /// Set when this is a Bot's Bot Chat.
    private var roster: BotRoster? {
        conversation.isBotChat ? workspace.roster : nil
    }

    /// Wide layouts centre the composer on an empty chat, like Grok on the web and Mac.
    private var centersComposer: Bool {
        isWide && conversation.isKnownEmpty
    }

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            CeilingMarker(ceiling: $ceiling)
            // The input, toolbar and sheets always belong to the selected chat.
            #if os(macOS)
            if let router {
                residentContent(router).id(workspace.id)
            } else {
                content(for: conversation).id(ObjectIdentifier(conversation))
            }
            #else
            content(for: conversation).id(ObjectIdentifier(conversation))
            #endif
            #if os(macOS)
            // The Mac's title bar is a solid 52 pt canvas bar aligned with the sidebar's top title
            // row, with a hairline that fades in once content scrolls beneath it (`docs/chat.md` §4).
            MacTitleBarBacking(height: titleBarHeight, showsDivider: isScrolledUnderTitleBar)
                .frame(maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea(edges: .top)
            #endif
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0; refitLift() }
        #if os(macOS)
        .onGeometryChange(for: CGFloat.self) { min($0.size.width, Theme.readableWidth + 40) } action: { transcriptColumnWidth = $0 }
        #endif
        // The collapsed buttons float over the chat, not in a bar: a `safeAreaBar` draws its own
        // glass across the whole bottom edge, which hid the messages it was supposed to uncover.
        .overlay(alignment: .bottom) {
            if showsCollapsedBar {
                CollapsedComposerBar(
                    unreadCount: collapsedUnreadCount,
                    hasDraftBadge: conversation.hasCollapsedDraftBadge,
                    glass: bottomGlass,
                    onJump: { collapsedJumpTrigger += 1 },
                    onReply: expandAndFocusComposer
                )
                .transition(.opacity)
                .animation(collapseAnimation, value: showsCollapsedBar)
            }
        }
        .safeAreaBar(edge: .bottom) {
            if !showsCollapsedBar {
                bottomBar
                    .environment(\.composerCeiling, ceiling)
                    .transition(.opacity)
                    .animation(collapseAnimation, value: showsCollapsedBar)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        barHeight = height
                        if !keyboardUp { expandedBarHeight = height }
                        refitLift()
                    }
            }
        }
        .safeAreaBar(edge: .top) {
            VStack(spacing: 8) {
                // The access gateway turns Bot Mode away too, and Retry can't get past it: a Bot
                // chat offers the sign-in like any chat (`chatAccessExpired`, §11.10).
                if let roster, workspace.accessRefusal == nil {
                    BotModeBanner(roster: roster)
                } else {
                    ConnectionBanner(workspace: workspace)
                }
                #if os(iOS)
                // A share waiting for its gateway (`docs/share.md` §4): what was shared is saved,
                // and goes in the composer once the gateway answers.
                if let waiting = app.share.waiting {
                    ShareWaitingBanner(text: waiting.text)
                }
                #endif
                // ⌘F: find in the loaded chat (`docs/search.md` §2).
                if conversation.findText != nil {
                    FindInChatBar(conversation: conversation)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: conversation.findText == nil)
        }
        #if os(macOS)
        .toolbar { toolbar }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // How tall the title bar is, for the backing drawn under it (`MacTitleBarBacking`).
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { titleBarHeight = $0 }
        #endif
        .environment(\.helperNavigator, helperNavigator)
        .environment(\.inspectorModel, conversation.inspector)
        .modifier(HelperPresentation(conversation: conversation, workspace: workspace, navigator: helperNavigator))
        #if os(macOS)
        // The Inspector makes the chat a split view column, sized by AppKit from the chat's
        // minimum. A question card counts at its narrowest, picks as tall as their text, so with
        // one up that minimum passed the window's height: the chat was laid out taller than its
        // window, and while the window wasn't on screen AppKit kept re-solving it until it threw
        // (`docs/development.md`). The chat takes the room it's given.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        #endif
        // The Inspector: tabs for what the chat shows, beside it or in a sheet.
        .modifier(InspectorPresentation(conversation: conversation, workspace: workspace, usesPanel: usesInspectorPanel))
        #if os(iOS)
        // The composer can be removed while reading older messages; the editor must outlive it.
        .sheet(item: $conversation.quoteEdit) { edit in
            PassageCommentEditor(edit: edit, onSave: { comment in
                let wasCollapsed = showsCollapsedBar
                conversation.saveQuote(edit, comment: comment)
                if wasCollapsed { expandAndFocusComposer() }
            }, onCancel: { conversation.quoteEdit = nil })
        }
        // Outside the inspector column: inside it, iPad drops the chat's toolbar (model picker,
        // New Chat) even while the inspector is closed.
        .toolbar { toolbar }
        #endif
        // Review, Undo, the timeline and the off state (`docs/checkpoints.md`).
        .modifier(CheckpointSheets(model: conversation.checkpoints))
        // The count above the composer opens every request in flight (`docs/monitoring.md`):
        // a sheet on iPhone, a popover hanging from the chip on the Mac.
        #if os(iOS)
        .sheet(isPresented: $showsInflight) {
            InflightPanel(
                monitoring: app.monitoring, onRequest: openInflightRequest, onOpenStats: openStatsFromInflight
            )
            .presentationDetents([.height(InflightPanel.height(for: app.monitoring)), .large])
            .presentationDragIndicator(.visible)
        }
        #endif
        .sheet(item: $selectedInflight) { flight in
            MonitoringRequestDetailView(
                flight: flight, timezone: app.monitoring.snapshot?.timezone ?? "+00:00"
            )
            #if os(macOS)
            .frame(width: 540, height: 620)
            #endif
        }
        // The count is live: the app's monitor session reads while a chat is on screen.
        .onAppear { app.monitoring.setConsumer(inflightConsumerID, active: true) }
        .onDisappear { app.monitoring.setConsumer(inflightConsumerID, active: false) }
        // A turn's Changes row where the Inspector isn't beside the chat (`docs/chat.md` §1).
        .sheet(item: Binding(get: { conversation.inspector.changesSheet }, set: { conversation.inspector.changesSheet = $0 })) { target in
            TurnChangesSheet(target: target, changes: { conversation.changes(forTurn: $0) }) { path in
                // The sheet goes first: the Inspector's own sheet rises once it's down.
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    conversation.inspector.openFile(path)
                }
            }
        }
        // The screen stays as chats change: each chat's Inspector learns where it shows.
        .task(id: "\(ObjectIdentifier(conversation).hashValue)-\(usesInspectorPanel)") {
            conversation.inspector.showsAsPanel = usesInspectorPanel
        }
        // Hermes asks before switching to an expensive model (`config.set` → `confirm_required`):
        // the message that asked waits for the answer (`docs/sessions-and-models.md` §4.1).
        .alert(
            String(localized: "Switch to \(ModelNames.display(conversation.modelConfirmation?.selection.model ?? ""))?"),
            isPresented: Binding(
                get: { conversation.modelConfirmation != nil },
                // Any other dismissal (the screen closing) is Keep Current Model: the message must
                // not be left waiting on an alert nobody can answer.
                set: { if !$0 { conversation.dismissModelConfirmation() } }
            ),
            presenting: conversation.modelConfirmation
        ) { confirmation in
            Button(String(localized: "Switch")) { conversation.confirmModel(confirmation) }
            Button(String(localized: "Keep Current Model"), role: .cancel) {
                conversation.keepCurrentModel(confirmation)
            }
        } message: { confirmation in
            Text(confirmation.message.isEmpty ? String(localized: "Hermes asks before switching to this model.") : confirmation.message)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { screenSize = $0 }
        // Steer from the inspector: the chat's composer takes the note.
        .onChange(of: conversation.helperSteerTarget) { _, target in
            if target != nil, isWide { composerFocused = true }
        }
        .navigationTitle(navigationTitle)
        .toolbarTitleDisplayMode(.inline)
        .task(id: conversation.id) {
            conversation.loadIfNeeded()
        }
        // First send in an empty chat on iPad and Mac: the centred composer glides to the bottom.
        .onChange(of: centersComposer) {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .snappy(duration: 0.42, extraBounce: 0.04)) {
                updateLift()
            }
        }
        .modifier(ChatHaptics(conversation: conversation, enabled: hapticsEnabled))
        .onChange(of: docksWhileTyping) { _, docks in
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : Theme.cardMotion) { docksRequest = docks }
        }
        // Something new to answer over an empty composer: the keyboard steps aside for its card.
        // Mid-typing it docks, and the typing carries on (`docs/quick-actions.md` §1).
        .onChange(of: conversation.waitingItems.map(\.id)) { old, new in
            guard new.contains(where: { !old.contains($0) }) else { return }
            let draftIsEmpty = conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && conversation.attachments.isEmpty && conversation.files.isEmpty
            if RequestDock.keyboardStepsAside(forArrivalWith: composerFocused, draftIsEmpty: draftIsEmpty, isWide: isWide) {
                composerFocused = false
            }
        }
        .onChange(of: conversation.id) {
            // Another chat in the same screen: nothing of the last one's carries over.
            collapseExpansion.resetForConversationSwitch()
            composerPresentationActive = false
            showsPermissions = false
            isComposerCollapsed = false
            collapsedUnreadCount = 0
            chipsHeight = 0
            #if os(macOS)
            if let restored = TranscriptView.warmRestore(
                for: conversation,
                workspace: workspace,
                warmStore: router?.transcriptWarmStore,
                windowID: router?.windowID,
                columnWidth: transcriptColumnWidth
            ) {
                isScrolledUnderTitleBar = restored.isScrolledPastTop
            } else {
                isScrolledUnderTitleBar = false
            }
            #endif
        }
        .onChange(of: isComposerInteracting) { _, active in
            collapseExpansion.interactionChanged(active)
        }
        .onChange(of: showsCollapsedBar) { _, collapsed in
            if !collapsed, isComposerCollapsed { isComposerCollapsed = false }
        }
        .modifier(CollapseKeyboardBehaviour(
            conversation: conversation,
            allowsCollapse: allowsComposerCollapse,
            collapseExpansion: $collapseExpansion,
            onExpandAndFocus: expandAndFocusComposer
        ))
        .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
            // A chat that can't send pictures doesn't take them (the composer's own drop says so).
            guard conversation.supportsImages else { return false }
            AttachmentLoader.load(providers) { conversation.attachments.append($0) }
            return true
        }
        #if DEBUG
        // `-HERMES_OPEN_VOICE YES` starts Talk in the first chat that opens, once per launch
        // (`LaunchFlags`): opening another chat after the call doesn't start one again.
        .task {
            guard UserDefaults.standard.bool(forKey: "HERMES_OPEN_VOICE"), !TalkCenter.shared.isActive else {
                return
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, LaunchFlags.takeSwitch("HERMES_OPEN_VOICE") else { return }
            startTalk()
        }
        #endif
        // ⌥⌘V (Chat → Talk): start a call here; the menu ends one.
        .onChange(of: workspace.voiceToggleRequests) { startTalk() }
        // Type, in the call: the cursor goes to this chat's field.
        .onChange(of: TalkCenter.shared.typeRequests) {
            guard TalkCenter.shared.session?.conversation === conversation else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                composerFocused = true
            }
        }
        // The call minimised (`talkMinimised`): its pill at the top of the chat.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let call = TalkCenter.shared.session, !TalkCenter.shared.isExpanded {
                CallPill(session: call)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if let waiting = TalkCenter.shared.pendingCall, !TalkCenter.shared.isExpanded {
                // A call from outside the app, minimised while it waits (`talkWaitingMinimised`).
                PendingCallPill(call: waiting)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: TalkCenter.shared.isExpanded)
        // While this chat is on screen its Inspector keeps its previews; switching away or
        // leaving cancels the task, and they're let go a while later.
        .task(id: conversation.id) {
            let inspector = conversation.inspector
            let shown = conversation
            inspector.chatOnScreen()
            // While it shows, its background processes are looked at every 5 s (`docs/background-processes.md`
            // §1) and a turn going on elsewhere every 10 s.
            shown.screenChanged(shown: true)
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            shown.screenChanged(shown: false)
            inspector.chatLeftScreen()
        }
        // Whether the Bot's ··· menu offers Open Screen: asked once the chat shows and Bot Mode is up
        // (`docs/inspector.md` §2.6); starts and stops elsewhere arrive as `display.status`.
        .task(id: "\(conversation.id)-\(roster?.isConnected == true)") {
            guard roster?.isConnected == true else { return }
            await conversation.inspector.screenController().refreshStatus()
        }
        .task(id: conversation.id) {
            guard workspace.voiceModeRequested else { return }
            workspace.voiceModeRequested = false
            try? await Task.sleep(for: .milliseconds(350))
            startTalk()
        }
    }

    // MARK: Requests

    /// While typing on a phone, the card steps aside for the dock.
    private var docksWhileTyping: Bool {
        RequestDock.docks(composerFocused: composerFocused, isWide: isWide)
    }

    /// The room above the rest of the bar, up to the top bar. On a turned phone a long card was
    /// taller than that and pushed the composer off the screen, so past it the card scrolls
    /// (`docs/quick-actions.md` §1).
    private var dockRoom: CGFloat {
        guard let ceiling, let dockBottom, dockBottom > ceiling else { return .infinity }
        return max(160, dockBottom - ceiling - 12)
    }

    private var dockOverflows: Bool { dockContentHeight > dockRoom + 1 }

    /// The card in a scroll view that is as tall as the card while it fits. It is always there,
    /// so turning the phone keeps the card's state; it scrolls and clips only past `dockRoom`,
    /// with the answers kept in view just above the composer. The card's glass has its own
    /// container inside the scroll view: the bar's container draws its glass above any clip, so
    /// a card in it ran on under the top bar.
    private var fittedRequestDock: some View {
        ScrollView(.vertical) {
            GlassEffectContainer(spacing: 10) {
                requestDock
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockContentHeight = $0 }
        }
        .modifier(HugsContent(maxHeight: dockRoom))
        .scrollPosition($dockScroll)
        .defaultScrollAnchor(.bottom)
        // A card that only starts to overflow when the phone turns kept its top in view on iOS 27,
        // with the answers below the edge, so it moves to them when it appears, starts to
        // overflow or turns, and when its room changes until the person scrolls it themselves.
        .onAppear { showDockAnswers() }
        .onChange(of: dockOverflows) { showDockAnswers() }
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { _ in showDockAnswers() }
        .onChange(of: dockRoom) {
            if !dockScrolledByPerson { dockScroll.scrollTo(edge: .bottom) }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .tracking || phase == .interacting { dockScrolledByPerson = true }
        }
        .scrollDisabled(!dockOverflows)
        .scrollClipDisabled(!dockOverflows)
        .scrollBounceBehavior(.basedOnSize)
        .scrollEdgeEffectHidden()
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY.rounded() } action: { dockBottom = $0 }
    }

    private func showDockAnswers() {
        dockScrolledByPerson = false
        dockScroll.scrollTo(edge: .bottom)
    }

    @ViewBuilder
    private var requestDock: some View {
        if docksRequest {
            NeedsYouDock(conversation: conversation) { composerFocused = false }
                .modifier(DockSlot(id: "dock", glass: bottomGlass))
        } else if let approval = conversation.pendingApproval {
            ApprovalCard(
                approval: approval,
                asker: askerName,
                waiting: conversation.waitingApprovals,
                onChoice: { conversation.respond(to: approval, with: $0) },
                onChoiceForAll: conversation.respondToAll,
                extras: conversation.usesGateway ? ApprovalCard.Extras(
                    explain: { conversation.deny(approval, saying: String(localized: "Explain what this command does and why you need it.")) },
                    denyWithNote: { conversation.deny(approval, saying: $0) },
                    allowEverything: {
                        // Never for a card fill or a flagged command: those are answered on their
                        // own card (an alert left up as the request changed lands here too).
                        guard !approval.isPaymentFill, !approval.smartDenied else { return }
                        conversation.setAllowsEverything(true)
                        conversation.respond(to: approval, with: .once, quietly: true)
                    },
                    showPermissions: { showsPermissions = true }
                ) : nil
            )
            // A new request gets a new card: no alert or Face ID prompt carries over to it.
            .id(approval.id)
            .sheet(isPresented: $showsPermissions) {
                ChatPermissionsSheet(conversation: conversation)
            }
            .modifier(DockSlot(id: "approval", glass: bottomGlass))
        } else if let request = conversation.shownRequest {
            VStack(alignment: .trailing, spacing: 6) {
                // Several waiting: which one of how many, stepped through as in the dock.
                let requests = conversation.requests.map(WaitingItem.request)
                if requests.count > 1, let index = requests.firstIndex(where: { $0.id == "r:" + request.id }) {
                    WaitingStepper(conversation: conversation, items: requests, index: index)
                        .padding(.horizontal, 4)
                        .glassEffect(.regular, in: .capsule)
                }
                RequestCard(request: request, conversation: conversation)
                    .id(request.id)
                    .modifier(DockSlot(id: "approval", glass: bottomGlass))
            }
        }
    }

    // MARK: Talk

    /// Talk (`docs/voice.md` §4): full screen on iPhone and iPad portrait, a panel on iPad
    /// landscape, its own window on the Mac.
    private var voiceModeAction: (() -> Void)? {
        startTalk
    }

    private func startTalk() {
        composerFocused = false
        TalkCenter.shared.start(conversation: conversation, workspace: workspace)
    }

    /// Who asks for approvals here.
    private var askerName: String {
        if let roster, let name = conversation.botName { return roster.bot(named: name)?.title ?? name }
        return "Hermes"
    }

    /// Who reads this chat's replies aloud (`docs/voice.md` §3).
    private var listenContext: ListenContext {
        let audio = conversation.audioBackend
        let botName = conversation.botName
        let profile = botName ?? conversation.chatProfile
        let roster = workspace.roster
        var bot = profile.flatMap { roster?.bot(named: $0) }
        // chatProfile already resolves a named gateway home. Only the primary profile
        // can use the roster's default Bot when there is no exact match.
        if let roster, bot == nil, botName == nil, profile == nil || profile == "default" {
            bot = roster.visibleBots.first(where: \.isDefault) ?? roster.profiles.first(where: \.isDefault)
        }
        let speaker = bot?.title ?? profile ?? "Hermes"
        let appearance: BotAppearance
        if let bot, let roster {
            appearance = roster.appearance(for: bot)
        } else if let profile, !profile.isEmpty {
            appearance = BotAppearance(profile: profile)
        } else {
            appearance = BotAppearance(profile: "hermes")
        }
        let title = navigationTitle
        // When Listen falls back to this device's voice, the mini player says why (`docs/voice.md` §6.1).
        let setup = VoiceSetup.of(workspace)
        let note = setup.status("listen", profile: botName).flatMap { $0.state == .limited ? $0 : nil }
        return ListenContext(title: title.isEmpty ? speaker : title, speaker: speaker, appearance: appearance,
                             backend: audio?.client, profile: audio?.profile, setupNote: note,
                             onSpeechFailure: { [weak setup] why in setup?.noteSpeechFailure(why, profile: botName) })
    }

    private var navigationTitle: String {
        if let roster, let name = conversation.botName {
            return roster.bot(named: name)?.title ?? name
        }
        // The same name the top bar shows (`ChatHeaderTitle`), so the window title and the bar
        // never disagree about where the person is.
        let session = conversation.stableKey.flatMap { workspace.session(forKey: $0) }
        return ChatHeader.title(of: session, fallback: String(localized: "New chat"))
    }

    // MARK: Content

    #if os(macOS)
    private func residentContent(_ router: WindowRouter) -> some View {
        let deck = router.transcriptWarmStore.pages
        let models = deck.visible(conversation, workspace: workspace.id)
        let selected = conversation.id
        return ZStack {
            ForEach(models, id: \.id) { model in
                let active = model === conversation
                ResidentPage(screen: self, model: model, active: active)
                    .equatable()
                    .environment(\.inspectorModel, model.inspector)
                    .transformEnvironment(\.pausesDecorativeMotion) { $0 = $0 || !active }
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .disabled(!active)
                    .transaction { if !active { $0.disablesAnimations = true } }
            }
        }
        .onChange(of: selected, initial: true) {
            deck.select(conversation, workspace: workspace.id, window: router.windowID)
        }
        .onChange(of: models.map(\.id)) { deck.discardInvalid() }
        .onDisappear { deck.clear(workspace: workspace.id) }
    }

    /// Keep the mounted subtree while the front chat changes. A parked page must neither
    /// observe the front chat's Listen context nor keep that chat alive after eviction.
    private struct ResidentPage: View, Equatable {
        let screen: ChatScreen
        let owner: ObjectIdentifier
        /// Only parked inputs compare equal across updates. The ForEach owns view identity.
        let frontUpdate: UUID?

        init(screen: ChatScreen, model: ConversationModel, active: Bool) {
            var page = screen
            if !active { page.conversation = model }
            self.screen = page
            self.owner = ObjectIdentifier(model)
            self.frontUpdate = active ? UUID() : nil
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.owner == rhs.owner && lhs.frontUpdate == rhs.frontUpdate
        }

        var body: some View {
            screen.content(for: screen.conversation, isFrontPage: frontUpdate != nil)
        }
    }

    /// Keep the last check with this mounted page. A connection change while parked is
    /// picked up on return, without checking again on every switch.
    private struct VoiceCheck: ViewModifier {
        let workspace: BotWorkspace
        let profile: String?
        let isFrontPage: Bool

        private struct Request: Equatable {
            let workspace: UUID
            let profile: String?
            let connected: Bool?
        }
        private let checked = State<Request?>()

        func body(content: Content) -> some View {
            let request = Request(workspace: workspace.id, profile: profile, connected: workspace.roster?.isConnected)
            content
                .onChange(of: request) {
                    // A disconnect and reconnect can end on the same value.
                    if !isFrontPage { checked.wrappedValue = nil }
                }
                .task(id: isFrontPage ? request : nil) {
                    guard isFrontPage, !Task.isCancelled, checked.wrappedValue != request,
                          request.connected == workspace.roster?.isConnected else { return }
                    checked.wrappedValue = request
                    await VoiceSetup.of(workspace).checkIfStale(profile: request.profile)
                }
        }
    }
    #endif

    @ViewBuilder
    private func content(for conversation: ConversationModel, isFrontPage: Bool = true) -> some View {
        switch conversation.loadState {
        case .idle where conversation.isEmpty && !conversation.isKnownEmpty,
             .loading where conversation.isEmpty:
            // An existing chat on its way: no greeting, no centred composer, and the chat's shape
            // if it takes a moment.
            ChatSkeleton()
        case .failed(let error) where conversation.isEmpty:
            StateMessage(
                symbol: "exclamationmark.bubble",
                title: String(localized: "Couldn't load this chat"),
                message: error.errorDescription,
                actionTitle: String(localized: "Try Again"),
                action: conversation.reload
            )
        default:
            if conversation.isEmpty, let roster, let name = conversation.botName {
                if roster.hasLoaded || roster.state.isOnline {
                    BotHelloView(
                        roster: roster,
                        botName: name,
                        conversation: conversation,
                        workspace: workspace,
                        centersComposer: centersComposer,
                        composerFocused: composerFocusedBinding
                    )
                } else {
                    ChatSkeleton()
                }
            } else if conversation.isEmpty {
                EmptyChatView(
                    workspace: workspace,
                    conversation: conversation,
                    centersComposer: centersComposer
                )
            } else {
                Group {
                    #if os(iOS)
                    // A tap on the chat puts the keyboard or expanded bar away, as dragging does.
                    TranscriptView(
                        conversation: conversation,
                        workspace: workspace,
                        onTap: collapseExpansion.allowsExplicitTapDismiss ? { collapseExpansion.explicitDismiss() } : nil,
                        collapseContext: collapseContext,
                        isComposerCollapsed: collapsedBinding,
                        collapsedUnreadCount: $collapsedUnreadCount,
                        collapsedJumpTrigger: collapsedJumpTrigger,
                        onRenewedScroll: { collapseExpansion.renewedScroll() },
                        onReachedBottom: { collapseExpansion.reachedBottom() }
                    )
                    #else
                    let activeConversationID = conversation.id
                    TranscriptView(
                        conversation: conversation,
                        workspace: workspace,
                        onTap: isFrontPage && collapseExpansion.allowsMacExplicitTapDismiss ? {
                            guard workspace.currentConversation.id == activeConversationID else { return }
                            collapseExpansion.explicitDismiss()
                        } : nil,
                        collapseContext: isFrontPage ? collapseContext : .disabled,
                        isComposerCollapsed: isFrontPage ? collapsedBinding : .constant(false),
                        collapsedUnreadCount: isFrontPage ? $collapsedUnreadCount : .constant(0),
                        collapsedJumpTrigger: isFrontPage ? collapsedJumpTrigger : 0,
                        onRenewedScroll: isFrontPage ? {
                            guard workspace.currentConversation.id == activeConversationID else { return }
                            collapseExpansion.renewedScrollOnDesktop()
                        } : nil,
                        onReachedBottom: isFrontPage ? {
                            guard workspace.currentConversation.id == activeConversationID else { return }
                            collapseExpansion.reachedBottomOnDesktop()
                        } : nil,
                        onTopScrolledChange: { scrolled in
                            guard workspace.currentConversation.id == activeConversationID else { return }
                            isScrolledUnderTitleBar = scrolled
                        },
                        warmStore: router?.transcriptWarmStore,
                        windowID: router?.windowID,
                        initialColumnWidth: transcriptColumnWidth,
                        isFrontPage: isFrontPage
                    )
                    #endif
                }
                // Voice messages and the Bot's audio play from the chat's gateway; replies are
                // read in the Bot's voice (`docs/voice.md` §2, §3).
                .environment(\.clipBackend, conversation.audioBackend?.client)
                .environment(\.clipGateway, Optional(workspace.id))
                .environment(\.listenContext, listenContext)
                #if os(macOS)
                .modifier(VoiceCheck(workspace: workspace, profile: conversation.botName, isFrontPage: isFrontPage))
                #else
                .task(id: workspace.roster?.isConnected) {
                    await VoiceSetup.of(workspace).checkIfStale(profile: conversation.botName)
                }
                #endif
            }
        }
    }

    /// How far to raise the composer so it sits a little above the middle of an empty chat,
    /// leaving room above it for the greeting.
    /// Measurements only re-fit a centred composer (window resized, keyboard shown); the glide
    /// down on the first send is `onChange(of: centersComposer)`'s, animated.
    private func refitLift() {
        if centersComposer { updateLift() }
    }

    /// Centred suggestion chips sit below the composer only in an empty Bot Chat.
    private var showsCentredChips: Bool {
        centersComposer && roster != nil && conversation.botName != nil
    }

    private func updateLift() {
        let target: CGFloat
        if centersComposer, contentHeight > 0, barHeight > 0 {
            let total = contentHeight + barHeight
            let bottomPadding: CGFloat = isWide ? 14 : 6
            let activeChipsHeight = showsCentredChips ? chipsHeight : 0
            let fromBottom = total * 0.5 - composerHeight / 2 - activeChipsHeight - bottomPadding
            target = max(0, min(fromBottom, total - composerHeight - activeChipsHeight - 220))
        } else {
            target = 0
        }
        if abs(target - lift) > 0.5 { lift = target }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if conversation.pendingApproval != nil || !conversation.requests.isEmpty {
                fittedRequestDock
                    .transition(reduceMotion ? .opacity : .risesFromComposer)
            }
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    if let notice = conversation.refusedNotice {
                        RefusedBanner(notice: notice, onRetry: conversation.retryRefused) { conversation.refusedNotice = nil }
                            .glassEffectID("refused", in: bottomGlass)
                            .transition(ComposerView.rowAppears)
                    } else if let banner = conversation.banner {
                        ErrorBanner(error: banner) { conversation.banner = nil }
                            .glassEffectID("banner", in: bottomGlass)
                            .transition(ComposerView.rowAppears)
                    }
                    if let goal = conversation.goal {
                        GoalBar(goal: goal, onClear: conversation.clearGoal)
                            .glassEffectID("goal", in: bottomGlass)
                            .transition(ComposerView.rowAppears)
                    }
                    // A reply being read aloud, from this chat or another (`miniPlayer`): 12 pt above
                    // the composer (the stack's 10 and 2 more), riding up with it as it grows
                    // (`docs/voice.md` §3).
                    if ListenPlayer.shared.isActive {
                        ListenMiniPlayer()
                            .glassEffectID("listen", in: bottomGlass)
                            .padding(.bottom, 2)
                            .transition(ComposerView.rowAppears)
                    }
                    // iPhone and iPad portrait: the Inspector's pill (`inspectorPill`) above the
                    // composer, with the in-flight count at the right end of the same row.
                    inspectorAndInflight
                    ComposerView(
                        conversation: conversation,
                        workspace: workspace,
                        focused: composerFocusedBinding,
                        onVoiceMode: voiceModeAction,
                        onInteractionChange: { active in
                            composerPresentationActive = active
                            collapseExpansion.interactionChanged(
                                active || isComposerInteracting
                            )
                        },
                        onTransientFocusLoss: {
                            collapseExpansion.transientFocusLoss()
                        }
                    )
                        .glassEffectID("composer", in: bottomGlass)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                    if centersComposer, let roster, let name = conversation.botName {
                        BotSuggestionChips(roster: roster, botName: name, conversation: conversation, focused: composerFocusedBinding, centered: true)
                            .padding(.top, 6)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height + 16 } action: { chipsHeight = $0 }
                            .transition(ComposerView.rowAppears)
                    }
                }
            }
        }
        .frame(maxWidth: Theme.readableWidth + 40)
        .padding(.horizontal, isWide ? 20 : 10)
        .padding(.bottom, (isWide ? 14 : 6) + lift)
    }


    /// The row above the composer: the Inspector's pill on the left, the in-flight count at the
    /// right end. Either can be absent; with both absent the row goes, as it did before.
    @ViewBuilder private var inspectorAndInflight: some View {
        let showsPill = !usesInspectorPanel
            && !conversation.inspector.tabs.isEmpty
            && !conversation.inspector.isPresented
        let showsChip = InflightChip.shows(for: app.monitoring)
        if showsPill || showsChip {
            HStack(spacing: 10) {
                if showsPill {
                    InspectorPill(inspector: conversation.inspector)
                }
                Spacer(minLength: 0)
                if showsChip {
                    InflightChip(monitoring: app.monitoring) {
                        // The click that opens the panel must not also dismiss it: it takes
                        // the next runloop turn, after this click has been delivered.
                        Task { @MainActor in showsInflight = true }
                    }
                    .accessibilityIdentifier("chat.inflight")
                    #if os(macOS)
                    // The Mac reads it by the button, not over the whole window.
                    .popover(isPresented: $showsInflight, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                        InflightPanel(
                            monitoring: app.monitoring,
                            onRequest: openInflightRequest,
                            onOpenStats: openStatsFromInflight
                        )
                    }
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(ComposerView.rowAppears)
        }
    }

    /// A row in the panel: the panel goes first, then the request's own page.
    private func openInflightRequest(_ flight: MonitoringFlight) {
        showsInflight = false
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            selectedInflight = flight
        }
    }

    private func openStatsFromInflight() {
        showsInflight = false
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            router?.sheet = .monitoring
        }
    }

    // MARK: Toolbar

    /// One set of items for every chat, Bot or not: what changes is inside them. Two toolbars, one
    /// for each, made switching between a chat and a Bot's chat rebuild every item of the window's
    /// toolbar and lay it out again, much of the switch on the Mac (`docs/chat.md` §4).
    ///
    /// On the Mac an item is also replaced, and the toolbar laid out again, whenever the views in
    /// it change kind: a title that is the chat's name in one chat and the Bot's title in the
    /// next, or ··· in place of New Chat. So there each item keeps one kind of view. The chat's
    /// title (leading, as on iPhone and iPad) and the Bot's title (centred) are two items, and
    /// Routines, New Chat and ··· are always there, each hidden where it doesn't belong.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        #if os(macOS)
        ToolbarItem(placement: .navigation) {
            ChatHeaderTitle(conversation: conversation, workspace: workspace)
        }
        // Plain text on the bar, as on iPhone and iPad, not in a glass capsule of its own.
        .sharedBackgroundVisibility(.hidden)
        .hidden(sidebarShowsOverChat || isBotChat)
        ToolbarItem(placement: .principal) {
            ZStack {
                botChatTitle
            }
        }
        .hidden(sidebarShowsOverChat || !isBotChat)
        inspectorToolbarItem
        if !windowIsNarrow {
            ToolbarItem(placement: .primaryAction) {
                routinesButton
            }
            .hidden(!isBotChat)
        }
        ToolbarItem(placement: .primaryAction) {
            newChatButton
        }
        .hidden(isBotChat)
        ToolbarItem(placement: .primaryAction) {
            botMenu
        }
        .hidden(!isBotChat)
        #else
        ToolbarItem(placement: .principal) {
            chatTitle
        }
        inspectorToolbarItem
        // Hiding a toolbar item needs iOS 26.4, so before it the item is left out.
        if isBotChat, !windowIsNarrow {
            ToolbarItem(placement: .primaryAction) {
                routinesButton
            }
        }
        ToolbarItem(placement: .primaryAction) {
            if isBotChat {
                botMenu
            } else {
                newChatButton
            }
        }
        #endif
    }

    private var isBotChat: Bool { roster != nil && conversation.botName != nil }

    @ViewBuilder
    private var chatTitle: some View {
        if let roster, let name = conversation.botName {
            BotChatTitle(roster: roster, botName: name, conversation: conversation)
        } else {
            // Where the person is (`docs/chat.md` §4): the chat's name and its profile.
            ChatHeaderTitle(conversation: conversation, workspace: workspace)
        }
    }

    #if os(macOS)
    /// A Bot's chat's title, centred on the Mac; the chat's own title is the leading item there.
    @ViewBuilder
    private var botChatTitle: some View {
        if let roster, let name = conversation.botName {
            BotChatTitle(roster: roster, botName: name, conversation: conversation)
        }
    }
    #endif

    private var routinesButton: some View {
        Button {
            if let roster, let name = conversation.botName {
                roster.routinesBot = name
            }
        } label: {
            Image(systemName: "alarm")
        }
        .accessibilityLabel("Routines")
        .help("Routines")
    }

    /// The Bot's ···; empty outside a Bot's chat, where the Mac keeps it hidden.
    private var botMenu: some View {
        Menu {
            if let roster, let name = conversation.botName {
                if let bot = roster.bot(named: name) {
                    BotActions(roster: roster, bot: bot)
                }
                Divider()
                if conversation.inspector.offersOpenScreen {
                    Button("Open Screen", systemImage: InspectorTab.Kind.screen.symbol) {
                        conversation.inspector.open(.screen)
                    }
                }
                Button("Compact Chat", systemImage: "arrow.down.right.and.arrow.up.left") {
                    conversation.draft = "/compact"
                    conversation.send()
                }
                .disabled(conversation.isWorking || conversation.sessionID == nil)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
    }

    /// The Inspector's button (Mac, iPad): ink while the panel is open.
    @ToolbarContentBuilder
    private var inspectorToolbarItem: some ToolbarContent {
        if isWide {
            ToolbarItem(placement: .primaryAction) {
                InspectorToolbarButton(inspector: conversation.inspector)
            }
        }
    }

    /// Whether this screen is already an empty draft targeting the currently selected profile.
    private var isEmptyDraftForSelectedProfile: Bool {
        guard conversation.isEmpty && conversation.sessionID == nil else { return false }
        let target: String? = workspace.isHomeProfile(named: workspace.selectedProfile) ? nil : workspace.selectedProfile
        return conversation.newChatProfile == target
    }

    private var newChatButton: some View {
        Button {
            workspace.startNewChat()
        } label: {
            Image(systemName: "square.and.pencil")
        }
        .accessibilityLabel("New chat")
        .help("New chat (⌘N)")
        .disabled(isEmptyDraftForSelectedProfile)
    }
}

#if os(macOS)
/// The Mac's title bar over the chat: a fully opaque 52 pt canvas bar so content below it stays
/// crisp with no grey fade band, plus a subtle 0.5 pt hairline that appears once content scrolls
/// underneath (`docs/chat.md` §4). Nothing in it takes a click.
private struct MacTitleBarBacking: View {
    let height: CGFloat
    var showsDivider = false

    /// The unified toolbar's height. The measured inset can read 0 or 2 for a while (a window
    /// opening or coming back, the title bar hidden in full screen until the pointer reaches it),
    /// and the bar followed it down to nothing: the messages ran across the title again.
    static let toolbarHeight: CGFloat = 52

    var body: some View {
        let total = max(height, Self.toolbarHeight)
        Theme.canvas
            .frame(height: total)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 0.5)
                    .opacity(showsDivider ? 1 : 0)
                    .animation(.easeOut(duration: 0.16), value: showsDivider)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
#endif

/// Sent, finished and needs-you taps. Changes within one chat count, not a switch to another chat
/// with other counts (the screen stays as chats change).
private struct ChatHaptics: ViewModifier {
    let conversation: ConversationModel
    let enabled: Bool

    private struct Count: Equatable {
        let chat: UUID
        let value: Int
    }

    private struct Request: Equatable {
        let chat: UUID
        let id: String?
    }

    private var sent: Count { Count(chat: conversation.id, value: conversation.sentTurns) }
    private var completed: Count { Count(chat: conversation.id, value: conversation.completedTurns) }
    private var approval: Request { Request(chat: conversation.id, id: conversation.pendingApproval?.id) }

    private func sameChat(_ old: Count, _ new: Count) -> Bool { enabled && old.chat == new.chat }

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(.impact(weight: .light), trigger: sent, condition: sameChat)
            .sensoryFeedback(.success, trigger: completed, condition: sameChat)
            .sensoryFeedback(.warning, trigger: approval) { (old: Request, new: Request) -> Bool in
                enabled && old.chat == new.chat && new.id != nil
            }
    }
}

/// A chat on its way (`chatSkeleton`, `docs/chat.md` §4): the shape of a chat, newest at the
/// bottom as the transcript lays it out, so the messages arrive into the room they'll take
/// instead of replacing a spinner. It waits a beat before showing, so a fast load doesn't flash
/// it, and holds still: an idle placeholder doesn't wake the CPU.
private struct ChatSkeleton: View {
    @State private var shows = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            VStack(alignment: .leading, spacing: 30) {
                Spacer(minLength: 0)
                bubble(width: min(260, width * 0.5))
                reply(lines: [1, 0.96, 0.88, 0.52], width: width)
                bubble(width: min(180, width * 0.36))
                reply(lines: [1, 0.92, 0.64], width: width)
            }
            .frame(width: width, height: proxy.size.height, alignment: .bottom)
        }
        .frame(maxWidth: Theme.readableWidth)
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(shows ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Loading the chat"))
        // Gone as the chat fades in (`TranscriptView`'s `settled`): one crossfade, no blank frame.
        .transition(.opacity.animation(.easeOut(duration: 0.2)))
        .task {
            try? await Task.sleep(for: .milliseconds(150))
            withAnimation(.easeOut(duration: 0.25)) { shows = true }
        }
    }

    /// Your message: a bubble's height and shape, on the right.
    private func bubble(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: Theme.Radius.bubble, style: .continuous)
            .fill(Theme.surface)
            .frame(width: width, height: 44)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// A reply: lines of text, the last one short.
    private func reply(lines: [CGFloat], width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(lines.indices, id: \.self) { index in
                Capsule()
                    .fill(Theme.surface)
                    .frame(width: width * lines[index], height: 12)
            }
        }
    }
}

/// Shown under the toolbar when Bot Mode's backend is unreachable or needs a sign-in.
private struct BotModeBanner: View {
    let roster: BotRoster

    var body: some View {
        switch roster.state {
        case .failed(let message):
            BotModeProblem(roster: roster, message: message, needsSignIn: false)
                .padding(.horizontal, 12)
                .frame(maxWidth: Theme.readableWidth + 40)
        case .signInRequired(let message):
            BotModeProblem(roster: roster, message: message, needsSignIn: true)
                .padding(.horizontal, 12)
                .frame(maxWidth: Theme.readableWidth + 40)
        default:
            EmptyView()
        }
    }
}

/// Shown under the toolbar while a share waits for its gateway to connect (`docs/share.md` §4):
/// the share is saved, and goes in the composer once the gateway answers. No button: the app
/// reconnects on its own, and looks in the inbox again each time it comes to the front.
#if os(iOS)
struct ShareWaitingBanner: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.and.arrow.down")
                .foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(Theme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 12)
        .frame(maxWidth: Theme.readableWidth + 40)
    }
}
#endif

/// Shown under the toolbar when the gateway can't be reached.
struct ConnectionBanner: View {
    let workspace: BotWorkspace
    @Environment(AppModel.self) private var app
    @Environment(WindowRouter.self) private var router: WindowRouter?
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var signsIn = false
    @State private var showsBackendAccessGuidance = false

    var body: some View {
        if let migration = workspace.bot.needsBackendMigration, workspace.bot.backend == nil {
            backendMigrationBanner(migration)
        } else if case .failed(let error) = workspace.connection, let refusal = error.accessRefusal {
            accessBanner(refusal)
        } else if case .failed(let error) = workspace.connection {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle")
                    .foregroundStyle(Theme.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text(error.errorDescription ?? "")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.primaryText)
                    if let suggestion = error.recoverySuggestion {
                        Text(suggestion)
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                Spacer(minLength: 8)
                if error == .missingAPIKey || error == .unauthorized || Self.needsSignIn(error) {
                    Button(Self.needsSignIn(error) ? "Sign In…" : "Edit Server") {
                        router?.sheet = .editGateway(workspace.bot)
                    }
                    .cardButton()
                    .controlSize(.small)
                } else if Self.isDeviceSetting(error) {
                    // A setting on this device is in the way (`docs/setup.md` §4.15).
                    Button("Open Settings") { DeviceSetup.openSettings(.localNetwork) }
                        .cardButton()
                        .controlSize(.small)
                } else {
                    Button("Retry") {
                        Task { await workspace.connect() }
                    }
                    .cardButton()
                    .controlSize(.small)
                }
            }
            .padding(12)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .frame(maxWidth: Theme.readableWidth + 40)
        }
    }

    /// Orange migration banner for a preserved legacy-only record awaiting a Hermes backend address.
    private func backendMigrationBanner(_ migration: BotConfiguration.BackendMigration) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(migration.bannerMessage(serverName: workspace.bot.name))
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Update Server…") {
                router?.sheet = .editGateway(workspace.bot)
            }
            .inkFilledButton()
            .controlSize(.small)
        }
        .padding(12)
        .background(Theme.warningTint, in: .rect(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Theme.warning.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .frame(maxWidth: Theme.readableWidth + 40)
    }

    /// An access gateway or proxy turned the app away before Hermes saw it (`accessTokenBanner`,
    /// `docs/connecting-and-voice.md` §11.5): what it said, and Access to fix it. A gateway that
    /// signs in in the browser signs in again right here (`chatAccessExpired`, §11.10).
    private func accessBanner(_ refusal: AccessRefusal) -> some View {
        HStack(spacing: 10) {
            Image(systemName: refusal.isSignIn ? "lock.shield.fill" : "xmark.shield")
                .foregroundStyle(refusal.isSignIn ? Theme.secondaryText : Theme.danger)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(refusal.bannerTitle)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.primaryText)
                Text(refusal.bannerDetail(gateway: workspace.bot.name))
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if refusal.isSignIn, workspace.bot.access?.method == .browserSignIn {
                Button("Sign In…") {
                    if workspace.bot.baseURL != nil {
                        signsIn = true
                    } else {
                        showsBackendAccessGuidance = true
                    }
                }
                .inkFilledButton()
                .controlSize(.small)
            } else {
                Button("Access") {
                    router?.sheet = .editGateway(workspace.bot)
                }
                .inkFilledButton()
                .controlSize(.small)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .frame(maxWidth: Theme.readableWidth + 40)
        .accessSignIn(
            isPresented: Binding(
                get: { signsIn && workspace.bot.baseURL != nil },
                set: { signsIn = $0 }
            ),
            gateway: workspace.bot.baseURL,
            identity: app.clientIdentity(for: workspace.bot)
        ) { session in
            let bot = workspace.bot
            guard let session else {
                // The page closed without a sign-in: look again, so the banner says what's true.
                Task { await workspace.connect() }
                return
            }
            do {
                try app.saveAccessSession(session, for: bot.id)
            } catch {
                ConnectionLog.logger.error("access: couldn't keep the sign-in: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
            }
        }
        .sheet(isPresented: $showsBackendAccessGuidance) {
            ServerWebAccessGuidanceSheet(workspace: workspace, refusal: refusal) {
                router?.sheet = .editGateway(workspace.bot)
            }
        }
    }

    /// Local Network, Wi-Fi or Mobile Data turned off for Hermes.
    static func isDeviceSetting(_ error: HermesError) -> Bool {
        guard case .unreachable(_, let reason) = error else { return false }
        return reason == .localNetworkDenied || reason == .mobileDataOff || reason == .wifiOff
    }

    private static func needsSignIn(_ error: HermesError) -> Bool {
        if case .server(401, "needs_sign_in", _) = error { return true }
        return false
    }
}

/// Hermes refused a message for a reason the app can't wait out (`refusedBanner`,
/// `docs/chat.md` §4d): its words, never red, Try Again where sending again can help, and Dismiss.
struct RefusedBanner: View {
    let notice: RefusedNotice
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised")
                .foregroundStyle(Theme.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Hermes didn't take this message")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                Text(notice.line)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            // Not where sending again can't help now (`refusedBannerSettle`).
            if notice.offersRetry {
                Button("Try Again", action: onRetry)
                    .prominentGlassButton()
                    .controlSize(.small)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(.vertical, -14)
                    .padding(.trailing, -10)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }
}

/// A dismissible error above the composer.
struct ErrorBanner: View {
    let error: HermesError
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Theme.danger)
            Text(error.errorDescription ?? "")
                .font(.footnote)
                .foregroundStyle(Theme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.secondaryText)
                    // 44pt to hit, without making the banner taller.
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(.vertical, -14)
                    .padding(.trailing, -10)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }
}

/// Where helpers show (`docs/helpers.md` §3) outside the Inspector: on iPhone the Team page and a
/// helper push onto the chat's stack. The Team tab is the Inspector's (`InspectorPresentation`).
private struct HelperPresentation: ViewModifier {
    let conversation: ConversationModel
    let workspace: BotWorkspace
    let navigator: HelperNavigator

    func body(content: Content) -> some View {
        let store = conversation.helpers
        content
            .navigationDestination(item: Binding(
                get: { store.pushedHelper },
                set: { store.pushedHelper = $0 }
            )) { helperID in
                HelperDetailView(store: store, conversation: conversation, workspace: workspace, helperID: helperID, style: .page)
                    .environment(\.helperNavigator, navigator)
            }
    }
}

/// What the slot above the composer shows: a card, the next one, or the dock while you type. The
/// contents blur across. The dock's glass is its own: sharing the card's, the change from one to
/// the other happened in a frame; as two, one flows into the other.
/// Keyboard visibility and edit/quote auto-expand listeners for iPhone composer collapse.
private struct CollapseKeyboardBehaviour: ViewModifier {
    let conversation: ConversationModel
    let allowsCollapse: Bool
    @Binding var collapseExpansion: ComposerCollapse.Expansion
    let onExpandAndFocus: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: conversation.editing?.id) { _, id in
                if id != nil, allowsCollapse { onExpandAndFocus() }
            }
            .onChange(of: conversation.editingQueued?.original.id) { _, id in
                if id != nil, allowsCollapse { onExpandAndFocus() }
            }
            .onChange(of: conversation.replyingTo.passages.last?.id) { _, id in
                if id != nil, allowsCollapse { onExpandAndFocus() }
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                collapseExpansion.keyboardWillShow()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                collapseExpansion.keyboardDidHide()
            }
            #endif
    }
}

/// The collapsed glass controls replacing the bottom bar while reading back (`docs/chat.md` §4):
/// two round corner buttons on iPhone, or one bottom-right 92×44 capsule on Mac.
private struct CollapsedComposerBar: View {
    let unreadCount: Int
    let hasDraftBadge: Bool
    let glass: Namespace.ID
    let onJump: () -> Void
    let onReply: () -> Void

    var body: some View {
        #if os(macOS)
        macBody
        #else
        phoneBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            GlassEffectContainer {
                HStack(spacing: 0) {
                    Button(action: onJump) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.primaryText)
                    .accessibilityLabel(jumpAccessibilityLabel)
                    .accessibilityIdentifier("chat.collapsedJump")
                    .help(jumpHelpLabel)

                    Rectangle()
                        .fill(Theme.separator)
                        .frame(width: 1, height: 20)
                        .frame(width: 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                    Button(action: onReply) {
                        Image(systemName: "bubble.left")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.primaryText)
                    .accessibilityLabel(hasDraftBadge ? Text("Reply, draft waiting") : Text("Reply"))
                    .accessibilityIdentifier("chat.collapsedReply")
                    .help(hasDraftBadge ? Text("Reply, draft waiting") : Text("Reply"))
                }
                .frame(width: 92, height: 44)
                .glassEffect(.regular, in: .capsule)
                .glassEffectID("collapsedCapsule", in: glass)
                .anchorPreference(key: CollapsedBadgeAnchors.self, value: .bounds) { [.capsule: $0] }
            }
            // Badges live outside `GlassEffectContainer` so the glass never hoists above them.
            .overlayPreferenceValue(CollapsedBadgeAnchors.self) { anchors in
                GeometryReader { proxy in
                    if let anchor = anchors[.capsule] {
                        let rect = proxy[anchor]
                        if unreadCount > 0 {
                            Color.clear
                                .frame(width: rect.width, height: rect.height)
                                .overlay(alignment: .topLeading) {
                                    unreadBadge
                                        .offset(x: -5, y: -5)
                                        .fixedSize()
                                }
                                .position(x: rect.midX, y: rect.midY)
                        }
                        if hasDraftBadge {
                            Color.clear
                                .frame(width: rect.width, height: rect.height)
                                .overlay(alignment: .topTrailing) {
                                    draftBadge
                                        .offset(x: 2, y: -2)
                                        .fixedSize()
                                }
                                .position(x: rect.midX, y: rect.midY)
                        }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .padding(.trailing, 18)
        .padding(.bottom, 12)
    }

    private var jumpHelpLabel: Text {
        switch unreadCount {
        case 0: Text("Scroll to latest")
        case 1: Text("Jump to 1 new message")
        default: Text("Jump to \(unreadCount) new messages")
        }
    }
    #endif

    private var phoneBody: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(alignment: .bottom, spacing: 0) {
                jumpButton
                    .anchorPreference(key: CollapsedBadgeAnchors.self, value: .bounds) { [.jump: $0] }
                Spacer(minLength: 0)
                replyButton
                    .anchorPreference(key: CollapsedBadgeAnchors.self, value: .bounds) { [.reply: $0] }
            }
        }
        // Badges live outside `GlassEffectContainer`: the container hoists its glass surfaces
        // above all non-glass siblings inside it, including `ZStack` layers drawn after a button.
        // Anchoring each button's bounds keeps the badges aligned to their corners over the glass.
        .overlayPreferenceValue(CollapsedBadgeAnchors.self) { anchors in
            GeometryReader { proxy in
                if unreadCount > 0, let anchor = anchors[.jump] {
                    let rect = proxy[anchor]
                    Color.clear
                        .frame(width: rect.width, height: rect.height)
                        .overlay(alignment: .topTrailing) {
                            unreadBadge
                                .offset(x: 5, y: -5)
                                .fixedSize()
                        }
                        .position(x: rect.midX, y: rect.midY)
                }
                if hasDraftBadge, let anchor = anchors[.reply] {
                    let rect = proxy[anchor]
                    Color.clear
                        .frame(width: rect.width, height: rect.height)
                        .overlay(alignment: .topTrailing) {
                            draftBadge
                                .offset(x: 2, y: -2)
                                .fixedSize()
                        }
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        // Sunk to the bottom edge, clear of the home indicator: the two buttons sit on the
        // messages rather than hovering above them.
        .padding(.bottom, 8)
    }

    private var jumpButton: some View {
        Button(action: onJump) {
            Image(systemName: "arrow.down")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 30, height: 30)
        }
        .foregroundStyle(Theme.primaryText)
        .glassButton()
        .buttonBorderShape(.circle)
        .glassEffectID("collapsedJump", in: glass)
        .accessibilityLabel(jumpAccessibilityLabel)
        .accessibilityIdentifier("chat.collapsedJump")
    }

    private var unreadBadge: some View {
        Text(UnreadCounter.label(unreadCount))
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(Theme.inkForeground)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(Theme.ink, in: Capsule())
    }

    private var replyButton: some View {
        Button(action: onReply) {
            Image(systemName: "bubble.left")
                .font(.system(size: 16, weight: .medium))
                .frame(width: 30, height: 30)
        }
        .foregroundStyle(Theme.primaryText)
        .glassButton()
        .buttonBorderShape(.circle)
        .glassEffectID("collapsedReply", in: glass)
        .accessibilityLabel(hasDraftBadge ? Text("Reply, draft waiting") : Text("Reply"))
        .accessibilityIdentifier("chat.collapsedReply")
    }

    private var draftBadge: some View {
        Circle()
            .fill(Theme.warning)
            .frame(width: 11, height: 11)
            .overlay(Circle().stroke(Theme.canvas, lineWidth: 1.5))
    }

    private var jumpAccessibilityLabel: Text {
        switch unreadCount {
        case 0: Text("Scroll to latest")
        case 1: Text("1 new message. Jump to it.")
        default: Text("\(unreadCount) new messages. Jump to the first one.")
        }
    }
}

nonisolated private struct CollapsedBadgeAnchors: SwiftUI.PreferenceKey {
    enum Slot: Hashable, Sendable { case jump, reply, capsule }
    static let defaultValue: [Slot: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Slot: Anchor<CGRect>], nextValue: () -> [Slot: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct DockSlot: ViewModifier {
    let id: String
    let glass: Namespace.ID

    func body(content: Content) -> some View {
        content
            .glassEffectID(id, in: glass)
            .transition(.blurReplace)
    }
}
