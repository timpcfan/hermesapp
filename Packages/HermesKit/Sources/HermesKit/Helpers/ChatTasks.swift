import Foundation

extension HelperTeam {
    /// Reconnect can report only the failed slots. Their indices survive, but the team size is unknown.
    public func displayCount(for helper: Helper) -> Int? {
        guard !isPartial else { return nil }
        let count = helper.parentID.map { children(of: $0).count } ?? total
        return count > helper.taskIndex ? count : nil
    }
}

/// What the composer needs from one conversation. A helper and a process have separate ID
/// spaces. Output, thinking and elapsed time belong to the open list and detail views.
public struct ChatTaskActivity: Equatable, Sendable {
    public enum Target: Hashable, Sendable {
        case helper(team: String, id: String)
        case process(String)
        case team(String)
    }

    public struct Entry: Equatable, Identifiable, Sendable {
        public enum State: Equatable, Sendable {
            case running, waiting, failed
            case succeeded(until: Date)
        }

        public let id: Target
        public let state: State

        var expiry: Date? {
            if case .succeeded(let until) = state { until } else { nil }
        }
    }

    public private(set) var helpers: [Entry] = []
    public private(set) var processes: [Entry] = []

    public init() {}

    public var isEmpty: Bool { helpers.isEmpty && processes.isEmpty }
    public var runningHelpers: Int { helpers.count { $0.state == .running } }
    public var runningProcesses: Int { processes.count { $0.state == .running } }
    public var waiting: Int { helpers.count { $0.state == .waiting } }
    public var failures: Int { helpers.count { $0.state == .failed } + processes.count { $0.state == .failed } }
    public var nextExpiry: Date? { (helpers + processes).compactMap(\.expiry).min() }

    /// Acknowledge only failures shown when the person tapped Clear.
    public mutating func clearFailures(_ targets: Set<Target>, tracker: inout ProcessTracker) {
        helpers.removeAll { $0.state == .failed && targets.contains($0.id) }
        for entry in processes where entry.state == .failed && targets.contains(entry.id) {
            if case .process(let id) = entry.id { tracker.markSeen(id) }
        }
        processes.removeAll { $0.state == .failed && targets.contains($0.id) }
    }

    public mutating func expire(at now: Date) {
        helpers.removeAll { $0.expiry.map { $0 <= now } ?? false }
        processes.removeAll { $0.expiry.map { $0 <= now } ?? false }
    }

    /// Acknowledgement is per member. A later tool event or save mustn't reannounce a failure.
    public mutating func viewedHelper(_ id: String, in team: String) {
        helpers.removeAll { $0.id == .helper(team: team, id: id) && $0.state == .failed }
    }

    public mutating func updateHelpers(from old: HelperTracker, to tracker: HelperTracker, now: Date = .now) {
        let visible = Dictionary(uniqueKeysWithValues: helpers.map { ($0.id, $0.state) })
        var result: [Entry] = []
        for team in tracker.orderedTeams where !tracker.archivedTeamIDs.contains(team.id) {
            // The tracker's owner is also the team the member page will resolve. Its order
            // already includes descendants, so walking children again would count them twice.
            for id in team.order where !id.isEmpty && tracker.team(containing: id)?.id == team.id {
                guard let helper = team.helpers[id] else { continue }
                let target = Target.helper(team: team.id, id: id)
                let prior = old.team(id: team.id)?.helpers[id]
                let state: Entry.State
                switch helper.status {
                case .queued: state = .waiting
                case .running: state = .running
                case .completed:
                    guard !helper.endedUnseen else { continue }
                    if case .succeeded(let until) = visible[target], until > now {
                        state = .succeeded(until: until)
                    } else if prior?.status != .completed || prior?.endedUnseen == true {
                        state = .succeeded(until: now.addingTimeInterval(ProcessChip.finishedHold))
                    } else { continue }
                case .interrupted: continue
                case .failed, .timeout, .error:
                    guard visible[target] == .failed || prior?.status.isFailure != true else { continue }
                    state = .failed
                }
                result.append(Entry(id: target, state: state))
            }
        }
        helpers = result
    }

    /// Only an observed run followed by a successful exit earns a check. Old logs, cleared
    /// processes, a lost session and a close request are never success signals.
    public mutating func updateProcesses(_ list: [BackgroundProcess], now: Date = .now) {
        let visible = Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0.state) })
        var seen = Set<String>()
        processes = list.compactMap { process in
            guard !process.id.isEmpty, seen.insert(process.id).inserted else { return nil }
            let target = Target.process(process.id)
            switch process.state {
            case .running: return Entry(id: target, state: .running)
            case .failed where !process.seenFailure: return Entry(id: target, state: .failed)
            case .finished:
                if visible[target] == .running {
                    return Entry(id: target, state: .succeeded(until: now.addingTimeInterval(ProcessChip.finishedHold)))
                }
                if case .succeeded(let until) = visible[target], until > now {
                    return Entry(id: target, state: .succeeded(until: until))
                }
                return nil
            default: return nil
            }
        }
    }
}

