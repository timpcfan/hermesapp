import Foundation
import HermesKit
import Observation
import SwiftUI

/// A chat's helpers (`docs/helpers.md`): live teams from `subagent.*` events, reconciled with
/// `subagent.list` on open and resume, saved to the spawn-tree archive when they finish, and
/// loaded back from it on demand. Owned by the chat's `ConversationModel`.
@MainActor
@Observable
final class HelperStore {
    /// What the views read; published from `staged` at most every 0.25 s, so ten busy helpers don't
    /// redraw the transcript on every tool.
    private(set) var tracker = HelperTracker()
    @ObservationIgnored private var staged = HelperTracker()
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    /// When this store last heard helper state from Hermes (`subagent.*` or `subagent.list`), for
    /// `LiveWorkRoster.merge` (`docs/inbox.md` §2).
    @ObservationIgnored private var lastEventAt: Date?

    /// Gateway-wide pause switch and limits (`delegation.status`).
    private(set) var delegation: DelegationStatus?
    /// Live transcripts of the helpers whose detail is open (`subagent.tail`).
    private(set) var tails: [String: HelperTail] = [:]
    /// Notes sent to helpers, by helper id, oldest first.
    private(set) var notes: [String: [HelperNote]] = [:]
    /// Saved runs of this chat, by label (the delegation id).
    private(set) var savedTrees: [String: SpawnTreeEntry] = [:]
    private(set) var headlines = HelperHeadlines()
    @ObservationIgnored private var activityChanged = false
    /// "It had already finished" after a Stop that found nothing to stop.
    var message: String?

    /// The transcript still asks for unclaimed IDs. Its rows no longer depend on them.
    @ObservationIgnored private(set) var teamKeys: [TeamKey] = []

    struct TeamKey: Equatable {
        let id: String
        let callID: String?
    }

    // MARK: Navigation

    /// The team on the Team page (iPhone, iPad portrait) or in the inspector (Mac, iPad landscape).
    var shownTeam: String?
    /// The helper open on the Team page or in the inspector.
    var shownHelper: String?
    /// iPhone: a helper opened straight from the chat, without the Team page under it.
    var pushedHelper: String?

    @ObservationIgnored private weak var conversation: ConversationModel?
    @ObservationIgnored private var tailReaders: [UUID: String] = [:]
    @ObservationIgnored private var tailTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var watchID = 0
    @ObservationIgnored private var reconcileGeneration = 0
    @ObservationIgnored private var reconciling = false
    @ObservationIgnored private var reconcileAgain = false
    @ObservationIgnored private var consecutiveReconcileFailures = 0
    @ObservationIgnored private var listUnsupported = false
    private(set) var listedSession: String?
    @ObservationIgnored private var listingSession: String?
    @ObservationIgnored private var listing: Task<Void, Never>?
    @ObservationIgnored private var treeLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var saving: Set<String> = []

    init(conversation: ConversationModel) {
        self.conversation = conversation
    }

    struct HelperNote: Identifiable, Equatable {
        enum State: Equatable {
            /// Accepted; it reads it after its current step.
            case waiting
            /// Its next step came: it has it.
            case read
            /// Rejected, or it finished before reading it.
            case missed
        }

        let id = UUID()
        let text: String
        var state: State
        let sentAt = Date.now
    }

    private var client: HelpersClient? {
        guard let roster = conversation?.gatewayRosterForHelpers, roster.isConnected else { return nil }
        return HelpersClient { method, params in try await roster.request(method, params) }
    }

    private var sessionID: String? { conversation?.runtimeSessionID }
    private var profile: String? { conversation?.chatProfile }

    /// The gateway socket is up: helper calls can go out.
    var isConnected: Bool { conversation?.gatewayRosterForHelpers?.isConnected ?? false }

    // MARK: Reading

    var teams: [HelperTeam] { tracker.orderedTeams }
    var hasLiveHelpers: Bool { tracker.hasLiveHelpers }

