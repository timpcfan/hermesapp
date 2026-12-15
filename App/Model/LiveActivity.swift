import Foundation
import HermesKit
import os
#if os(macOS)
import AppKit
#endif

/// What each of a gateway's chats is doing right now (`docs/inbox.md` §2 The activity line): one
/// line per chat, for the rows, the jump pill and the Live Activity.
///
/// Chats the app is attached to (open, or recently opened and still subscribed) say exactly what
/// runs: the tool, the helpers, the words, what Hermes waits for. The others come from
/// `session.active_list` (Bot Mode), polled every 5 s while a list is on screen and after
/// `sessions.changed`. A gateway without Bot Mode has its list polled while it's on screen. A Mac
/// app behind other apps asks every 30 s and not on each change: its list stays on screen all day,
/// and the dashboard it asks is often the busy process on that Mac.
@Observable
final class LiveActivity {
    /// The line per chat key (as `UnreadStore`'s), only for chats with something to say.
    private(set) var lines: [String: ActivityLine] = [:] {
        didSet {
            for (key, slot) in slots where slot.line != lines[key] { slot.line = lines[key] }
            noteInboxActivity()
            #if HERMES_PUSH
            // In front, the badge counts the chats whose row waits on the person (`docs/notifications.md` §2 Badge).
            if Set(lines.filter { $0.value.needsYou }.keys) != Set(oldValue.filter { $0.value.needsYou }.keys) {
                Task { await PushCenter.shared.applyBadge() }
            }
            #endif
        }
    }
    /// One chat's line and live-work counts, observed alone (`line(for:)`, `liveWork(for:)`):
    /// a row follows only its own chat, and each property tracks independently so streaming words
    /// don't dirty unrelated rows or unchanged live-work chips.
    @Observable final class Slot {
        fileprivate(set) var line: ActivityLine?
        fileprivate(set) var liveWork: LiveWorkCounts?
    }
    @ObservationIgnored private var slots: [String: Slot] = [:]
    /// Merged live-work counts per chat key (`subagent.roster` + attached helper/process events),
    /// populated even while a main turn is running (`.thinking`/`.writing`/`.tool`), written into
    /// per-row `Slot.liveWork` only when a row's counts change.
    @ObservationIgnored private var liveWorkByKey: [String: LiveWorkCounts] = [:]
    /// Which chats run and which wait on the person, for the inbox's regions (`docs/inbox.md`
    /// §2a). Unlike `lines` it changes only when a chat starts, stops or starts waiting, never
    /// with each streamed word, so the list isn't rebuilt while a reply streams.
    private(set) var inbox = InboxActivity()
    /// When this launch first saw each running chat run, for a row's duration. A fallback: a chat
    /// the app is attached to has the turn's real start, and a session carries the prompt's time
    /// in `lastActive`. Read beside a row's own line, so it isn't observed itself.
    @ObservationIgnored private var runningSince: [String: Date] = [:]
    /// What each chat was doing at the last change, for the inbox's return times.
    @ObservationIgnored private var phases: [String: InboxReturns.Phase] = [:]
    /// Bots whose reply just landed: their face is happy for 2 s (`docs/bot-faces.md` §9).
    private(set) var justReplied: Set<String> = []

    @ObservationIgnored weak var workspace: BotWorkspace?
    /// Workspace-wide `session.active_list` snapshot bucketed per profile (Hermes 1.0 Session
    /// Authority) or as a single shared bucket (legacy `tui_gateway`).
    @ObservationIgnored private var activeRoster = ActiveSessionsRoster()
    /// Detached internal-source ordinary sessions (`oneshot`, `cron`, `tool`, `kanban`) inferred
    /// from their stored tail rows because they do not register in `session.active_list`.
    @ObservationIgnored private var sessionElsewhere = SessionElsewhereTracker()
    @ObservationIgnored private var sessionElsewhereReads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var sessionElsewhereGeneration = 0
    @ObservationIgnored private var lastSessionElsewherePoll = Date.distantPast
    @ObservationIgnored private let keptTurns = KeptTurns()
    @ObservationIgnored private var lastActivePoll = Date.distantPast
    @ObservationIgnored private var activeBackoff = LiveWorkRoster.Backoff()
    @ObservationIgnored private var skippedActiveProfiles: Set<String> = []
    @ObservationIgnored private var activeUnsupported = false
    @ObservationIgnored private var activeUnsupportedAt: Date?
    @ObservationIgnored private var isPollingActive = false
    @ObservationIgnored private var pendingActivePoll: (force: Bool, notice: SessionsChangedNotice?)?
    @ObservationIgnored private var activeGeneration = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSoonNotice: SessionsChangedNotice?
    /// The last turn stopped (an attached chat's error, or a `failed_turn` row), until opened.
    @ObservationIgnored private var failures: [String: String] = [:]
    @ObservationIgnored private var visibleLists = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    /// Which version of each attached chat's rows its last line was read from (`refresh`).
    @ObservationIgnored private var lastLineVersions: [String: Int] = [:]
    @ObservationIgnored private var lineRefresh: Task<Void, Never>?
    @ObservationIgnored private var pollSoon: Task<Void, Never>?
    @ObservationIgnored private var lastListRefresh = Date.distantPast
    /// App-wide `subagent.roster` snapshot bucketed per profile, merged with attached events.
    @ObservationIgnored private var liveWorkRoster = LiveWorkRoster()
    @ObservationIgnored private var lastRosterPoll = Date.distantPast
    @ObservationIgnored private var rosterBackoff = LiveWorkRoster.Backoff()
    @ObservationIgnored private var skippedRosterProfiles: Set<String> = []
    @ObservationIgnored private var rosterUnsupported = false
    @ObservationIgnored private var rosterUnsupportedAt: Date?
    @ObservationIgnored private var isPollingRoster = false
    @ObservationIgnored private var pendingForcedRosterPoll = false
    @ObservationIgnored private var rosterGeneration = 0
    @ObservationIgnored private var rosterTask: Task<Void, Never>?
    @ObservationIgnored private static let liveWorkLog = Logger(subsystem: "co.caffeinatedcode.hermes", category: "live-work")
    @ObservationIgnored private static let activeLog = Logger(subsystem: "co.caffeinatedcode.hermes", category: "active-sessions")
    #if DEBUG
    /// Lightweight debug-only counters for diagnosing `subagent.roster` delivery without affecting
    /// Release builds or observation graphs.
    struct RosterDiagnostics: Equatable {
        var pollAttempts = 0
        var successCount = 0
        var transientFailureCount = 0
        var profileNotFoundCount = 0
        var unsupportedCount = 0
        var skippedByGuardCount = 0
        var lastPollAt: Date?
        var lastProfiles: [String] = []
        var lastLiveSessionCount = 0
        var lastError: String?

