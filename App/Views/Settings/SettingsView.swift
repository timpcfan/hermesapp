import HermesKit
import HermesMarkdown
#if HERMES_PUSH
import HermesPush
#endif
import SwiftUI
#if os(iOS)
import ActivityKit
import LocalAuthentication
#else
import AppKit
#endif

/// Settings (`docs/settings.md`): on iPhone a light grouped directory (`Servers` + `App Settings`),
/// on iPad a two-column split view with the same two sections in its sidebar. The Mac uses
/// `MacSettingsView`.
struct SettingsView: View {
    /// A sheet closes with Done. The iPhone tab keeps Settings on screen, so there it draws no
    /// Done button (there is nothing to dismiss to).
    var allowsDismiss = true

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    var body: some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, sizeClass == .regular {
            SettingsSplitView(allowsDismiss: allowsDismiss)
        } else {
            SettingsList(allowsDismiss: allowsDismiss)
        }
        #else
        SettingsList(allowsDismiss: allowsDismiss)
        #endif
    }

    static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}

/// iPhone (and an iPad window too narrow for two columns): two sections (`Servers` and
/// `App Settings`) with each preference domain pushed on tap.
private struct SettingsList: View {
    var allowsDismiss = true

    @Environment(AppModel.self) private var app
    @Environment(WindowRouter.self) private var router: WindowRouter?
    @Environment(\.dismiss) private var dismiss
    @State private var editing: BotConfiguration?
    @State private var isAddingBot = false
    @State private var diagnostics: BotWorkspace?
    /// Apps and Tools from Skills or a plugin link.
    @State private var opensAppsAndTools = false
    /// A voice fallback note's Set Up… opens Voice & Audio.
    @State private var opensVoice = false

    private var voiceSummary: String {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            return String(localized: "Talk engine, voice replies, Raise to Listen and language")
        }
        #endif
        return String(localized: "Talk engine, voice replies and language")
    }

    private var notificationsSummary: String {
        #if os(iOS)
        String(localized: "Alerts, Lock Screen, Live Activity, sounds and haptics")
        #else
        String(localized: "Alerts, sounds and Dock badge")
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                ServersSection(editing: $editing, isAddingBot: $isAddingBot, diagnostics: $diagnostics) {
                    NavigationLink {
                        SettingsAgentsView()
                    } label: {
                        SettingsRowLabel(
                            symbol: "person.2",
                            title: "Agents",
                            summary: String(localized: "View all agents and show hidden ones")
                        )
                    }
                }

                Section {
                    NavigationLink {
                        SettingsGeneralView()
                    } label: {
                        SettingsRowLabel(
                            symbol: "gearshape",
                            title: "General",
                            summary: String(localized: "Appearance, permissions, advanced and version")
                        )
                    }
                    NavigationLink {
                        SettingsChatView()
                    } label: {
                        SettingsRowLabel(
                            symbol: "bubble.left",
                            title: "Chat",
                            summary: String(localized: "Steps, usage, scrolling and reply behavior")
                        )
                    }
                    NavigationLink {
                        SettingsVoiceView(workspace: app.currentWorkspace)
                    } label: {
                        SettingsRowLabel(
                            symbol: "waveform",
                            title: "Voice & Audio",
                            summary: voiceSummary
                        )
                    }
                    NavigationLink {
                        SettingsNotificationsView()
                    } label: {
                        SettingsRowLabel(
                            symbol: "bell",
                            title: "Notifications & Sounds",
                            summary: notificationsSummary
                        )
                    }
                } header: {
                    Text("App Settings")
                } footer: {
                    Text("Hermes \(SettingsView.versionString) · Beta")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 8)
                }
            }
            .formStyle(.grouped)
            .onAppear { takeOpenRequests() }
            .onChange(of: router?.settingsOpen.revision) { _, _ in takeOpenRequests() }
            .navigationDestination(isPresented: $opensAppsAndTools) {
                if let workspace = app.currentWorkspace { AppsAndToolsView(model: workspace.appsAndTools) }
            }
            .navigationDestination(isPresented: $opensVoice) {
                SettingsVoiceView(workspace: app.currentWorkspace)
            }
            .navigationTitle("Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if allowsDismiss {
                    ToolbarItem(placement: .confirmationAction) {
                        SettingsDoneButton { dismiss() }
                    }
                }
            }
            #endif
            .serverSheets(editing: $editing, isAddingBot: $isAddingBot, diagnostics: $diagnostics)
        }
        #if os(macOS)
        .frame(width: 520, height: 560)
        #endif
    }

    /// Takes an Apps and Tools request (Skills' row or a plugin link) and a Voice & Audio request.
    private func takeOpenRequests() {
        guard let router else { return }
        if router.settingsOpen.takeAppsAndTools(workspaceAvailable: app.currentWorkspace != nil) {
            opensAppsAndTools = true
        }
        if router.opensVoiceSettings {
            router.opensVoiceSettings = false
            opensVoice = true
        }
    }
}

#if os(iOS)
/// A page of iPad Settings, picked in the sidebar.
private enum SettingsPane: Hashable {
    case agents, apps, general, chat, voice, notifications
}

/// iPad (`ipadSettings`, `ipadSettingsPortrait`, `ipadSettingsAX5`): `Servers` and `App Settings`
/// in the sidebar, with the selected preference page beside it.
private struct SettingsSplitView: View {
    var allowsDismiss = true

    @Environment(AppModel.self) private var app
    @Environment(WindowRouter.self) private var router: WindowRouter?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var pane: SettingsPane? = .general
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var isLandscape = true
    @State private var editing: BotConfiguration?
    @State private var isAddingBot = false
    @State private var diagnostics: BotWorkspace?

