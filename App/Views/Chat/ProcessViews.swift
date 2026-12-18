import HermesKit
import SwiftUI

/// A process's state as a glyph (`docs/background-processes.md` §4), never colour alone: a
/// still green dot while it runs (only the chat's live line moves, `docs/chat.md` §4a), a green check when it finished, a red triangle when it failed
/// (the step's red node says it there), a grey square when it was stopped.
struct ProcessStateGlyph: View {
    let state: BackgroundProcess.State
    /// The failed triangle (rows, the chip); the step shows its failure on its node.
    var showsFailure = false
    var size: CGFloat = 13

    var body: some View {
        Group {
            switch state {
            case .running:
                StatusDot(color: Theme.success)
                    .frame(width: size, height: size)
            case .finished:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: size))
                    .foregroundStyle(Theme.success)
            case .failed:
                if showsFailure {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: size))
                        .foregroundStyle(Theme.danger)
                }
            case .stopped:
                Image(systemName: "stop.fill")
                    .font(.system(size: size * 0.75))
                    .foregroundStyle(Theme.tertiaryText)
            case .ended:
                EmptyView()
            }
        }
        .transition(.opacity)
        .accessibilityHidden(true)
    }
}

nonisolated func chatTaskString(_ value: String.LocalizationValue) -> String {
    String(localized: value, table: "ChatTasks")
}

/// The only task button in this chat's composer. Never observe output or run a timer here.
struct ProcessChipView: View {
    let conversation: ConversationModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.composerChipSizing) private var composerSizing
    @Environment(\.openWindow) private var openWindow
    @State private var showsList = false
    @State private var confirming: ConversationModel.StoppableProcess?

    private var activity: ChatTaskActivity { conversation.taskActivity }
    private var syncing: Bool { !conversation.tasksConnected && (activity.runningHelpers + activity.runningProcesses + activity.waiting > 0) }

    var body: some View {
        if !activity.isEmpty || showsList || confirming != nil {
            Button { showsList = true } label: {
                ViewThatFits(in: .horizontal) {
                    counts(compact: false)
                    counts(compact: true)
                }
                .frame(minHeight: composerSizing?.chipMinHeight ?? ComposerSizing.large.chipMinHeight)
                .overlay(Capsule().strokeBorder(Theme.hairline))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(chatTaskString("Chat tasks"))
            .accessibilityLabel(Text(spoken))
            .accessibilityHint(Text(chatTaskString("Shows helpers and background processes")))
            .accessibilityIdentifier("chatTasks")
            .contextMenu { shortcuts }
            .accessibilityActions { shortcuts }
            .onChange(of: conversation.sessionID) {
                showsList = false
                confirming = nil
            }
            .popover(isPresented: $showsList, arrowEdge: .bottom) {
                ChatTaskList(conversation: conversation, dismiss: { showsList = false })
                    .presentationCompactAdaptation(.popover)
            }
            .confirmationDialog(
                Text(chatTaskString("Stop \(confirming?.name ?? "")?")),
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible, presenting: confirming
            ) { process in
                Button(chatTaskString("Stop"), role: .destructive) {
                    guard conversation.tasksConnected,
                          conversation.stoppableProcesses.contains(where: { $0.id == process.id && !$0.isStopping }) else { return }
                    conversation.stopProcess(process.id)
                }
                Button(chatTaskString("Cancel"), role: .cancel) {}
            } message: { process in
                Text("\(process.id) · \(conversation.inspector.gatewayMachineName)")
            }
            .transition(reduceMotion ? .opacity : .scale(scale: 0.6, anchor: .leading).combined(with: .opacity))
        }
    }

    @ViewBuilder private var shortcuts: some View {
        let running = conversation.stoppableProcesses
        ForEach(running) { process in
            let name = running.contains { $0.id != process.id && $0.name == process.name } ? "\(process.name) · \(process.id)" : process.name
            Button(chatTaskString("Stop \(name)"), systemImage: "stop.fill", role: .destructive) {
                confirming = process
            }
            .disabled(process.isStopping || syncing)
        }
        if !running.isEmpty { Divider() }
        Button(chatTaskString("Show Terminal"), systemImage: "apple.terminal") {
            let inspector = conversation.inspector
            #if os(macOS)
            if inspector.frontDetached(InspectorTab.terminal.id, using: openWindow) {
                inspector.terminalPage = nil
                return
            }
            #endif
            inspector.openTerminal()
        }
    }

    private func badge(_ count: Int, symbol: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
            Text(count, format: .number)
        }
    }

    private func counts(compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 6) {
            if activity.runningHelpers > 0 {
                badge(activity.runningHelpers, symbol: "person.2")
            }
            if activity.runningHelpers > 0 && activity.runningProcesses > 0 {
                Rectangle().fill(Theme.hairline).frame(width: 1, height: 12)
            }
            if activity.runningProcesses > 0 {
                badge(activity.runningProcesses, symbol: "apple.terminal")
            }
            if activity.waiting > 0 {
                badge(activity.waiting, symbol: "hourglass")
            }
            if activity.failures > 0 {
                badge(activity.failures, symbol: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.danger)
            }
            if syncing {
                Image(systemName: "arrow.triangle.2.circlepath")
            } else if activity.nextExpiry != nil {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
            } else if activity.isEmpty {
                Image(systemName: "clock.arrow.circlepath")
            }
        }
        .font(compact ? .caption2.weight(.semibold) : .footnote.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(Theme.primaryText)
        .lineLimit(1)
        .minimumScaleFactor(compact ? 0.7 : 1)
        .padding(.horizontal, compact ? 5 : 9)
    }

    private var spoken: String {
        var parts = [chatTaskString("Chat tasks")]
        if activity.runningHelpers > 0 {
            parts.append(activity.runningHelpers == 1 ? chatTaskString("1 helper running") : chatTaskString("\(activity.runningHelpers) helpers running"))
        }
        if activity.runningProcesses > 0 {
            parts.append(activity.runningProcesses == 1 ? chatTaskString("1 background process running") : chatTaskString("\(activity.runningProcesses) background processes running"))
        }
        if activity.waiting > 0 { parts.append(chatTaskString("\(activity.waiting) waiting")) }
        if activity.failures > 0 { parts.append(chatTaskString("\(activity.failures) failed")) }
        if syncing { parts.append(chatTaskString("Waiting to sync")) }
        if activity.nextExpiry != nil { parts.append(chatTaskString("Just finished")) }
        return parts.joined(separator: ", ")
    }
}