        var summary: String {
            "polls=\(pollAttempts) ok=\(successCount) fail=\(transientFailureCount) missing=\(profileNotFoundCount) unsupported=\(unsupportedCount) skipped=\(skippedByGuardCount) live=\(lastLiveSessionCount) profiles=\(lastProfiles.joined(separator: ",")) err=\(lastError ?? "none")"
        }
    }
    @ObservationIgnored private(set) var rosterDiagnostics = RosterDiagnostics()
    #endif
    #if os(macOS)
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    #endif

    init() {
        #if os(macOS)
        // Back in front: the lines as they are now, not at the next 30 s look.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appBecameActive()
            }
        }
        #endif
    }

    /// `lines` changed: the inbox's sets and its return times follow, only if a chat's phase did.
    private func noteInboxActivity() {
        var next: [String: InboxReturns.Phase] = [:]
        for (key, line) in lines {
            next[key] = if case .failed = line { .failed } else if line.needsYou { .needsYou } else { .working }
        }
        guard next != phases else { return }
        phases = next
        let activity = InboxActivity(
            live: Set(next.filter { $0.value != .failed }.keys),
            needsYou: Set(next.filter { $0.value == .needsYou }.keys)
        )
        if activity != inbox {
            let now = Date()
            runningSince = runningSince.filter { activity.live.contains($0.key) }
            for key in activity.live where runningSince[key] == nil { runningSince[key] = now }
            inbox = activity
        }
        workspace?.noteActivity(next)
    }

    /// When this launch first saw `key` running, while it still runs.
    func runningStart(for key: String) -> Date? { runningSince[key] }

    // MARK: Reading

    private func slot(for key: String) -> Slot {
        if let slot = slots[key] { return slot }
        let slot = Slot()
        slot.line = lines[key]
        slot.liveWork = liveWorkByKey[key]
        slots[key] = slot
        return slot
    }

    func line(for key: String) -> ActivityLine? {
        slot(for: key).line
    }

    /// Merged running helpers and background processes for one chat key, isolated to that row's
    /// `Slot` so reading it never observes other rows or streaming text changes. Non-nil even while
    /// a main turn runs (`.thinking`/`.writing`/`.tool`).
    func liveWork(for key: String) -> LiveWorkCounts? {
        slot(for: key).liveWork
    }

    // MARK: Lists on screen

    /// A chat list came on screen: poll while it's there.
    func listAppeared() {
        visibleLists += 1
        if pollTask == nil {
            startPolling()
        } else {
            if workspace?.roster?.isConnected == true {
                triggerActivePoll(force: true)
            }
            triggerSessionElsewherePoll(force: true)
        }
    }

    func listDisappeared() {
        visibleLists = max(0, visibleLists - 1)
        guard visibleLists == 0 else { return }
        pollTask?.cancel()
        pollTask = nil
    }

    /// Now, then every 5 s (30 s while the Mac app is in the back).
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                let interval: Double = AppPresence.isInBack ? 30 : 5
                try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(interval * 0.2))
            }
        }
    }

    /// `sessions.changed`: a turn started or ended somewhere. Coalesces bursts into one short
    /// follow-up poll scoped to the profiles Hermes named (all profiles on legacy `{}` payloads).
    func sessionsChanged(_ notice: SessionsChangedNotice = SessionsChangedNotice(fullRefresh: true)) {
        guard !AppPresence.isInBack else { return }
        if var pending = pendingSoonNotice {
            pending.merge(notice)
            pendingSoonNotice = pending
        } else {
            pendingSoonNotice = notice
        }
        guard pollSoon == nil else { return }
        pollSoon = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.2))
            guard let self, !Task.isCancelled else { return }
            self.pollSoon = nil
            let merged = self.pendingSoonNotice ?? SessionsChangedNotice(fullRefresh: true)
            self.pendingSoonNotice = nil
            await self.poll(forceRoster: true, notice: merged)
        }
    }

    /// Bot Mode socket opened or reconnected: keep cached buckets (marked unverified) so rows do
    /// not flash back to Done/ended or falsely trigger `unread.update()`, then immediately read
    /// `session.active_list` and `subagent.roster` so fresh snapshots replace them right away.
    func rosterConnected() {
        rosterGeneration &+= 1
        rosterTask?.cancel()
        rosterTask = nil
        isPollingRoster = false
        pendingForcedRosterPoll = false
        rosterUnsupported = false
        rosterUnsupportedAt = nil
        rosterBackoff.reset()
        skippedRosterProfiles.removeAll()
        lastRosterPoll = .distantPast
        liveWorkRoster.markAllUnverified()

        activeGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        isPollingActive = false
        pendingActivePoll = nil
        activeUnsupported = false
        activeUnsupportedAt = nil
        activeBackoff.reset()
        skippedActiveProfiles.removeAll()
        lastActivePoll = .distantPast
        activeRoster.markAllUnverified()

        sessionElsewhereGeneration &+= 1
        for task in sessionElsewhereReads.values { task.cancel() }
        sessionElsewhereReads.removeAll()
        lastSessionElsewherePoll = .distantPast

        triggerActivePoll(force: true)
        triggerRosterPoll()
        triggerSessionElsewherePoll(force: true)
    }

    /// Bot Mode socket closed: stop any in-flight read and mark cached buckets unverified without
    /// clearing them, so a brief socket drop never flashes running rows back to Done/ended.
    func rosterDisconnected() {
        rosterGeneration &+= 1
        rosterTask?.cancel()
        rosterTask = nil
        isPollingRoster = false
        pendingForcedRosterPoll = false
        rosterUnsupported = false
        rosterUnsupportedAt = nil
        rosterBackoff.reset()
        skippedRosterProfiles.removeAll()
        lastRosterPoll = .distantPast
        liveWorkRoster.markAllUnverified()

        activeGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        isPollingActive = false
        pendingActivePoll = nil
        activeUnsupported = false
        activeUnsupportedAt = nil
        activeBackoff.reset()
        skippedActiveProfiles.removeAll()
        lastActivePoll = .distantPast
        activeRoster.markAllUnverified()

        sessionElsewhereGeneration &+= 1
        for task in sessionElsewhereReads.values { task.cancel() }
        sessionElsewhereReads.removeAll()
        lastSessionElsewherePoll = .distantPast
    }

    /// App returned to the foreground: self-heal transient backoff / skipped profiles and refresh
    /// active sessions and `subagent.roster` now.
    func appBecameActive() {
        rosterBackoff.reset()
        skippedRosterProfiles.removeAll()
        if rosterUnsupported,
           let at = rosterUnsupportedAt,
           Date.now.timeIntervalSince(at) >= 60 {
            rosterUnsupported = false
            rosterUnsupportedAt = nil
        }
        lastRosterPoll = .distantPast

        activeBackoff.reset()
        skippedActiveProfiles.removeAll()
        if activeUnsupported,
           let at = activeUnsupportedAt,
           Date.now.timeIntervalSince(at) >= 60 {
            activeUnsupported = false
            activeUnsupportedAt = nil
        }
        lastActivePoll = .distantPast
        lastSessionElsewherePoll = .distantPast

        if pollTask != nil {
            startPolling()
        } else {
            if workspace?.roster?.isConnected == true {
                triggerActivePoll(force: true)
                triggerRosterPoll()
            }
            triggerSessionElsewherePoll(force: true)
        }
    }

    /// The chat list changed: re-resolve cached active sessions and live-work counts against newly
    /// loaded rows (e.g. compressed lineages on cold launch) and poll any newly discovered profile.
    func sessionsListUpdated() {
        if activeRoster.hasActiveSessions || liveWorkRoster.hasLiveWork || !liveWorkByKey.isEmpty || sessionElsewhere.hasActive {
            refresh()
        }
        triggerSessionElsewherePoll(force: false)
        guard let workspace, workspace.roster?.isConnected == true else { return }
        let home = homeProfile(in: workspace)
        if !isActiveUnsupportedNow() {
            let profiles = activeProfiles(in: workspace, home: home)
            if profiles.contains(where: { activeRoster.needsRefresh(for: $0) && !skippedActiveProfiles.contains($0) }) {
                triggerActivePoll(force: true)
            }
        }
        if !isRosterUnsupportedNow() {
            let profiles = rosterProfiles(in: workspace, home: home)
            if profiles.contains(where: { liveWorkRoster.needsRefresh(for: $0) && !skippedRosterProfiles.contains($0) }) {
                triggerRosterPoll()
            }
        }
    }

    /// The Bot roster's profile list changed: re-resolve Bot canonical keys and immediately poll
    /// any profile that wasn't known at connect time.
    func profilesListUpdated() {
        if activeRoster.hasActiveSessions || liveWorkRoster.hasLiveWork {
            refresh()
        }
        guard let workspace, workspace.roster?.isConnected == true else { return }
        let home = homeProfile(in: workspace)
        if !isActiveUnsupportedNow() {
            let profiles = activeProfiles(in: workspace, home: home)
            if profiles.contains(where: { activeRoster.needsRefresh(for: $0) && !skippedActiveProfiles.contains($0) }) {
                triggerActivePoll(force: true)
            }
        }
        if !isRosterUnsupportedNow() {
            let profiles = rosterProfiles(in: workspace, home: home)
            if profiles.contains(where: { liveWorkRoster.needsRefresh(for: $0) && !skippedRosterProfiles.contains($0) }) {
                triggerRosterPoll()
            }
        }
    }

    /// The user switched profiles in the rail/strip: if that profile hasn't been polled yet (or is
    /// unverified after a reconnect), fetch its active sessions immediately.
    func selectedProfileChanged() {
        guard let workspace, workspace.roster?.isConnected == true, !isActiveUnsupportedNow() else { return }
        let selected = LiveWorkRoster.normalizedProfile(workspace.selectedProfile) ?? homeProfile(in: workspace)
        if activeRoster.needsRefresh(for: selected), !skippedActiveProfiles.contains(selected) {
            triggerActivePoll(force: true)
        }
    }

    /// An attached conversation's helper store published a change (e.g. background helpers started
    /// or finished after the main turn ended).
    func helpersChanged() {
        refresh()
    }

    private func triggerActivePoll(force: Bool, notice: SessionsChangedNotice? = nil) {
        guard workspace?.roster?.isConnected == true, !isActiveUnsupportedNow() else { return }
        if isPollingActive {
            enqueuePendingActivePoll(force: force, notice: notice)
            return
        }
        activeTask = Task { [weak self] in
            await self?.pollActiveSessions(force: force, notice: notice)
        }
    }

    private func enqueuePendingActivePoll(force: Bool, notice: SessionsChangedNotice?) {
        if var existing = pendingActivePoll {
            existing.force = existing.force || force
            switch (existing.notice, notice) {
            case (nil, _), (_, nil):
                existing.notice = nil
            case (var a?, let b?):
                a.merge(b)
                existing.notice = a
            }
            pendingActivePoll = existing
        } else {
            pendingActivePoll = (force, notice)
        }
    }

    private func isActiveUnsupportedNow(at now: Date = .now) -> Bool {
        guard activeUnsupported else { return false }
        if let at = activeUnsupportedAt, now.timeIntervalSince(at) >= 600 {
            activeUnsupported = false
            activeUnsupportedAt = nil
            return false
        }
        return true
    }

    private func triggerRosterPoll() {
        guard workspace?.roster?.isConnected == true, !isRosterUnsupportedNow() else { return }
        // Never cancel an in-flight valid poll (which previously raced with `isPollingRoster` and
        // dropped both the cancelled poll and the replacement). Coalesce into one immediate follow-up.
        if isPollingRoster {
            pendingForcedRosterPoll = true
            return
        }
        rosterTask = Task { [weak self] in
            await self?.pollRosterIfNeeded(force: true)
        }
    }

    private func isRosterUnsupportedNow(at now: Date = .now) -> Bool {
        guard rosterUnsupported else { return false }
        // Self-heal after 10 minutes in case a gateway upgraded in place over a long-lived session.
        if let at = rosterUnsupportedAt, now.timeIntervalSince(at) >= 600 {
            rosterUnsupported = false
            rosterUnsupportedAt = nil
            return false
        }
        return true
    }

    func tearDown() {
        pollTask?.cancel()
        tickTask?.cancel()
        pollSoon?.cancel()
        lineRefresh?.cancel()
        rosterTask?.cancel()
        activeTask?.cancel()
        for task in sessionElsewhereReads.values { task.cancel() }
        pollTask = nil
        tickTask = nil
        pollSoon = nil
        pendingSoonNotice = nil
        lineRefresh = nil
        rosterTask = nil
        activeTask = nil
        sessionElsewhereReads.removeAll()
        sessionElsewhere.clearAll()
        rosterGeneration &+= 1
        activeGeneration &+= 1
        sessionElsewhereGeneration &+= 1
        lastSessionElsewherePoll = .distantPast
        isPollingRoster = false
        pendingForcedRosterPoll = false
        isPollingActive = false
        pendingActivePoll = nil
        #if os(macOS)
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
        #endif
    }

    private func poll(forceRoster: Bool = false, notice: SessionsChangedNotice? = nil) async {
        guard let workspace else { return }
        if workspace.roster?.isConnected == true {
            // Run `subagent.roster` and `session.active_list` concurrently so neither starves the other.
            let rosterPoll = Task { [weak self] in
                await self?.pollRosterIfNeeded(force: forceRoster)
            }
            await pollActiveSessions(force: forceRoster, notice: notice)
            await rosterPoll.value
            triggerSessionElsewherePoll(force: forceRoster)
        } else {
            if visibleLists > 0, Date.now.timeIntervalSince(lastListRefresh) >= 15 {
                // No change events without Bot Mode: the list itself, now and then.
                lastListRefresh = .now
                await workspace.refreshSessions()
            }
            triggerSessionElsewherePoll(force: forceRoster)
        }
    }

    /// Inspects recent detached internal-source ordinary sessions (`oneshot`, `cron`, `tool`,
    /// `kanban`) whose turns are not listed by `session.active_list`. Reads only bounded candidates'
    /// 12-row tails, tip-deduplicating idle candidates and re-checking active ones on the 5 s poll
    /// cadence (30 s when Mac is in the back) without creating `ConversationModel`s.
    private func triggerSessionElsewherePoll(force: Bool) {
        guard let workspace else { return }
        let now = Date.now
        let covered = sessionElsewhereCoveredKeys(in: workspace)
        if sessionElsewhere.prune(keeping: workspace.allSessions, coveredKeys: covered, now: now) {
            refresh()
        }
        let candidates = SessionElsewhereTracker.candidates(from: workspace.allSessions, now: now)
        guard !candidates.isEmpty else { return }

        let interval: TimeInterval = AppPresence.isInBack ? 30 : 5
        let allowActiveRecheck = force || now.timeIntervalSince(lastSessionElsewherePoll) >= interval - 0.5
        let defaultProfile = workspace.backendProfile ?? homeProfile(in: workspace)
        let generation = sessionElsewhereGeneration
        let gatewayID = workspace.bot.id.uuidString
        var kickedActiveRecheck = false

        for candidate in candidates {
            let key = candidate.stableID
            guard sessionElsewhere.needsRead(for: candidate, coveredKeys: covered) else { continue }
            guard sessionElsewhereReads[key] == nil else { continue }
            let isActiveRecheck = sessionElsewhere.active[key] != nil
            if isActiveRecheck && !allowActiveRecheck { continue }
            guard workspace.canFetchSessionTranscript(for: candidate) else { continue }
            if isActiveRecheck { kickedActiveRecheck = true }

            let sentAt = Date.now
            let keptKey = "\(gatewayID)-\(key)"
            sessionElsewhereReads[key] = Task { [weak self, weak workspace] in
                guard let workspace else { return }
                do {
                    let transcript = try await workspace.fetchSessionTranscript(
                        for: candidate,
                        profile: defaultProfile,
                        limit: SessionElsewhereTracker.tailLimit
                    )
                    guard let self, !Task.isCancelled, generation == self.sessionElsewhereGeneration else { return }
                    self.sessionElsewhereReads[key] = nil
                    let settledAt = self.keptTurns.turn(for: keptKey).stoppedAt
                    let changed = self.sessionElsewhere.recordRead(
                        for: candidate,
                        messages: transcript.messages,
                        sentAt: sentAt,
                        now: .now,
                        settledAt: settledAt
                    )
                    if changed { self.refresh() }
                } catch is CancellationError {
                    if let self, generation == self.sessionElsewhereGeneration {
                        self.sessionElsewhereReads[key] = nil
                    }
                } catch {
                    guard let self, !Task.isCancelled, generation == self.sessionElsewhereGeneration else { return }
                    self.sessionElsewhereReads[key] = nil
                    let (domain, code) = GatewaySocket.failureLogFields(error)
                    Self.activeLog.debug("detached session tail read failed: \(domain, privacy: .public) \(code)")
                    if self.sessionElsewhere.recordFailure(for: key) {
                        self.refresh()
                    }
                }
            }
        }
        if kickedActiveRecheck {
            lastSessionElsewherePoll = now
        }
    }

    private func sessionElsewhereCoveredKeys(in workspace: BotWorkspace) -> Set<String> {
        let home = homeProfile(in: workspace)
        let bots = (workspace.roster?.profiles ?? []).map {
            ActiveSessionsRoster.BotIdentity(
                name: $0.name,
                canonicalID: $0.canonicalSession?.id,
                resolvedID: $0.canonicalSession?.resolvedID
            )
        }
        var covered = Set(
            activeRoster.resolveLines(homeProfile: home, sessions: workspace.allSessions, bots: bots).keys
        )
        for (key, conversation) in workspace.attachedConversations where conversation.isWorking {
            covered.insert(key)
        }
        return covered
    }

    /// Reads `session.active_list` across all known profiles on Hermes 1.0 Session Authority (or
    /// once process-wide on legacy `tui_gateway`). Runs on connect, foreground, `sessions.changed`,
    /// new profile discovery, and every 5 s while visible (30 s while Mac is in the back).
    private func pollActiveSessions(force: Bool, notice: SessionsChangedNotice?) async {
        guard let workspace, let roster = workspace.roster, roster.isConnected else { return }
        let now = Date.now
        guard !isActiveUnsupportedNow(at: now) else { return }
        if isPollingActive {
            enqueuePendingActivePoll(force: force, notice: notice)
            return
        }
        guard activeBackoff.isAllowed(at: now) else { return }

        isPollingActive = true
        let generation = activeGeneration
        defer {
            isPollingActive = false
            if let pending = pendingActivePoll {
                pendingActivePoll = nil
                if !Task.isCancelled, generation == activeGeneration, workspace.roster?.isConnected == true {
                    triggerActivePoll(force: pending.force, notice: pending.notice)
                }
            }
        }

        let authority = (try? await roster.sessionAuthority()) == true
        guard !Task.isCancelled, generation == activeGeneration, workspace.roster?.isConnected == true else { return }

        let interval: TimeInterval = AppPresence.isInBack ? 30 : 5
        var nextRoster = activeRoster
        var anySuccess = false
        var hitTransientFailure = false

        if authority {
            let home = homeProfile(in: workspace)
            let known = activeProfiles(in: workspace, home: home)
            let targets: [String]
            if let notice {
                targets = ActiveSessionsRoster.affectedProfiles(
                    notice: notice,
                    knownProfiles: known,
                    skippedProfiles: skippedActiveProfiles
                )
            } else {
                targets = known.filter { !skippedActiveProfiles.contains($0) }
            }
            guard !targets.isEmpty else { return }
            let hasMissing = targets.contains { activeRoster.needsRefresh(for: $0) }
            guard force || hasMissing || now.timeIntervalSince(lastActivePoll) >= interval - 0.5 else { return }
            lastActivePoll = now

            for profile in targets {
                guard !Task.isCancelled, generation == activeGeneration, workspace.roster?.isConnected == true else { return }
                let param = ActiveSessionsRoster.requestProfileParam(
                    for: profile,
                    homeProfile: home,
                    configuredProfileName: workspace.bot.profileName
                )
                let client = ProjectsClient(profile: param) { method, params in
                    try await roster.request(method, params, timeout: .seconds(15))
                }
                let sentAt = Date.now
                do {
                    let rows = try await client.activeSessions()
                    guard !Task.isCancelled, generation == activeGeneration else { return }
                    skippedActiveProfiles.remove(profile)
                    nextRoster.set(profile: profile, at: sentAt, sessions: rows)
                    anySuccess = true
                } catch let error as GatewayRPCError where error.isMethodNotFound {
                    guard generation == activeGeneration else { return }
                    activeUnsupported = true
                    activeUnsupportedAt = .now
                    if !activeRoster.buckets.isEmpty {
                        activeRoster.clearAll()
                        refresh()
                    }
                    return
                } catch let error as GatewayRPCError where error.isProfileUnavailable {
                    // 4064 or 4001 profile_mismatch: authoritative refusal for this profile only.
                    skippedActiveProfiles.insert(profile)
                    nextRoster.clear(profile: profile)
                    continue
                } catch {
                    guard generation == activeGeneration else { return }
                    hitTransientFailure = true
                    let (domain, code) = GatewaySocket.failureLogFields(error)
                    Self.activeLog.debug("session.active_list transient error: \(domain, privacy: .public) \(code)")
                    continue
                }
            }
            if !known.isEmpty {
                let kept = Set(known)
                skippedActiveProfiles.formIntersection(kept)
                nextRoster.prune(keeping: kept)
            }
        } else {
            guard force || activeRoster.needsSharedRefresh() || now.timeIntervalSince(lastActivePoll) >= interval - 0.5 else { return }
            lastActivePoll = now
            let client = ProjectsClient(profile: workspace.bot.profileName) { method, params in
                try await roster.request(method, params, timeout: .seconds(15))
            }
            let sentAt = Date.now
            do {
                let rows = try await client.activeSessions()
                guard !Task.isCancelled, generation == activeGeneration else { return }
                nextRoster.setShared(at: sentAt, sessions: rows)
                anySuccess = true
            } catch let error as GatewayRPCError where error.isMethodNotFound {
                guard generation == activeGeneration else { return }
                activeUnsupported = true
                activeUnsupportedAt = .now
                if !activeRoster.buckets.isEmpty {
                    activeRoster.clearAll()
                    refresh()
                }
                return
            } catch {
                guard generation == activeGeneration else { return }
                hitTransientFailure = true
                let (domain, code) = GatewaySocket.failureLogFields(error)
                Self.activeLog.debug("session.active_list transient error: \(domain, privacy: .public) \(code)")
            }
        }

        guard !Task.isCancelled, generation == activeGeneration else { return }
        if anySuccess {
            if !hitTransientFailure { activeBackoff.recordSuccess() }
        } else if hitTransientFailure {
            activeBackoff.recordFailure(at: .now)
        }
        if nextRoster != activeRoster {
            activeRoster = nextRoster
            refresh()
        }
    }

    /// Reads `subagent.roster` once per profile present in the chat list over the shared Bot Mode
    /// socket: every 10 s while visible, 30 s while Mac is in the background, or immediately on
    /// connect / foreground / `sessions.changed` / a new profile appearing. Zero requests without
    /// a connected Bot Mode socket.
    private func pollRosterIfNeeded(force: Bool) async {
        guard let workspace, let roster = workspace.roster, roster.isConnected else {
            #if DEBUG
            rosterDiagnostics.skippedByGuardCount += 1
            #endif
            return
        }
        let now = Date.now
        guard !isRosterUnsupportedNow(at: now) else {
            #if DEBUG
            rosterDiagnostics.skippedByGuardCount += 1
            #endif
            return
        }
        if isPollingRoster {
            if force { pendingForcedRosterPoll = true }
            return
        }
        guard rosterBackoff.isAllowed(at: now) else {
            #if DEBUG
            rosterDiagnostics.skippedByGuardCount += 1
            #endif
            return
        }
        let home = homeProfile(in: workspace)
        let profiles = rosterProfiles(in: workspace, home: home)
        guard !profiles.isEmpty else {
            #if DEBUG
            rosterDiagnostics.skippedByGuardCount += 1
            #endif
            return
        }
        let interval: TimeInterval = AppPresence.isInBack ? 30 : 10
        let hasMissing = profiles.contains { liveWorkRoster.needsRefresh(for: $0) && !skippedRosterProfiles.contains($0) }
        guard force || hasMissing || now.timeIntervalSince(lastRosterPoll) >= interval - 0.5 else { return }

        isPollingRoster = true
        let generation = rosterGeneration
        defer {
            isPollingRoster = false
            if pendingForcedRosterPoll {
                pendingForcedRosterPoll = false
                if !Task.isCancelled, generation == rosterGeneration, workspace.roster?.isConnected == true {
                    triggerRosterPoll()
                }
            }
        }
        lastRosterPoll = now
        #if DEBUG
        rosterDiagnostics.pollAttempts += 1
        rosterDiagnostics.lastPollAt = now
        rosterDiagnostics.lastProfiles = profiles
        #endif
        let client = HelpersClient { method, params in
            try await roster.request(method, params, timeout: .seconds(10))
        }
        var nextRoster = liveWorkRoster
        var anySuccess = false
        var hitTransientFailure = false

        for profile in profiles {
            guard !Task.isCancelled, generation == rosterGeneration, workspace.roster?.isConnected == true else { return }
            let sentAt = Date.now
            do {
                let counts = try await client.roster(profile: profile)
                guard !Task.isCancelled, generation == rosterGeneration else { return }
                skippedRosterProfiles.remove(profile)
                nextRoster.set(profile: profile, at: sentAt, sessions: counts)
                anySuccess = true
            } catch let error as GatewayRPCError where error.isMethodNotFound {
                guard generation == rosterGeneration else { return }
                rosterUnsupported = true
                rosterUnsupportedAt = .now
                #if DEBUG
                rosterDiagnostics.unsupportedCount += 1
                rosterDiagnostics.lastError = "rpc:\(error.code)"
                Self.liveWorkLog.debug("subagent.roster unsupported (-32601); \(self.rosterDiagnostics.summary, privacy: .private)")
                #endif
                if !liveWorkRoster.buckets.isEmpty {
                    liveWorkRoster.clearAll()
                    refresh()
                }
                return
            } catch let error as GatewayRPCError where error.isProfileNotFound {
                // 4064: authoritative unknown-profile answer — skip and clear only this profile.
                skippedRosterProfiles.insert(profile)
                nextRoster.clear(profile: profile)
                #if DEBUG
                rosterDiagnostics.profileNotFoundCount += 1
                rosterDiagnostics.lastError = "profile_not_found:\(profile)"
                #endif
                continue
            } catch {
                // Transient error on one profile: keep its last bucket and keep polling other
                // healthy profiles instead of aborting the entire sweep.
                guard generation == rosterGeneration else { return }
                hitTransientFailure = true
                let nsError = error as NSError
                Self.liveWorkLog.debug("subagent.roster transient error: \(nsError.domain, privacy: .public) \(nsError.code)")
                #if DEBUG
                rosterDiagnostics.transientFailureCount += 1
                rosterDiagnostics.lastError = "\(nsError.domain):\(nsError.code)"
                #endif
                continue
            }
        }

        guard !Task.isCancelled, generation == rosterGeneration else { return }
        if anySuccess {
            if !hitTransientFailure {
                rosterBackoff.recordSuccess()
            }
            #if DEBUG
            rosterDiagnostics.successCount += 1
            if !hitTransientFailure { rosterDiagnostics.lastError = nil }
            #endif
        } else if hitTransientFailure {
            rosterBackoff.recordFailure(at: .now)
        }
        let kept = Set(profiles)
        skippedRosterProfiles.formIntersection(kept)
        nextRoster.prune(keeping: kept)
        #if DEBUG
        rosterDiagnostics.lastLiveSessionCount = nextRoster.buckets.values.reduce(0) { $0 + $1.sessions.count }
        #endif
        if nextRoster != liveWorkRoster {
            liveWorkRoster = nextRoster
            refresh()
            reconcileStaleAttachedWork(in: workspace)
        }
    }

    /// When a fresh `subagent.roster` read reports fewer running processes or helpers than an
    /// attached chat's older local state, ask that chat to reconcile its Terminal / Team snapshot
    /// immediately instead of waiting out a missed event or off-screen interval.
    private func reconcileStaleAttachedWork(in workspace: BotWorkspace) {
        let home = homeProfile(in: workspace)
        let sessionsByKey = workspace.sessionsByKey
        for (key, conversation) in workspace.attachedConversations {
            let snapshot: LiveWorkRoster.Snapshot?
            if key.hasPrefix("bot:"), let roster = workspace.roster {
                let botName = String(key.dropFirst(4))
                let canonical = roster.bot(named: botName)?.canonicalSession
                let ids = [canonical?.id, canonical?.resolvedID].compactMap { $0 }
                snapshot = ids.isEmpty ? nil : liveWorkRoster.read(storedIDs: ids, profile: botName)
            } else {
                snapshot = liveWorkRoster.read(forKey: key, sessionsByKey: sessionsByKey, homeProfile: home)
            }
            guard let snapshot else { continue }
            let localProcesses = conversation.runningProcessCount
            let processState = conversation.liveWorkProcessEventState
            if localProcesses > snapshot.counts.processes, processState == nil || snapshot.at > processState!.at {
                Task { await conversation.refreshProcesses() }
            }
            if let helperStore = conversation.helpersIfLoaded, helperStore.hasLiveHelpers {
                let helperState = helperStore.liveWorkEventState
                let localHelpers = helperStore.teams.reduce(0) { $0 + $1.runningCount + $1.waitingCount }
                if localHelpers > snapshot.counts.subagents, helperState == nil || snapshot.at > helperState!.at {
                    Task { await helperStore.reconcile() }
                }
            }
        }
    }

    private func homeProfile(in workspace: BotWorkspace) -> String {
        LiveWorkRoster.resolveHomeProfile(
            configured: workspace.bot.profileName,
            firstHomeSessionProfile: workspace.allSessions.first(where: { LiveWorkRoster.normalizedProfile($0.keyProfile) == nil })?.profile,
            defaultRosterProfile: workspace.roster?.profiles.first(where: \.isDefault)?.name
        )
    }

    private func activeProfiles(in workspace: BotWorkspace, home: String) -> [String] {
        var sessions = workspace.allSessions
        if let settled = workspace.settled {
            sessions.append(contentsOf: settled.rows)
            if let revealed = settled.revealed { sessions.append(revealed) }
        }
        if let snoozed = workspace.snoozed {
            sessions.append(contentsOf: snoozed.rows.values)
            if let revealed = snoozed.revealed { sessions.append(revealed) }
        }
        let listed = (workspace.roster?.profiles ?? []).map(\.name)
        return ActiveSessionsRoster.targetProfiles(
            selectedProfile: workspace.selectedProfile,
            homeProfile: home,
            listedProfiles: listed,
            sessions: sessions
        )
    }

    private func rosterProfiles(in workspace: BotWorkspace, home: String) -> [String] {
        var extra = Set<String>()
        var includesHome = workspace.allSessions.isEmpty

        func inspect(_ session: HermesSession) {
            if let keyProfile = LiveWorkRoster.normalizedProfile(session.keyProfile) {
                if keyProfile == home {
                    includesHome = true
                } else {
                    extra.insert(keyProfile)
                }
            } else {
                includesHome = true
            }
        }

        for session in workspace.allSessions { inspect(session) }
        if let settled = workspace.settled {
            for session in settled.rows { inspect(session) }
            if let revealed = settled.revealed { inspect(revealed) }
        }
        if let snoozed = workspace.snoozed {
            for session in snoozed.rows.values { inspect(session) }
            if let revealed = snoozed.revealed { inspect(revealed) }
        }
        if let selected = LiveWorkRoster.normalizedProfile(workspace.selectedProfile) {
            if selected == home {
                includesHome = true
            } else {
                extra.insert(selected)
            }
        }
        for profile in workspace.roster?.profiles ?? [] {
            if let name = LiveWorkRoster.normalizedProfile(profile.name) {
                if name == home {
                    includesHome = true
                } else {
                    extra.insert(name)
                }
            }
        }

        var targets: [String] = includesHome ? [home] : []
        targets.append(contentsOf: extra.sorted())
        return targets
    }

    // MARK: Attached chats

    /// An attached chat started, changed or finished a turn: follow it at most 4 times a second
    /// while it works (`docs/inbox.md` §3).
    func conversationChanged() {
        refresh()
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                let busy = self.refresh()
                if !busy {
                    self.tickTask = nil
                    return
                }
            }
        }
    }

    /// An idle attached chat's last line moved: a reply stored, a message sent, a turn that ended.
    /// Once for everything that moved in the same pass (a reload sets the rows and the turn).
    func lastLineMoved() {
        guard lineRefresh == nil else { return }
        lineRefresh = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.lineRefresh = nil
            self.refresh()
        }
    }

    /// The roster found a Bot answering another Bot where no events reach the app, or that turn
    /// ended (`BotRoster.runningElsewhere`).
    func elsewhereChanged() {
        refresh()
    }

    /// A Bot's turn settled (`BotRoster.chatSettledTurn`, `settleOwnTurn`): the line the last
    /// `session.active_list` gave its Bot Chat goes now, not at the next poll (30 s with the Mac app in
    /// the back). A poll that still lists it running brings it back.
    func botTurnSettled(_ name: String) {
        guard let canonical = workspace?.roster?.bot(named: name)?.canonicalSession else { return }
        let ids = Set([canonical.id, canonical.resolvedID].compactMap { $0 })
        if activeRoster.clearSessions(matching: ids, profile: name) {
            refresh()
        }
    }

    /// A reply landed in a Bot Chat: its face is happy for 2 s.
    func botReplied(_ name: String) {
        justReplied.insert(name)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.justReplied.remove(name)
        }
    }

    /// The last turn of a chat counted in the list (`UnreadStore`): a `failed_turn` row, its text in
    /// `failed`, says it stopped.
    func lastTurn(of key: String, failed: String?) {
        guard failures[key] != failed else { return }
        failures[key] = failed
        refresh()
    }

    /// The chat was opened: a failure has been seen.
    func opened(_ key: String) {
        guard failures[key] != nil else { return }
        failures[key] = nil
        refresh()
    }

    /// Every line again. Returns whether an attached chat is still working.
    @discardableResult
    private func refresh() -> Bool {
        guard let workspace else { return false }
        let home = homeProfile(in: workspace)
        let bots = (workspace.roster?.profiles ?? []).map {
            ActiveSessionsRoster.BotIdentity(
                name: $0.name,
                canonicalID: $0.canonicalSession?.id,
                resolvedID: $0.canonicalSession?.resolvedID
            )
        }
        var knownSessions = workspace.allSessions
        if let settled = workspace.settled {
            knownSessions.append(contentsOf: settled.rows)
            if let revealed = settled.revealed { knownSessions.append(revealed) }
        }
        if let snoozed = workspace.snoozed {
            knownSessions.append(contentsOf: snoozed.rows.values)
            if let revealed = snoozed.revealed { knownSessions.append(revealed) }
        }
        var remoteResolved = activeRoster.resolveLines(homeProfile: home, sessions: knownSessions, bots: bots)
        for (key, resolved) in sessionElsewhere.resolvedLines(now: .now) where remoteResolved[key] == nil {
            remoteResolved[key] = resolved
        }
        var next: [String: ActivityLine] = remoteResolved.mapValues(\.line)
        var nextLiveWork: [String: LiveWorkCounts] = [:]
        var busy = false
        let sessionsByKey = workspace.sessionsByKey
        let attached = workspace.attachedConversations
        let attachedKeys = Set(attached.map(\.0))
        lastLineVersions = lastLineVersions.filter { attachedKeys.contains($0.key) }
        for (key, conversation) in attached {
            // Four times a second while any chat works: an idle chat's last line only when what
            // it's read from moved, not flattened again from its last reply every time. The reply
            // that just ended counts before Hermes stores it (`rowLastLine`).
            if !conversation.isWorking, conversation.loadState == .loaded, lastLineVersions[key] != conversation.lastLineVersion {
                lastLineVersions[key] = conversation.lastLineVersion
                let (line, asOf) = conversation.rowLastLine
                workspace.unread.noteLastLine(key, line, asOf: asOf)
            }
            let snapshot: LiveWorkRoster.Snapshot?
            if key.hasPrefix("bot:"), let roster = workspace.roster {
                let botName = String(key.dropFirst(4))
                let canonical = roster.bot(named: botName)?.canonicalSession
                let ids = [canonical?.id, canonical?.resolvedID].compactMap { $0 }
                snapshot = ids.isEmpty ? nil : liveWorkRoster.read(storedIDs: ids, profile: botName)
            } else {
                snapshot = liveWorkRoster.read(forKey: key, sessionsByKey: sessionsByKey, homeProfile: home)
            }
            let mergedWork = LiveWorkRoster.merge(
                eventSubagents: conversation.helpersIfLoaded?.liveWorkEventState,
                eventProcesses: conversation.liveWorkProcessEventState,
                roster: snapshot
            )
            if !mergedWork.isEmpty { nextLiveWork[key] = mergedWork }
            let localLine = Self.line(for: conversation)
            let attachedState = ActiveSessionsRoster.AttachedState(
                line: localLine,
                isSubscribed: conversation.isLiveSubscribed,
                lastTurnEndedAt: conversation.lastTurnEndedAt
            )
            next[key] = ActiveSessionsRoster.mergeLine(
                remote: remoteResolved[key]?.line,
                remoteSentAt: remoteResolved[key]?.sentAt,
                attached: attachedState
            )
            if conversation.isWorking { busy = true }
        }
        // Unattached rows with helpers or background processes still running (`subagent.roster`):
        // only populate `nextLiveWork` for the trailing chips without touching `next[key]`, so
        // whether a row sits in Working is still decided by its main turn alone. Covers main,
        // settled, snoozed, and Bot canonical chats.
        if liveWorkRoster.hasLiveWork {
            func recordUnattached(_ session: HermesSession) {
                let key = session.stableID
                guard !attachedKeys.contains(key), nextLiveWork[key] == nil else { return }
                let counts = liveWorkRoster.counts(for: session, homeProfile: home)
                guard !counts.isEmpty else { return }
                nextLiveWork[key] = counts
            }
            for session in workspace.allSessions { recordUnattached(session) }
            if let settled = workspace.settled {
                for session in settled.rows { recordUnattached(session) }
                if let revealed = settled.revealed { recordUnattached(revealed) }
            }
            if let snoozed = workspace.snoozed {
                for session in snoozed.rows.values { recordUnattached(session) }
                if let revealed = snoozed.revealed { recordUnattached(revealed) }
            }
            for bot in workspace.roster?.profiles ?? [] {
                let key = UnreadStore.botKey(bot.name)
                guard !attachedKeys.contains(key), nextLiveWork[key] == nil,
                      let canonical = bot.canonicalSession else { continue }
                let ids = [canonical.id, canonical.resolvedID].compactMap { $0 }
                guard let counts = liveWorkRoster.read(storedIDs: ids, profile: bot.name)?.counts,
                      !counts.isEmpty else { continue }
                nextLiveWork[key] = counts
            }
        }
        for (key, message) in failures where next[key] == nil {
            next[key] = .failed(message)
        }
        // A Bot answering another Bot in Hermes's one-shot process: no events, no `active_list`
        // row, only its stored rows (`ElsewhereTurn`). Its call when one is open, else thinking.
        for (name, turn) in workspace.roster?.runningElsewhere ?? [:] {
            let key = UnreadStore.botKey(name)
            guard next[key] == nil else { continue }
            if let tool = turn.runningTool {
                let descriptor = ToolDescriptor.describe(tool)
                next[key] = .tool(symbol: descriptor.symbol, title: descriptor.activeTitle, progress: nil)
            } else {
                next[key] = .thinking
            }
        }
        if nextLiveWork != liveWorkByKey {
            liveWorkByKey = nextLiveWork
            for (key, slot) in slots where slot.liveWork != liveWorkByKey[key] {
                slot.liveWork = liveWorkByKey[key]
            }
        }
        if next != lines {
            // A chat that stops running is counted now: `UnreadStore` waits out a running turn.
            let stopped = lines.contains { key, line in line.isLive && next[key]?.isLive != true }
            let liveBotsMoved = Set(lines.filter { $0.key.hasPrefix("bot:") && $0.value.isLive }.keys)
                != Set(next.filter { $0.key.hasPrefix("bot:") && $0.value.isLive }.keys)
            lines = next
            if stopped { workspace.unread.update() }
            // A Bot row stands at its activity while its turn runs (`RowTime`).
            if liveBotsMoved { workspace.roster?.reorder() }
        }
        return busy
    }

    /// An attached chat's line: what it waits for, else the tool, the helpers, the words.
    static func line(for conversation: ConversationModel) -> ActivityLine? {
        if let waiting = waitingLine(for: conversation) { return waiting }
        if !conversation.isWorking {
            return conversation.turnError.map { .failed($0.message) }
        }
        // The message hasn't reached the gateway: never "Thinking…" while it waits for it.
        if conversation.deliveryNote == .waiting { return .sending(gateway: conversation.gatewayName) }
        guard let live = conversation.live else { return .thinking }
        let progress = live.turn.plan.isEmpty ? nil : ActivityLine.PlanProgress(
            done: live.turn.plan.filter { $0.status == .completed }.count, total: live.turn.plan.count
        )
        if case .tool(let tool)? = live.turn.steps.last(where: { if case .tool(let tool) = $0 { tool.status == .running } else { false } }) {
            let descriptor = ToolDescriptor.describe(tool.name)
            return .tool(symbol: descriptor.symbol, title: toolTitle(descriptor, preview: tool.preview), progress: progress)
        }
        let helpers = conversation.helpersIfLoaded?.tracker.orderedTeams.reduce(0) { $0 + $1.runningCount } ?? 0
        if helpers > 0 { return .helpers(helpers) }
        let words = live.pendingText.isEmpty ? live.turn.answer : live.pendingText
        if !words.isEmpty { return .writing(ActivityLine.writingTail(words)) }
        return .thinking
    }

    /// What an attached chat waits for from the person: an approval, then its oldest request. The
    /// head of `line(for:)`, read alone by the Bot Chat's title, which mustn't redraw with each
    /// streamed word (`docs/chat.md` §4a).
    static func waitingLine(for conversation: ConversationModel) -> ActivityLine? {
        if conversation.pendingApproval != nil { return .waiting(.approval) }
        if let request = conversation.requests.first { return .waiting(needs(request)) }
        return nil
    }

    /// "Running swift test": a command says what it runs, other tools what they do.
    private static func toolTitle(_ descriptor: ToolDescriptor, preview: String?) -> String {
        guard descriptor.symbol == "terminal", let preview, !preview.isEmpty else { return descriptor.activeTitle }
        let words = preview.split(separator: " ").prefix(3).joined(separator: " ")
        return String(localized: "Running \(words)")
    }

    private static func needs(_ request: HermesRequest) -> ActivityLine.NeedsYou {
        switch request.kind {
        case .clarify, .choose: .question
        case .secret, .sudo, .vaultUnlock, .vaultSaveLogin, .vaultCode, .connection: .key
        }
    }
}
