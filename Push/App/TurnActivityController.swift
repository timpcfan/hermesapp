#if os(iOS)
import ActivityKit
import HermesKit
import HermesPush
import UIKit

/// The Live Activity for long turns (`docs/notifications.md` §4): one activity per gateway once
/// any turn has run 15 s. A new turn on the same gateway never hijacks the focused task; any
/// pending approval or question temporarily takes priority without overwriting focus, then
/// restores focus (or falls back to another running task) once resolved. The activity ends only
/// when the last active task on that gateway finishes.
@MainActor
final class TurnActivityController {
    struct TrackedConversation {
        weak var conversation: ConversationModel?
        var gatewayID: UUID
        var key: TurnActivityTaskKey
        var startedAt: Date
    }

    struct IntentVerification {
        var refusal: PushResponder.Failure?
        var route: PushNotice.Answer?
        var profile: String?
    }

    struct ActiveTaskRow: Identifiable, Hashable {
        var key: TurnActivityTaskKey
        var title: String
        var bot: String?
        var face: FaceLook?
        var step: String
        var startedAt: Date
        var isFocused: Bool
        var needsYou: Bool
        var progress: TurnActivityState.Progress?

        var id: String { "\(key.profile)::\(key.sessionID)" }
    }

    struct ActiveTasksSnapshot {
        var gatewayName: String
        var rows: [ActiveTaskRow]
        var focus: TurnActivityTaskKey?
        var hasUrgentOverride: Bool
    }

    private unowned let center: PushCenter
    private var gateways: [UUID: TurnActivityGatewayState] = [:]
    private var conversations: [ObjectIdentifier: TrackedConversation] = [:]
    private var tokenTasks: [String: Task<Void, Never>] = [:]
    private var pushTokens: [String: String] = [:]
    private var lastPushedComparable: [String: TurnActivityState] = [:]
    private var pendingStart: Task<Void, Never>?
    private var foregroundRefresh: Task<Void, Never>?
    private var isBackground = false

    init(center: PushCenter) {
        self.center = center
    }

    private var enabled: Bool {
        center.preferences.liveActivity && ActivityAuthorizationInfo().areActivitiesEnabled && center.deviceToken != nil
    }

    // MARK: - Turns & Requests

    func turnStarted(in conversation: ConversationModel, gatewayID: UUID, at date: Date) {
        guard let workspace = center.model?.workspaces[gatewayID],
              let key = taskKey(for: conversation) else { return }
        conversations[ObjectIdentifier(conversation)] = TrackedConversation(
            conversation: conversation, gatewayID: gatewayID, key: key, startedAt: date
        )
        var state = gatewayState(for: gatewayID, workspace: workspace)
        let task = buildTask(from: conversation, key: key, workspace: workspace, startedAt: date, now: .now)
        state.upsertTask(task, now: .now)
        if let savedFocus = center.shared.activityFocus(gateway: gatewayID), state.tasks[savedFocus] != nil {
            _ = state.setFocus(savedFocus, now: .now)
        }
        gateways[gatewayID] = state
        syncRemoteActiveTasks(gatewayID: gatewayID, workspace: workspace)
        syncApprovalAndRequests(in: conversation, gatewayID: gatewayID, workspace: workspace)
        pushActiveUpdate(gatewayID: gatewayID, workspace: workspace)
        scheduleStart()
    }

    func turnFinished(in conversation: ConversationModel, ok: Bool, result: String?) {
        let tracked = conversations.removeValue(forKey: ObjectIdentifier(conversation))
        guard let gatewayID = tracked?.gatewayID ?? center.workspace(of: conversation)?.id,
              let key = tracked?.key ?? taskKey(for: conversation) else { return }
        guard let workspace = center.model?.workspaces[gatewayID] else { return }
        var state = gatewayState(for: gatewayID, workspace: workspace)
        let title = center.chatTitle(of: conversation, in: workspace)
        let face = faceLook(for: conversation, in: workspace)
        let outcome = state.finishTask(
            key,
            ok: ok,
            result: result,
            title: title,
            bot: botDisplayName(for: conversation, in: workspace),
            face: face,
            startedAt: tracked?.startedAt,
            now: .now
        )
        gateways[gatewayID] = state
        center.shared.setActivityFocus(state.focus, gateway: gatewayID)

        switch outcome {
        case .continueActive(let next):
            pushState(next, gatewayID: gatewayID, workspace: workspace)
            if let focus = state.focus {
                syncFocusToPlugin(gatewayID: gatewayID, workspace: workspace, focus: focus, action: "focus")
            }
        case .endActivity(let terminal):
            endGatewayActivities(gatewayID: gatewayID, with: terminal, dismissal: .after(.now.addingTimeInterval(240)))
        case .ignored:
            break
        }
        stopForegroundRefreshIfIdle()
    }