    /// 330 pt in landscape, 300 in portrait, 480 at the accessibility sizes.
    private var sidebarWidth: CGFloat {
        typeSize.isAccessibilitySize ? 480 : isLandscape ? 330 : 300
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
                .toolbar(removing: .sidebarToggle)
                // Last, and pinned: under the toolbar change, or as a width alone, the split view
                // kept its own 320 pt.
                .navigationSplitViewColumnWidth(min: sidebarWidth, ideal: sidebarWidth, max: sidebarWidth)
        } detail: {
            NavigationStack {
                page
                    .toolbar {
                        if allowsDismiss {
                            ToolbarItem(placement: .confirmationAction) {
                                SettingsDoneButton { dismiss() }
                            }
                        }
                    }
            }
            .id(pane)
        }
        .navigationSplitViewStyle(.balanced)
        // Nothing hides the sidebar: there's no toggle, and portrait keeps both columns.
        .onChange(of: columns) { if columns != .all { columns = .all } }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isLandscape = $0 }
        .onAppear { takeOpenRequests() }
        .onChange(of: router?.settingsOpen.revision) { _, _ in takeOpenRequests() }
        .serverSheets(editing: $editing, isAddingBot: $isAddingBot, diagnostics: $diagnostics)
    }

    private func takeOpenRequests() {
        guard let router else { return }
        if router.settingsOpen.takeAppsAndTools(workspaceAvailable: app.currentWorkspace != nil) {
            pane = .apps
        }
        if router.opensVoiceSettings {
            router.opensVoiceSettings = false
            pane = .voice
        }
    }

    private var sidebar: some View {
        List(selection: $pane) {
            ServersSection(editing: $editing, isAddingBot: $isAddingBot, diagnostics: $diagnostics, inSidebar: true) {
                SettingsRowLabel(symbol: "person.2", title: "Agents")
                    .settingsSidebarRow(SettingsPane.agents, selection: pane)
            }

            Section("App Settings") {
                SettingsRowLabel(symbol: "gearshape", title: "General")
                    .settingsSidebarRow(SettingsPane.general, selection: pane)
                SettingsRowLabel(symbol: "bubble.left", title: "Chat")
                    .settingsSidebarRow(SettingsPane.chat, selection: pane)
                SettingsRowLabel(symbol: "waveform", title: "Voice & Audio")
                    .settingsSidebarRow(SettingsPane.voice, selection: pane)
                SettingsRowLabel(symbol: "bell", title: "Notifications & Sounds")
                    .settingsSidebarRow(SettingsPane.notifications, selection: pane)
            }
        }
        .listStyle(.insetGrouped)
        // The design's sidebar is the sheet's own grouped page, white cards on it, rather than
        // the system's tinted sidebar.
        .scrollContentBackground(.hidden)
        .background(Theme.sheetBackground)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var page: some View {
        switch pane ?? .general {
        case .agents:
            SettingsAgentsView()
        case .apps:
            if let workspace = app.currentWorkspace { AppsAndToolsView(model: workspace.appsAndTools) }
        case .general:
            SettingsGeneralView()
        case .chat:
            SettingsChatView()
        case .voice:
            SettingsVoiceView(workspace: app.currentWorkspace)
        case .notifications:
            SettingsNotificationsView()
        }
    }
}
#endif

// MARK: - Agents

/// Settings → Agents: lists every profile across configured servers — including profiles hidden
/// from the rail/strip on this device — so hidden agents can always be restored or opened in
/// View Agent.
struct SettingsAgentsView: View {
    @Environment(AppModel.self) private var app
    @State private var selectedWorkspace: BotWorkspace?
    @State private var agentTarget: AgentSheetTarget?
    /// `BotWorkspace.railHiddenProfiles` is `@ObservationIgnored`, so local actions and sheet
    /// dismissal bump this counter to refresh hidden badges and restore buttons immediately.
    @State private var visibilityRevision = 0

    private var workspaces: [BotWorkspace] {
        app.bots.compactMap { app.workspaces[$0.id] }
    }

    var body: some View {
        let allWorkspaces = workspaces
        Group {
            if allWorkspaces.isEmpty {
                StateMessage(
                    symbol: "person.2",
                    title: String(localized: "No Agents"),
                    message: String(localized: "Add a server in Settings to see and manage its agents.")
                )
            } else {
                agentsForm(workspaces: allWorkspaces)
                    .agentSheet(workspace: selectedWorkspace ?? allWorkspaces[0], target: $agentTarget)
            }
        }
        .navigationTitle("Agents")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { visibilityRevision += 1 }
        .onChange(of: agentTarget) {
            if agentTarget == nil { visibilityRevision += 1 }
        }
    }

    private func agentsForm(workspaces: [BotWorkspace]) -> some View {
        let _ = visibilityRevision
        return Form {
            ForEach(workspaces) { workspace in
                Section {
                    // Uses `orderedProfiles` (all profiles, hidden ones included) rather than
                    // `visibleProfiles`, so hidden agents stay reachable here.
                    ForEach(workspace.orderedProfiles, id: \.self) { profile in
                        let isHidden = workspace.isProfileHidden(profile)
                        let canHide = workspace.canHideProfile(profile)
                        SettingsAgentRow(
                            workspace: workspace,
                            profile: profile,
                            isHidden: isHidden,
                            canHide: canHide,
                            onOpen: {
                                selectedWorkspace = workspace
                                agentTarget = AgentSheetTarget(profile: profile)
                            },
                            onShow: {
                                workspace.showProfile(profile)
                                visibilityRevision += 1
                            },
                            onHide: {
                                workspace.hideProfile(profile)
                                visibilityRevision += 1
                            }
                        )
                    }
                } header: {
                    Text(workspaces.count > 1 ? workspace.bot.name : String(localized: "Agents"))
                } footer: {
                    if workspace.id == workspaces.last?.id {
                        Text("All agents on your servers, including any hidden on this device. Tap an agent to open View Agent.")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// One agent row in Settings → Agents: drawn face (`BotFace`), title, `@handle`, profile/server
/// subtitle, dimmed styling + `Hidden` tag + `Show` button when hidden, and tap-to-open View Agent.
private struct SettingsAgentRow: View {
    let workspace: BotWorkspace
    let profile: String
    let isHidden: Bool
    let canHide: Bool
    let onOpen: () -> Void
    let onShow: () -> Void
    let onHide: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    private var bot: BotProfile? {
        workspace.roster?.bot(named: profile)
    }

    private var isDefault: Bool {
        bot?.isDefault == true || workspace.isHomeProfile(named: profile)
    }

    private var title: String {
        if let bot, !bot.title.isEmpty { return bot.title }
        if isDefault { return "Hermes" }
        return profile
    }

    private var handle: String {
        bot?.mentionTag ?? (isDefault ? "hermes" : profile)
    }

    private var appearance: BotAppearance {
        if let roster = workspace.roster, let bot {
            return roster.appearance(for: bot)
        }
        return BotAppearance(profile: profile)
    }

    private var subtitle: String {
        "\(profile) · \(workspace.bot.name)"
    }

    private var showActionLabel: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
            ? String(localized: "Show in Strip")
            : String(localized: "Show in Rail")
        #else
        String(localized: "Show in Rail")
        #endif
    }

    private var hideActionLabel: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
            ? String(localized: "Hide from Strip")
            : String(localized: "Hide from Rail")
        #else
        String(localized: "Hide from Rail")
        #endif
    }

    private var spokenLabel: String {
        var parts = [title, "@\(handle)", subtitle]
        if isHidden { parts.append(String(localized: "Hidden")) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    openButton
                    if isHidden {
                        showButton
                    }
                }
            } else {
                HStack(spacing: 10) {
                    openButton
                    if isHidden {
                        showButton
                    }
                }
            }
        }
        .contextMenu {
            Button("View Agent…", systemImage: "person.crop.circle", action: onOpen)
            if isHidden {
                Button(showActionLabel, systemImage: "eye", action: onShow)
            } else {
                Button(hideActionLabel, systemImage: "eye.slash", action: onHide)
                    .disabled(!canHide)
            }
        }
    }

    private var openButton: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                BotFace(appearance: appearance, size: 32)
                    .opacity(isHidden ? 0.45 : 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .foregroundStyle(isHidden ? Theme.secondaryText : Theme.primaryText)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        if isHidden {
                            TagLabel(title: String(localized: "Hidden"), style: .warning, isSmall: true)
                        }
                    }

                    HStack(spacing: 4) {
                        Text("@\(handle)")
                            .font(.caption.monospaced())
                        Text("·")
                            .font(.caption)
                        Text(subtitle)
                            .font(.caption)
                    }
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .opacity(isHidden ? 0.75 : 1)
                }

                Spacer(minLength: 8)

                if !isHidden {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.tertiaryText)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityHint("Opens View Agent")
    }

