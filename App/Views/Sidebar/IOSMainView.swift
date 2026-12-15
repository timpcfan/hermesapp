#if os(iOS)
import HermesKit
import SwiftUI

/// The iPhone's root: the system's tab bar with Chats and Settings, plus the prominent
/// compose button beside them (3 slots total; the Bots tab is merged into Chats via the horizontal
/// Profile strip and each profile's Bot Main Chat card). iPad and Mac keep the split view in
/// `MainView`; this file is only compiled for iOS and only shown at a compact width.
///
/// The tab bar is the system's own, untouched: it shrinks as a list scrolls down and hides under a
/// pushed screen. A picked chat, Bot chat, group or page pushes over the Chats list with the
/// system's back button and swipe (`docs/design-to-swiftui.md` §6). The selection itself stays in
/// `BotWorkspace`, so notifications, search and links open screens exactly as they do on iPad and
/// Mac.
struct IOSMainView: View {
    @Bindable var workspace: BotWorkspace
    /// The window was left on the list (not in a pushed screen), kept with the window.
    var onListChanged: (Bool) -> Void = { _ in }

    @Environment(WindowRouter.self) private var router: WindowRouter?
    @State private var tab = IOSMainTab.chats
    /// What the bar itself shows. The compose circle is a tab in form only (iOS 27's prominent
    /// tab), so a tap on it is undone here before SwiftUI keeps it: left selected, its empty
    /// content would leave a black screen with no way back (`docs/inbox.md` §9).
    @State private var barSelection = IOSMainTab.chats
    /// The Chats tab's pushed screen (sessions, Bot main chats, groups, tasks, skills).
    @State private var chatPath: [DetailRoute] = []
    /// The search page over the whole window, so Search Chats (⌥⌘F) can bring it up from
    /// Settings or a pushed chat as well as the list.
    @State private var showsSearch = false

    private var showsDetail: Bool { !chatPath.isEmpty }

    var body: some View {
        tabs
            .tabBarMinimizeBehavior(.onScrollDown)
            .fullScreenCover(isPresented: $showsSearch) {
                IOSSearchPage(workspace: workspace)
            }
            .onChange(of: workspace.navigation.pushes) {
                pushSelection()
            }
            .onChange(of: workspace.navigation.pops) { popToRoot() }
            .onChange(of: router?.sidebarSearchFocus) { _, _ in
                openSearchFromCommand()
            }
            .onAppear {
                guard !showsDetail else { return }
                if workspace.sidebarMode != .chats { workspace.sidebarMode = .chats }
                workspace.setShowsDetail(false)
                onListChanged(true)
            }
            .onChange(of: showsDetail) { _, shows in
                workspace.setShowsDetail(shows)
                onListChanged(!shows)
            }
            .onChange(of: barSelection) { _, picked in
                pickFromBar(picked)
            }
            .onChange(of: tab) { _, newTab in
                if barSelection != newTab { barSelection = newTab }
                guard !showsDetail else { return }
                if newTab == .chats, workspace.sidebarMode != .chats {
                    workspace.sidebarMode = .chats
                }
                Keyboard.dismiss()
            }
    }

    /// Search Chats (⌥⌘F): back to the Chats tab and the list, then the search page over it.
    private func openSearchFromCommand() {
        if tab != .chats {
            tab = .chats
            barSelection = .chats
        }
        if workspace.sidebarMode != .chats { workspace.sidebarMode = .chats }
        if !chatPath.isEmpty { chatPath.removeAll() }
        showsSearch = true
    }