    func approvalChanged(in conversation: ConversationModel, approval: ApprovalRequest?, replacing old: ApprovalRequest?) {
        guard let workspace = center.workspace(of: conversation) else { return }
        let gatewayID = workspace.id
        var state = gatewayState(for: gatewayID, workspace: workspace)
        var changed = false

        if let old, old.id != approval?.id {
            let oldIDs = Set([old.requestID, old.gatewayRequestID, old.id].compactMap { $0 })
            if state.resolveRequests(oldIDs, now: .now) { changed = true }
        }
        if let approval, let key = taskKey(for: conversation),
           let reqID = approval.requestID ?? approval.gatewayRequestID, !reqID.isEmpty {
            let openOnly = approval.smartDenied || approval.isPaymentFill
            let route: PushNotice.Answer? = if let runID = conversation.live?.runID {
                .init(via: "run", runID: runID)
            } else {
                .init(via: "socket", sessionID: key.sessionID)
            }
            let expiresAt = approval.timeout.map { (approval.askedAt ?? .now).addingTimeInterval($0) }
            let pending = TurnActivityPendingRequest(
                requestID: reqID,
                key: key,
                kind: .approval,
                title: center.chatTitle(of: conversation, in: workspace),
                bot: botDisplayName(for: conversation, in: workspace),
                face: faceLook(for: conversation, in: workspace),
                command: approval.command,
                expiresAt: expiresAt,
                openedAt: approval.askedAt ?? .now,
                openOnly: openOnly,
                smartDenied: approval.smartDenied,
                surface: approval.isPaymentFill ? PaymentFill.surface : nil,
                answerable: route != nil,
                answer: route
            )
            if state.upsertRequest(pending, now: .now) { changed = true }
        }
        guard changed else { return }
        gateways[gatewayID] = state
        pushActiveUpdate(gatewayID: gatewayID, workspace: workspace)
    }

    func requestsChanged(in conversation: ConversationModel, requests: [HermesRequest], old: [HermesRequest]) {
        guard let workspace = center.workspace(of: conversation) else { return }
        let gatewayID = workspace.id
        var state = gatewayState(for: gatewayID, workspace: workspace)
        var changed = false

        let oldIDs = Set(old.map(\.id))
        let newIDs = Set(requests.map(\.id))
        let gone = oldIDs.subtracting(newIDs)
        if !gone.isEmpty, state.resolveRequests(gone, now: .now) { changed = true }

        if let key = taskKey(for: conversation) {
            for req in requests {
                let kind: TurnActivityState.RequestKind = req.kind.carriesSecret ? .password : .question
                let prompt: String = switch req.kind {
                case .clarify(let questions): questions.first?.question ?? String(localized: "Has a question")
                case .choose(let choice): choice.question
                case .secret, .sudo, .vaultUnlock, .vaultSaveLogin, .vaultCode: String(localized: "Needs a password")
                case .connection: String(localized: "Needs your OK")
                }
                let pending = TurnActivityPendingRequest(
                    requestID: req.id,
                    key: key,
                    kind: kind,
                    title: center.chatTitle(of: conversation, in: workspace),
                    bot: botDisplayName(for: conversation, in: workspace),
                    face: faceLook(for: conversation, in: workspace),
                    question: prompt,
                    expiresAt: req.deadline,
                    openedAt: req.receivedAt,
                    openOnly: true,
                    answerable: false,
                    answer: .init(via: "socket", sessionID: key.sessionID)
                )
                if state.upsertRequest(pending, now: .now) { changed = true }
            }
        }
        guard changed else { return }
        gateways[gatewayID] = state
        pushActiveUpdate(gatewayID: gatewayID, workspace: workspace)
    }

    func requestsResolved(_ ids: Set<String>, gatewayID: UUID? = nil) {
        requestsResolved(Array(ids), gatewayID: gatewayID)
    }

    /// One or more waiting requests settled (answered here or on another device): removes ONLY
    /// those request ids, then advances to the next pending request, restores focus, or falls back.
    func requestsResolved(_ ids: [String], gatewayID: UUID? = nil) {
        let idSet = Set(ids.filter { !$0.isEmpty })
        guard !idSet.isEmpty else { return }

        let targetGateways: [UUID] = if let gatewayID { [gatewayID] } else { Array(gateways.keys) }
        for gid in targetGateways {
            guard var state = gateways[gid] else { continue }
            if state.resolveRequests(idSet, now: .now) {
                gateways[gid] = state
                center.shared.setActivityFocus(state.focus, gateway: gid)
                if let workspace = center.model?.workspaces[gid] {
                    pushActiveUpdate(gatewayID: gid, workspace: workspace)
                }
            }
        }

        // Also reconcile any Live Activity whose current remote-pushed state still shows one of `ids`
        // (for example when woken in the background before `gateways` has an in-memory entry).
        for activity in Activity<TurnActivityAttributes>.activities where gatewayID == nil || activity.attributes.gatewayID == gatewayID {
            let gid = activity.attributes.gatewayID
            if gateways[gid]?.snapshot(now: .now) != nil { continue }
            let current = openedState(of: activity)
            guard current.phase == .needsYou, let reqID = current.requestID, idSet.contains(reqID) else { continue }
            var next = current
            next.phase = .working
            next.command = nil
            next.question = nil
            next.requestID = nil
            next.requestKind = nil
            next.expiresAt = nil
            next.openOnly = nil
            next.smartDenied = nil
            next.isOverride = false
            next.step = String(localized: "Continuing")
            next.shortAction = String(localized: "Continuing")
            next.lastStep = String(localized: "Approval handled")
            next.lastStepAt = .now
            if let focusSession = current.focusSessionID, !focusSession.isEmpty {
                next.sessionID = focusSession
                next.profile = current.focusProfile
            }
            next.updatedAt = .now
            let id = activity.id
            Task { await Self.update(id, to: next, staleDate: Self.staleDate(for: next)) }
        }
    }

