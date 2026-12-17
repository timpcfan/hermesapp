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
        var key: TurnActivityTaskKey?
        var startedAt: Date
        let generation = UUID()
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
    private var progressTasks: [String: Task<Void, Never>] = [:]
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
        guard let workspace = center.model?.workspaces[gatewayID] else { return }
        let key = taskKey(for: conversation)
        conversations[ObjectIdentifier(conversation)] = TrackedConversation(
            conversation: conversation, gatewayID: gatewayID, key: key, startedAt: date
        )
        guard let key else { scheduleStart(); return }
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

    func finishWhenReady(in conversation: ConversationModel, turn: AssistantTurn?, ok: Bool) {
        let id = ObjectIdentifier(conversation)
        let finished = Date.now
        let session = conversation.sessionID
        let initial = turn.map { PushCenter.firstLine($0.previewText) } ?? ""
        guard ok, initial.isEmpty, let generation = conversations[id]?.generation, let turnID = turn?.id else {
            turnFinished(in: conversation, ok: ok, result: ok ? initial : nil, at: finished)
            return
        }
        Task { [weak self, weak conversation] in
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, let conversation, self.conversations[id]?.generation == generation,
                      !conversation.isWorking, conversation.sessionID == session else { return }
                if let stored = conversation.latestAssistantTurn, stored.id == turnID {
                    let result = PushCenter.firstLine(stored.previewText)
                    if !result.isEmpty {
                        self.turnFinished(in: conversation, ok: ok, result: result, at: finished)
                        return
                    }
                }
            }
            self?.finishIfCurrent(id, generation: generation, at: finished)
        }
    }

    private func finishIfCurrent(_ id: ObjectIdentifier, generation: UUID, at date: Date) {
        guard let entry = conversations[id], entry.generation == generation,
              let conversation = entry.conversation, !conversation.isWorking else { return }
        turnFinished(in: conversation, ok: true, result: nil, at: date)
    }

    private func turnFinished(in conversation: ConversationModel, ok: Bool, result: String?, at finished: Date) {
        let tracked = conversations.removeValue(forKey: ObjectIdentifier(conversation))
        guard let gatewayID = tracked?.gatewayID ?? center.workspace(of: conversation)?.id,
              let key = tracked?.key ?? taskKey(for: conversation) else { return }
        guard let workspace = center.model?.workspaces[gatewayID] else { return }
        var state = gatewayState(for: gatewayID, workspace: workspace)
        let title = activityTitle(for: conversation, in: workspace)
        let face = faceLook(for: conversation, in: workspace)
        let outcome = state.finishTask(
            key,
            ok: ok,
            result: result,
            title: title,
            bot: botDisplayName(for: conversation, in: workspace),
            face: face,
            startedAt: tracked?.startedAt,
            now: finished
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

        let convKey = taskKey(for: conversation)
        if let old, old.id != approval?.id {
            let oldIDs = Set([old.requestID, old.gatewayRequestID, old.id].compactMap { $0 })
            if state.resolveRequests(oldIDs, for: convKey, now: .now) { changed = true }
        }
        if let approval, let key = convKey,
           let reqID = approval.requestID ?? approval.gatewayRequestID, !reqID.isEmpty {
            let route: PushNotice.Answer? = if let runID = conversation.live?.runID {
                .init(via: "run", runID: runID)
            } else if workspace.bot.backend != nil || workspace.roster?.state.isOnline == true {
                .init(via: "socket", sessionID: key.sessionID)
            } else {
                nil
            }
            let openOnly = approval.smartDenied || approval.isPaymentFill || route == nil
            let expiresAt = approval.timeout.map { (approval.askedAt ?? .now).addingTimeInterval($0) }
            let pending = TurnActivityPendingRequest(
                requestID: reqID,
                key: key,
                kind: .approval,
                title: activityTitle(for: conversation, in: workspace),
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

        let convKey = taskKey(for: conversation)
        let oldIDs = Set(old.map(\.id))
        let newIDs = Set(requests.map(\.id))
        let gone = oldIDs.subtracting(newIDs)
        if !gone.isEmpty, state.resolveRequests(gone, for: convKey, now: .now) { changed = true }

        if let key = convKey {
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
                    title: activityTitle(for: conversation, in: workspace),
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

    func requestsResolved(_ ids: Set<String>, gatewayID: UUID? = nil, for key: TurnActivityTaskKey? = nil) {
        requestsResolved(Array(ids), gatewayID: gatewayID, for: key)
    }

    /// One or more waiting requests settled (answered here or on another device): removes ONLY
    /// those request ids (scoped to `key` when provided so another profile's identical id is never
    /// cleared), then advances to the next pending request, restores focus, or falls back.
    func requestsResolved(_ ids: [String], gatewayID: UUID? = nil, for key: TurnActivityTaskKey? = nil) {
        let idSet = Set(ids.filter { !$0.isEmpty })
        guard !idSet.isEmpty else { return }

        let targetGateways: [UUID] = if let gatewayID { [gatewayID] } else { Array(gateways.keys) }
        for gid in targetGateways {
            guard var state = gateways[gid] else { continue }
            if state.resolveRequests(idSet, for: key, now: .now) {
                gateways[gid] = state
                center.shared.setActivityFocus(state.focus, gateway: gid)
                if let workspace = center.model?.workspaces[gid] {
                    pushActiveUpdate(gatewayID: gid, workspace: workspace)
                }
            }
        }

        // Also reconcile any Live Activity whose current authenticated remote-pushed state still
        // shows one of `ids` (e.g. cold-start wake before `gateways` has an in-memory entry).
        for activity in Activity<TurnActivityAttributes>.activities where gatewayID == nil || activity.attributes.gatewayID == gatewayID {
            let gid = activity.attributes.gatewayID
            if gateways[gid]?.snapshot(now: .now) != nil { continue }
            guard let current = verifiedState(of: activity),
                  let next = current.reconcilingColdStartResolution(
                    requestIDs: idSet,
                    for: key,
                    fallbackSessionID: activity.attributes.sessionID,
                    now: .now
                  ) else { continue }
            let id = activity.id
            guard let token = Self.token else { continue }
            Task { await Self.update(id, to: next, staleDate: Self.staleDate(for: next), token: token) }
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
                title: task.title.isEmpty ? String(localized: "Pilot") : task.title,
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

    /// Fail-closed verification of a Live Activity Allow / Deny intent against the currently active
    /// decrypted activity, display policy, ownership, command completeness, and explicit route.
    func verifyIntentAnswer(
        _ request: TurnActivityIntentRequest,
        now: Date = .now
    ) -> Result<TurnActivityVerifiedAnswer, TurnActivityAnswerRefusal> {
        TurnActivityIntentVerifier.verify(
            request: request,
            activeActivity: activeSnapshot(for: request.gatewayID, now: now),
            coordinator: gateways[request.gatewayID],
            showDetails: center.shared.preferences.showDetails,
            now: now
        )
    }

    private func activeSnapshot(for gatewayID: UUID, now: Date) -> TurnActivityActiveSnapshot? {
        guard let activity = activeActivity(for: gatewayID) else { return nil }
        let isStale = activity.activityState == .stale
            || (activity.content.staleDate.map { $0 <= now } ?? false)
        let verified = activity.content.state.verifiedState(
            keys: center.shared.keys(for: gatewayID),
            token: center.shared.activityToken(creating: false)
        )
        return TurnActivityActiveSnapshot(
            id: activity.id,
            gatewayID: activity.attributes.gatewayID,
            fallbackSessionID: activity.attributes.sessionID,
            isActive: activity.activityState == .active,
            isStale: isStale,
            verifiedState: verified
        )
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
        progressPreferencesChanged()
        for live in Activity<TurnActivityAttributes>.activities where live.activityState == .active {
            let id = live.id, gateway = live.attributes.gatewayID
            if progressTasks[id] == nil {
                observeProgress(of: live)
            } else if live.content.state.sealed != nil {
                Task { await Self.refreshProgress(id: id, gateway: gateway) }
            }
        }
        reconcileAllGateways()
        scheduleStart()
        startForegroundRefreshIfNeeded()
    }

    /// Called after the new preferences have been written to the App Group. Re-registering
    /// the same token changes the mode without requesting a second focus alert.
    func progressPreferencesChanged(for target: UUID? = nil) {
        for live in Activity<TurnActivityAttributes>.activities where live.activityState == .active {
            let gateway = live.attributes.gatewayID
            guard target == nil || target == gateway else { continue }
            guard let workspace = center.model?.workspaces[gateway], live.attributes.displayNonce != nil else { continue }
            if tokenTasks[live.id] == nil {
                observeToken(of: live, workspace: workspace, gatewayID: gateway)
            }
            let focus = gateways[gateway]?.focus ?? center.shared.activityFocus(gateway: gateway)
                ?? TurnActivityTaskKey(profile: nil, sessionID: live.attributes.sessionID)
            syncFocusToPlugin(gatewayID: gateway, workspace: workspace, focus: focus, action: "register")
        }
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
        // New chats often receive a session ID after the working notification.
        let awaitingID = conversations.values.contains { $0.key == nil && $0.conversation?.isWorking == true }
        var nextWait: Double? = awaitingID ? 1 : nil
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
            // Retry on the foreground scheduler if the shared Keychain is temporarily unavailable.
            guard let token = Self.token else {
                nextWait = min(nextWait ?? .infinity, 3)
                continue
            }
            startActivity(gatewayID: gatewayID, workspace: workspace, initialState: snap, token: token)
        }
        startForegroundRefreshIfNeeded()
        return nextWait
    }

    private func startActivity(gatewayID: UUID, workspace: BotWorkspace, initialState: TurnActivityState, token: String) {
        let session = initialState.focusSessionID ?? initialState.sessionID ?? ""
        guard !session.isEmpty else { return }
        var attributes = TurnActivityAttributes(
            gatewayID: gatewayID,
            gatewayName: workspace.bot.name,
            sessionID: session,
            chatTitle: initialState.title ?? String(localized: "Pilot"),
            bot: initialState.bot,
            face: initialState.face
        )
        let nonce = UUID()
        attributes.displayNonce = nonce
        center.shared.pinActivityDisplay(token: token, gateway: gatewayID, nonce: nonce)
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(
                    state: .init(initialState, token: token),
                    staleDate: Self.staleDate(for: initialState),
                    relevanceScore: initialState.phase == .needsYou ? 100 : 50
                ),
                pushType: .token
            )
            lastPushedComparable[activity.id] = Self.comparable(initialState)
            observeProgress(of: activity)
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
            var openRequestKeys = Set<TurnActivityRequestKey>()
            for (_, conv) in workspace.attachedConversations where conv.isWorking {
                if let key = taskKey(for: conv) {
                    activeKeys.insert(key)
                    if let app = conv.pendingApproval, let rid = app.requestID ?? app.gatewayRequestID {
                        openRequestKeys.insert(.init(taskKey: key, requestID: rid))
                    }
                    for req in conv.requests {
                        openRequestKeys.insert(.init(taskKey: key, requestID: req.id))
                    }
                }
            }
            for (rowKey, line) in workspace.activity.lines where line.isLive {
                if let key = taskKey(forInboxKey: rowKey, in: workspace) { activeKeys.insert(key) }
            }
            if var state = gateways[gatewayID], !activeKeys.isEmpty {
                _ = state.reconcile(activeKeys: activeKeys, openRequestKeys: openRequestKeys, now: .now)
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
            if entry.key == nil { conversations[id]?.key = key }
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
        let attachedKeys = Set(conversations.values.filter { $0.gatewayID == gatewayID }.compactMap(\.key))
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
        let title = activityTitle(for: conversation, in: workspace)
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
            } else if workspace.bot.backend != nil || workspace.roster?.state.isOnline == true {
                .init(via: "socket", sessionID: key.sessionID)
            } else {
                nil
            }
            let expiresAt = approval.timeout.map { (approval.askedAt ?? .now).addingTimeInterval($0) }
            state.upsertRequest(.init(
                requestID: reqID,
                key: key,
                kind: .approval,
                title: activityTitle(for: conversation, in: workspace),
                bot: botDisplayName(for: conversation, in: workspace),
                face: faceLook(for: conversation, in: workspace),
                command: approval.command,
                expiresAt: expiresAt,
                openedAt: approval.askedAt ?? .now,
                openOnly: approval.smartDenied || approval.isPaymentFill || route == nil,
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
        // Never suppress the next refresh after a failed credential read, or replace a
        // verified card with a local state that the widget cannot authenticate.
        guard lastPushedComparable[activity.id] != comparable, let token = Self.token else { return }
        lastPushedComparable[activity.id] = comparable
        let id = activity.id
        let staleDate = Self.staleDate(for: state)
        Task { await Self.update(id, to: state, staleDate: staleDate, token: token) }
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

    private func verifiedState(of activity: Activity<TurnActivityAttributes>) -> TurnActivityState? {
        activity.content.state.verifiedState(
            keys: center.shared.keys(for: activity.attributes.gatewayID),
            token: center.shared.activityToken(creating: false)
        )
    }

    // ActivityKit may deliver a sealed snapshot after our local Focus update. As long as
    // iOS gives the app execution time, let the app open it with the installation key.
    // Suspended apps can also run this same path from RefreshProgressIntent.
    private func observeProgress(of activity: Activity<TurnActivityAttributes>) {
        let id = activity.id, gateway = activity.attributes.gatewayID
        guard progressTasks[id] == nil else { return }
        progressTasks[id] = Task { [weak self] in
            defer { self?.progressTasks[id] = nil }
            await Self.monitorProgress(id: id, gateway: gateway)
        }
    }

    nonisolated static func monitorProgress(id: String, gateway: UUID) async {
        guard let live = activity(id), live.attributes.gatewayID == gateway else { return }
        let updates = live.contentUpdates
        await refreshProgress(id: id, gateway: gateway)
        for await value in updates {
            guard !Task.isCancelled else { return }
            if value.state.sealed != nil {
                await refreshProgress(id: id, gateway: gateway)
            }
        }
    }

    nonisolated static func refreshProgress(id: String, gateway: UUID) async {
        guard !Task.isCancelled, let live = activity(id), live.attributes.gatewayID == gateway,
              live.activityState == .active else { return }
        let current = live.content, shared = PushShared.current
        guard let envelope = current.state.sealed, current.state.local == nil, current.state.token == nil,
              current.state.phase == .working, let stale = current.staleDate, stale > .now,
              let installation = shared.gateways.first(where: { $0.value.appID == gateway })?.key,
              let key = try? shared.deviceKey(installation: installation),
              let token = shared.activityToken(creating: false),
              let state = shared.verifiedProgress(envelope, keys: [key], token: token, gateway: gateway,
                                                  nonce: live.attributes.displayNonce, now: .now),
              shared.gateways[installation]?.appID == gateway,
              !Task.isCancelled, live.activityState == .active, stale > .now,
              live.content.staleDate == stale, live.content.state == current.state else { return }
        // Keep the original expiry and relevance. Never echo a local card or replace a request.
        await live.update(.init(state: .init(state, token: token), staleDate: stale,
                                relevanceScore: current.relevanceScore))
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
                    ?? self.center.shared.activityFocus(gateway: gatewayID)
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
        let token = pushTokens[activityID] ?? activity.pushToken?.map { String(format: "%02x", $0) }.joined()
        Task { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            await self.sendActivityCommand(
                workspace: workspace,
                deviceID: deviceID,
                token: token,
                focus: focus,
                activityID: activityID,
                action: token == nil ? "focus" : action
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
        let gateway = workspace.id
        guard !activityID.isEmpty, !Task.isCancelled, !center.shared.isPushStopped(appID: gateway),
              let live = activeActivity(for: gateway), live.id == activityID,
              action == "focus" || token?.isEmpty == false else { return }
        let nonce = live.attributes.displayNonce
        let installation = center.shared.gateways.first(where: { $0.value.appID == gateway })?.key
        let eligible = center.shared.canRequestProgress(gateway: gateway, nonce: nonce, hasToken: token?.isEmpty == false)
        let mode = eligible && center.preferences.liveActivity ? center.preferences.effectiveProgressMode : .strict
        var payload: [String: JSONValue] = [
            "device_id": .string(deviceID),
            "session_id": .string(focus.sessionID),
            "focus_session_id": .string(focus.sessionID),
            "activity_id": .string(activityID),
            "protocol": .number(2),
            "action": .string(action),
        ]
        if let token, !token.isEmpty { payload["token"] = .string(token) }
        if let nonce {
            payload["progress_mode"] = .string(mode.rawValue)
            payload["progress_nonce"] = .string(nonce.uuidString.lowercased())
        }
        if !focus.profile.isEmpty {
            payload["focus_profile"] = .string(focus.profile)
            payload["profile"] = .string(focus.profile)
        }
        let encoded = (try? String(data: JSONEncoder().encode(JSONValue.object(payload)), encoding: .utf8)) ?? "{}"
        let result = try? await PushResponder.withSocket(workspace) { request in
            try await request("command.dispatch", [
                "name": .string("app-push"),
                "arg": .string("activity " + encoded),
            ])
        }
        // The socket can return after a replacement, a privacy change or a gateway removal.
        guard !Task.isCancelled, let nonce, let installation, mode != .strict,
              center.preferences.effectiveProgressMode == mode, center.preferences.liveActivity,
              center.model?.workspaces[gateway] === workspace,
              let current = activeActivity(for: gateway), current.id == activityID,
              current.attributes.displayNonce == nonce, let output = result?["output"]?.stringValue else { return }
        center.shared.pinActivityProgress(output: output, installation: installation, gateway: gateway, nonce: nonce)
    }

    private func forget(_ activity: Activity<TurnActivityAttributes>) {
        let activityID = activity.id
        if let nonce = activity.attributes.displayNonce {
            center.shared.clearActivityProgress(gateway: activity.attributes.gatewayID, nonce: nonce)
        }
        progressTasks.removeValue(forKey: activityID)?.cancel()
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

    private func activityTitle(for conversation: ConversationModel, in workspace: BotWorkspace) -> String {
        if !conversation.isBotChat, let title = TurnActivityState.usefulTitle(center.chatTitle(of: conversation, in: workspace)) {
            return title
        }
        // Only the most recent user row can label this turn. Do not skip a hidden or automated
        // message to find a previous person's prompt.
        var latest = conversation.shownPendingUser
        if latest == nil {
            for item in conversation.rows.reversed() {
                if case .user(let entry) = item { latest = entry; break }
            }
        }
        guard let entry = latest, entry.isFromPerson, !entry.isHidden, !entry.isSteer,
              let line = entry.text.split(whereSeparator: { $0.isNewline }).first,
              let text = TurnActivityState.usefulTitle(String(line)),
              !["<", "[", "{", "/", "```", "MEDIA:", "::"].contains(where: { text.hasPrefix($0) }) else { return "" }
        return text
    }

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
        return String(localized: "Pilot")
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
        guard let state, let token else {
            // Do not leave a stale approval or a working card on screen after the task ends.
            await activity(id)?.end(nil, dismissalPolicy: .immediate)
            return
        }
        await activity(id)?.end(.init(state: .init(state, token: token), staleDate: nil), dismissalPolicy: dismissal)
    }

    nonisolated private static func update(_ id: String, to state: TurnActivityState, staleDate: Date?, token: String) async {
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
