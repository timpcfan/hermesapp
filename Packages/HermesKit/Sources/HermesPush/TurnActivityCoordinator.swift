import Foundation

/// Uniquely identifies an active task within a single gateway: `(profile, sessionID)` keeps
/// identical session ids across different profiles isolated.
public struct TurnActivityTaskKey: Codable, Hashable, Sendable, Comparable {
    /// Empty string for the gateway's default/home profile, else the Bot's profile name.
    public var profile: String
    public var sessionID: String

    public init(profile: String? = nil, sessionID: String) {
        self.profile = TurnActivityState.normalizeProfile(profile) ?? ""
        self.sessionID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var optionalProfile: String? {
        profile.isEmpty ? nil : profile
    }

    public static func < (lhs: TurnActivityTaskKey, rhs: TurnActivityTaskKey) -> Bool {
        if lhs.profile != rhs.profile { return lhs.profile < rhs.profile }
        return lhs.sessionID < rhs.sessionID
    }
}

/// Uniquely identifies a pending request within a single gateway: `(taskKey, requestID)` ensures
/// identical request ids in different profiles or sessions never collide or clear each other.
public struct TurnActivityRequestKey: Codable, Hashable, Sendable, Comparable {
    public var taskKey: TurnActivityTaskKey
    public var requestID: String

    public init(taskKey: TurnActivityTaskKey, requestID: String) {
        self.taskKey = taskKey
        self.requestID = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func < (lhs: TurnActivityRequestKey, rhs: TurnActivityRequestKey) -> Bool {
        if lhs.taskKey != rhs.taskKey { return lhs.taskKey < rhs.taskKey }
        return lhs.requestID < rhs.requestID
    }
}

/// One active turn running on a gateway.
public struct TurnActivityTask: Hashable, Sendable {
    public var key: TurnActivityTaskKey
    public var title: String
    public var bot: String?
    public var face: FaceLook?
    public var startedAt: Date
    public var updatedAt: Date
    public var step: String
    public var shortAction: String
    public var lastStep: String?
    public var lastStepAt: Date?
    public var progress: TurnActivityState.Progress?

    public init(
        key: TurnActivityTaskKey,
        title: String,
        bot: String? = nil,
        face: FaceLook? = nil,
        startedAt: Date,
        updatedAt: Date? = nil,
        step: String = "Working",
        shortAction: String = "Working",
        lastStep: String? = nil,
        lastStepAt: Date? = nil,
        progress: TurnActivityState.Progress? = nil
    ) {
        self.key = key
        self.title = title
        self.bot = bot
        self.face = face
        self.startedAt = startedAt
        self.updatedAt = updatedAt ?? startedAt
        self.step = step
        self.shortAction = shortAction
        self.lastStep = lastStep
        self.lastStepAt = lastStepAt
        self.progress = progress
    }
}

/// An open waiting request (approval, question, or password) attached to one task on a gateway.
public struct TurnActivityPendingRequest: Hashable, Sendable {
    public var requestID: String
    public var key: TurnActivityTaskKey
    public var kind: TurnActivityState.RequestKind
    public var title: String
    public var bot: String?
    public var face: FaceLook?
    public var command: String?
    public var question: String?
    public var expiresAt: Date?
    public var openedAt: Date
    public var openOnly: Bool
    public var smartDenied: Bool
    public var surface: String?
    public var answerable: Bool
    public var answer: PushNotice.Answer?

    public init(
        requestID: String,
        key: TurnActivityTaskKey,
        kind: TurnActivityState.RequestKind,
        title: String,
        bot: String? = nil,
        face: FaceLook? = nil,
        command: String? = nil,
        question: String? = nil,
        expiresAt: Date? = nil,
        openedAt: Date = .now,
        openOnly: Bool = false,
        smartDenied: Bool = false,
        surface: String? = nil,
        answerable: Bool = true,
        answer: PushNotice.Answer? = nil
    ) {
        self.requestID = requestID
        self.key = key
        self.kind = kind
        self.title = title
        self.bot = bot
        self.face = face
        self.command = VisibleText.of(command)
        self.question = VisibleText.of(question)
        self.expiresAt = expiresAt
        self.openedAt = openedAt
        self.openOnly = openOnly
        self.smartDenied = smartDenied
        self.surface = surface
        self.answerable = answerable
        self.answer = answer
    }

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

/// Deterministic, per-gateway multi-task Live Activity state machine (`docs/notifications.md` §4).
///
/// Invariants:
/// - One card per gateway; adding a new task never drifts an existing active `focus`.
/// - Any unexpired pending request temporarily overrides the displayed card without modifying `focus`.
/// - Multiple pending requests follow FIFO order by `openedAt` (stable under the person's tap).
/// - Resolving a request removes only that `requestID`, then shows the next pending request, restores
///   `focus` if still active, or falls back to a remaining running task.
/// - Only finishing the last active task (with no remaining open requests) ends the Live Activity.
public struct TurnActivityGatewayState: Sendable, Equatable {
    public enum FinishOutcome: Equatable, Sendable {
        /// Other tasks or waiting requests remain; keep the activity alive and push `state`.
        case continueActive(TurnActivityState)
        /// The final active task finished; end the Live Activity with this terminal state.
        case endActivity(TurnActivityState)
        /// The finished task was already unknown or superseded.
        case ignored
    }