    // MARK: - Focus Switching & Active Tasks List

    /// Switches this device's focused task on `gatewayID` (from Pilot's Active Tasks sheet).
    @discardableResult
    func focus(gatewayID: UUID, key: TurnActivityTaskKey) -> Bool {
        guard let workspace = center.model?.workspaces[gatewayID] else { return false }
        syncRemoteActiveTasks(gatewayID: gatewayID, workspace: workspace)
        var state = gatewayState(for: gatewayID, workspace: workspace)
        guard state.setFocus(key, now: .now) else { return false }
        gateways[gatewayID] = state
        center.shared.setActivityFocus(key, gateway: gatewayID)
        pushActiveUpdate(gatewayID: gatewayID, workspace: workspace)
        syncFocusToPlugin(gatewayID: gatewayID, workspace: workspace, focus: key, action: "focus")
        return true
    }

    /// Snapshot for Pilot's same-gateway Active Tasks sheet.
    func activeTasks(for gatewayID: UUID, in workspace: BotWorkspace) -> ActiveTasksSnapshot {
        refreshTrackedConversations(for: gatewayID, workspace: workspace)
        syncRemoteActiveTasks(gatewayID: gatewayID, workspace: workspace)
        var state = gatewayState(for: gatewayID, workspace: workspace)
        _ = state.prune(now: .now)
        gateways[gatewayID] = state
        let waitingKeys = Set(state.pending.values.filter { !$0.isExpired(at: .now) }.map(\.key))
        let rows = state.orderedTasks(now: .now).map { task in
            ActiveTaskRow(
                key: task.key,
                title: task.title.isEmpty ? String(localized: "New Chat") : task.title,
                bot: task.bot,
                face: task.face,
                step: task.step,
                startedAt: task.startedAt,
                isFocused: state.focus == task.key,
                needsYou: waitingKeys.contains(task.key),
                progress: task.progress
            )
        }
        let snap = state.snapshot(now: .now)
        return ActiveTasksSnapshot(
            gatewayName: workspace.bot.name,
            rows: rows,
            focus: state.focus,
            hasUrgentOverride: snap?.isOverride == true
        )
    }

    // MARK: - Intent Verification & Answer Routing

    func verifyIntentAnswer(
        gatewayID: UUID,
        sessionID: String,
        profile: String?,
        requestID: String,
        allow: Bool
    ) -> IntentVerification {
        let now = Date.now
        // 1. Check decrypted Live Activity content state first (authoritative on Lock Screen).
        if let activity = activeActivity(for: gatewayID) {
            let state = openedState(of: activity)
            if state.requestID == requestID {
                if state.isApprovalExpired(at: now) {
                    return IntentVerification(refusal: .expired, route: state.answer, profile: state.normalizedProfile)
                }
                if state.resolvedSessionID(fallback: activity.attributes.sessionID) != sessionID {
                    return IntentVerification(refusal: .expired, route: state.answer, profile: state.normalizedProfile)
                }
                if allow {
                    if state.openOnly == true || state.smartDenied == true || state.surface == PaymentFill.surface
                        || state.answerable == false || PaymentFill.isPaymentFill(state.command) {
                        return IntentVerification(refusal: .answerInApp, route: state.answer, profile: state.normalizedProfile)
                    }
                    if center.shared.preferences.showDetails == .never {
                        return IntentVerification(refusal: .answerInApp, route: state.answer, profile: state.normalizedProfile)
                    }
                }
                return IntentVerification(refusal: nil, route: state.answer, profile: state.normalizedProfile)
            }
        }
        // 2. Fall back to in-memory gateway coordinator for the exact requestID.
        if let pending = gateways[gatewayID]?.pendingRequest(id: requestID, at: now) {
            if pending.key.sessionID != sessionID {
                return IntentVerification(refusal: .expired, route: pending.answer, profile: pending.key.optionalProfile)
            }
            if allow, pending.openOnly || pending.smartDenied || pending.surface == PaymentFill.surface || !pending.answerable {
                return IntentVerification(refusal: .answerInApp, route: pending.answer, profile: pending.key.optionalProfile)
            }
            return IntentVerification(refusal: nil, route: pending.answer, profile: pending.key.optionalProfile)
        }
        return IntentVerification(refusal: nil, route: nil, profile: TurnActivityState.normalizeProfile(profile))
    }