/// The delegation facts available even if no device saved its tree.
public struct StoredDelegation: Equatable, Sendable {
    public let delegationID: String
    public let count: Int
    public let goals: [String]

    public init?(tool: ToolActivity) {
        guard tool.name == "delegate_task", let object = HelperTracker.object(tool.result.map(JSONValue.string)),
              let id = object["delegation_id"]?.stringValue, !id.isEmpty else { return nil }
        delegationID = id
        if case .array(let rows)? = object["goals"] { goals = rows.compactMap(\.stringValue) } else { goals = [] }
        count = object["count"]?.truncatedIntValue ?? goals.count
    }
}

/// Only a change to a team's size, ownership or live state needs to invalidate a work title.
public struct HelperHeadlines: Equatable, Sendable {
    public struct Headline: Equatable, Sendable {
        public let count: Int
        public let isWorking: Bool
    }

    private var byID: [String: Headline] = [:]
    private var byCall: [String: String] = [:]

    public init(teams: [HelperTeam] = []) {
        for team in teams {
            byID[team.id] = Headline(count: team.everyone, isWorking: team.isLive)
            if let call = team.callID { byCall[call] = team.id }
        }
    }

    public func headline(for turn: AssistantTurn) -> Headline? {
        var seen = Set<String>()
        var count = 0
        var working = false
        for step in turn.steps {
            guard case .tool(let tool) = step, tool.name == "delegate_task" else { continue }
            let stored = StoredDelegation(tool: tool)
            guard let id = stored?.delegationID ?? tool.callID.flatMap({ byCall[$0] }),
                  seen.insert(id).inserted else { continue }
            let team = byID[id]
            count += max(team?.count ?? 0, stored?.count ?? 0)
            working = working || team?.isWorking == true
        }
        return seen.isEmpty ? nil : Headline(count: count, isWorking: working)
    }
}

/// Built on demand from the loaded chat. An entry without a tree or log still names its
/// original destination, even when a newer task has exactly the same title.
public struct ChatTaskHistory: Sendable {
    public struct Run: Identifiable, Sendable {
        public let id: String
        public let goals: [String]
        public let count: Int
        public let date: Date?
    }

    public struct Command: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let date: Date?
    }

    public let runs: [Run]
    public let commands: [Command]

    public init(items: [TranscriptItem], teams: [HelperTeam], trees: [String: SpawnTreeEntry], processes: [BackgroundProcess]) {
        var runs: [String: Run] = [:]
        var commands: [String: Command] = [:]
        for item in items {
            switch item {
            case .assistant(let turn):
                for step in turn.steps {
                    guard case .tool(let tool) = step else { continue }
                    if let stored = StoredDelegation(tool: tool) {
                        let id = stored.delegationID
                        runs[id] = Run(id: id, goals: stored.goals, count: stored.count, date: turn.startedAt)
                    } else if let id = tool.startedProcessID {
                        let name = tool.startedProcessName ?? ProcessNaming.name(for: tool.startedCommand ?? "")
                        commands[id] = Command(id: id, name: name, date: turn.startedAt)
                    }
                }
            case .notice(let notice):
                for work in notice.work {
                    guard case .process(let process) = work, !process.isUnlisted, !process.id.isEmpty else { continue }
                    let name = commands[process.id]?.name ?? ProcessNaming.name(for: process.command)
                    commands[process.id] = Command(id: process.id, name: name, date: notice.timestamp)
                }
            default: continue
            }
        }
        for (id, tree) in trees {
            runs[id] = Run(id: id, goals: runs[id]?.goals ?? [], count: tree.count,
                           date: tree.finishedAt ?? tree.startedAt ?? runs[id]?.date)
        }
        for team in teams {
            if team.isLive {
                runs[team.id] = nil
            } else if team.isFinished {
                let goals = team.topLevel.map(\.goal)
                runs[team.id] = Run(id: team.id, goals: team.isPartial ? runs[team.id]?.goals ?? goals : goals,
                                    count: max(team.everyone, runs[team.id]?.count ?? 0),
                                    date: team.finishedAt ?? team.startedAt ?? runs[team.id]?.date)
            }
        }
        for process in processes {
            commands[process.id] = process.isRunning ? nil : Command(id: process.id, name: process.name,
                date: process.finishedAt ?? process.startedAt ?? commands[process.id]?.date)
        }
        self.runs = runs.values.sorted { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
        self.commands = commands.values.sorted { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
    }

    /// A chat may have multiple saves of the same delegation. Prefer the most complete record.
    public static func index(_ entries: [SpawnTreeEntry], sessionID: String) -> [String: SpawnTreeEntry] {
        var result: [String: SpawnTreeEntry] = [:]
        for entry in entries where entry.sessionID == sessionID && !entry.path.isEmpty {
            guard let label = entry.label, !label.isEmpty else { continue }
            if let kept = result[label],
               (kept.count, kept.finishedAt ?? .distantPast) >= (entry.count, entry.finishedAt ?? .distantPast) { continue }
            result[label] = entry
        }
        return result
    }
}