/// A transient list in the composer popover or the Inspector's existing Open menu.
struct ChatTaskList: View {
    let conversation: ConversationModel
    var backToMenu: (() -> Void)?
    let dismiss: () -> Void

    @Environment(\.helperNavigator) private var navigator
    @Environment(\.openWindow) private var openWindow
    @State private var showingHistory = false
    @State private var contentHeight: CGFloat = 120
    @State private var selection: ChatTaskActivity.Target?
    @State private var selectedSession: String?

    private var history: Bool { showingHistory || backToMenu != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if history {
                    Button {
                        if let backToMenu { backToMenu() } else { showingHistory = false }
                    } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(IconButtonStyle(size: 32))
                    .accessibilityLabel(chatTaskString("Back"))
                }
                Text(history ? chatTaskString("Task history") : chatTaskString("Chat tasks"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(IconButtonStyle(size: 32))
                    .accessibilityLabel(chatTaskString("Close"))
            }
            .padding(.leading, history ? 6 : 14)
            .padding(.trailing, 6)
            .padding(.top, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if history {
                        TaskHistoryRows(conversation: conversation, select: select)
                    } else {
                        current
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealHeight: min(contentHeight, 320), maxHeight: min(contentHeight, 320))
            .id(history)
            if !history {
                Divider()
                Button { showingHistory = true } label: {
                    Label(chatTaskString("Task history"), systemImage: "clock.arrow.circlepath")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(Theme.primaryText)
        .padding(.bottom, 6)
        .frame(idealWidth: 300, maxWidth: 320)
        .onDisappear {
            guard let selection, selectedSession == conversation.sessionID else { return }
            self.selection = nil
            // A compact Inspector sheet and a pushed helper must wait for the popover to leave.
            open(selection)
        }
    }

    @ViewBuilder private var current: some View {
        let activity = conversation.taskActivity
        if activity.isEmpty {
            Text(chatTaskString("No active tasks")).font(.subheadline).padding(14)
        } else {
            if !conversation.tasksConnected, activity.waiting + activity.runningProcesses + activity.runningHelpers > 0 {
                Label(chatTaskString("Waiting to sync"), systemImage: "arrow.triangle.2.circlepath")
                    .font(.footnote)
                    .padding(.horizontal, 14)
            }
            group(chatTaskString("Helpers"), entries: activity.helpers.filter { $0.state == .running })
            group(chatTaskString("Waiting"), entries: activity.helpers.filter { $0.state == .waiting })
            group(chatTaskString("Background processes"), entries: activity.processes.filter { $0.state == .running })
            let entries = activity.helpers + activity.processes
            group(chatTaskString("Failed"), entries: entries.filter { $0.state == .failed })
            group(chatTaskString("Just finished"), entries: entries.filter {
                if case .succeeded = $0.state { return true }
                return false
            })
        }
    }

    @ViewBuilder private func group(_ title: String, entries: [ChatTaskActivity.Entry]) -> some View {
        if !entries.isEmpty {
            HStack(spacing: 0) {
                TaskSectionTitle(title: title)
                Spacer()
                if entries.first?.state == .failed {
                    Button {
                        conversation.clearTaskFailures(Set(entries.map(\.id)))
                        if conversation.taskActivity.isEmpty { dismiss() }
                    } label: {
                        Text(chatTaskString("Clear"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 14)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(chatTaskString("Clear failure alerts"))
                    .accessibilityIdentifier("chatTasks.clearFailures")
                }
            }
            ForEach(entries) { entry in
                switch entry.id {
                case .helper(let teamID, let id):
                    if let team = conversation.helpers.team(id: teamID), let helper = team.helpers[id] {
                        Button { select(team.isPartial ? .team(teamID) : entry.id) } label: {
                            HelperRow(helper: helper, team: team)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                case .process(let id):
                    if let process = conversation.processes.first(where: { $0.id == id }) {
                        TaskListRow(title: process.name, detail: process.latestLine(botName: conversation.botTitle) ?? process.shownCommand,
                                    process: process) { select(entry.id) }
                    }
                case .team: EmptyView()
                }
            }
        }
    }

    private func select(_ target: ChatTaskActivity.Target) {
        selectedSession = conversation.sessionID
        selection = target
        dismiss()
    }

    private func open(_ target: ChatTaskActivity.Target) {
        let inspector = conversation.inspector
        let store = conversation.helpers
        guard inspector.conversation === conversation,
              conversation.isOnScreenForHelpers || conversation.workspace?.currentConversation === conversation else { return }
        switch target {
        case .helper(let team, let id):
            guard store.team(containing: id)?.id == team else { return }
            #if os(macOS)
            if inspector.frontDetached("team:\(team)", using: openWindow) {
                store.shownHelper = id
                return
            }
            #endif
            navigator?.openHelper(id, team)
        case .process(let id):
            #if os(macOS)
            if inspector.frontDetached(InspectorTab.terminal.id, using: openWindow) {
                inspector.terminalPage = id
                conversation.markProcessSeen(id)
                return
            }
            #endif
            inspector.openTerminal(id)
            conversation.markProcessSeen(id)
        case .team(let id):
            store.shownHelper = nil
            #if os(macOS)
            if inspector.frontDetached("team:\(id)", using: openWindow) { return }
            #endif
            if let navigator { navigator.openTeam(id) } else { inspector.openTeam(id) }
        }
    }
}

/// Fetch only the index while it is visible. TeamView loads the one tree that was chosen.
private struct TaskHistoryRows: View {
    let conversation: ConversationModel
    let select: (ChatTaskActivity.Target) -> Void

    @State private var history: ChatTaskHistory?
    @State private var loading = true

    var body: some View {
        let store = conversation.helpers
        let session = conversation.sessionID
        LazyVStack(alignment: .leading, spacing: 0) {
            if let history {
                if !history.runs.isEmpty {
                    TaskSectionTitle(title: chatTaskString("Teams"))
                    ForEach(history.runs) { run in
                        let title = run.goals.first(where: { !$0.isEmpty }) ?? chatTaskString("Team")
                        let count = run.count == 1 ? chatTaskString("1 helper") : chatTaskString("\(run.count) helpers")
                        TaskListRow(title: title, detail: "\(count) · \(dateOrID(run.date, run.id))") { select(.team(run.id)) }
                    }
                }
                if !history.commands.isEmpty {
                    TaskSectionTitle(title: chatTaskString("Background processes"))
                    ForEach(history.commands) { command in
                        TaskListRow(title: command.name, detail: dateOrID(command.date, command.id)) { select(.process(command.id)) }
                    }
                }
                if history.runs.isEmpty && history.commands.isEmpty && !loading {
                    Text(chatTaskString("No finished tasks")).font(.subheadline).padding(14)
                }
            }
            if loading {
                SkeletonRows().frame(height: 84).clipped()
            } else if session != nil && store.listedSession != session {
                Text(chatTaskString("Saved teams are unavailable."))
                    .font(.footnote).foregroundStyle(Theme.secondaryText).padding(14)
            }
        }
        .task(id: store.isConnected ? session : nil) {
            let previous = store.savedTrees
            history = conversation.taskHistory
            loading = true
            await store.listSavedTrees(refresh: true)
            guard !Task.isCancelled, conversation.sessionID == session else { return }
            if previous != store.savedTrees { history = conversation.taskHistory }
            loading = false
        }
    }

    private func dateOrID(_ date: Date?, _ id: String) -> String {
        guard let date else { return id }
        return "\(date.formatted(date: .abbreviated, time: .shortened)) · \(id)"
    }
}

private struct TaskSectionTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct TaskListRow: View {
    let title: String
    let detail: String
    var process: BackgroundProcess?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let process { ProcessStateGlyph(state: process.state, showsFailure: true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.medium)).lineLimit(2)
                    if !detail.isEmpty {
                        Text(detail).font(.footnote).foregroundStyle(Theme.secondaryText).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let process, process.isRunning, let start = process.startedAt {
                    Text(start, style: .timer).font(.caption.monospacedDigit()).fixedSize()
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.tertiaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(process?.stateLabel() ?? ""))
    }
}