    private var showButton: some View {
        Button("Show", action: onShow)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Show \(title)"))
    }
}

// MARK: - General

/// Settings → General: appearance, device permissions, version/updates/links, and collapsed
/// Advanced tools (`Clear In-App Browsing Data…`, `Render Inline Widgets`, Debug gallery).
struct SettingsGeneralView<UpdatesRow: View>: View {
    @Environment(AppModel.self) private var app
    @AppStorage(PreferenceKey.appearance) private var appearance = AppearancePreference.system
    @AppStorage(WidgetSettings.renderInlineKey) private var rendersInline = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var device = DeviceSetup.shared
    @State private var showsAdvanced = false
    @State private var confirmingClearBrowsingData = false
    @State private var openedPermission: String?
    @ViewBuilder var updatesRow: () -> UpdatesRow

    init(@ViewBuilder updatesRow: @escaping () -> UpdatesRow) {
        self.updatesRow = updatesRow
    }

    var body: some View {
        Form {
            Section {
                if typeSize.isAccessibilitySize {
                    Picker("Appearance", selection: $appearance) { appearanceOptions }
                        .pickerStyle(.inline)
                } else {
                    #if os(macOS)
                    Picker(selection: $appearance) {
                        appearanceOptions
                    } label: {
                        Text("Appearance")
                        Text("Match macOS or stay in Light or Dark mode.")
                    }
                    .pickerStyle(.segmented)
                    #else
                    HStack(spacing: 16) {
                        Text("Appearance")
                        Picker("Appearance", selection: $appearance) { appearanceOptions }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                    }
                    #endif
                }
            } header: {
                Text("Appearance")
            } footer: {
                #if os(iOS)
                Text("Match this device or stay in Light or Dark mode.")
                #endif
            }

            Section {
                ForEach(device.statuses) { status in
                    SetupRow(
                        status,
                        symbol: SetupOverviewView.symbol(for: status.id),
                        fix: device.fix(for: status.id),
                        open: { openedPermission = status.id }
                    ) {
                        permissionDetail(status)
                    }
                }
            } header: {
                Text("Device Permissions")
            } footer: {
                Text("Hermes asks for each permission the first time a feature needs it.")
            }

            Section {
                AboutVersionRow(version: SettingsView.versionString)
                updatesRow()
                aboutLink(title: "Source code on GitHub", symbol: "curlybraces", url: URL(string: "https://github.com/vburojevic/hermes")!)
                aboutLink(title: "Hermes Agent documentation", symbol: "book", url: URL(string: "https://hermes-agent.nousresearch.com/docs/")!)
                aboutLink(
                    title: "Hermes Agent on GitHub",
                    symbol: "chevron.left.forwardslash.chevron.right",
                    url: URL(string: "https://github.com/NousResearch/hermes-agent")!
                )
            } header: {
                #if os(macOS)
                Text("About & Updates")
                #else
                Text("About")
                #endif
            } footer: {
                Text("An independent app by Caffeinated Code for Hermes Agent, the open-source agent by Nous Research. Not affiliated with Nous Research.")
                    #if os(macOS)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                    #endif
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                    Button(role: .destructive) {
                        confirmingClearBrowsingData = true
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Clear In-App Browsing Data…")
                            Text("Sign out of sites opened in Hermes’s built-in browser.")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText)
                        }
                    }
                    .disabled(app.bots.isEmpty)

                    Toggle(isOn: $rendersInline) {
                        Text("Render Inline Widgets")
                        Text("Draw ```widget code blocks in any reply for agent testing.")
                    }

                    #if DEBUG
                    NavigationLink {
                        WidgetGallery().settingsPage(back: String(localized: "General"))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Widgets Gallery")
                                .foregroundStyle(Theme.primaryText)
                            Text("Preview widget visual states.")
                                .font(.caption)
                                .foregroundStyle(Theme.secondaryText)
                        }
                    }
                    #endif
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            device.refresh()
        }
        #else
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            device.refresh()
        }
        #endif
        .onAppear { device.refresh() }
        .navigationDestination(item: $openedPermission) { id in
            ZStack {
                Color.clear
                if let status = device.statuses.first(where: { $0.id == id }) {
                    permissionDetail(status)
                }
            }
        }
        .confirmationDialog(
            String(localized: "Clear browsing data in this app?"),
            isPresented: $confirmingClearBrowsingData,
            titleVisibility: .visible
        ) {
            Button("Clear In-App Browsing Data", role: .destructive) {
                let ids = app.bots.map(\.id)
                Task {
                    for id in ids {
                        await BrowserController.clearData(gateway: id)
                    }
                }
            }
        } message: {
            Text("Every site you signed in to in Hermes’s built-in browser forgets you.")
        }
    }

    @ViewBuilder private var appearanceOptions: some View {
        ForEach(AppearancePreference.allCases) { option in
            Text(option.title).tag(option)
        }
    }

    private func permissionDetail(_ status: SetupStatus) -> some View {
        FeatureSetupPage(status: status, check: { device.refresh() }, fix: device.fix(for: status.id))
            .settingsPage(back: String(localized: "General"))
    }

    @ViewBuilder private func aboutLink(title: LocalizedStringKey, symbol: String, url: URL) -> some View {
        #if os(macOS)
        Link(destination: url) {
            LabeledContent(title) { Image(systemName: "arrow.up.right") }
                .foregroundStyle(Theme.primaryText)
        }
        #else
        AboutLinkRow(title: title, symbol: symbol, url: url)
        #endif
    }
}

extension SettingsGeneralView where UpdatesRow == EmptyView {
    init() {
        self.init { EmptyView() }
    }
}

// MARK: - Chat

/// Settings → Chat: client-side reading, sending, scrolling, Mac Inspector layout, and collapsed
/// Advanced options. Shared across Mac, iPad and iPhone.
struct SettingsChatView: View {
    @AppStorage(PreferenceKey.showsBotMainChat) private var showsBotMainChat = true
    #if os(iOS)
    @AppStorage(PreferenceKey.showsStats) private var showsStats = false
    #endif
    @AppStorage(PreferenceKey.expandAgentActivity) private var expandAgentActivity = false
    @AppStorage(PreferenceKey.showUsage) private var showUsage = false
    @AppStorage(PreferenceKey.sendWithReturn) private var sendWithReturn = true
    @AppStorage(PreferenceKey.keepChatAtBottom) private var keepChatAtBottom = SendScroll.keepsAtBottomByDefault
    @AppStorage(PreferenceKey.openChatsAt) private var openChatsAt = OpenChatsAt.firstUnread
    #if os(macOS)
    @AppStorage(PreferenceKey.inspectorCodeSize) private var inspectorCodeSize = InspectorCodeSize.standard
    @AppStorage(PreferenceKey.inspectorPresentationMode) private var inspectorPresentationMode = InspectorPresentationMode.defaultMode
    #endif
    @State private var showsAdvanced = false