    public struct TerminalSummary: Equatable, Sendable {
        public var key: TurnActivityTaskKey
        public var title: String
        public var bot: String?
        public var face: FaceLook?
        public var startedAt: Date
        public var endedAt: Date
        public var ok: Bool
        public var result: String?
    }

    public static let maxOtherSummaries = 2
    public static let defaultTaskTTL: TimeInterval = 7200
    public static let defaultResolvedTTL: TimeInterval = 1800

    public var gatewayName: String
    public private(set) var tasks: [TurnActivityTaskKey: TurnActivityTask] = [:]
    public private(set) var focus: TurnActivityTaskKey?
    public private(set) var pending: [TurnActivityRequestKey: TurnActivityPendingRequest] = [:]
    private var resolvedAt: [TurnActivityRequestKey: Date] = [:]
    private var unscopedResolvedAt: [String: Date] = [:]
    private var endedAt: [TurnActivityTaskKey: Date] = [:]
    public private(set) var lastTerminal: TerminalSummary?
    public private(set) var revision = 0

    public init(gatewayName: String) {
        self.gatewayName = gatewayName
    }

    /// Adds or updates a running task. Rejects stale/out-of-order updates from an already-ended turn
    /// or older timestamp, and never drifts `focus` when the currently focused task is still active.
    @discardableResult
    public mutating func upsertTask(_ incoming: TurnActivityTask, now: Date = .now) -> Bool {
        guard !incoming.key.sessionID.isEmpty else { return false }
        if let ended = endedAt[incoming.key], incoming.startedAt <= ended, incoming.updatedAt <= ended {
            return false
        }
        if let existing = tasks[incoming.key], incoming.updatedAt < existing.updatedAt {
            return false
        }
        var task = incoming
        if TurnActivityState.usefulTitle(task.title) == nil, let existing = tasks[incoming.key],
           existing.startedAt == task.startedAt { task.title = existing.title }
        // Preserve previously known verified lastStep if the incoming update omits it.
        if task.lastStep == nil, let existing = tasks[incoming.key], existing.startedAt == incoming.startedAt {
            task.lastStep = existing.lastStep
            task.lastStepAt = existing.lastStepAt
        }
        if task.progress == nil, let existing = tasks[incoming.key], existing.startedAt == incoming.startedAt {
            task.progress = existing.progress
        }
        tasks[task.key] = task
        // Stable focus: only initialize focus when none exists or the previous focus is no longer running.
        if let currentFocus = focus, tasks[currentFocus] != nil {
            // Keep existing focus unchanged.
        } else {
            focus = task.key
        }
        revision += 1
        return true
    }

    /// Explicitly focuses `key` on this gateway (user tapped "Focus" in Pilot's Active Tasks list).
    /// Returns false if `key` is not currently active.
    @discardableResult
    public mutating func setFocus(_ key: TurnActivityTaskKey, now: Date = .now) -> Bool {
        guard tasks[key] != nil else { return false }
        focus = key
        revision += 1
        return true
    }

    /// Registers or refreshes a waiting request (approval/question/password). Never alters `focus`.
    @discardableResult
    public mutating func upsertRequest(_ request: TurnActivityPendingRequest, now: Date = .now) -> Bool {
        guard !request.requestID.isEmpty, !request.key.sessionID.isEmpty else { return false }
        if request.isExpired(at: now) { return false }
        let rkey = TurnActivityRequestKey(taskKey: request.key, requestID: request.requestID)
        if let resolved = resolvedAt[rkey], request.openedAt <= resolved {
            return false
        }
        if let resolved = unscopedResolvedAt[request.requestID], request.openedAt <= resolved {
            return false
        }
        if let existing = pending[rkey], request.openedAt < existing.openedAt {
            return false
        }
        pending[rkey] = request
        revision += 1
        return true
    }

