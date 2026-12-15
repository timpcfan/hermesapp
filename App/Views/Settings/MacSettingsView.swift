#if os(macOS)
import HermesKit
import HermesMacSupport
import SwiftUI

/// Settings on the Mac: six uniform 680 pt tabs — General, Servers, Agents, Chat, Voice & Audio,
/// and Notifications.
struct MacSettingsView: View {
    let updater: Updater
    @Environment(AppModel.self) private var app

    /// The tabs' titles, in order.
    static var tabTitles: [String] {
        [
            String(localized: "General"),
            String(localized: "Servers"),
            String(localized: "Agents"),
            String(localized: "Chat"),
            String(localized: "Voice & Audio"),
            String(localized: "Notifications"),
        ]
    }

    /// Unified width across every Settings tab so switching tabs never resizes the window width.
    static let paneWidth: CGFloat = 680
    private static let paneHeight: CGFloat = 620

    private static let validPanes: Set<String> = [
        "general", "servers", "agents", "chat", "voice", "notifications",
    ]

    @AppStorage(PreferenceKey.appearance) private var appearance = AppearancePreference.system
    /// The selected tab; persisted across openings and used by external deep links.
    @AppStorage(MacSettingsView.paneKey) private var pane = "general"
    static let paneKey = "macSettings.pane"

    var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: "general") {
                NavigationStack {
                    MacGeneralPane(updater: updater)
                }
                .frame(width: Self.paneWidth, height: Self.paneHeight)
            }
            Tab("Servers", systemImage: "server.rack", value: "servers") {
                ServersPane()
                    .frame(width: Self.paneWidth)
            }
            Tab("Agents", systemImage: "person.2", value: "agents") {
                NavigationStack {
                    SettingsAgentsView()
                }
                .frame(width: Self.paneWidth, height: Self.paneHeight)
            }
            Tab("Chat", systemImage: "bubble.left", value: "chat") {
                SettingsChatView()
                    .frame(width: Self.paneWidth, height: Self.paneHeight)
            }
            Tab("Voice & Audio", systemImage: "waveform", value: "voice") {
                NavigationStack {
                    SettingsVoiceView(workspace: app.currentWorkspace)
                }
                .frame(width: Self.paneWidth, height: Self.paneHeight)
            }
            Tab("Notifications", systemImage: "bell", value: "notifications") {
                NavigationStack {
                    SettingsNotificationsView()
                }
                .frame(width: Self.paneWidth, height: Self.paneHeight)
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .onAppear { normalizePane() }
        .onChange(of: pane) { normalizePane() }
    }

    /// Maps legacy tab identifiers (e.g. from prior versions or removed tabs) to a valid tab.
    private func normalizePane() {
        if pane == "gateways" {
            pane = "servers"
        } else if !Self.validPanes.contains(pane) {
            pane = "general"
        }
    }
}

/// Estimates toolbar tab width for a set of titles. Kept as a helper, without widening the
/// Settings window past `MacSettingsView.paneWidth` (6 tabs fit well under 680 pt).
@MainActor
@Observable
final class SettingsTabsFit {
    private(set) var width: CGFloat

    init(titles: [String]) {
        width = titles.map(Self.tabWidth).reduce(0, +) + CGFloat(max(titles.count - 1, 0)) + 16
        #if DEBUG
        let start = UserDefaults.standard.double(forKey: "HERMES_SETTINGS_TABS_START")
        if start > 0 { width = start }
        #endif
    }

    private static func tabWidth(_ title: String) -> CGFloat {
        let label = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        return max(55, ceil(label) + 7)
    }

    func check(_ window: NSWindow) {
        guard let toolbar = window.toolbar, let visible = toolbar.visibleItems else { return }
        let clipped = toolbar.items.filter { item in !visible.contains { $0 === item } }
        guard !clipped.isEmpty else { return }
        let needed = window.frame.width + clipped.map { Self.tabWidth($0.label) + 1 }.reduce(0, +)
        if needed > width { width = needed }
    }
}

/// General tab on the Mac: shares `SettingsGeneralView` and capability-gates Sparkle updates so
/// non-Sparkle builds omit the toggle completely.
private struct MacGeneralPane: View {
    @Bindable var updater: Updater

    var body: some View {
        SettingsGeneralView {
            if updater.isAvailable {
                Toggle(isOn: $updater.checksAutomatically) {
                    Text("Check for updates automatically")
                    Text("Download app updates automatically in the background.")
                }
            }
        }
    }
}

/// Servers tab on the Mac: native boxed server list with + / − below it, plus Pair a Device…,
/// Diagnostics…, and Edit…. Return or double-click edits, Delete asks to remove, and right-click
/// opens the context menu.
private struct ServersPane: View {
    @Environment(AppModel.self) private var app
    @State private var selection: UUID?
    @State private var isAdding = false
    @State private var editing: BotConfiguration?
    @State private var pairing: UUID?
    @State private var diagnostics: BotWorkspace?
    @State private var removing: BotConfiguration?
    @State private var isRemoving = false
    @State private var removeError: String?
    /// The tallest row as drawn (40 pt at the default size), so the list is as tall as its rows.
    @State private var rowHeight: CGFloat = 40

    /// The rows shown before the list scrolls.
    private static let visibleRows = 6

    private var selected: BotConfiguration? {
        app.bots.first { $0.id == (selection ?? app.bots.first?.id) }
    }