    var body: some View {
        Form {
            Section("Reading & Display") {
                Toggle(isOn: $showsBotMainChat) {
                    Text("Show Bot Main Chat")
                    Text("Pin each profile’s main Bot chat at the top of its list.")
                }
                Toggle(isOn: $expandAgentActivity) {
                    Text("Show agent steps while working")
                    Text("Expand tool calls and thinking as Hermes runs.")
                }
                Toggle(isOn: $showUsage) {
                    Text("Show usage under replies")
                    Text("Display tokens, cost and context usage under each reply.")
                }
            }

            Section("Sending & Scrolling") {
                #if os(macOS)
                Toggle(isOn: $sendWithReturn) {
                    Text("Send with Return")
                    Text("Press Return to send and Shift-Return for a new line.")
                }
                #endif
                FollowUpDefaultPicker()
                Toggle(isOn: $keepChatAtBottom) {
                    Text("Keep chat at bottom when sending")
                    Text("Keep new messages anchored at the bottom instead of gliding to the top.")
                }
            }

            YouSettingsSection()

            #if os(macOS)
            Section("Inspector") {
                Picker(selection: $inspectorPresentationMode) {
                    ForEach(InspectorPresentationMode.allCases) { option in
                        Text(option.title).tag(option)
                    }
                } label: {
                    Text("Inspector opens in")
                    Text("Dock the Inspector next to the chat or open its own window.")
                }
            }
            #endif

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                    #if os(iOS)
                    Toggle(isOn: $showsStats) {
                        Text("Show Stats")
                        Text("The Xunxin monitoring entry beside the Chats list’s filter button.")
                    }
                    #endif

                    Picker(selection: $openChatsAt) {
                        ForEach(OpenChatsAt.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    } label: {
                        Text("Open chats at")
                        Text("Where to scroll when opening a chat with unread messages.")
                    }

                    #if os(iOS)
                    Toggle(isOn: $sendWithReturn) {
                        Text("Send with Return")
                        Text("Press Return to send and Shift-Return for a new line on a hardware keyboard.")
                    }
                    #endif

                    #if os(macOS)
                    Picker(selection: $inspectorCodeSize) {
                        ForEach(InspectorCodeSize.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    } label: {
                        Text("Code text size")
                        Text("Monospaced font size for files in the Inspector.")
                    }
                    #endif
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Chat")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - Voice & Audio

/// Settings → Voice & Audio: Talk engine (capability-gated for Realtime), voice replies,
/// Raise to Listen (iPhone), transcription language, compact conditional setup banner, and
/// collapsed Advanced controls.
struct SettingsVoiceView: View {
    let workspace: BotWorkspace?

    @AppStorage(TalkPreferences.Key.engine) private var engine = TalkPreferences.EngineChoice.realtime
    @AppStorage(TalkPreferences.Key.pause) private var pause = Endpointer.Pause.normal.rawValue
    @AppStorage(TalkPreferences.Key.replies) private var replies = TalkPreferences.Replies.whenISpeak
    #if os(iOS)
    @AppStorage(TalkPreferences.Key.raiseToListen) private var raiseToListen = true
    @AppStorage(TalkPreferences.Key.studioMic) private var studioMic = true
    #endif
    @AppStorage(TalkPreferences.Key.codeAndTables) private var codeAndTables = SpokenDetail.describe.rawValue
    @AppStorage(TalkPreferences.Key.language) private var language = ""
    @AppStorage(TalkPreferences.Key.transcribeOn) private var transcribeOn = TalkPreferences.TranscribeOn.device
    @AppStorage(TalkPreferences.Key.heyHermes) private var heyHermes = false

    @State private var realtimeAvailable: Bool?
    @State private var installed: [Locale] = []
    @State private var showsAdvanced = false

    private var voiceIssues: [SetupStatus] {
        guard let workspace else { return [] }
        return VoiceSetup.of(workspace).statuses(for: nil).filter {
            $0.state == .notSetUp || $0.state == .limited
        }
    }

    private var languages: [Locale] {
        var all = installed
        if !language.isEmpty, !all.contains(where: { $0.identifier == language }) {
            all.append(Locale(identifier: language))
        }
        return all.sorted { DictationLanguageMenu.name($0) < DictationLanguageMenu.name($1) }
    }

    var body: some View {
        Form {
            if let workspace, !voiceIssues.isEmpty {
                Section {
                    NavigationLink {
                        VoiceSetupDetailView(workspace: workspace)
                            .settingsPage(back: String(localized: "Voice & Audio"))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.warning)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(voiceIssues.count == 1 ? voiceIssues[0].title : String(localized: "\(voiceIssues.count) voice features need setup"))
                                    .foregroundStyle(Theme.primaryText)
                                if let detail = voiceIssues.first?.line {
                                    Text(detail)
                                        .font(.caption)
                                        .foregroundStyle(Theme.secondaryText)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 8)
                            Text("Fix…")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.ink)
                        }
                    }
                }
            }

            Section("Talk & Replies") {
                if realtimeAvailable == false {
                    Picker(selection: .constant(TalkPreferences.EngineChoice.hermesVoice)) {
                        Text(TalkPreferences.EngineChoice.hermesVoice.title)
                            .tag(TalkPreferences.EngineChoice.hermesVoice)
                    } label: {
                        Text("Talk engine")
                        Text("This server doesn’t have Realtime voice enabled, so Talk uses Hermes Voice.")
                    }
                    .disabled(true)
                } else {
                    Picker(selection: $engine) {
                        ForEach(TalkPreferences.EngineChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    } label: {
                        Text("Talk engine")
                        Text("Choose low-latency OpenAI Realtime or on-device Hermes Voice.")
                    }
                }

                Picker(selection: $replies) {
                    ForEach(TalkPreferences.Replies.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                } label: {
                    Text("Voice replies")
                    Text("When Hermes attaches spoken audio to replies.")
                }

                #if os(iOS)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Toggle(isOn: $raiseToListen) {
                        Text("Raise to Listen")
                        Text("Hold your iPhone to your ear to listen and speak.")
                    }
                }
                #endif

                Picker(selection: $language) {
                    Text("Device Language").tag("")
                    ForEach(languages, id: \.identifier) { locale in
                        Text(DictationLanguageMenu.name(locale)).tag(locale.identifier)
                    }
                } label: {
                    Text("Transcription language")
                    Text("Language used for dictation and voice messages.")
                }
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                    Picker(selection: $pause) {
                        Text("Short").tag(Endpointer.Pause.short.rawValue)
                        Text("Normal").tag(Endpointer.Pause.normal.rawValue)
                        Text("Long").tag(Endpointer.Pause.long.rawValue)
                    } label: {
                        Text("Answer after a pause of")
                        Text("How long Hermes waits after you stop speaking.")
                    }

                    Toggle(isOn: $heyHermes) {
                        Text("Hey Hermes")
                        Text("Listen for the wake word while Hermes is open.")
                    }
                    .onChange(of: heyHermes) {
                        HeyHermes.shared.update(workspace: workspace, retry: true)
                        guard let workspace else { return }
                        Task { await VoiceSetup.of(workspace).checkSetup() }
                    }

                    #if os(iOS)
                    Toggle(isOn: $studioMic) {
                        Text("AirPods studio-quality mic")
                        Text("Use high-quality AirPods audio capture during Talk.")
                    }
                    #endif

                    Picker(selection: $codeAndTables) {
                        Text("Describe them").tag(SpokenDetail.describe.rawValue)
                        Text("Skip").tag(SpokenDetail.skip.rawValue)
                    } label: {
                        Text("Code and tables")
                        Text("How Listen reads code blocks and tables aloud.")
                    }

                    Picker(selection: $transcribeOn) {
                        Text("This \(VoiceSetup.device)").tag(TalkPreferences.TranscribeOn.device)
                        Text("The Server").tag(TalkPreferences.TranscribeOn.gateway)
                    } label: {
                        Text("Transcribe on")
                        Text("Run live call transcription locally or on your server.")
                    }
                    .onChange(of: transcribeOn) {
                        guard let workspace else { return }
                        Task { await VoiceSetup.of(workspace).checkSetup() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Voice & Audio")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: workspace?.id) {
            installed = await SpeechInput.installedDictationLocales()
            guard let workspace else { realtimeAvailable = nil; return }
            await VoiceSetup.of(workspace).check(profile: nil)
            guard let roster = workspace.roster, roster.isConnected else {
                realtimeAvailable = nil
                return
            }
            let profile = workspace.bot.profileName
            realtimeAvailable = (try? await roster.backendClient.voiceLiveStatus(profile: profile))?.isRealtime
        }
    }
}

/// Detail page opened from the compact Voice & Audio setup banner.
private struct VoiceSetupDetailView: View {
    let workspace: BotWorkspace
    @State private var keyEntry: VoiceKeyEntry?

    var body: some View {
        Form {
            VoiceSetupSections(setup: VoiceSetup.of(workspace), keyEntry: $keyEntry)
        }
        .formStyle(.grouped)
        .voiceSetup(VoiceSetup.of(workspace), profile: nil, keyEntry: $keyEntry)
        .navigationTitle("Voice Setup")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - Notifications & Sounds

/// Settings → Notifications & Sounds: alerts (hiding unavailable toggles when denied), iOS Lock
/// Screen options, consolidated Chat/Talk sounds and haptics, Dock/App Icon badge, and per-server
/// push status.
struct SettingsNotificationsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(PreferenceKey.chatSounds) private var chatSounds = false
    @AppStorage(TalkPreferences.Key.sounds) private var talkSounds = true
    #if os(iOS)
    @AppStorage(PreferenceKey.haptics) private var haptics = true
    #endif
    #if HERMES_PUSH
    @Bindable private var push = PushCenter.shared
    @State private var setupServer: SetupServer?

    private struct SetupServer: Identifiable {
        let id: UUID
    }

    private static var badgeTitle: LocalizedStringKey {
        #if os(macOS)
        "Dock Badge"
        #else
        "App Icon Badge"
        #endif
    }

    private var needsYouBinding: Binding<Bool> {
        Binding(
            get: { push.preferences.approvals || push.preferences.passwords },
            set: { enabled in
                push.preferences.approvals = enabled
                push.preferences.passwords = enabled
            }
        )
    }
    #endif

    var body: some View {
        Form {
            #if HERMES_PUSH
            if push.isDenied {
                Section { deniedCard }
            } else {
                if push.authorization == .notDetermined {
                    Section {
                        Button("Turn On Notifications") {
                            Task { await push.requestAuthorization() }
                        }
                        .inkFilledButton()
                        .frame(maxWidth: .infinity)
                    } footer: {
                        Text("Hermes asks when it first needs you. You can also turn notifications on here.")
                    }
                }

                Section {
                    Toggle(isOn: needsYouBinding) {
                        Text("Approvals and sign-ins")
                        Text("Urgent alerts when Hermes pauses for your approval or login.")
                    }
                    Toggle(isOn: $push.preferences.replies) {
                        Text("Replies")
                        Text("Notify when a reply over 30 seconds finishes in the background.")
                    }
                    Picker(selection: $push.preferences.tasks) {
                        Text("All").tag(PushPreferences.Tasks.all)
                        Text("Failures Only").tag(PushPreferences.Tasks.failures)
                        Text("Off").tag(PushPreferences.Tasks.off)
                    } label: {
                        Text("Scheduled tasks")
                        Text("Which scheduled task runs send a notification.")
                    }
                    Picker(selection: $push.preferences.bots) {
                        Text("All").tag(PushPreferences.Bots.all)
                        Text("Mentions").tag(PushPreferences.Bots.mentions)
                        Text("Off").tag(PushPreferences.Bots.off)
                    } label: {
                        Text("Bots and group chats")
                        Text("Which Bot and group messages alert you.")
                    }
                } header: {
                    Text("Alerts")
                } footer: {
                    if push.timeSensitive == .disabled {
                        Text("Time Sensitive is off for Hermes in \(NotificationSettingsView.systemSettingsName), so a Focus holds urgent alerts back.")
                    }
                }
                #if os(iOS)
                .pickerStyle(.navigationLink)
                #endif

                #if os(iOS)
                Section {
                    Toggle(isOn: $push.preferences.showsText) {
                        Text("Show Message Text")
                        Text("Show the reply, question or command on the Lock Screen.")
                    }
                    Toggle(isOn: $push.preferences.liveActivity) {
                        Text("Live Activity")
                        Text(Self.lockScreen.liveActivity)
                    }
                    LiveActivityPrivacyPicker(preferences: $push.preferences)
                } header: {
                    Text("Lock Screen")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(Self.lockScreen.footer)
                        if push.preferences.liveActivity, !ActivityAuthorizationInfo().areActivitiesEnabled {
                            Text("Live Activities are off for Hermes in iOS Settings, so none show.")
                        } else if let error = push.activityError {
                            Text("The last Live Activity didn't start: \(error)")
                        }
                        if let settings = URL(string: UIApplication.openNotificationSettingsURLString) {
                            Link("Notification Settings", destination: settings)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.ink)
                        }
                    }
                }
                #endif
            }
            #endif

            Section {
                Toggle(isOn: $chatSounds) {
                    Text("Chat sounds")
                    Text("Play a soft sound when you send and receive messages.")
                }
                Toggle(isOn: $talkSounds) {
                    Text("Talk sounds")
                    Text("Play tones when Talk starts listening, sends and ends.")
                }
                #if os(iOS)
                Toggle(isOn: $haptics) {
                    Text("Haptics")
                    Text("Play subtle taps for key chat interactions.")
                }
                #endif
                #if HERMES_PUSH
                Picker(selection: $push.badgeMode) {
                    Text("Unread Chats").tag(PushShared.BadgeMode.unreadChats)
                    Text("Needs You").tag(PushShared.BadgeMode.needsYou)
                } label: {
                    Text(Self.badgeTitle)
                    Text("What the badge count on the app icon represents.")
                }
                #endif
            } header: {
                #if HERMES_PUSH
                Text("Sounds & Badge")
                #else
                Text("Sounds")
                #endif
            }

            #if HERMES_PUSH
            if !push.isDenied, !app.bots.isEmpty {
                Section {
                    ForEach(app.bots) { bot in
                        let state = push.gatewayStates[bot.id] ?? .unknown
                        if state.isOn {
                            NavigationLink {
                                GatewayPushDetail(bot: bot)
                                    .settingsPage(back: String(localized: "Notifications"))
                            } label: {
                                ServerPushRow(bot: bot, state: state) {}
                            }
                        } else {
                            ServerPushRow(bot: bot, state: state) { setupServer = SetupServer(id: bot.id) }
                        }
                    }
                } header: {
                    Text("Servers")
                } footer: {
                    #if os(macOS)
                    Text("Notifications are encrypted on the server; only your devices can read them. While Hermes is open, this Mac gets them over the live connection.")
                    #else
                    Text("Each server sends its own notifications through the Hermes app plugin. They are encrypted on the server; only this device can read them.")
                    #endif
                }
            }
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Notifications & Sounds")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if HERMES_PUSH
        .sheet(item: $setupServer) { target in
            PushSetupSheet(gatewayID: target.id)
        }
        .task {
            await push.refreshAuthorization()
            for workspace in app.workspaces.values { await push.check(workspace) }
        }
        .onDisappear { push.cancelChecksAgain() }
        #endif
    }

    #if HERMES_PUSH
    private var deniedCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "bell.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Theme.warning, in: .rect(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Notifications are off")
                        .foregroundStyle(Theme.primaryText)
                    Text("Hermes can’t reach you when it needs an answer. Turn them on in \(NotificationSettingsView.systemSettingsName).")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            Divider()
            Button("Open \(NotificationSettingsView.systemSettingsName)") { push.openSystemSettings() }
                .foregroundStyle(Theme.ink)
        }
        .padding(.vertical, 4)
    }

    #if os(iOS)
    private static let lockScreen: LockScreenWording = {
        let context = LAContext()
        let canUseBiometrics = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let unlock: LockScreenWording.Unlock = switch canUseBiometrics ? context.biometryType : LABiometryType.none {
        case .faceID: .faceID
        case .touchID: .touchID
        default: .passcode
        }
        return LockScreenWording(device: UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone, unlock: unlock)
    }()
    #endif
    #endif
}

#if HERMES_PUSH
/// One server's push notification status without legacy Bot Mode wording.
private struct ServerPushRow: View {
    let bot: BotConfiguration
    let state: PushCenter.GatewayState
    let setUp: () -> Void
    @State private var editingSignIn = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if wraps {
                VStack(alignment: .leading, spacing: 8) {
                    #if os(iOS)
                    BotAvatar(bot: bot, size: 34)
                    #endif
                    texts
                    trailing
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    #if os(iOS)
                    BotAvatar(bot: bot, size: 34)
                    #endif
                    texts
                    Spacer(minLength: 8)
                    trailing
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var wraps: Bool {
        #if os(iOS)
        typeSize.isAccessibilitySize && hasCapsule
        #else
        false
        #endif
    }

    private var hasCapsule: Bool {
        switch state {
        case .on, .unknown: false
        case .checking: PushCenter.shared.checkingAgain.contains(bot.id)
        default: true
        }
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(bot.name)
                .foregroundStyle(Theme.primaryText)
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }

    @ViewBuilder private var trailing: some View {
        switch state {
        case .on:
            #if os(macOS)
            Text("Push on").foregroundStyle(Theme.secondaryText)
            #else
            StatusDot(color: Theme.success)
            #endif
        case .notInstalled, .needsBackend, .stopped:
            Button("Set Up…", action: setUp)
                #if os(macOS)
                .buttonStyle(.bordered)
                #else
                .cardButton()
                #endif
        case .needsSignIn:
            Button("Edit Sign-In…") { editingSignIn = true }
                #if os(macOS)
                .buttonStyle(.bordered)
                #else
                .cardButton()
                #endif
                .sheet(isPresented: $editingSignIn) {
                    NavigationStack {
                        BotEditorView(mode: .edit(bot)) { editingSignIn = false }
                    }
                    #if os(macOS)
                    .frame(width: 520).frame(minHeight: 420, idealHeight: 540)
                    #endif
                }
        case .checking where PushCenter.shared.checkingAgain.contains(bot.id):
            checkAgainButton
                .hidden()
                .overlay(alignment: wraps ? .leading : .trailing) { Spinner() }
        case .checking, .unknown:
            ProgressView().controlSize(.small)
        case .offline, .failed, .notRegistered:
            checkAgainButton
        }
    }

    private var checkAgainButton: some View {
        Button("Check Again") { PushCenter.shared.checkAgain(bot.id) }
            #if os(macOS)
            .buttonStyle(.bordered)
            #else
            .cardButton()
            #endif
    }

    private var detail: String? {
        switch state {
        case .on(let relay?):
            String(localized: "Push on · the relay isn’t answering: \(relay)")
        case .on:
            #if os(macOS)
            nil
            #else
            String(localized: "Push on")
            #endif
        case .notInstalled:
            #if os(macOS)
            String(localized: "Notifies this Mac while Hermes is open. The Hermes app plugin also reaches your iPhone and iPad.")
            #else
            String(localized: "Needs the Hermes app plugin to send notifications.")
            #endif
        case .needsBackend:
            String(localized: "Connect to the Hermes server to manage push notifications.")
        case .needsSignIn:
            String(localized: "Sign in again to manage push notifications on this server.")
        case .stopped:
            String(localized: "You stopped notifications from this server.")
        case .notRegistered(let reason):
            reason
        case .offline:
            String(localized: "Offline")
        case .failed(let message):
            message
        case .checking, .unknown:
            String(localized: "Checking…")
        }
    }
}
#endif

// MARK: - Server Diagnostics

/// Server-scoped health diagnostics opened from `Servers → Diagnostics…`: excludes device-local
/// permissions (now in `General → Device Permissions`) and removed Bot Mode rows.
struct ServerDiagnosticsView: View {
    let workspace: BotWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var opened: String?
    @State private var editing: BotConfiguration?
    @State private var choosingProvider = false
    @State private var inFront = false

    private var setup: SetupCenter { workspace.setup }

    private var serverStatuses: [SetupStatus] {
        setup.hermesStatuses.filter { $0.id != GatewaySetup.ID.botMode }
    }

    private var featureStatuses: [SetupStatus] {
        setup.featureStatuses.filter { $0.id != GatewaySetup.ID.botMode }
    }

    private var allServerStatuses: [SetupStatus] {
        serverStatuses + featureStatuses + setup.deviceReachStatuses + workspace.voiceSetup.setupStatuses
    }

    private var fixes: SetupFixes {
        SetupFixes(
            workspace: workspace,
            editGateway: { editing = workspace.bot },
            chooseProvider: { choosingProvider = true }
        )
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(SetupSummary.text(allServerStatuses, hasChecked: setup.checkPhase != .firstCheck))
                        .foregroundStyle(Theme.secondaryText)
                    Spacer()
                    checkAgainButton
                }
            }
            Section(workspace.bot.name) {
                ForEach(serverStatuses) { statusRow($0) }
            }
            Section("Features") {
                ForEach(featureStatuses) { statusRow($0) }
            }
            Section("Reaching You") {
                ForEach(setup.deviceReachStatuses) { statusRow($0) }
            }
            Section("Voice & Audio") {
                ForEach(workspace.voiceSetup.setupStatuses) { statusRow($0) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Diagnostics")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await setup.check() }
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .onAppear { inFront = true }
        .onDisappear { inFront = false }
        .task(id: workspace.roster?.isConnected) { await setup.check() }
        .sheet(item: $editing) { bot in
            NavigationStack {
                BotEditorView(mode: .edit(bot)) { editing = nil }
            }
            #if os(macOS)
            .frame(width: 520).frame(minHeight: 420, idealHeight: 540)
            #endif
        }
        .sheet(isPresented: $choosingProvider) {
            SetupFlowView(workspace: workspace, startAt: .model, modelOnly: true) {
                choosingProvider = false
                Task { await setup.check() }
            }
            #if os(macOS)
            .frame(width: 560, height: 680)
            #endif
        }
        .alert(
            "Couldn't Change It",
            isPresented: Binding(get: { inFront && setup.fixError != nil }, set: { if !$0 { setup.fixError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(setup.fixError ?? "")
        }
        .navigationDestination(item: $opened) { id in
            ZStack {
                Color.clear
                if let status = allServerStatuses.first(where: { $0.id == id }) {
                    statusDestination(status)
                }
            }
        }
    }

    @ViewBuilder private var checkAgainButton: some View {
        let spinning = setup.checkPhase.showsSpinner
        let button = Button("Check Again", systemImage: "arrow.clockwise") {
            Task { await setup.check() }
        }
        .disabled(!setup.checkPhase.canCheck)
        #if os(macOS)
        button
            .cardButton()
            .opacity(spinning ? 0 : 1)
            .accessibilityHidden(spinning)
            .overlay {
                if spinning { Spinner().accessibilityLabel("Checking") }
            }
        #else
        if spinning {
            Spinner().accessibilityLabel("Checking")
        } else {
            button
        }
        #endif
    }

    private func statusRow(_ status: SetupStatus) -> some View {
        SetupRow(
            status,
            symbol: SetupOverviewView.symbol(for: status.id),
            fix: fixes.action(for: status),
            confirm: fixes.confirmation(for: status),
            open: { opened = status.id }
        ) {
            statusDestination(status)
        }
    }

    @ViewBuilder private func statusDestination(_ status: SetupStatus) -> some View {
        switch status.id {
        #if HERMES_PUSH
        case SetupCenter.notificationsID:
            SettingsNotificationsView()
        #endif
        case SetupCenter.widgetsID:
            AppPluginSetupPage(workspace: workspace, plugin: .widgets)
        case let id where id.hasPrefix(VoiceSetupRules.prefix):
            SettingsVoiceView(workspace: workspace)
        default:
            FeatureSetupPage(
                status: status,
                check: { await setup.check() },
                fix: fixes.action(for: status)
            )
        }
    }
}

// MARK: - Shared Rows & Sections

/// Done (✓) on Settings' toolbar. Escape presses it from a hardware keyboard.
private struct SettingsDoneButton: View {
    let action: () -> Void

    var body: some View {
        // Ink, as the design draws it and as the app's other sheets confirm.
        Button("Done", systemImage: "checkmark", action: action)
            .buttonStyle(.glassProminent)
            .tint(Theme.ink)
            .keyboardShortcut(.cancelAction)
    }
}

/// A Settings row's leading part: its ink tile, its title and an optional one-line summary.
/// `compact` is the iPad sidebar's smaller summary.
struct SettingsRowLabel: View {
    let symbol: String
    let title: Text
    var summary: String?
    var compact = false

    init(symbol: String, title: LocalizedStringKey, summary: String? = nil, compact: Bool = false) {
        self.symbol = symbol
        self.title = Text(title)
        self.summary = summary
        self.compact = compact
    }

    /// A title already read from a table (Stats' own copy comes from `Stats`).
    init(symbol: String, localizedTitle title: String, summary: String? = nil, compact: Bool = false) {
        self.symbol = symbol
        self.title = Text(verbatim: title)
        self.summary = summary
        self.compact = compact
    }

    var body: some View {
        HStack(spacing: 12) {
            GlyphTile(symbol: symbol, ink: true, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                title.foregroundStyle(Theme.primaryText)
                if let summary {
                    Text(summary)
                        .font(compact ? .caption2 : .caption)
                        .foregroundStyle(Theme.secondaryText)
                        .contentTransition(.numericText())
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Servers: a row per server (Edit on tap, Diagnostics in context menu), Add Server…, an optional
/// Agents entry, and the Keychain footer.
private struct ServersSection<AgentsRow: View>: View {
    @Environment(AppModel.self) private var app
    @Binding var editing: BotConfiguration?
    @Binding var isAddingBot: Bool
    @Binding var diagnostics: BotWorkspace?
    var inSidebar = false
    @ViewBuilder var agentsRow: () -> AgentsRow

    var body: some View {
        Section {
            ForEach(app.bots) { bot in
                let workspace = app.workspaces[bot.id]
                Button {
                    editing = bot
                } label: {
                    SettingsServerRow(bot: bot, workspace: workspace, inSidebar: inSidebar)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Edit…") { editing = bot }
                    if let workspace {
                        Button("Diagnostics…") { diagnostics = workspace }
                    }
                }
                .listRowBackground(inSidebar ? Theme.sheetCell : nil)
            }
            Button("Add Server…", systemImage: "plus") {
                isAddingBot = true
            }
            .listRowBackground(inSidebar ? Theme.sheetCell : nil)
            agentsRow()
        } header: {
            Text("Servers")
        } footer: {
            Text("Sign-in credentials are stored in the Keychain on this device.")
        }
    }
}

/// Settings → Chat → You: what Hermes calls you. The empty chat greets with it, and setup writes
/// it too — one value (`WelcomeProgress.shared.name`), kept per device.
struct YouSettingsSection: View {
    var showsHeader = true
    @State private var draft = WelcomeProgress.shared.name

    var body: some View {
        Section {
            TextField("Your name", text: $draft)
                #if os(iOS)
                .textInputAutocapitalization(.words)
                #endif
                .autocorrectionDisabled()
                .onSubmit(save)
        } header: {
            if showsHeader { Text("You") }
        } footer: {
            Text("Shown in the greeting on a new chat. Leave it empty for a plain hello.")
        }
        .onDisappear(perform: save)
    }

    private func save() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != WelcomeProgress.shared.name else { return }
        WelcomeProgress.shared.name = trimmed
    }
}

/// A link that leaves the app: its ink tile, its title and ↗ at the end.
private struct AboutLinkRow: View {
    let title: LocalizedStringKey
    let symbol: String
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                GlyphTile(symbol: symbol, ink: true, size: 30)
                Text(title).foregroundStyle(Theme.primaryText)
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.tertiaryText)
                    .accessibilityHidden(true)
            }
        }
    }
}

private extension View {
    /// Add Server, Edit Server, and Server Diagnostics sheets over Settings.
    func serverSheets(
        editing: Binding<BotConfiguration?>,
        isAddingBot: Binding<Bool>,
        diagnostics: Binding<BotWorkspace?>
    ) -> some View {
        sheet(isPresented: isAddingBot) {
            NavigationStack {
                BotEditorView(mode: .add) { isAddingBot.wrappedValue = false }
            }
            #if os(macOS)
            .frame(width: 520).frame(minHeight: 420, idealHeight: 540)
            #endif
        }
        .sheet(item: editing) { bot in
            NavigationStack {
                BotEditorView(mode: .edit(bot)) { editing.wrappedValue = nil }
            }
            #if os(macOS)
            .frame(width: 520).frame(minHeight: 420, idealHeight: 540)
            #endif
        }
        .sheet(item: diagnostics) { workspace in
            NavigationStack {
                ServerDiagnosticsView(workspace: workspace)
            }
            #if os(macOS)
            .frame(width: 560, height: 600)
            #endif
        }
    }
}

/// A server in Settings: its name, its address with the Hermes version, and a status dot with one
/// short word.
private struct SettingsServerRow: View {
    let bot: BotConfiguration
    let workspace: BotWorkspace?
    /// iPad's sidebar: the avatar beside the lines, and no chevron (the row opens a sheet).
    var inSidebar = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var signInStopped: Bool {
        workspace?.roster?.stop == .refused || workspace?.roster?.stop == .tokenWithheld
    }

    var body: some View {
        let status = workspace.map(ConnectionStatus.init)
        Group {
            if inSidebar {
                HStack(spacing: 12) {
                    BotAvatar(bot: bot, size: 34)
                    stackedLines(status)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if typeSize.isAccessibilitySize {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        BotAvatar(bot: bot, size: 34)
                        stackedLines(status)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    chevron
                }
            } else {
                HStack(spacing: 12) {
                    BotAvatar(bot: bot, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bot.name)
                            .foregroundStyle(Theme.primaryText)
                        addressLines(status)
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    if let status {
                        statusLabel(status)
                            .font(.footnote)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    chevron
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel(status))
    }

    private func stackedLines(_ status: ConnectionStatus?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(bot.name)
                .foregroundStyle(Theme.primaryText)
            Group {
                if signInStopped {
                    Text("Sign-in required")
                        .foregroundStyle(Theme.warning)
                } else {
                    Text(bot.wrappingDisplayAddress)
                    if let detail = status?.detail {
                        Text(detail)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(Theme.secondaryText)
            if let status {
                statusLabel(status)
                    .font(.caption)
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder private func addressLines(_ status: ConnectionStatus?) -> some View {
        if signInStopped {
            Text("Sign-in required")
                .foregroundStyle(Theme.warning)
        } else {
            ViewThatFits(in: .horizontal) {
                Text(([bot.displayAddress] + [status?.detail].compactMap(\.self)).joined(separator: " · "))
                VStack(alignment: .leading, spacing: 2) {
                    Text(bot.displayAddress)
                        .truncationMode(.middle)
                    if let detail = status?.detail {
                        Text(detail)
                    }
                }
            }
            .lineLimit(1)
        }
    }

    private func statusLabel(_ status: ConnectionStatus) -> some View {
        HStack(spacing: 6) {
            StatusDot(color: status.color)
            Text(status.title)
        }
        .foregroundStyle(Theme.secondaryText)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.tertiaryText)
    }

    private func spokenLabel(_ status: ConnectionStatus?) -> String {
        [bot.name, signInStopped ? String(localized: "Sign-in required") : status?.title, status?.detail]
            .compactMap(\.self)
            .joined(separator: ", ")
    }
}

/// Settings → General → About's version row, tagged Beta while Hermes is in public beta.
struct AboutVersionRow: View {
    let version: String

    var body: some View {
        LabeledContent("Version") {
            HStack(spacing: 6) {
                Text(version)
                TagLabel(title: String(localized: "Beta"))
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// Retained for non-Settings callers (`BotSheet`, `SetupOverviewView`). Not shown in Settings.
struct MemorySettingsRow: View {
    let workspace: BotWorkspace
    var scope: MemoryModel.Scope = .hermes
    @State private var model: MemoryModel?

    private var title: String {
        if case .bot(let name) = scope, let bot = workspace.roster?.bot(named: name) {
            return String(localized: "What \(bot.title) Remembers")
        }
        return String(localized: "Memory")
    }

    var body: some View {
        NavigationLink {
            if let model { MemoryView(model: model).settingsPage(back: String(localized: "Back")) }
        } label: {
            HStack(spacing: 12) {
                if scope == .hermes {
                    GlyphTile(symbol: "brain", ink: true, size: 30)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Theme.primaryText)
                    Text(model?.summary ?? String(localized: "What Hermes knows about you"))
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .contentTransition(.numericText())
                }
            }
        }
        .onAppear {
            if model == nil {
                let saves: [String] = switch scope {
                case .hermes: workspace.currentConversation.memorySaves
                case .bot(let name): workspace.roster?.conversation(for: name).memorySaves ?? []
                }
                let created = MemoryModel(workspace: workspace, scope: scope, newInChat: saves)
                model = created
                Task { await created.load(includingPending: scope == .hermes) }
            }
        }
        .onChange(of: workspace.roster?.isConnected) {
            if let model, model.isOnline, model.list == nil { Task { await model.load() } }
        }
        .accessibilityHint("What Hermes remembers about you and your setup")
    }
}

#if os(iOS)
extension View {
    /// A Settings sidebar row: tagged for the list's selection, which keeps ↑↓ and VoiceOver's
    /// selected trait, and drawn with the design's quiet wash rather than the accent fill.
    fileprivate func settingsSidebarRow(_ pane: SettingsPane, selection: SettingsPane?) -> some View {
        tag(pane)
            .listRowBackground(
                Theme.sheetCell.overlay(selection == pane ? Theme.rowSelected : .clear)
            )
    }
}
#endif