    /// Removes only the resolved request ids (optionally scoped to one `(profile, sessionID)` task
    /// so answering in one profile never clears an identical request id in another) and records
    /// tombstones to prevent stale replays. Never alters `focus` while it remains active.
    @discardableResult
    public mutating func resolveRequests(
        _ ids: Set<String>,
        for key: TurnActivityTaskKey? = nil,
        now: Date = .now
    ) -> Bool {
        guard !ids.isEmpty else { return false }
        var changed = false
        for id in ids where !id.isEmpty {
            if let key {
                let rkey = TurnActivityRequestKey(taskKey: key, requestID: id)
                resolvedAt[rkey] = now
                if pending.removeValue(forKey: rkey) != nil {
                    changed = true
                }
            } else {
                unscopedResolvedAt[id] = now
                let matching = pending.keys.filter { $0.requestID == id }
                for rkey in matching {
                    resolvedAt[rkey] = now
                    pending.removeValue(forKey: rkey)
                    changed = true
                }
            }
        }
        // If focus already ended while overridden, fall back now that a request settled.
        if let currentFocus = focus, tasks[currentFocus] == nil {
            focus = fallbackFocusKey()
        }
        if changed { revision += 1 }
        return changed
    }

    /// Finishes one task. Keeps the Live Activity alive if any other task or waiting request remains;
    /// returns `.endActivity` only when this was the last active work on the gateway.
    public mutating func finishTask(
        _ key: TurnActivityTaskKey,
        ok: Bool,
        result: String?,
        title: String? = nil,
        bot: String? = nil,
        face: FaceLook? = nil,
        startedAt: Date? = nil,
        now: Date = .now
    ) -> FinishOutcome {
        let removedTask = tasks.removeValue(forKey: key)
        let matchingRequests = pending.keys.filter { $0.taskKey == key }
        for rkey in matchingRequests {
            pending.removeValue(forKey: rkey)
            resolvedAt[rkey] = now
        }
        endedAt[key] = now

        guard removedTask != nil || !matchingRequests.isEmpty else {
            return .ignored
        }

        let summary = TerminalSummary(
            key: key,
            title: TurnActivityState.usefulTitle(title) ?? TurnActivityState.usefulTitle(removedTask?.title) ?? "",
            bot: bot ?? removedTask?.bot,
            face: face ?? removedTask?.face,
            startedAt: startedAt ?? removedTask?.startedAt ?? now,
            endedAt: now,
            ok: ok,
            result: TurnActivityState.sanitizedSummary(result, maxBytes: 120)
        )
        lastTerminal = summary

        if focus == key {
            focus = fallbackFocusKey()
        }
        prune(now: now)
        revision += 1

        if let next = snapshot(now: now) {
            return .continueActive(next)
        }
        let terminal = TurnActivityState(
            phase: .done,
            startedAt: summary.startedAt,
            title: summary.title.isEmpty ? nil : summary.title,
            progress: removedTask?.progress,
            result: summary.result,
            ok: summary.ok,
            endedAt: summary.endedAt,
            gateway: gatewayName,
            version: 2,
            sessionID: summary.key.sessionID,
            profile: summary.key.optionalProfile,
            bot: summary.bot,
            face: summary.face,
            focusSessionID: summary.key.sessionID,
            focusProfile: summary.key.optionalProfile,
            isOverride: false,
            lastStep: removedTask?.lastStep,
            lastStepAt: removedTask?.lastStepAt,
            otherCount: 0,
            others: nil,
            pendingCount: 0,
            revision: revision,
            updatedAt: now
        )
        return .endActivity(terminal)
    }

    /// Removes expired pending requests, stale tasks beyond `taskTTL`, and old tombstones.
    @discardableResult
    public mutating func prune(
        now: Date = .now,
        taskTTL: TimeInterval = defaultTaskTTL,
        resolvedTTL: TimeInterval = defaultResolvedTTL
    ) -> Bool {
        var changed = false
        for (rkey, req) in pending where req.isExpired(at: now) {
            pending.removeValue(forKey: rkey)
            resolvedAt[rkey] = now
            changed = true
        }
        for (key, task) in tasks where now.timeIntervalSince(task.updatedAt) > taskTTL {
            tasks.removeValue(forKey: key)
            changed = true
        }
        resolvedAt = resolvedAt.filter { now.timeIntervalSince($0.value) <= resolvedTTL }
        unscopedResolvedAt = unscopedResolvedAt.filter { now.timeIntervalSince($0.value) <= resolvedTTL }
        endedAt = endedAt.filter { now.timeIntervalSince($0.value) <= resolvedTTL }
        if let currentFocus = focus, tasks[currentFocus] == nil {
            let next = fallbackFocusKey()
            if next != focus {
                focus = next
                changed = true
            }
        }
        if changed { revision += 1 }
        return changed
    }