    func answerRoute(gatewayID: UUID, sessionID: String, requestID: String) -> PushNotice.Answer? {
        if let pending = gateways[gatewayID]?.pendingRequest(id: requestID, at: .now),
           pending.key.sessionID == sessionID, let answer = pending.answer {
            return answer
        }
        if let activity = activeActivity(for: gatewayID) {
            let state = openedState(of: activity)
            if state.requestID == requestID,
               state.resolvedSessionID(fallback: activity.attributes.sessionID) == sessionID,
               let answer = state.answer {
                return answer
            }
        }
        return nil
    }

    // MARK: - App Lifecycle

    /// Leaving: still in front for a moment, the last chance to start an activity and sync state.
    func appWillResignActive() {
        refreshAllGateways()
        if enabled { _ = startDue() }
    }

    func appDidEnterBackground() {
        isBackground = true
        pendingStart?.cancel()
        pendingStart = nil
        foregroundRefresh?.cancel()
        foregroundRefresh = nil
    }

    func appDidBecomeActive() {
        isBackground = false
        reconcileAllGateways()
        scheduleStart()
        startForegroundRefreshIfNeeded()
    }

    func gatewayRemoved(_ gatewayID: UUID) {
        gateways.removeValue(forKey: gatewayID)
        conversations = conversations.filter { $0.value.gatewayID != gatewayID }
        center.shared.setActivityFocus(nil, gateway: gatewayID)
        endGatewayActivities(gatewayID: gatewayID, with: nil, dismissal: .immediate)
    }

    // MARK: - Start Scheduling & Foreground Refresh

    private func scheduleStart() {
        guard enabled, pendingStart == nil, !isBackground else { return }
        pendingStart = Task { [weak self] in
            while let self, !Task.isCancelled, !self.isBackground {
                guard let wait = self.startDue() else { break }
                try? await Task.sleep(for: .seconds(max(wait, 0.5)))
            }
            self?.pendingStart = nil
        }
    }

    /// Starts each gateway's single activity once any of its tasks passes 15 s. Never replaces an
    /// already-active activity for the same gateway; updates it in place instead.
    private func startDue() -> Double? {
        guard enabled else { return nil }
        var nextWait: Double?
        let now = Date.now

        for (gatewayID, workspace) in center.model?.workspaces ?? [:] {
            refreshTrackedConversations(for: gatewayID, workspace: workspace)
            syncRemoteActiveTasks(gatewayID: gatewayID, workspace: workspace)
            guard var state = gateways[gatewayID] else { continue }
            _ = state.prune(now: now)
            gateways[gatewayID] = state
            guard !state.tasks.isEmpty else { continue }

            let eligibility = state.startEligibility(threshold: 15, now: now)
            guard eligibility.ready else {
                if let wait = eligibility.nextWait { nextWait = min(nextWait ?? .infinity, wait) }
                continue
            }
            guard let snap = state.snapshot(now: now) else { continue }

            let existing = Activity<TurnActivityAttributes>.activities.filter { $0.attributes.gatewayID == gatewayID }
            if let live = existing.first(where: { $0.activityState == .active }) {
                // Keep the single gateway activity alive and update it in place.
                pushState(snap, to: live)
                for duplicate in existing where duplicate.id != live.id {
                    let id = duplicate.id
                    Task { await Self.end(id, with: nil, dismissal: .immediate) }
                    forget(duplicate)
                }
                continue
            }
            for stale in existing {
                let id = stale.id
                Task { await Self.end(id, with: nil, dismissal: .immediate) }
                forget(stale)
            }
            startActivity(gatewayID: gatewayID, workspace: workspace, initialState: snap)
        }
        startForegroundRefreshIfNeeded()
        return nextWait
    }