    private var selectedWorkspace: BotWorkspace? {
        selected.flatMap { app.workspaces[$0.id] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(app.bots) { bot in
                        ServerListRow(bot: bot, workspace: app.workspaces[bot.id])
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if height > rowHeight { rowHeight = height }
                            }
                            .tag(bot.id)
                    }
                }
                .listStyle(.inset)
                .alternatingRowBackgrounds(.disabled)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    if let bot = bot(in: ids) {
                        Button("Edit…") { editing = bot }
                        Button("Pair a Device…") { pairing = bot.id }
                        if let workspace = app.workspaces[bot.id] {
                            Button("Diagnostics…") { diagnostics = workspace }
                        }
                        Divider()
                        Button("Remove…", role: .destructive) { removing = bot }
                            .disabled(isRemoving)
                    }
                } primaryAction: { ids in
                    editing = bot(in: ids)
                }
                .onDeleteCommand {
                    guard !isRemoving else { return }
                    removing = app.bots.first { $0.id == selection }
                }
                .frame(height: CGFloat(min(max(app.bots.count, 1), Self.visibleRows)) * rowHeight + 10)

                Divider()
                HStack(spacing: 0) {
                    Button { isAdding = true } label: {
                        Image(systemName: "plus").frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .help("Add Server…")
                    .accessibilityLabel("Add Server…")
                    Divider().frame(height: 14)
                    Button { removing = selected } label: {
                        Image(systemName: "minus").frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .disabled(selected == nil || isRemoving)
                    .help("Remove Server…")
                    .accessibilityLabel("Remove Server…")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
            }
            .background(Theme.sheetCell)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))

            HStack(spacing: 8) {
                Spacer()
                Button("Pair a Device…") { pairing = selected?.id }
                    .disabled(selected == nil)
                Button("Diagnostics…") { diagnostics = selectedWorkspace }
                    .disabled(selectedWorkspace == nil)
                Button("Edit…") { editing = selected }
                    .disabled(selected == nil)
            }
            .buttonStyle(.bordered)

            Text("Sign-in credentials are stored in the Keychain on this Mac.")
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sheetBackground)
        .onAppear { if selection == nil { selection = app.bots.first?.id } }
        .sheet(isPresented: $isAdding) {
            NavigationStack {
                BotEditorView(mode: .add) { isAdding = false }
            }
            .frame(width: 520).frame(minHeight: 420, idealHeight: 540)
        }
        .sheet(item: $editing) { bot in
            NavigationStack {
                BotEditorView(mode: .edit(bot)) { editing = nil }
            }
            .frame(width: 520).frame(minHeight: 420, idealHeight: 540)
        }
        .sheet(item: Binding(get: { pairing.map(PairingTarget.init) }, set: { pairing = $0?.id })) { target in
            PairingSheet(botID: target.id)
        }
        .sheet(item: $diagnostics) { workspace in
            NavigationStack {
                ServerDiagnosticsView(workspace: workspace)
            }
            .frame(width: 560, height: 600)
        }
        .alert(
            "Remove “\(removing?.name ?? "")”?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                guard let bot = removing, !isRemoving else { return }
                isRemoving = true
                Task {
                    defer { isRemoving = false }
                    do {
                        try await app.removeBot(bot.id)
                        if selection == bot.id { selection = nil }
                    } catch {
                        removeError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("Its chats stay on the server. Its saved sign-in credentials are removed from this Mac.")
        }
        .alert("Couldn't Remove", isPresented: Binding(get: { removeError != nil }, set: { if !$0 { removeError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(removeError ?? "")
        }
    }

    private struct PairingTarget: Identifiable {
        let id: UUID
    }

    /// The server a right-click or a double-click is about (the list selects one at a time).
    private func bot(in ids: Set<UUID>) -> BotConfiguration? {
        guard let id = ids.first else { return nil }
        return app.bots.first { $0.id == id }
    }
}

/// One server in the Mac list: avatar, name, address + Hermes version, and its state beside the
/// dot, without legacy Bot Mode labels.
private struct ServerListRow: View {
    let bot: BotConfiguration
    let workspace: BotWorkspace?

    private var signInStopped: Bool {
        workspace?.roster?.stop == .refused || workspace?.roster?.stop == .tokenWithheld
    }

    var body: some View {
        let status = workspace.map { ConnectionStatus($0) }
        let color = status?.color ?? Theme.placeholderText
        let title = status?.title ?? String(localized: "Not connected")
        let subtitle = subtitleText(status: status)
        HStack(spacing: 10) {
            BotAvatar(bot: bot, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(bot.name)
                    .foregroundStyle(Theme.primaryText)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(signInStopped ? Theme.warning : Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(subtitle)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                StatusDot(color: color)
                    .frame(width: 14, height: 14)
                    .background(Circle().fill(color.opacity(0.22)))
            }
            .help(title)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([bot.name, signInStopped ? String(localized: "Sign-in required") : title, status?.detail].compactMap { $0 }.joined(separator: ", "))
    }

    private func subtitleText(status: ConnectionStatus?) -> String {
        if signInStopped {
            return "\(bot.displayAddress) · \(String(localized: "Sign-in required"))"
        }
        return ([bot.displayAddress] + [status?.detail].compactMap(\.self)).joined(separator: " · ")
    }
}
#endif