    /// Reconciles local state after reconnect or foreground refresh.
    @discardableResult
    public mutating func reconcile(
        activeKeys: Set<TurnActivityTaskKey>,
        openRequestIDs: Set<String>? = nil,
        now: Date = .now
    ) -> Bool {
        var changed = false
        for key in Array(tasks.keys) where !activeKeys.contains(key) {
            tasks.removeValue(forKey: key)
            endedAt[key] = now
            changed = true
        }
        if let openRequestIDs {
            for rkey in Array(pending.keys) where !openRequestIDs.contains(rkey.requestID) {
                pending.removeValue(forKey: rkey)
                resolvedAt[rkey] = now
                changed = true
            }
        }
        if let currentFocus = focus, tasks[currentFocus] == nil {
            focus = fallbackFocusKey()
            changed = true
        }
        if prune(now: now) { changed = true }
        if changed { revision += 1 }
        return changed
    }

    /// Whether any active task has passed `threshold` seconds so the Live Activity may start.
    public func startEligibility(threshold: TimeInterval = 15, now: Date = .now) -> (ready: Bool, nextWait: TimeInterval?) {
        var minWait: TimeInterval?
        for task in tasks.values {
            let elapsed = now.timeIntervalSince(task.startedAt)
            if elapsed >= threshold {
                return (true, nil)
            }
            let remaining = threshold - elapsed
            minWait = min(minWait ?? .infinity, remaining)
        }
        return (false, minWait)
    }

    /// Ordered active tasks for Pilot's Active Tasks sheet: waiting first, then focused, then by start time.
    public func orderedTasks(now: Date = .now) -> [TurnActivityTask] {
        let waitingKeys = Set(pending.values.filter { !$0.isExpired(at: now) }.map(\.key))
        return tasks.values.sorted { a, b in
            let aWaiting = waitingKeys.contains(a.key), bWaiting = waitingKeys.contains(b.key)
            if aWaiting != bWaiting { return aWaiting }
            let aFocus = (a.key == focus), bFocus = (b.key == focus)
            if aFocus != bFocus { return aFocus }
            if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
            return a.key < b.key
        }
    }

    /// Produces the single Live Activity card state for this gateway right now, or `nil` if idle.
    public func snapshot(now: Date = .now) -> TurnActivityState? {
        let activePending = pending.values
            .filter { !$0.isExpired(at: now) }
            .sorted { a, b in
                if a.openedAt != b.openedAt { return a.openedAt < b.openedAt }
                return a.requestID < b.requestID
            }

        let effectiveFocus = focus.flatMap { tasks[$0] != nil ? $0 : nil } ?? fallbackFocusKey()

        if let urgent = activePending.first {
            let task = tasks[urgent.key]
            let otherTasks = buildOthers(excluding: urgent.key, waitingKeys: Set(activePending.map(\.key)))
            let isOverride = effectiveFocus != nil && effectiveFocus != urgent.key
            return TurnActivityState(
                phase: .needsYou,
                step: task?.step,
                startedAt: task?.startedAt ?? urgent.openedAt,
                title: urgent.title.isEmpty ? task?.title : urgent.title,
                progress: task?.progress,
                command: urgent.command,
                question: urgent.question,
                requestID: urgent.openOnly ? nil : urgent.requestID,
                expiresAt: urgent.expiresAt,
                gateway: gatewayName,
                answer: urgent.answer,
                version: 2,
                sessionID: urgent.key.sessionID,
                profile: urgent.key.optionalProfile,
                bot: urgent.bot ?? task?.bot,
                face: urgent.face ?? task?.face,
                focusSessionID: effectiveFocus?.sessionID ?? urgent.key.sessionID,
                focusProfile: effectiveFocus != nil ? effectiveFocus?.optionalProfile : urgent.key.optionalProfile,
                isOverride: isOverride,
                requestKind: urgent.kind,
                openOnly: urgent.openOnly ? true : nil,
                smartDenied: urgent.smartDenied ? true : nil,
                surface: urgent.surface,
                answerable: urgent.answerable,
                routeUncertain: false,
                shortAction: urgent.kind == .approval ? "Confirm" : "Reply",
                lastStep: task?.lastStep,
                lastStepAt: task?.lastStepAt,
                otherCount: otherTasks.total,
                others: otherTasks.items.isEmpty ? nil : otherTasks.items,
                pendingCount: activePending.count,
                revision: revision,
                updatedAt: now
            )
        }

        guard let shownKey = effectiveFocus, let shown = tasks[shownKey] else {
            return nil
        }

        let otherTasks = buildOthers(excluding: shownKey, waitingKeys: [])
        return TurnActivityState(
            phase: .working,
            step: shown.step,
            startedAt: shown.startedAt,
            title: shown.title.isEmpty ? nil : shown.title,
            progress: shown.progress,
            gateway: gatewayName,
            version: 2,
            sessionID: shown.key.sessionID,
            profile: shown.key.optionalProfile,
            bot: shown.bot,
            face: shown.face,
            focusSessionID: shown.key.sessionID,
            focusProfile: shown.key.optionalProfile,
            isOverride: false,
            shortAction: shown.shortAction,
            lastStep: shown.lastStep,
            lastStepAt: shown.lastStepAt,
            otherCount: otherTasks.total,
            others: otherTasks.items.isEmpty ? nil : otherTasks.items,
            pendingCount: 0,
            revision: revision,
            updatedAt: now
        )
    }