    private func startActivity(gatewayID: UUID, workspace: BotWorkspace, initialState: TurnActivityState) {
        let session = initialState.focusSessionID ?? initialState.sessionID ?? ""
        guard !session.isEmpty else { return }
        let attributes = TurnActivityAttributes(
            gatewayID: gatewayID,
            gatewayName: workspace.bot.name,
            sessionID: session,
            chatTitle: initialState.title ?? String(localized: "New Chat"),
            bot: initialState.bot,
            face: initialState.face
        )
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(
                    state: .init(initialState, token: Self.token),
                    staleDate: Self.staleDate(for: initialState),
                    relevanceScore: initialState.phase == .needsYou ? 100 : 50
                ),
                pushType: .token
            )
            lastPushedComparable[activity.id] = Self.comparable(initialState)
            observeToken(of: activity, workspace: workspace, gatewayID: gatewayID)
        } catch {
            center.recordActivityError(error)
        }
    }

    private func startForegroundRefreshIfNeeded() {
        guard !isBackground, foregroundRefresh == nil else { return }
        guard Activity<TurnActivityAttributes>.activities.contains(where: { $0.activityState == .active }) else { return }
        foregroundRefresh = Task { [weak self] in
            while let self, !Task.isCancelled, !self.isBackground {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, !self.isBackground else { break }
                if !Activity<TurnActivityAttributes>.activities.contains(where: { $0.activityState == .active }) {
                    break
                }
                self.refreshAllGateways()
            }
            self?.foregroundRefresh = nil
        }
    }

    private func stopForegroundRefreshIfIdle() {
        guard !Activity<TurnActivityAttributes>.activities.contains(where: { $0.activityState == .active }) else { return }
        foregroundRefresh?.cancel()
        foregroundRefresh = nil
    }

    private func refreshAllGateways() {
        guard let workspaces = center.model?.workspaces else { return }
        for (gatewayID, workspace) in workspaces {
            guard activeActivity(for: gatewayID) != nil || gateways[gatewayID]?.tasks.isEmpty == false else { continue }
            refreshTrackedConversations(for: gatewayID, workspace: workspace)
            syncRemoteActiveTasks(gatewayID: gatewayID, workspace: workspace)
            pushActiveUpdate(gatewayID: gatewayID, workspace: workspace)
        }
    }

    private func reconcileAllGateways() {
        guard let workspaces = center.model?.workspaces else { return }
        for (gatewayID, workspace) in workspaces {
            guard gateways[gatewayID] != nil || activeActivity(for: gatewayID) != nil else { continue }
            refreshTrackedConversations(for: gatewayID, workspace: workspace)
            syncRemoteActiveTasks(gatewayID: gatewayID, workspace: workspace)
            var activeKeys = Set<TurnActivityTaskKey>()
            var openReqIDs = Set<String>()
            for (_, conv) in workspace.attachedConversations where conv.isWorking {
                if let key = taskKey(for: conv) { activeKeys.insert(key) }
                if let app = conv.pendingApproval, let rid = app.requestID ?? app.gatewayRequestID { openReqIDs.insert(rid) }
                for req in conv.requests { openReqIDs.insert(req.id) }
            }
            for (rowKey, line) in workspace.activity.lines where line.isLive {
                if let key = taskKey(forInboxKey: rowKey, in: workspace) { activeKeys.insert(key) }
            }
            if var state = gateways[gatewayID], !activeKeys.isEmpty {
                _ = state.reconcile(activeKeys: activeKeys, openRequestIDs: openReqIDs, now: .now)
                gateways[gatewayID] = state
                pushActiveUpdate(gatewayID: gatewayID, workspace: workspace)
            }
        }
    }

    // MARK: - Task & Step Extraction

    private func gatewayState(for gatewayID: UUID, workspace: BotWorkspace) -> TurnActivityGatewayState {
        if var existing = gateways[gatewayID] {
            existing.gatewayName = workspace.bot.name
            return existing
        }
        return TurnActivityGatewayState(gatewayName: workspace.bot.name)
    }

    private func refreshTrackedConversations(for gatewayID: UUID, workspace: BotWorkspace) {
        var state = gatewayState(for: gatewayID, workspace: workspace)
        var any = false
        for (id, entry) in conversations where entry.gatewayID == gatewayID {
            guard let conv = entry.conversation else {
                conversations.removeValue(forKey: id)
                continue
            }
            guard conv.isWorking, let key = taskKey(for: conv) else { continue }
            let task = buildTask(from: conv, key: key, workspace: workspace, startedAt: entry.startedAt, now: .now)
            if state.upsertTask(task, now: .now) { any = true }
            syncApprovalAndRequests(in: conv, gatewayID: gatewayID, workspace: workspace, into: &state)
        }
        if any || gateways[gatewayID] != nil {
            gateways[gatewayID] = state
        }
    }

    /// Pulls unattached running sessions on the same gateway (`workspace.activity.lines`) so
    /// multi-task counts and Pilot's Active Tasks sheet see sessions started elsewhere too.
    private func syncRemoteActiveTasks(gatewayID: UUID, workspace: BotWorkspace) {
        var state = gatewayState(for: gatewayID, workspace: workspace)
        let attachedKeys = Set(conversations.values.filter { $0.gatewayID == gatewayID }.map(\.key))
        var any = false
        for (rowKey, line) in workspace.activity.lines where line.isLive {
            guard let key = taskKey(forInboxKey: rowKey, in: workspace), !attachedKeys.contains(key) else { continue }
            let started = workspace.activity.runningStart(for: rowKey) ?? .now
            let title = titleForInboxKey(rowKey, in: workspace)
            let (step, short) = Self.sanitizedAction(from: line)
            let botName = botNameForInboxKey(rowKey, in: workspace)
            let face = botName.flatMap { faceLook(forBotName: $0, in: workspace) }
            let task = TurnActivityTask(
                key: key,
                title: title,
                bot: botName.flatMap { workspace.roster?.bot(named: $0)?.title } ?? botName,
                face: face,
                startedAt: started,
                updatedAt: .now,
                step: step,
                shortAction: short
            )
            if state.upsertTask(task, now: .now) { any = true }
        }
        if any { gateways[gatewayID] = state }
    }

    private func buildTask(
        from conversation: ConversationModel,
        key: TurnActivityTaskKey,
        workspace: BotWorkspace,
        startedAt: Date,
        now: Date
    ) -> TurnActivityTask {
        let title = center.chatTitle(of: conversation, in: workspace)
        let line = LiveActivity.line(for: conversation)
        let (step, short) = Self.sanitizedAction(from: line, fallbackStatus: conversation.liveStatus)

        // Real plan progress ONLY when the turn has an actual plan.
        let plan = conversation.live?.turn.plan ?? []
        let progress: TurnActivityState.Progress? = plan.isEmpty ? nil : TurnActivityState.Progress(
            done: plan.filter { $0.status == .completed }.count,
            total: plan.count
        )

        // Verified recent completed step ONLY when a real tool step succeeded (never fabricated).
        var lastStep: String?
        var lastStepAt: Date?
        if let steps = conversation.live?.turn.steps,
           case .tool(let completed)? = steps.last(where: {
               if case .tool(let tool) = $0 { return tool.status == .succeeded }
               return false
           }) {
            lastStep = TurnActivityState.sanitizedSummary(ToolDescriptor.describe(completed.name).doneTitle, maxBytes: 64)
            if let started = completed.startedAt {
                lastStepAt = started.addingTimeInterval(max(0, completed.duration ?? 0))
            }
        }

        return TurnActivityTask(
            key: key,
            title: title,
            bot: botDisplayName(for: conversation, in: workspace),
            face: faceLook(for: conversation, in: workspace),
            startedAt: startedAt,
            updatedAt: now,
            step: step,
            shortAction: short,
            lastStep: lastStep,
            lastStepAt: lastStepAt,
            progress: progress
        )
    }

    private func syncApprovalAndRequests(
        in conversation: ConversationModel,
        gatewayID: UUID,
        workspace: BotWorkspace
    ) {
        var state = gatewayState(for: gatewayID, workspace: workspace)
        syncApprovalAndRequests(in: conversation, gatewayID: gatewayID, workspace: workspace, into: &state)
        gateways[gatewayID] = state
    }

    private func syncApprovalAndRequests(
        in conversation: ConversationModel,
        gatewayID: UUID,
        workspace: BotWorkspace,
        into state: inout TurnActivityGatewayState
    ) {
        guard let key = taskKey(for: conversation) else { return }
        if let approval = conversation.pendingApproval,
           let reqID = approval.requestID ?? approval.gatewayRequestID, !reqID.isEmpty {
            let route: PushNotice.Answer? = if let runID = conversation.live?.runID {
                .init(via: "run", runID: runID)
            } else {
                .init(via: "socket", sessionID: key.sessionID)
            }
            let expiresAt = approval.timeout.map { (approval.askedAt ?? .now).addingTimeInterval($0) }
            state.upsertRequest(.init(
                requestID: reqID,
                key: key,
                kind: .approval,
                title: center.chatTitle(of: conversation, in: workspace),
                bot: botDisplayName(for: conversation, in: workspace),
                face: faceLook(for: conversation, in: workspace),
                command: approval.command,
                expiresAt: expiresAt,
                openedAt: approval.askedAt ?? .now,
                openOnly: approval.smartDenied || approval.isPaymentFill,
                smartDenied: approval.smartDenied,
                surface: approval.isPaymentFill ? PaymentFill.surface : nil,
                answerable: route != nil,
                answer: route
            ), now: .now)
        }
    }

    private static func sanitizedAction(from line: ActivityLine?, fallbackStatus: String? = nil) -> (step: String, short: String) {
        switch line {
        case .starting?:
            return (String(localized: "Starting"), String(localized: "Starting"))
        case .thinking?:
            return (String(localized: "Thinking"), String(localized: "Thinking"))
        case .writing?:
            return (String(localized: "Writing reply"), String(localized: "Writing"))
        case .tool(let symbol, let title, _)?:
            let safeStep: String = if symbol == "terminal" {
                // Never leak shell arguments, paths or tokens into the Live Activity step line.
                String(localized: "Running a command")
            } else {
                TurnActivityState.sanitizedSummary(title, maxBytes: 80) ?? String(localized: "Working")
            }
            return (safeStep, shortWord(forSymbol: symbol))
        case .helpers(let count)?:
            return (String(localized: "Running \(count) helpers"), String(localized: "Helpers"))
        case .waiting(.approval)?:
            return (String(localized: "Waiting for approval"), String(localized: "Confirm"))
        case .waiting(.question)?:
            return (String(localized: "Waiting for reply"), String(localized: "Reply"))
        case .waiting(.key)?:
            return (String(localized: "Needs a password"), String(localized: "Password"))
        case .routine?:
            return (String(localized: "Running routine"), String(localized: "Routine"))
        case .sending?:
            return (String(localized: "Sending"), String(localized: "Sending"))
        case .failed?, nil:
            let safe = TurnActivityState.sanitizedSummary(fallbackStatus, maxBytes: 80) ?? String(localized: "Working")
            return (safe, String(localized: "Working"))
        }
    }

    private static func shortWord(forSymbol symbol: String) -> String {
        switch symbol {
        case "terminal", "chevron.left.forwardslash.chevron.right": String(localized: "Running")
        case "globe", "magnifyingglass", "doc.text.magnifyingglass", "clock.arrow.circlepath": String(localized: "Searching")
        case "doc.text", "doc.richtext", "book.closed": String(localized: "Reading")
        case "square.and.pencil", "pencil.line": String(localized: "Editing")
        case "checklist": String(localized: "Planning")
        case "safari": String(localized: "Browsing")
        case "person.2": String(localized: "Delegating")
        case "brain": String(localized: "Memory")
        case "photo", "film": String(localized: "Creating")
        case "eye": String(localized: "Viewing")
        case "paperplane": String(localized: "Messaging")
        default: String(localized: "Working")
        }
    }

    // MARK: - ActivityKit Updates & Plugin Token Sync

    private func pushActiveUpdate(gatewayID: UUID, workspace: BotWorkspace) {
        guard let snap = gateways[gatewayID]?.snapshot(now: .now) else { return }
        pushState(snap, gatewayID: gatewayID, workspace: workspace)
    }

    private func pushState(_ state: TurnActivityState, gatewayID: UUID, workspace: BotWorkspace) {
        guard let activity = activeActivity(for: gatewayID) else { return }
        pushState(state, to: activity)
    }

    private func pushState(_ state: TurnActivityState, to activity: Activity<TurnActivityAttributes>) {
        let comparable = Self.comparable(state)
        guard lastPushedComparable[activity.id] != comparable else { return }
        lastPushedComparable[activity.id] = comparable
        let id = activity.id
        let staleDate = Self.staleDate(for: state)
        Task { await Self.update(id, to: state, staleDate: staleDate) }
    }

    private func endGatewayActivities(gatewayID: UUID, with state: TurnActivityState?, dismissal: ActivityUIDismissalPolicy) {
        let existing = Activity<TurnActivityAttributes>.activities.filter { $0.attributes.gatewayID == gatewayID }
        for activity in existing {
            let id = activity.id
            lastPushedComparable.removeValue(forKey: id)
            Task { await Self.end(id, with: state, dismissal: dismissal) }
            forget(activity)
        }
    }

    private func activeActivity(for gatewayID: UUID) -> Activity<TurnActivityAttributes>? {
        Activity<TurnActivityAttributes>.activities.first {
            $0.attributes.gatewayID == gatewayID && $0.activityState == .active
        }
    }

    private func openedState(of activity: Activity<TurnActivityAttributes>) -> TurnActivityState {
        activity.content.state.state(
            keys: center.shared.keys(for: activity.attributes.gatewayID),
            token: center.shared.activityToken(creating: false)
        )
    }

    /// Hands the activity's push token and v2 focus to the gateway plugin.
    private func observeToken(of activity: Activity<TurnActivityAttributes>, workspace: BotWorkspace, gatewayID: UUID) {
        let deviceID = center.shared.deviceID
        let activityID = activity.id
        tokenTasks[activityID]?.cancel()
        tokenTasks[activityID] = Task { [weak self, weak workspace] in
            for await data in activity.pushTokenUpdates {
                let token = data.map { String(format: "%02x", $0) }.joined()
                guard let self, let workspace else { return }
                self.pushTokens[activityID] = token
                let focus = self.gateways[gatewayID]?.focus
                    ?? TurnActivityTaskKey(profile: nil, sessionID: activity.attributes.sessionID)
                await self.sendActivityCommand(
                    workspace: workspace,
                    deviceID: deviceID,
                    token: token,
                    focus: focus,
                    activityID: activityID,
                    action: "register"
                )
            }
        }
    }

    private func syncFocusToPlugin(gatewayID: UUID, workspace: BotWorkspace, focus: TurnActivityTaskKey, action: String) {
        guard let activity = activeActivity(for: gatewayID) else { return }
        let deviceID = center.shared.deviceID
        let activityID = activity.id
        let token = pushTokens[activityID]
        Task { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            await self.sendActivityCommand(
                workspace: workspace,
                deviceID: deviceID,
                token: token,
                focus: focus,
                activityID: activityID,
                action: action
            )
        }
    }

    private func sendActivityCommand(
        workspace: BotWorkspace,
        deviceID: String,
        token: String?,
        focus: TurnActivityTaskKey,
        activityID: String,
        action: String
    ) async {
        var payload: [String: JSONValue] = [
            "device_id": .string(deviceID),
            "session_id": .string(focus.sessionID),
            "focus_session_id": .string(focus.sessionID),
            "activity_id": .string(activityID),
            "protocol": .number(2),
            "action": .string(action),
        ]
        if let token { payload["token"] = .string(token) }
        if !focus.profile.isEmpty {
            payload["focus_profile"] = .string(focus.profile)
            payload["profile"] = .string(focus.profile)
        }
        let encoded = (try? String(data: JSONEncoder().encode(JSONValue.object(payload)), encoding: .utf8)) ?? "{}"
        _ = try? await PushResponder.withSocket(workspace) { request in
            try await request("command.dispatch", [
                "name": .string("app-push"),
                "arg": .string("activity " + encoded),
            ])
        }
    }

    private func forget(_ activity: Activity<TurnActivityAttributes>) {
        let activityID = activity.id
        tokenTasks.removeValue(forKey: activityID)?.cancel()
        pushTokens.removeValue(forKey: activityID)
        lastPushedComparable.removeValue(forKey: activityID)
        guard let workspace = center.model?.workspaces[activity.attributes.gatewayID] else { return }
        let deviceID = center.shared.deviceID
        Task {
            _ = try? await PushResponder.withSocket(workspace) { request in
                try await request("command.dispatch", [
                    "name": .string("app-push"),
                    "arg": .string("activity " + Self.json(["device_id": deviceID, "activity_id": activityID, "action": "end"])),
                ])
            }
        }
    }

    // MARK: - Identity Helpers

    private func taskKey(for conversation: ConversationModel) -> TurnActivityTaskKey? {
        guard let session = conversation.sessionID, !session.isEmpty else { return nil }
        return TurnActivityTaskKey(profile: conversation.chatProfile, sessionID: session)
    }

    private func taskKey(forInboxKey rowKey: String, in workspace: BotWorkspace) -> TurnActivityTaskKey? {
        if rowKey.hasPrefix("bot:") {
            let botName = String(rowKey.dropFirst(4))
            let canonical = workspace.roster?.bot(named: botName)?.canonicalSession
            guard let id = canonical?.resolvedID ?? canonical?.id, !id.isEmpty else { return nil }
            return TurnActivityTaskKey(profile: botName, sessionID: id)
        }
        let parsed = ProfileRowKey.parse(rowKey)
        let stored = workspace.session(forKey: rowKey)?.id ?? parsed.lineageID
        guard !stored.isEmpty else { return nil }
        return TurnActivityTaskKey(profile: parsed.profile, sessionID: stored)
    }

    private func titleForInboxKey(_ rowKey: String, in workspace: BotWorkspace) -> String {
        if rowKey.hasPrefix("bot:") {
            let name = String(rowKey.dropFirst(4))
            return workspace.roster?.bot(named: name)?.title ?? name
        }
        if let title = workspace.session(forKey: rowKey)?.title, !title.isEmpty { return title }
        return String(localized: "New Chat")
    }

    private func botNameForInboxKey(_ rowKey: String, in workspace: BotWorkspace) -> String? {
        if rowKey.hasPrefix("bot:") { return String(rowKey.dropFirst(4)) }
        return ProfileRowKey.parse(rowKey).profile
    }

    private func botDisplayName(for conversation: ConversationModel, in workspace: BotWorkspace) -> String? {
        guard let profile = conversation.botName ?? TurnActivityState.normalizeProfile(conversation.chatProfile) else { return nil }
        return workspace.roster?.bot(named: profile)?.title ?? profile
    }

    private func faceLook(for conversation: ConversationModel, in workspace: BotWorkspace) -> FaceLook? {
        guard let profile = conversation.botName ?? TurnActivityState.normalizeProfile(conversation.chatProfile) else { return nil }
        return faceLook(forBotName: profile, in: workspace)
    }

    private func faceLook(forBotName name: String, in workspace: BotWorkspace) -> FaceLook? {
        guard let roster = workspace.roster, let bot = roster.bot(named: name) else { return nil }
        let appearance = roster.appearance(for: bot)
        return appearance.imageURL == nil ? appearance.look : nil
    }

    private static func comparable(_ state: TurnActivityState) -> TurnActivityState {
        var copy = state
        copy.revision = nil
        copy.updatedAt = nil
        return copy
    }

    private static func staleDate(for state: TurnActivityState) -> Date {
        let base = Date.now.addingTimeInterval(900)
        if state.phase == .needsYou, let expires = state.expiresAt, expires > .now {
            return min(base, expires)
        }
        return base
    }

    // Activities aren't Sendable: tasks look them up by id instead of carrying them.
    nonisolated private static func activity(_ id: String) -> Activity<TurnActivityAttributes>? {
        Activity<TurnActivityAttributes>.activities.first { $0.id == id }
    }

    nonisolated private static func end(_ id: String, with state: TurnActivityState?, dismissal: ActivityUIDismissalPolicy) async {
        await activity(id)?.end(state.map { .init(state: .init($0, token: token), staleDate: nil) }, dismissalPolicy: dismissal)
    }

    nonisolated private static func update(_ id: String, to state: TurnActivityState, staleDate: Date?) async {
        let relevance: Double = state.phase == .needsYou ? 100 : 50
        await activity(id)?.update(.init(state: .init(state, token: token), staleDate: staleDate, relevanceScore: relevance))
    }

    /// Marks the states this app writes, so the widget never believes a `local` one from a push.
    nonisolated private static var token: String? { PushShared.current.activityToken(creating: true) }

    private static func json(_ values: [String: String]) -> String {
        (try? String(data: JSONEncoder().encode(values), encoding: .utf8)) ?? "{}"
    }
}
#endif