    /// Event-fed running helper count and when Hermes last confirmed it, for `LiveWorkRoster.merge`.
    var liveWorkEventState: (count: Int, at: Date)? {
        guard let lastEventAt else { return nil }
        let count = tracker.orderedTeams.reduce(0) { $0 + $1.runningCount }
        return (count, lastEventAt)
    }

    func team(forCall callID: String) -> HelperTeam? { tracker.team(forCall: callID) }
    func team(id: String) -> HelperTeam? { tracker.team(id: id) }
    func team(containing helperID: String) -> HelperTeam? { tracker.team(containing: helperID) }
    func helper(_ id: String) -> Helper? { tracker.helper(id) }

    /// Teams no `delegate_task` in the transcript claims, by call or delegation id (events seen
    /// before the call returned, or a chat opened mid-run): shown with the latest reply.
    func unanchoredTeamIDs(claimed: Set<String>) -> [String] {
        teamKeys.filter { key in !claimed.contains(key.id) && !(key.callID.map(claimed.contains) ?? false) }.map(\.id)
    }

    /// Looking at a past run shouldn't change what ⌥⌘T opens.
    private var latestEventTeamID: String?
    var latestTeamID: String? {
        if let latest = latestEventTeamID ?? conversation?.lastStoredDelegation?.delegationID { return latest }
        guard let listedSession, listedSession == conversation?.sessionID else { return nil }
        return savedTrees.values.max { ($0.finishedAt ?? .distantPast) < ($1.finishedAt ?? .distantPast) }?.label
    }

    /// ⌥⌘T: the Team inspector (or page) for the latest team, or closes it.
    func toggleTeam() {
        if shownTeam != nil {
            shownTeam = nil
            shownHelper = nil
        } else {
            shownTeam = latestTeamID
        }
    }

    // MARK: Events

    func receive(_ event: GatewayEvent) {
        let helperID = event.payload["subagent_id"]?.stringValue
        let previous = helperID.flatMap { staged.helper($0) }
        guard staged.apply(type: event.type, payload: event.payload, sessionID: event.sessionID.isEmpty ? sessionID : event.sessionID) else { return }
        lastEventAt = .now
        if let helperID {
            let current = staged.helper(helperID)
            if previous?.status != current?.status || previous?.taskCount != current?.taskCount
                || previous?.parentID != current?.parentID || previous?.endedUnseen != current?.endedUnseen {
                activityChanged = true
            }
            updateNotes(helperID: helperID, type: event.type)
        }
        schedulePublish()
        if let team = staged.team(containing: helperID ?? ""), team.isFinished { save(team) }
        if staged.hasLiveHelpers { watchHelpers() }
    }

    /// Link a delegation to the work title in its parent turn.
    func delegationEvent(_ event: GatewayEvent) {
        guard let callID = event.payload["tool_id"]?.stringValue else { return }
        activityChanged = true
        if event.type == "tool.start" {
            staged.delegationStarted(callID: callID)
        } else {
            staged.delegationReturned(callID: callID, result: event.payload["result"], sessionID: event.sessionID.isEmpty ? sessionID : event.sessionID)
        }
        schedulePublish()
        if staged.hasLiveHelpers { watchHelpers() }
    }