    /// Reconciles local state with profile-scoped open request keys.
    @discardableResult
    public mutating func reconcile(
        activeKeys: Set<TurnActivityTaskKey>,
        openRequestKeys: Set<TurnActivityRequestKey>,
        now: Date = .now
    ) -> Bool {
        var changed = false
        for key in Array(tasks.keys) where !activeKeys.contains(key) {
            tasks.removeValue(forKey: key)
            endedAt[key] = now
            changed = true
        }
        for rkey in Array(pending.keys) where !openRequestKeys.contains(rkey) {
            pending.removeValue(forKey: rkey)
            resolvedAt[rkey] = now
            changed = true
        }
        if let currentFocus = focus, tasks[currentFocus] == nil {
            focus = fallbackFocusKey()
            changed = true
        }
        if prune(now: now) { changed = true }
        if changed { revision += 1 }
        return changed
    }

    /// Looks up a pending request by exact `(profile, sessionID, requestID)` scope.
    public func pendingRequest(id: String, for key: TurnActivityTaskKey, at now: Date = .now) -> TurnActivityPendingRequest? {
        let rkey = TurnActivityRequestKey(taskKey: key, requestID: id)
        guard let req = pending[rkey], !req.isExpired(at: now) else { return nil }
        return req
    }

    /// Whether `(key, id)` already has a recent resolution tombstone.
    public func isRequestResolved(id: String, for key: TurnActivityTaskKey, at now: Date = .now) -> Bool {
        let rkey = TurnActivityRequestKey(taskKey: key, requestID: id)
        if let at = resolvedAt[rkey], now.timeIntervalSince(at) <= Self.defaultResolvedTTL { return true }
        if let at = unscopedResolvedAt[id], now.timeIntervalSince(at) <= Self.defaultResolvedTTL { return true }
        return false
    }

    private func fallbackFocusKey() -> TurnActivityTaskKey? {
        tasks.values.min { a, b in
            if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
            return a.key < b.key
        }?.key
    }

    private func buildOthers(
        excluding displayed: TurnActivityTaskKey,
        waitingKeys: Set<TurnActivityTaskKey>
    ) -> (total: Int, items: [TurnActivityState.OtherTask]) {
        let remaining = tasks.values
            .filter { $0.key != displayed }
            .sorted { a, b in
                let aW = waitingKeys.contains(a.key), bW = waitingKeys.contains(b.key)
                if aW != bW { return aW }
                if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
                return a.key < b.key
            }
        let items = remaining.prefix(Self.maxOtherSummaries).map { task in
            TurnActivityState.OtherTask(
                sessionID: task.key.sessionID,
                profile: task.key.optionalProfile,
                bot: task.bot,
                title: TurnActivityState.clipUTF8(task.title, maxBytes: 32),
                shortAction: TurnActivityState.clipUTF8(task.shortAction, maxBytes: 16),
                needsYou: waitingKeys.contains(task.key) ? true : nil
            )
        }
        return (remaining.count, items)
    }
}