    /// From iOS 27 the compose button is the bar's own prominent tab: the system draws it as a
    /// separate glass circle beside the two tabs (Chats, Settings), on the same line, and
    /// shrinks and hides it with the bar. Tapping it directly starts a new chat in the currently
    /// selected Profile with no secondary profile menu. iOS 26 has no prominent tab, so there the
    /// button floats over the lists instead (`stack`).
    @ViewBuilder private var tabs: some View {
        if #available(iOS 27.0, *) {
            TabView(selection: $barSelection) {
                chatsTab
                settingsTab
                Tab(composeTitle, systemImage: "square.and.pencil", value: IOSMainTab.compose, role: .prominent) {
                    // Never shown: picking the circle acts instead (`pickFromBar`).
                    Color.clear
                }
            }
        } else {
            TabView(selection: $tab) {
                chatsTab
                settingsTab
            }
        }
    }

    private var chatsTab: some TabContent<IOSMainTab> {
        Tab("Chats", systemImage: "bubble.left", value: IOSMainTab.chats) {
            stack(path: $chatPath) { IOSChatList(workspace: workspace, showsSearch: $showsSearch) }
        }
    }

    private var settingsTab: some TabContent<IOSMainTab> {
        Tab("Settings", systemImage: "gearshape", value: IOSMainTab.settings) {
            // Settings brings its own NavigationStack; a second one around it would nest.
            SettingsView(allowsDismiss: false)
        }
    }

    /// VoiceOver label for the prominent compose circle.
    private var composeTitle: LocalizedStringResource {
        "New Chat in \(workspace.selectedProfile)"
    }

    /// Picking the compose circle acts and leaves the bar on Chats: that tab has no screen behind
    /// it, and left selected it showed a black one with no way back. The action waits a turn: run
    /// inside the selection change, the screen it pushes hides and shows the bar while the bar is
    /// still settling.
    private func pickFromBar(_ picked: IOSMainTab) {
        guard picked == .compose else {
            tab = picked
            return
        }
        barSelection = .chats
        Task { composeDirect() }
    }

    /// Starts a new chat directly in the currently selected Profile, switching back to Chats first
    /// if the user tapped compose from Settings.
    private func composeDirect() {
        if tab != .chats {
            tab = .chats
            barSelection = .chats
        }
        IOSComposeButton.startNewChat(in: workspace)
    }

    /// The Chats list and any pushed detail screen. The tab bar steps aside for a pushed screen,
    /// as the system's own apps do; the list keeps its own header in place of a navigation bar.
    private func stack(path: Binding<[DetailRoute]>, @ViewBuilder root: () -> some View) -> some View {
        NavigationStack(path: path) {
            root()
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
                    if #available(iOS 27.0, *) {
                        // The compose circle is the bar's prominent tab (`tabs`).
                        EmptyView()
                    } else {
                        IOSComposeButton(tab: .chats, workspace: workspace) {
                            composeDirect()
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 8)
                    }
                }
                .navigationDestination(for: DetailRoute.self) { _ in
                    DetailView(workspace: workspace)
                        .toolbar(.hidden, for: .tabBar)
                }
        }
    }

    /// A selection asked to be seen (`CompactNavigation.pushes`): New Chat, a row, a Bot main
    /// chat, a search result, a notification or a link. Always pushes over `chatPath` so `.bot`
    /// and `.group` deep links work seamlessly without a dedicated Bots tab.
    private func pushSelection() {
        let route = workspace.detailRoute(compact: true)
        if route == .botsHome {
            tab = .chats
            popToRoot()
            return
        }
        if tab != .chats {
            tab = .chats
            barSelection = .chats
        }
        push(route, on: &chatPath)
    }

    private func push(_ route: DetailRoute, on path: inout [DetailRoute]) {
        if path.isEmpty {
            path = [route]
        } else {
            path[path.count - 1] = route
        }
    }

    /// The screen on show went away under the person (its chat deleted or archived): back to the
    /// list, as a collapsed split view does.
    private func popToRoot() {
        if !chatPath.isEmpty { chatPath.removeAll() }
    }
}

/// The tabs, in the order the bar shows them. `compose` is the round button beside the bar from
/// iOS 27: a tab only in form, so it is never the selection.
enum IOSMainTab: Hashable {
    case chats, settings, compose
}

/// The round button over a list's bottom-right corner, above the tab bar, on iOS 26 (from iOS 27
/// the bar's prominent tab takes its place): directly creates a new chat in the currently selected
/// Profile with a subtle profile-color indicator dot in its bottom-right corner (`ux-design-v4.html`
/// Panel 5). Settings has nothing to create, so it has none.
struct IOSComposeButton: View {
    let tab: IOSMainTab
    let workspace: BotWorkspace
    var onCompose: (() -> Void)?

    var body: some View {
        switch tab {
        case .chats:
            let profile = workspace.selectedProfile
            let dotColor = accentColor(for: profile)
            Button {
                if let onCompose {
                    onCompose()
                } else {
                    Self.startNewChat(in: workspace)
                }
            } label: {
                Label("New Chat in \(profile)", systemImage: "square.and.pencil")
                    .labelStyle(.iconOnly)
            }
            .buttonBorderShape(.circle)
            .controlSize(.extraLarge)
            .glassButton()
            .overlay(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(dotColor)
                    .frame(width: 14, height: 14)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .stroke(Theme.canvas, lineWidth: 2)
                    )
                    .offset(x: 1, y: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityLabel("New Chat in \(profile)")
            .accessibilityIdentifier("tab.compose")
        case .settings, .compose:
            EmptyView()
        }
    }

    private func accentColor(for profile: String) -> Color {
        if let roster = workspace.roster, let bot = roster.bot(named: profile) {
            return roster.appearance(for: bot).color
        }
        return Color(ProfileMonogram.color(for: profile))
    }

    /// Starts a new chat in the currently selected profile. The draft is a Chats-mode screen: make
    /// sure the mode agrees before the detail resolves its route.
    static func startNewChat(in workspace: BotWorkspace) {
        if workspace.sidebarMode != .chats { workspace.sidebarMode = .chats }
        workspace.startNewChat()
    }
}
#endif