    private func schedulePublish() {
        guard publishTask == nil else { return }
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.publishTask = nil
            if self.tracker != self.staged {
                let old = self.tracker
                withAnimation(Theme.snappy) { self.tracker = self.staged }
                if self.activityChanged { self.updateActivity(from: old) }
            }
        }
    }

    private func publishNow() {
        publishTask?.cancel()
        publishTask = nil
        if tracker != staged {
            let old = tracker
            tracker = staged
            updateActivity(from: old)
        }
    }

    private func updateActivity(from old: HelperTracker) {
        activityChanged = false
        let teams = tracker.orderedTeams
        let keys = teams.filter { !tracker.archivedTeamIDs.contains($0.id) }.map { TeamKey(id: $0.id, callID: $0.callID) }
        if keys != teamKeys { teamKeys = keys }
        if latestEventTeamID != keys.last?.id { latestEventTeamID = keys.last?.id }
        let titles = HelperHeadlines(teams: teams)
        if titles != headlines { headlines = titles }
        conversation?.helpersChanged(from: old, to: tracker)
    }

    /// Notes are read at the helper's next step; one it hadn't read when it finished is missed.
    /// Hermes also names a note that never landed in the summary ("[steer did not land — …]"), which
    /// catches one taken for read because a tool ran after it was sent.
    private func updateNotes(helperID: String, type: String) {
        guard var list = notes[helperID], list.contains(where: { $0.state != .missed }) else { return }
        switch type {
        case "subagent.tool", "subagent.thinking", "subagent.progress":
            for index in list.indices where list[index].state == .waiting && Date.now.timeIntervalSince(list[index].sentAt) > 0.3 {
                list[index].state = .read
            }
        case "subagent.complete":
            let summary = staged.helper(helperID)?.summary ?? ""
            let landed = !summary.contains("[steer did not land")
            for index in list.indices where list[index].state != .missed {
                let named = !landed && summary.contains(String(list[index].text.prefix(60)))
                if list[index].state == .waiting || named { list[index].state = .missed }
            }
        default:
            return
        }
        notes[helperID] = list
    }

    // MARK: Snapshots

    /// `subagent.list` for the chat's live session: on open, on every resume, and periodically while
    /// any helper is live so a lost `subagent.complete` still converges cleanly.
    func reconcile() async {
        guard !reconciling else {
            reconcileAgain = true
            return
        }
        reconciling = true
        defer { reconciling = false }
        let generation = reconcileGeneration
        repeat {
            reconcileAgain = false
            await reconcileOnce(allowReattach: true)
        } while reconcileAgain && generation == reconcileGeneration
        if generation == reconcileGeneration, staged.hasLiveHelpers { watchHelpers() }
    }

    private func reconcileOnce(allowReattach: Bool) async {
        guard let client, let sessionID else { return }
        let generation = reconcileGeneration
        do {
            let list = try await client.list(sessionID: sessionID, profile: profile)
            guard generation == reconcileGeneration, conversation?.tasksConnected == true, self.sessionID == sessionID,
                  case .array? = list["subagents"] else { return }
            consecutiveReconcileFailures = 0
            listUnsupported = false
            staged.reconcile(list: list, sessionID: sessionID)
            lastEventAt = .now
            publishNow()
            for team in staged.orderedTeams where team.isFinished { save(team) }
        } catch let error as GatewayRPCError where error.isMethodNotFound {
            // An older gateway has no `subagent.list` (-32601).
            listUnsupported = true
        } catch let error as GatewayRPCError where error.isStaleSessionProjection {
            guard generation == reconcileGeneration, sessionID == self.sessionID, !Task.isCancelled else { return }
            // A gone or rotated runtime session: re-attach once and retry against the new runtime
            // id. If the gateway is connected and still reports it gone, settle locally live rows.
            if allowReattach, isConnected, await conversation?.reattachForAncillary() == true {
                await reconcileOnce(allowReattach: false)
                return
            }
            if isConnected, !allowReattach {
                if staged.settleAllLive() {
                    lastEventAt = .now
                    publishNow()
                    for team in staged.orderedTeams where team.isFinished { save(team) }
                }
            } else {
                consecutiveReconcileFailures += 1
            }
        } catch {
            consecutiveReconcileFailures += 1
        }
    }

    /// The chat came on screen: return to the 5 s reconcile pace and look now when helpers are live.
    func screenShown() {
        guard staged.hasLiveHelpers else { return }
        watchTask?.cancel()
        watchTask = nil
        watchHelpers(lookingNow: true)
    }

    /// Cancels periodic helper reconciliation (`ConversationModel.cancelAll`).
    func cancelWatch() {
        watchTask?.cancel()
        watchTask = nil
        reconcileGeneration += 1
        publishTask?.cancel()
        publishTask = nil
        listing?.cancel()
        treeLoads.values.forEach { $0.cancel() }
        pause()
        consecutiveReconcileFailures = 0
        listUnsupported = false
    }

    private func watchHelpers(lookingNow: Bool = false) {
        guard watchTask == nil, !listUnsupported, staged.hasLiveHelpers else { return }
        watchID += 1
        let id = watchID
        watchTask = Task { [weak self] in
            var looksNow = lookingNow
            while !Task.isCancelled {
                if !looksNow {
                    let base: Double = self?.conversation?.isOnScreenForHelpers == true ? 5 : 30
                    let failures = self?.consecutiveReconcileFailures ?? 0
                    let interval = failures > 0 ? min(base * Double(1 << min(failures, 3)), 30) : base
                    try? await Task.sleep(for: .seconds(interval))
                }
                looksNow = false
                guard let self, !Task.isCancelled else { return }
                if Self.isInUse { await self.reconcile() }
                guard !self.listUnsupported, self.staged.hasLiveHelpers else { break }
            }
            if self?.watchID == id { self?.watchTask = nil }
        }
    }

    private static var isInUse: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState != .background
        #else
        true
        #endif
    }

    func loadStatus() async {
        guard let client else { return }
        if let status = try? await client.status() { delegation = status }
    }

    // MARK: Actions

    /// Stops one helper (`subagent.interrupt`); a waiting one is cancelled the same way.
    func stop(_ helper: Helper) {
        guard let client, let sessionID else { return }
        let profile = profile
        Task {
            do {
                let found = try await client.interrupt(sessionID: sessionID, helperID: helper.id, profile: profile)
                if !found {
                    message = String(localized: "It had already finished.")
                    if staged.markEndedUnseen(helperID: helper.id) {
                        lastEventAt = .now
                        publishNow()
                        if let team = staged.team(containing: helper.id), team.isFinished { save(team) }
                    }
                    await reconcile()
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    /// A note for one helper (`subagent.steer`): it reads it after its current step.
    func steer(_ helper: Helper, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var note = HelperNote(text: trimmed, state: .waiting)
        guard let client, let sessionID, helper.status.isLive, helper.acceptingSteer else {
            note.state = .missed
            notes[helper.id, default: []].append(note)
            return
        }
        let profile = profile
        notes[helper.id, default: []].append(note)
        let id = note.id
        Task {
            let result = (try? await client.steer(sessionID: sessionID, helperID: helper.id, text: trimmed, profile: profile)) ?? .rejected
            if result == .rejected {
                staged.steerRejected(helperID: helper.id)
                publishNow()
                setNote(id, of: helper.id, to: .missed)
            }
        }
    }

    private func setNote(_ id: UUID, of helperID: String, to state: HelperNote.State) {
        guard let index = notes[helperID]?.firstIndex(where: { $0.id == id }) else { return }
        notes[helperID]?[index].state = state
    }

    func discardNote(_ note: HelperNote, of helperID: String) {
        notes[helperID]?.removeAll { $0.id == note.id }
    }

    /// "Send to Hermes": the note goes to the parent instead.
    func sendNoteToHermes(_ note: HelperNote, of helperID: String) {
        discardNote(note, of: helperID)
        conversation?.sendMessage(note.text)
    }

    /// "Ask Hermes to Retry": Hermes has no retry call, so the parent is asked.
    func askToRetry(_ helper: Helper, in team: HelperTeam) {
        conversation?.sendMessage(String(localized: "Retry helper \(team.number(of: helper)): \(helper.goal)"))
    }

    /// Stops (or allows again) new helpers on the whole gateway.
    func setPaused(_ paused: Bool) {
        guard let client else { return }
        delegation?.paused = paused
        Task {
            if let value = try? await client.setPaused(paused) { delegation?.paused = value }
            await loadStatus()
        }
    }

    // MARK: Live transcript

    /// Polls `subagent.tail` every 2 s while a helper's detail is on screen.
    func followTail(_ helperID: String?, reader: UUID) {
        guard tailReaders[reader] != helperID else { return }
        let previous = tailReaders[reader]
        tailReaders[reader] = helperID
        if let previous, !tailReaders.values.contains(previous) {
            tailTasks.removeValue(forKey: previous)?.cancel()
        }
        guard let helperID, tailTasks[helperID] == nil, helper(helperID)?.status == .running else { return }
        tailTasks[helperID] = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.helper(helperID)?.status == .running else { break }
                if let client = self?.client, let sessionID = self?.sessionID,
                   let tail = try? await client.tail(sessionID: sessionID, helperID: helperID, profile: self?.profile),
                   let self, !Task.isCancelled, self.sessionID == sessionID {
                    if tail.available || self.tails[helperID] == nil { self.tails[helperID] = tail }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Spawn trees

    /// Saves a finished team (Hermes doesn't); the label is its delegation id, so the turn finds it
    /// again after a restart. Never a team known only from its failures; and one that finished out
    /// of sight only if no record of it exists (another device may have watched it to the end).
    private func save(_ team: HelperTeam) {
        guard team.savedPath == nil, !team.isPartial, !saving.contains(team.id), let client, let key = conversation?.sessionID else { return }
        saving.insert(team.id)
        Task {
            if team.all.contains(where: \.endedUnseen) {
                await listSavedTrees()
                if listedSession != key || savedTrees[team.id] != nil {
                    saving.remove(team.id)
                    return
                }
            }
            if let path = try? await client.save(team, sessionKey: key, label: team.id) {
                staged.markSaved(teamID: team.id, path: path)
                publishNow()
            }
            saving.remove(team.id)
        }
    }

    /// Share the index request between history, restored Team tabs and the save safeguard.
    /// Session rotation invalidates the index and any in-flight lookup.
    func listSavedTrees(refresh: Bool = false) async {
        guard let key = conversation?.sessionID else { return }
        if listedSession == key, !refresh { return }
        if let listing, listingSession == key {
            await listing.value
            return
        }
        guard let client else { return }
        listing?.cancel()
        listingSession = key
        let task = Task { [weak self] in
            guard let entries = try? await client.savedTrees(sessionKey: key),
                  !Task.isCancelled, let self, self.conversation?.sessionID == key else { return }
            self.savedTrees = ChatTaskHistory.index(entries, sessionID: key)
            self.listedSession = key
        }
        listing = task
        await task.value
        if listingSession == key { listing = nil }
    }

    /// Only the selected Team loads its tree. Keep any known failures if the archive is absent.
    func loadTree(delegationID: String) async {
        guard let key = conversation?.sessionID, staged.team(id: delegationID)?.needsArchive ?? true else { return }
        await listSavedTrees()
        guard !Task.isCancelled, key == conversation?.sessionID, listedSession == key,
              let entry = savedTrees[delegationID], let client else { return }
        if let running = treeLoads[entry.path] {
            await running.value
            return
        }
        let task = Task { [weak self] in
            guard let team = try? await client.loadTree(path: entry.path, teamID: delegationID),
                  !Task.isCancelled, let self, self.conversation?.sessionID == key,
                  self.savedTrees[delegationID]?.path == entry.path else { return }
            self.staged.load(tree: team)
            self.publishNow()
        }
        treeLoads[entry.path] = task
        await task.value
        treeLoads[entry.path] = nil
    }

    /// Called when the person leaves the chat.
    func pause() {
        tailTasks.values.forEach { $0.cancel() }
        tailTasks = [:]
        tailReaders = [:]
    }
}

extension EnvironmentValues {
    /// The chat's helpers, for work titles in the transcript.
    @Entry var helperStore: HelperStore?
}

/// Who the composer is writing to while steering a helper ("To helper 1 · it reads this after its
/// current step").
struct HelperSteerTarget: Equatable {
    var helperID: String
    var number: String
}
