import HermesKit
import HermesPush
import SwiftUI

/// Same-gateway active tasks list opened from the Live Activity's multi-task footer
/// (`ActivityListLink`, `docs/notifications.md` §4). Tapping a row opens that session;
/// tapping Focus switches the main Live Activity card without disturbing other tasks.
struct ActiveTasksSheet: View {
    let gatewayID: UUID
    let workspace: BotWorkspace
    let dismissSheet: () -> Void

    @State private var focusedKey: TurnActivityTaskKey?
    @State private var refreshNonce = 0

    var body: some View {
        NavigationStack {
            Group {
                let items = currentRows
                if items.isEmpty {
                    ContentUnavailableView {
                        Label("No Active Tasks", systemImage: "checkmark.circle")
                    } description: {
                        Text("Nothing is running on \(workspace.bot.name) right now.")
                    }
                } else {
                    List {
                        if hasUrgentOverride {
                            Section {
                                Label("A task is waiting for your decision. Your focused task will return once it’s handled.", systemImage: "exclamationmark.circle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(Palette.warning)
                            }
                        }
                        Section {
                            ForEach(items) { row in
                                taskRow(row)
                            }
                        } header: {
                            Text(workspace.bot.name)
                        }
                    }
                }
            }
            .navigationTitle("Active Tasks")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismissSheet() }
                }
            }
            .onAppear {
                focusedKey = PushCenter.shared.shared.activityFocus(gateway: gatewayID)
                refreshNonce &+= 1
            }
        }
    }

    @ViewBuilder
    private func taskRow(_ row: Row) -> some View {
        HStack(spacing: 12) {
            Button {
                open(row)
            } label: {
                HStack(spacing: 10) {
                    avatar(for: row)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.title)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(1)
                            if let bot = row.bot, !bot.isEmpty, bot != row.title {
                                Text(bot)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        HStack(spacing: 6) {
                            if row.needsYou {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Palette.warning)
                            }
                            Text(row.step)
                                .font(.subheadline)
                                .foregroundStyle(row.needsYou ? Palette.warning : Palette.textSecondary)
                                .lineLimit(1)
                            if let progress = row.progress, progress.total > 0 {
                                Text("· \(progress.done)/\(progress.total)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        }
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(row.title), \(row.step)")

            #if os(iOS)
            if row.isFocused {
                Text("Focused")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Palette.controlFill, in: Capsule())
                    .accessibilityLabel("Focused on Live Activity")
            } else {
                Button("Focus") {
                    focus(row.key)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.onInk)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Palette.ink, in: Capsule())
                .buttonStyle(.plain)
                .accessibilityLabel("Focus \(row.title) on Live Activity")
            }
            #endif
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func avatar(for row: Row) -> some View {
        if let face = row.face {
            StillFace(look: face, mood: row.needsYou ? .listening : .working, size: 28, time: 0.6)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Palette.ink)
                .frame(width: 28, height: 28)
                .overlay {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.onInk)
                }
                .accessibilityHidden(true)
        }
    }

    private func open(_ row: Row) {
        dismissSheet()
        let link = ChatLink(gateway: gatewayID, session: row.key.sessionID, profile: row.key.optionalProfile)
        PushCenter.shared.show(link, in: workspace)
    }

    #if os(iOS)
    private func focus(_ key: TurnActivityTaskKey) {
        if let controller = PushCenter.shared.activities as? TurnActivityController,
           controller.focus(gatewayID: gatewayID, key: key) {
            focusedKey = key
            refreshNonce &+= 1
        }
    }
    #endif

    private struct Row: Identifiable {
        var key: TurnActivityTaskKey
        var title: String
        var bot: String?
        var face: FaceLook?
        var step: String
        var isFocused: Bool
        var needsYou: Bool
        var progress: TurnActivityState.Progress?

        var id: String { "\(key.profile)::\(key.sessionID)" }
    }

    private var hasUrgentOverride: Bool {
        _ = refreshNonce
        #if os(iOS)
        if let controller = PushCenter.shared.activities as? TurnActivityController {
            return controller.activeTasks(for: gatewayID, in: workspace).hasUrgentOverride
        }
        #endif
        return false
    }

    private var currentRows: [Row] {
        _ = refreshNonce
        #if os(iOS)
        if let controller = PushCenter.shared.activities as? TurnActivityController {
            let snapshot = controller.activeTasks(for: gatewayID, in: workspace)
            return snapshot.rows.map { row in
                Row(
                    key: row.key,
                    title: row.title,
                    bot: row.bot,
                    face: row.face,
                    step: row.step,
                    isFocused: focusedKey.map { $0 == row.key } ?? row.isFocused,
                    needsYou: row.needsYou,
                    progress: row.progress
                )
            }
        }
        #endif
        // Fallback (e.g. macOS): list live rows from `workspace.activity.lines`.
        return workspace.activity.lines.compactMap { rowKey, line -> Row? in
            guard line.isLive else { return nil }
            let profile: String?
            let sessionID: String
            let title: String
            if rowKey.hasPrefix("bot:") {
                let name = String(rowKey.dropFirst(4))
                profile = name
                sessionID = workspace.roster?.bot(named: name)?.canonicalSession?.resolvedID
                    ?? workspace.roster?.bot(named: name)?.canonicalSession?.id ?? ""
                title = workspace.roster?.bot(named: name)?.title ?? name
            } else {
                let parsed = ProfileRowKey.parse(rowKey)
                profile = parsed.profile
                sessionID = workspace.session(forKey: rowKey)?.id ?? parsed.lineageID
                title = workspace.session(forKey: rowKey)?.title ?? String(localized: "New Chat")
            }
            guard !sessionID.isEmpty else { return nil }
            let key = TurnActivityTaskKey(profile: profile, sessionID: sessionID)
            let botName = profile.flatMap { workspace.roster?.bot(named: $0)?.title }
            let face = profile.flatMap { name -> FaceLook? in
                guard let roster = workspace.roster, let bot = roster.bot(named: name) else { return nil }
                let appearance = roster.appearance(for: bot)
                return appearance.imageURL == nil ? appearance.look : nil
            }
            return Row(
                key: key,
                title: title.isEmpty ? String(localized: "New Chat") : title,
                bot: botName,
                face: face,
                step: line.needsYou ? String(localized: "Waiting for you") : String(localized: "Working"),
                isFocused: focusedKey == key,
                needsYou: line.needsYou,
                progress: nil
            )
        }
    }
}
