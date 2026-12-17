import Foundation
import Testing
@testable import HermesKit
@testable import HermesPush

@Suite("Turn Activity Fusion 02")
struct TurnActivityFusionTests {
    @Test func sealedProgressCanBeRedisplayedByTheAppOnlyAfterVerification() throws {
        let suite = "pilot.relay.\(UUID().uuidString)"
        let app = PushShared(suiteName: suite)
        defer { app.defaults.removePersistentDomain(forName: suite) }
        let gateway = UUID(), nonce = UUID(), key = PushDeviceKey()
        let token = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        _ = app.remember(installationID: "fixture", appID: gateway, name: "Test")
        app.pinActivityDisplay(token: token, gateway: gateway, nonce: nonce)
        var task = TurnActivityState(phase: .working, step: "Reading files", startedAt: base,
                                     title: "Focused", progress: .init(done: 3, total: 4), version: 2,
                                     sessionID: "second", profile: "blue", focusSessionID: "second", focusProfile: "blue",
                                     updatedAt: base)
        let sealed = try key.seal(task)
        func relay(_ envelope: PushEnvelope, _ keys: [PushDeviceKey], _ challenge: UUID? = nonce) -> TurnActivityState? {
            app.verifiedProgress(envelope, keys: keys, token: token, gateway: gateway, nonce: challenge, now: base)
        }
        #expect(relay(sealed, []) == nil)
        #expect(relay(sealed, [PushDeviceKey()]) == nil)
        #expect(relay(sealed, [key], nil) == nil)
        #expect(relay(sealed, [key], UUID()) == nil)
        let displayed = try #require(relay(sealed, [key]))
        #expect(displayed.progress?.done == 3 && displayed.title == "Focused")
        #expect(displayed.sessionID == "second" && displayed.profile == "blue")
        #expect(displayed.openOnly == true && displayed.answerable == false)
        #expect(app.readOnlyActivity(displayed, token: token, gateway: gateway, nonce: nonce) == displayed)
        task.phase = .needsYou
        task.command = "private"
        let request = try key.seal(task)
        #expect(relay(request, [key]) == nil)
        task.phase = .working
        let mixed = try key.seal(task)
        #expect(relay(mixed, [key]) == nil)
        task.command = nil
        task.sessionID = nil
        let ambiguous = try key.seal(task)
        #expect(relay(ambiguous, [key]) == nil)
        task.sessionID = "second"
        task.focusProfile = "other"
        let crossed = try key.seal(task)
        #expect(relay(crossed, [key]) == nil)
        #expect(app.verifiedProgress(sealed, keys: [key], token: token, gateway: gateway, nonce: nonce,
                                     now: base.addingTimeInterval(901)) == nil)
        app.preferences.showDetails = .never
        #expect(relay(sealed, [key]) == nil)
        app.defaults.set(Data([255]), forKey: "push.preferences")
        #expect(relay(sealed, [key]) == nil)
        app.preferences = PushPreferences()
        app.preferences.liveActivity = false
        #expect(relay(sealed, [key]) == nil)
        app.preferences = PushPreferences()
        app.gateways = [:]
        #expect(relay(sealed, [key]) == nil)
    }

    @Test func displayProofIsLocalReadOnlyAndBoundToOneActivity() throws {
        let suite = "pilot.display.\(UUID().uuidString)"
        let app = PushShared(suiteName: suite)
        defer { app.defaults.removePersistentDomain(forName: suite) }
        let widget = PushShared(suiteName: suite)
        let gateway = UUID(), nonce = UUID()
        let token = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let task = TurnActivityState(phase: .working, step: "Reading files", startedAt: base,
                                     title: "Task", progress: .init(done: 2, total: 4), version: 2,
                                     sessionID: "one", otherCount: 1)
        func show(_ candidate: String?, _ value: TurnActivityState, _ id: UUID, _ challenge: UUID?) -> TurnActivityState? {
            widget.readOnlyActivity(value, token: candidate, gateway: id, nonce: challenge)
        }
        #expect(show(token, task, gateway, nonce) == nil)
        app.pinActivityDisplay(token: token, gateway: gateway, nonce: nonce)
        let display = try #require(show(token, task, gateway, nonce))
        #expect(display.title == task.title && display.step == task.step && display.startedAt == base)
        #expect(display.openOnly == true && display.answerable == false && display.effectiveOtherCount == 1)
        #expect(display.progress == task.progress)
        #expect(show(nil, task, gateway, nonce) == nil)
        #expect(show(Data(repeating: 0, count: 32).base64EncodedString(), task, gateway, nonce) == nil)
        #expect(show(token, task, UUID(), nonce) == nil)
        #expect(show(token, task, gateway, UUID()) == nil)
        #expect(show(token, task, gateway, nil) == nil)
        var request = task
        request.phase = .needsYou
        request.command = "private command"
        #expect(show(token, request, gateway, nonce) == nil)
        request.phase = .done
        #expect(show(token, request, gateway, nonce)?.command == nil)
        app.preferences.showDetails = .never
        #expect(show(token, task, gateway, nonce) == nil)
        app.defaults.set(Data([0xff]), forKey: "push.preferences")
        #expect(show(token, task, gateway, nonce) == nil)
        app.defaults.set(Data(#"{"show_details":"unknown"}"#.utf8), forKey: "push.preferences")
        #expect(show(token, task, gateway, nonce) == nil)
        app.preferences = PushPreferences()
        let next = UUID()
        app.pinActivityDisplay(token: token, gateway: gateway, nonce: next)
        #expect(show(token, task, gateway, nonce) == nil)
        #expect(show(token, task, gateway, next) != nil)
        app.leavePush(appID: gateway)
        #expect(show(token, task, gateway, next) == nil)
    }

    @Test func liveActivityVerificationSeparatesFailuresWithoutTrustingUnverifiedContent() throws {
        let task = TurnActivityState(phase: .working, step: "Reading files", startedAt: base, sessionID: "one")
        let key = PushDeviceKey()
        let sealed = try key.seal(task)
        let invalid = try key.seal(["started_at": "not a date"])
        func verify(_ local: TurnActivityState?, _ token: String?, _ expected: String?,
                    _ envelope: PushEnvelope?, _ keys: [PushDeviceKey]) -> Result<TurnActivityState, TurnActivityVerification.Failure> {
            TurnActivityVerification.open(local: local, token: token, expected: expected, sealed: envelope, keys: keys)
        }
        #expect(verify(task, "ok", "ok", nil, []) == .success(task))
        #expect(verify(task, nil, "ok", nil, []) == .failure(.missingToken))
        #expect(verify(task, "ok", nil, nil, []) == .failure(.tokenUnavailable))
        #expect(verify(task, "old", "ok", nil, []) == .failure(.tokenMismatch))
        #expect(verify(nil, nil, nil, nil, []) == .failure(.empty))
        #expect(verify(nil, nil, nil, sealed, []) == .failure(.keyUnavailable))
        #expect(verify(nil, nil, nil, sealed, [PushDeviceKey()]) == .failure(.decryption))
        #expect(verify(nil, nil, nil, invalid, [key]) == .failure(.decoding))
        #expect(verify(nil, nil, nil, sealed, [PushDeviceKey(), key]) == .success(task))
        let other = TurnActivityState(phase: .needsYou, command: "untrusted")
        #expect(verify(other, "old", "ok", sealed, [key]) == .success(task))
    }

    @Test("A late placeholder cannot erase a task, last success or measured progress")
    func terminalKeepsTaskEvidence() {
        var gateway = TurnActivityGatewayState(gatewayName: "Test")
        let key = TurnActivityTaskKey(profile: "p", sessionID: "one")
        gateway.upsertTask(.init(key: key, title: "整理相册", startedAt: base, step: "Working", shortAction: "Working",
                                 lastStep: "已读取照片", lastStepAt: base, progress: .init(done: 2, total: 3)), now: base)
        gateway.upsertTask(.init(key: key, title: "New Chat", startedAt: base, step: "Working", shortAction: "Working"), now: base)
        let end = gateway.finishTask(key, ok: true, result: nil, title: "New Chat", now: base.addingTimeInterval(92))
        guard case .endActivity(let card) = end else { Issue.record("missing terminal"); return }
        #expect(card.title == "整理相册")
        #expect(card.lastStep == "已读取照片")
        #expect(card.progress?.done == 2)
        #expect(card.result == nil)
    }

    private let base = Date(timeIntervalSince1970: 1_792_000_000)

    @Test("A v2 approval missing the displayed session must never borrow the original activity session")
    func v2ApprovalRequiresItsOwnSession() throws {
        let json = #"{"v":2,"phase":"needsYou","command":"pwd","request_id":"a1","request_kind":"approval","answerable":true,"is_override":false}"#
        let state = try JSONDecoder().decode(TurnActivityState.self, from: Data(json.utf8))
        #expect(state.version == 2)
        #expect(state.resolvedSessionID(fallback: "previous") == nil)
        #expect(!state.canQuickApprove(fallbackSessionID: "previous", hidesDetails: false, isStale: false, at: base))
    }

    @Test("A v2 working state missing session_id never borrows fallback, while legacy v1 approval still works")
    func v2WorkingNeverBorrowsAndV1RemainsCompatible() throws {
        let v2WorkingJSON = #"{"v":2,"phase":"working","step":"Searching files","session_id":"  "}"#
        let v2Working = try JSONDecoder().decode(TurnActivityState.self, from: Data(v2WorkingJSON.utf8))
        #expect(v2Working.resolvedSessionID(fallback: "previous") == nil)

        let v1ApprovalJSON = #"{"phase":"needsYou","command":"pwd","request_id":"a1","expires_at":1792000300,"answer":{"via":"socket","session_id":"sess_v1"}}"#
        let v1Approval = try JSONDecoder().decode(TurnActivityState.self, from: Data(v1ApprovalJSON.utf8))
        #expect(v1Approval.version == nil)
        #expect(v1Approval.resolvedSessionID(fallback: "sess_v1") == "sess_v1")
        #expect(v1Approval.canQuickApprove(fallbackSessionID: "sess_v1", hidesDetails: false, isStale: false, at: base))

        // Missing or mismatched answer route fails closed even on v1.
        let v1NoRouteJSON = #"{"phase":"needsYou","command":"pwd","request_id":"a1","expires_at":1792000300}"#
        let v1NoRoute = try JSONDecoder().decode(TurnActivityState.self, from: Data(v1NoRouteJSON.utf8))
        #expect(!v1NoRoute.canQuickApprove(fallbackSessionID: "sess_v1", hidesDetails: false, isStale: false, at: base))
    }

    // MARK: - Legacy & Protocol Compatibility

    @Test("Legacy v1 plugin payload decodes cleanly without fabricating plan or last step")
    func legacyV1DecodesCleanly() throws {
        let json = #"{"phase":"working","step":"Searching the web","started_at":1792000000,"title":"Weekend trip","gateway":"Studio Mac"}"#
        let state = try JSONDecoder().decode(TurnActivityState.self, from: Data(json.utf8))
        #expect(state.phase == .working)
        #expect(state.version == nil)
        #expect(state.sessionID == nil)
        #expect(state.resolvedSessionID(fallback: "sess_legacy") == "sess_legacy")
        #expect(!state.hasPlan)
        #expect(state.lastStep == nil && state.lastStepAt == nil)
        #expect(state.effectiveOtherCount == 0 && state.others == nil)
        #expect(state.isOverride == nil)
    }

    @Test("v2 state round-trips through device sealing within APNs 4 KB budget")
    func sealedV2RoundTripAndSize() throws {
        let key = PushDeviceKey()
        let state = TurnActivityState(
            phase: .working,
            step: "Searching files",
            startedAt: base,
            title: "Audit workspace",
            progress: .init(done: 2, total: 5),
            gateway: "Studio Mac",
            version: 2,
            sessionID: "sess_b",
            profile: "ops",
            bot: "Ops",
            focusSessionID: "sess_b",
            focusProfile: "ops",
            isOverride: false,
            shortAction: "Searching",
            lastStep: "Read a file",
            lastStepAt: base.addingTimeInterval(45),
            otherCount: 3,
            others: [
                .init(sessionID: "sess_a", profile: nil, bot: nil, title: "Release notes", shortAction: "Editing"),
                .init(sessionID: "sess_c", profile: "writer", bot: "Ada", title: "Blog draft", shortAction: "Thinking"),
            ],
            pendingCount: 0,
            revision: 7,
            updatedAt: base.addingTimeInterval(60)
        )
        let envelope = try key.seal(state)
        let opened = try key.open(TurnActivityState.self, from: envelope)
        #expect(opened == state)

        // Simulate full APNs liveactivity envelope as Relay/convex/validate.ts measures it.
        struct APSContent: Encodable {
            let phase: String
            let sealed: PushEnvelope
        }
        let encodedEnvelope = try JSONEncoder().encode(APSContent(phase: state.phase.rawValue, sealed: envelope))
        // Envelope + ~200 bytes of outer aps fields must stay well under APNs 4096-byte cap.
        #expect(encodedEnvelope.count + 250 < 4096)
    }

    // MARK: - Focus Stability & Multi-Task Selection

    @Test("New turns never drift existing focus and others summary is capped at 2")
    func focusDoesNotDriftAndOthersCapped() {
        var gw = TurnActivityGatewayState(gatewayName: "Studio Mac")
        let keyA = TurnActivityTaskKey(sessionID: "sess_a")
        let keyB = TurnActivityTaskKey(sessionID: "sess_b")
        let keyC = TurnActivityTaskKey(profile: "ops", sessionID: "sess_c")
        let keyD = TurnActivityTaskKey(profile: "writer", sessionID: "sess_d")

        gw.upsertTask(.init(key: keyA, title: "Task A", startedAt: base, step: "Searching the web", shortAction: "Searching"), now: base)
        #expect(gw.focus == keyA)

        gw.upsertTask(.init(key: keyB, title: "Task B", startedAt: base.addingTimeInterval(5), step: "Running a command", shortAction: "Running"), now: base.addingTimeInterval(5))
        #expect(gw.focus == keyA, "starting B must not hijack focus from A")

        gw.upsertTask(.init(key: keyC, title: "Task C", bot: "Ops", startedAt: base.addingTimeInterval(10), step: "Editing files", shortAction: "Editing"), now: base.addingTimeInterval(10))
        gw.upsertTask(.init(key: keyD, title: "Task D", bot: "Ada", startedAt: base.addingTimeInterval(15), step: "Planning", shortAction: "Planning"), now: base.addingTimeInterval(15))
        #expect(gw.focus == keyA)

        let snap = gw.snapshot(now: base.addingTimeInterval(20))
        #expect(snap?.sessionID == "sess_a")
        #expect(snap?.focusSessionID == "sess_a")
        #expect(snap?.otherCount == 3)
        #expect(snap?.others?.count == 2)
        #expect(snap?.others?.map(\.sessionID) == ["sess_b", "sess_c"])

        // User explicitly switches focus to B.
        let focusedB = gw.setFocus(keyB, now: base.addingTimeInterval(21))
        #expect(focusedB)
        let afterFocus = gw.snapshot(now: base.addingTimeInterval(21))
        #expect(afterFocus?.sessionID == "sess_b")
        #expect(afterFocus?.focusSessionID == "sess_b")
        #expect(afterFocus?.otherCount == 3)
        #expect(afterFocus?.others?.map(\.sessionID) == ["sess_a", "sess_c"])
    }

    // MARK: - Priority Override Acceptance Scenario

    @Test("Focus B, A requests approval on top, resolving A restores B without mutating focus")
    func priorityOverrideRestoresFocusB() {
        var gw = TurnActivityGatewayState(gatewayName: "Studio Mac")
        let keyA = TurnActivityTaskKey(profile: "ops", sessionID: "sess_a")
        let keyB = TurnActivityTaskKey(sessionID: "sess_b")

        gw.upsertTask(.init(key: keyA, title: "Deploy A", bot: "Ops", startedAt: base, step: "Running a command", shortAction: "Running"), now: base)
        gw.upsertTask(.init(key: keyB, title: "Analyze B", startedAt: base.addingTimeInterval(3), step: "Reading files", shortAction: "Reading", progress: .init(done: 2, total: 5)), now: base.addingTimeInterval(3))
        let focusedB = gw.setFocus(keyB, now: base.addingTimeInterval(4))
        #expect(focusedB)

        let reqA = TurnActivityPendingRequest(
            requestID: "req_a1",
            key: keyA,
            kind: .approval,
            title: "Deploy A",
            bot: "Ops",
            command: "swift test",
            expiresAt: base.addingTimeInterval(300),
            openedAt: base.addingTimeInterval(10),
            answer: .init(via: "socket", sessionID: "sess_a")
        )
        let addedReq = gw.upsertRequest(reqA, now: base.addingTimeInterval(10))
        #expect(addedReq)
        #expect(gw.focus == keyB, "override must never overwrite underlying focus")

        let duringOverride = gw.snapshot(now: base.addingTimeInterval(11))
        #expect(duringOverride?.phase == .needsYou)
        #expect(duringOverride?.sessionID == "sess_a")
        #expect(duringOverride?.profile == "ops")
        #expect(duringOverride?.requestID == "req_a1")
        #expect(duringOverride?.isOverride == true)
        #expect(duringOverride?.focusSessionID == "sess_b")
        #expect(duringOverride?.focusProfile == nil)
        #expect(duringOverride?.canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base.addingTimeInterval(11)) == true)

        // Resolve ONLY A's request -> B is restored.
        let resolvedA = gw.resolveRequests(["req_a1"], now: base.addingTimeInterval(15))
        #expect(resolvedA)
        let afterResolve = gw.snapshot(now: base.addingTimeInterval(15))
        #expect(afterResolve?.phase == .working)
        #expect(afterResolve?.sessionID == "sess_b")
        #expect(afterResolve?.profile == nil)
        #expect(afterResolve?.isOverride == false)
        #expect(afterResolve?.progress == .init(done: 2, total: 5))
        #expect(afterResolve?.otherCount == 1)
    }

    @Test("When focused B ends during A override, resolving A falls back to running A and ends only on last finish")
    func fallbackWhenFocusEndedDuringOverride() {
        var gw = TurnActivityGatewayState(gatewayName: "Studio Mac")
        let keyA = TurnActivityTaskKey(sessionID: "sess_a")
        let keyB = TurnActivityTaskKey(sessionID: "sess_b")

        gw.upsertTask(.init(key: keyA, title: "Task A", startedAt: base, step: "Running a command", shortAction: "Running"), now: base)
        gw.upsertTask(.init(key: keyB, title: "Task B", startedAt: base.addingTimeInterval(2), step: "Planning", shortAction: "Planning"), now: base.addingTimeInterval(2))
        gw.setFocus(keyB, now: base.addingTimeInterval(3))

        gw.upsertRequest(.init(requestID: "req_a", key: keyA, kind: .approval, title: "Task A", command: "ls -la", expiresAt: base.addingTimeInterval(300), openedAt: base.addingTimeInterval(5)), now: base.addingTimeInterval(5))

        // B finishes while A is waiting -> activity MUST stay alive showing A's request.
        let bOutcome = gw.finishTask(keyB, ok: true, result: "B finished", now: base.addingTimeInterval(8))
        guard case .continueActive(let whileWaiting) = bOutcome else {
            Issue.record("expected activity to stay alive while A still runs")
            return
        }
        #expect(whileWaiting.phase == .needsYou && whileWaiting.sessionID == "sess_a")

        // Now resolve A's request -> falls back to running A (not ended!).
        gw.resolveRequests(["req_a"], now: base.addingTimeInterval(12))
        let resumed = gw.snapshot(now: base.addingTimeInterval(12))
        #expect(resumed?.phase == .working)
        #expect(resumed?.sessionID == "sess_a")
        #expect(resumed?.otherCount == 0)

        // Finally A fails -> LAST task ends activity with true failure state.
        let aOutcome = gw.finishTask(keyA, ok: false, result: "Build failed", now: base.addingTimeInterval(20))
        guard case .endActivity(let terminal) = aOutcome else {
            Issue.record("expected last task finishing to end activity")
            return
        }
        #expect(terminal.phase == .done)
        #expect(terminal.ok == false)
        #expect(terminal.result == "Build failed")
        #expect(terminal.sessionID == "sess_a")
    }

    @Test("Multiple pending requests stay FIFO, expire cleanly, and ignore out-of-order replays")
    func multiRequestFIFOExpiryAndOutOfOrder() {
        var gw = TurnActivityGatewayState(gatewayName: "Studio Mac")
        let keyA = TurnActivityTaskKey(sessionID: "sess_a")
        let keyB = TurnActivityTaskKey(sessionID: "sess_b")
        let keyC = TurnActivityTaskKey(sessionID: "sess_c")

        gw.upsertTask(.init(key: keyB, title: "B", startedAt: base), now: base)
        gw.upsertTask(.init(key: keyA, title: "A", startedAt: base.addingTimeInterval(1)), now: base.addingTimeInterval(1))
        gw.upsertTask(.init(key: keyC, title: "C", startedAt: base.addingTimeInterval(2)), now: base.addingTimeInterval(2))

        let reqA = TurnActivityPendingRequest(requestID: "req_1", key: keyA, kind: .approval, title: "A", command: "git status", expiresAt: base.addingTimeInterval(100), openedAt: base.addingTimeInterval(10))
        let reqC = TurnActivityPendingRequest(requestID: "req_2", key: keyC, kind: .question, title: "C", question: "Keep original?", expiresAt: base.addingTimeInterval(60), openedAt: base.addingTimeInterval(12))
        gw.upsertRequest(reqA, now: base.addingTimeInterval(10))
        gw.upsertRequest(reqC, now: base.addingTimeInterval(12))

        // FIFO: req_1 stays on top even after req_2 arrives.
        let first = gw.snapshot(now: base.addingTimeInterval(15))
        #expect(first?.requestID == "req_1" && first?.pendingCount == 2)

        // Resolve req_1 -> advances to req_2.
        gw.resolveRequests(["req_1"], now: base.addingTimeInterval(20))
        let second = gw.snapshot(now: base.addingTimeInterval(20))
        #expect(second?.requestID == "req_2" && second?.sessionID == "sess_c" && second?.pendingCount == 1)

        // Out-of-order replay of resolved req_1 must be rejected.
        let replayed = gw.upsertRequest(reqA, now: base.addingTimeInterval(21))
        #expect(!replayed)

        // Past req_2's deadline (t+60) -> restores B automatically!
        let afterExpiry = gw.snapshot(now: base.addingTimeInterval(65))
        #expect(afterExpiry?.phase == .working && afterExpiry?.sessionID == "sess_b" && afterExpiry?.pendingCount == 0)
    }

    @Test("Identical session IDs in different profiles remain strictly isolated")
    func crossProfileSessionIsolation() {
        var gw = TurnActivityGatewayState(gatewayName: "Studio Mac")
        let homeKey = TurnActivityTaskKey(profile: nil, sessionID: "shared_sess")
        let opsKey = TurnActivityTaskKey(profile: "ops", sessionID: "shared_sess")

        gw.upsertTask(.init(key: homeKey, title: "Home Chat", startedAt: base, step: "Reading files"), now: base)
        gw.upsertTask(.init(key: opsKey, title: "Ops Chat", bot: "Ops", startedAt: base.addingTimeInterval(5), step: "Running a command"), now: base.addingTimeInterval(5))

        #expect(gw.tasks.count == 2)
        #expect(gw.focus == homeKey)

        // Finishing ops's shared_sess must NOT finish home's shared_sess.
        let outcome = gw.finishTask(opsKey, ok: true, result: "Ops done", now: base.addingTimeInterval(20))
        guard case .continueActive(let remaining) = outcome else {
            Issue.record("home profile session should still be active")
            return
        }
        #expect(remaining.sessionID == "shared_sess")
        #expect(remaining.profile == nil)
        #expect(remaining.title == "Home Chat")
        #expect(remaining.otherCount == 0)
    }

    @Test("Out-of-order stale task updates and reconnect reconciliation behave safely")
    func outOfOrderAndReconcile() {
        var gw = TurnActivityGatewayState(gatewayName: "Studio Mac")
        let keyA = TurnActivityTaskKey(sessionID: "sess_a")
        let keyB = TurnActivityTaskKey(sessionID: "sess_b")

        gw.upsertTask(.init(key: keyA, title: "A", startedAt: base, updatedAt: base.addingTimeInterval(20), step: "Editing files"), now: base.addingTimeInterval(20))
        // Stale earlier timestamp must be ignored.
        let acceptedStale = gw.upsertTask(.init(key: keyA, title: "A", startedAt: base, updatedAt: base.addingTimeInterval(10), step: "Thinking"), now: base.addingTimeInterval(21))
        #expect(!acceptedStale)
        #expect(gw.tasks[keyA]?.step == "Editing files")

        // Finish A, then receive delayed update from the finished turn -> ignored.
        _ = gw.finishTask(keyA, ok: true, result: "Done", now: base.addingTimeInterval(30))
        let acceptedLate = gw.upsertTask(.init(key: keyA, title: "A", startedAt: base, updatedAt: base.addingTimeInterval(25), step: "Late tool"), now: base.addingTimeInterval(31))
        #expect(!acceptedLate)
        #expect(gw.tasks.isEmpty)

        // Genuinely new turn in same session (startedAt > endedAt) is accepted.
        let acceptedNew = gw.upsertTask(.init(key: keyA, title: "A", startedAt: base.addingTimeInterval(40), updatedAt: base.addingTimeInterval(40), step: "Thinking"), now: base.addingTimeInterval(40))
        #expect(acceptedNew)
        gw.upsertTask(.init(key: keyB, title: "B", startedAt: base.addingTimeInterval(42), updatedAt: base.addingTimeInterval(42)), now: base.addingTimeInterval(42))

        // Reconcile after reconnect: only B is still running on gateway.
        let reconciled = gw.reconcile(activeKeys: [keyB], openRequestIDs: [], now: base.addingTimeInterval(50))
        #expect(reconciled)
        #expect(gw.tasks.keys.sorted() == [keyB])
        #expect(gw.focus == keyB)
    }

    // MARK: - Quick Approval Security Policy

    @Test("Quick approval enforces length, truncation, expiry, privacy, stale, payment, risk, and route checks")
    func quickApprovePolicyChecks() {
        func makeApproval(
            command: String? = "git status",
            requestID: String? = "req_1",
            sessionID: String? = "sess_a",
            isOverride: Bool? = false,
            expiresAt: Date? = base.addingTimeInterval(120),
            openOnly: Bool? = nil,
            smartDenied: Bool? = nil,
            surface: String? = nil,
            answerable: Bool? = true,
            routeUncertain: Bool? = nil,
            requestKind: TurnActivityState.RequestKind? = .approval,
            answer: PushNotice.Answer? = .init(via: "socket", sessionID: "sess_a")
        ) -> TurnActivityState {
            TurnActivityState(
                phase: .needsYou,
                command: command,
                requestID: requestID,
                expiresAt: expiresAt,
                answer: answer,
                sessionID: sessionID,
                isOverride: isOverride,
                requestKind: requestKind,
                openOnly: openOnly,
                smartDenied: smartDenied,
                surface: surface,
                answerable: answerable,
                routeUncertain: routeUncertain
            )
        }

        // Valid short command -> allowed.
        #expect(makeApproval().canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Hidden details -> denied.
        #expect(!makeApproval().canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: true, isStale: false, at: base))
        // Stale -> denied.
        #expect(!makeApproval().canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: true, at: base))
        // Expired -> denied.
        #expect(!makeApproval(expiresAt: base.addingTimeInterval(-1)).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Long (>50 chars) -> denied.
        #expect(!makeApproval(command: String(repeating: "a", count: 51)).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Truncated ("…") -> denied.
        #expect(!makeApproval(command: "python3 export…").canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Multiline -> denied.
        #expect(!makeApproval(command: "ls\nrm -rf /").canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Flagged / openOnly / payment fill / unanswerable -> denied.
        #expect(!makeApproval(smartDenied: true).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(openOnly: true).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(surface: PaymentFill.surface).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(command: "Fill payment card 'Visa' on https://a.co").canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(answerable: false).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Uncertain route or unattributed override -> denied.
        #expect(!makeApproval(routeUncertain: true).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(sessionID: nil, isOverride: true).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Question / password -> denied.
        #expect(!makeApproval(requestKind: .question).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Missing / malformed / mismatched answer route -> denied.
        #expect(!makeApproval(answer: nil).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(answer: .init(via: "socket", sessionID: "other_sess")).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(!makeApproval(answer: .init(via: "run", runID: "")).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        #expect(makeApproval(answer: .init(via: "run", runID: "run_42")).canQuickApprove(fallbackSessionID: "sess_b", hidesDetails: false, isStale: false, at: base))
        // Invisible bidi override characters are rendered visible on decode/init.
        let bidi = makeApproval(command: "echo \u{202E}txt")
        #expect(bidi.command?.contains("⟨U+202E⟩") == true)
    }

    // MARK: - Fail-Closed Intent Verification & Execution

    @Test("Fail-closed intent execution blocks both Allow and Deny on every untrusted or mismatched condition without clearing any request")
    func failClosedIntentVerificationAndExecution() async {
        let gwID = UUID()
        let opsKey = TurnActivityTaskKey(profile: "ops", sessionID: "sess_a")
        let homeKey = TurnActivityTaskKey(profile: nil, sessionID: "sess_a")

        func validState(
            sessionID: String? = "sess_a",
            profile: String? = "ops",
            requestID: String? = "req_1",
            command: String? = "git status",
            expiresAt: Date? = base.addingTimeInterval(120),
            route: PushNotice.Answer? = .init(via: "socket", sessionID: "sess_a"),
            openOnly: Bool? = nil,
            smartDenied: Bool? = nil,
            surface: String? = nil,
            answerable: Bool? = true
        ) -> TurnActivityState {
            TurnActivityState(
                phase: .needsYou,
                command: command,
                requestID: requestID,
                expiresAt: expiresAt,
                answer: route,
                version: 2,
                sessionID: sessionID,
                profile: profile,
                focusSessionID: "sess_b",
                focusProfile: nil,
                isOverride: true,
                requestKind: .approval,
                openOnly: openOnly,
                smartDenied: smartDenied,
                surface: surface,
                answerable: answerable,
                routeUncertain: false
            )
        }

        func snapshot(
            id: String = "act-live",
            gatewayID: UUID = gwID,
            isActive: Bool = true,
            isStale: Bool = false,
            state: TurnActivityState? = validState()
        ) -> TurnActivityActiveSnapshot {
            TurnActivityActiveSnapshot(
                id: id,
                gatewayID: gatewayID,
                fallbackSessionID: "sess_b",
                isActive: isActive,
                isStale: isStale,
                verifiedState: state
            )
        }

        func request(
            activityID: String? = "act-live",
            sessionID: String = "sess_a",
            profile: String? = "ops",
            requestID: String = "req_1",
            allow: Bool
        ) -> TurnActivityIntentRequest {
            TurnActivityIntentRequest(
                gatewayID: gwID,
                activityID: activityID,
                sessionID: sessionID,
                profile: profile,
                requestID: requestID,
                allow: allow
            )
        }

        // Coordinator holds BOTH ("ops", "sess_a", "req_1") and ("", "sess_a", "req_1")!
        var coordinator = TurnActivityGatewayState(gatewayName: "Studio Mac")
        coordinator.upsertTask(.init(key: opsKey, title: "Ops A", startedAt: base), now: base)
        coordinator.upsertTask(.init(key: homeKey, title: "Home A", startedAt: base), now: base)
        coordinator.upsertRequest(.init(
            requestID: "req_1", key: opsKey, kind: .approval, title: "Ops A",
            command: "git status", expiresAt: base.addingTimeInterval(120), openedAt: base,
            answer: .init(via: "socket", sessionID: "sess_a")
        ), now: base)
        coordinator.upsertRequest(.init(
            requestID: "req_1", key: homeKey, kind: .approval, title: "Home A",
            command: "pwd", expiresAt: base.addingTimeInterval(120), openedAt: base.addingTimeInterval(1),
            answer: .init(via: "socket", sessionID: "sess_a")
        ), now: base)

        actor Recorder {
            var checked = 0
            var approved: [TurnActivityVerifiedAnswer] = []
            var resolved: [TurnActivityVerifiedAnswer] = []
            var failures: [TurnActivityAnswerError] = []
            func noteCheck() { checked += 1 }
            func noteApprove(_ v: TurnActivityVerifiedAnswer) { approved.append(v) }
            func noteResolve(_ v: TurnActivityVerifiedAnswer) { resolved.append(v) }
            func noteFailure(_ e: TurnActivityAnswerError) { failures.append(e) }
        }

        // Every one of these failure cases must block BOTH allow=true AND allow=false, send nothing,
        // and never call onResolved!
        let badCases: [(String, TurnActivityIntentRequest, TurnActivityActiveSnapshot?, PushPreferences.ShowDetails)] = [
            // Controller / active activity missing
            ("no-active-allow", request(allow: true), nil, .always),
            ("no-active-deny", request(allow: false), nil, .always),
            // Old card (activityID mismatch / missing)
            ("old-card-allow", request(activityID: "act-old", allow: true), snapshot(), .always),
            ("old-card-deny", request(activityID: "act-old", allow: false), snapshot(), .always),
            ("missing-act-id-deny", request(activityID: nil, allow: false), snapshot(), .always),
            // Ended or stale card
            ("inactive-deny", request(allow: false), snapshot(isActive: false), .always),
            ("stale-allow", request(allow: true), snapshot(isStale: true), .always),
            ("stale-deny", request(allow: false), snapshot(isStale: true), .always),
            // Undecryptable / unverified payload
            ("undecryptable-allow", request(allow: true), snapshot(state: nil), .always),
            ("undecryptable-deny", request(allow: false), snapshot(state: nil), .always),
            // Hidden details display policy
            ("hidden-details-allow", request(allow: true), snapshot(), .never),
            ("hidden-details-deny", request(allow: false), snapshot(), .never),
            // Replaced request
            ("replaced-allow", request(requestID: "req_old", allow: true), snapshot(), .always),
            ("replaced-deny", request(requestID: "req_old", allow: false), snapshot(), .always),
            // Expired request
            ("expired-allow", request(allow: true), snapshot(state: validState(expiresAt: base.addingTimeInterval(-1))), .always),
            ("expired-deny", request(allow: false), snapshot(state: validState(expiresAt: base.addingTimeInterval(-1))), .always),
            // Long or truncated command
            ("long-cmd-allow", request(allow: true), snapshot(state: validState(command: String(repeating: "x", count: 55))), .always),
            ("long-cmd-deny", request(allow: false), snapshot(state: validState(command: String(repeating: "x", count: 55))), .always),
            ("clipped-cmd-deny", request(allow: false), snapshot(state: validState(command: "git push…")), .always),
            // Flagged / payment fill
            ("smart-denied-deny", request(allow: false), snapshot(state: validState(smartDenied: true)), .always),
            ("payment-deny", request(allow: false), snapshot(state: validState(surface: PaymentFill.surface)), .always),
            // Profile mismatch (home vs ops)
            ("profile-mismatch-allow", request(profile: nil, allow: true), snapshot(), .always),
            ("profile-mismatch-deny", request(profile: nil, allow: false), snapshot(), .always),
            ("other-profile-deny", request(profile: "writer", allow: false), snapshot(), .always),
            // Missing or wrong route (never guesses socket!)
            ("missing-route-allow", request(allow: true), snapshot(state: validState(route: nil)), .always),
            ("missing-route-deny", request(allow: false), snapshot(state: validState(route: nil)), .always),
            ("wrong-socket-session-deny", request(allow: false), snapshot(state: validState(route: .init(via: "socket", sessionID: "sess_other"))), .always),
            ("empty-run-id-allow", request(allow: true), snapshot(state: validState(route: .init(via: "run", runID: ""))), .always),
            // Missing v2 session_id
            ("missing-v2-session-deny", request(allow: false), snapshot(state: validState(sessionID: nil)), .always),
        ]

        for (label, req, snap, details) in badCases {
            let rec = Recorder()
            let outcome = await TurnActivityAnswerExecutor.execute(
                request: req,
                verify: { r in
                    TurnActivityIntentVerifier.verify(
                        request: r, activeActivity: snap, coordinator: coordinator, showDetails: details, now: base
                    )
                },
                checkApproval: { _ in await rec.noteCheck() },
                approve: { v in await rec.noteApprove(v) },
                onResolved: { v in await rec.noteResolve(v) },
                onFailure: { e in await rec.noteFailure(e) }
            )
            if case .answered = outcome {
                Issue.record("Case \(label) unexpectedly succeeded")
            }
            #expect(await rec.checked == 0, "Case \(label) must not call checkApproval")
            #expect(await rec.approved.isEmpty, "Case \(label) must not call approve")
            #expect(await rec.resolved.isEmpty, "Case \(label) must not resolve or clear any request")
            #expect(await rec.failures.count == 1, "Case \(label) must report refusal")
        }

        // Neither profile's pending request was touched by any refusal!
        #expect(coordinator.pendingRequest(id: "req_1", for: opsKey, at: base) != nil)
        #expect(coordinator.pendingRequest(id: "req_1", for: homeKey, at: base) != nil)
    }

    @Test("Verified run and socket routes execute correctly, enforce network re-check, never fake success, and isolate same-ID cross-profile requests")
    func verifiedExecutionAndCrossProfileRequestIsolation() async {
        let gwID = UUID()
        let opsKey = TurnActivityTaskKey(profile: "ops", sessionID: "sess_a")
        let homeKey = TurnActivityTaskKey(profile: nil, sessionID: "sess_a")

        var coordinator = TurnActivityGatewayState(gatewayName: "Studio Mac")
        coordinator.upsertTask(.init(key: opsKey, title: "Ops A", startedAt: base), now: base)
        coordinator.upsertTask(.init(key: homeKey, title: "Home A", startedAt: base), now: base)
        coordinator.upsertRequest(.init(
            requestID: "req_dup", key: opsKey, kind: .approval, title: "Ops A",
            command: "git status", expiresAt: base.addingTimeInterval(120), openedAt: base,
            answer: .init(via: "run", runID: "run_99")
        ), now: base)
        coordinator.upsertRequest(.init(
            requestID: "req_dup", key: homeKey, kind: .approval, title: "Home A",
            command: "pwd", expiresAt: base.addingTimeInterval(120), openedAt: base.addingTimeInterval(1),
            answer: .init(via: "socket", sessionID: "sess_a")
        ), now: base)

        let opsState = TurnActivityState(
            phase: .needsYou, command: "git status", requestID: "req_dup",
            expiresAt: base.addingTimeInterval(120), answer: .init(via: "run", runID: "run_99"),
            version: 2, sessionID: "sess_a", profile: "ops", requestKind: .approval, answerable: true
        )
        let opsSnap = TurnActivityActiveSnapshot(
            id: "act-1", gatewayID: gwID, fallbackSessionID: "sess_b",
            isActive: true, isStale: false, verifiedState: opsState
        )
        let allowOps = TurnActivityIntentRequest(
            gatewayID: gwID, activityID: "act-1", sessionID: "sess_a", profile: "ops", requestID: "req_dup", allow: true
        )

        // 1. Network re-check fails with gatewayAnswerInApp -> approve and onResolved MUST NOT run!
        var approved = 0
        var resolved = 0
        let blockedByNetwork = await TurnActivityAnswerExecutor.execute(
            request: allowOps,
            verify: { TurnActivityIntentVerifier.verify(request: $0, activeActivity: opsSnap, coordinator: coordinator, showDetails: .always, now: base) },
            checkApproval: { _ in throw TurnActivityAnswerError.gatewayAnswerInApp },
            approve: { _ in approved += 1 },
            onResolved: { _ in resolved += 1 },
            onFailure: { _ in }
        )
        #expect(blockedByNetwork == .refused(.gatewayAnswerInApp))
        #expect(approved == 0 && resolved == 0)

        // 2. Transport failure on approve -> NEVER marks resolved (no fake success)!
        let transportFailed = await TurnActivityAnswerExecutor.execute(
            request: allowOps,
            verify: { TurnActivityIntentVerifier.verify(request: $0, activeActivity: opsSnap, coordinator: coordinator, showDetails: .always, now: base) },
            checkApproval: { _ in },
            approve: { _ in throw TurnActivityAnswerError.transportFailed },
            onResolved: { _ in resolved += 1 },
            onFailure: { _ in }
        )
        #expect(transportFailed == .refused(.transportFailed))
        #expect(resolved == 0)

        // 3. Successful Allow on ops ("run_99") -> checks network, sends run route, resolves ONLY ops's req_dup!
        var seenRoute: PushNotice.Answer?
        var checkedCount = 0
        let succeeded = await TurnActivityAnswerExecutor.execute(
            request: allowOps,
            verify: { TurnActivityIntentVerifier.verify(request: $0, activeActivity: opsSnap, coordinator: coordinator, showDetails: .always, now: base) },
            checkApproval: { v in
                checkedCount += 1
                #expect(v.route == .init(via: "run", runID: "run_99"))
            },
            approve: { v in seenRoute = v.route },
            onResolved: { v in
                coordinator.resolveRequests([v.requestID], for: v.key, now: base.addingTimeInterval(5))
            },
            onFailure: { _ in Issue.record("Unexpected failure") }
        )
        #expect(checkedCount == 1)
        #expect(seenRoute == .init(via: "run", runID: "run_99"))
        if case .answered(let ans) = succeeded {
            #expect(ans.key == opsKey && ans.requestID == "req_dup")
        } else {
            Issue.record("Expected answered outcome")
        }
        // Ops request is resolved, while Home's identical requestID ("req_dup") stays untouched!
        #expect(coordinator.pendingRequest(id: "req_dup", for: opsKey, at: base.addingTimeInterval(5)) == nil)
        #expect(coordinator.pendingRequest(id: "req_dup", for: homeKey, at: base.addingTimeInterval(5)) != nil)

        // 4. Valid Deny on Home ("socket", "sess_a") passes all verification and resolves Home's req_dup.
        let homeState = TurnActivityState(
            phase: .needsYou, command: "pwd", requestID: "req_dup",
            expiresAt: base.addingTimeInterval(120), answer: .init(via: "socket", sessionID: "sess_a"),
            version: 2, sessionID: "sess_a", profile: nil, requestKind: .approval, answerable: true
        )
        let homeSnap = TurnActivityActiveSnapshot(
            id: "act-1", gatewayID: gwID, fallbackSessionID: "sess_b",
            isActive: true, isStale: false, verifiedState: homeState
        )
        let denyHome = TurnActivityIntentRequest(
            gatewayID: gwID, activityID: "act-1", sessionID: "sess_a", profile: nil, requestID: "req_dup", allow: false
        )
        var denyChecked = 0
        var denySent: TurnActivityVerifiedAnswer?
        let denied = await TurnActivityAnswerExecutor.execute(
            request: denyHome,
            verify: { TurnActivityIntentVerifier.verify(request: $0, activeActivity: homeSnap, coordinator: coordinator, showDetails: .always, now: base) },
            checkApproval: { _ in denyChecked += 1 },
            approve: { v in denySent = v },
            onResolved: { v in
                coordinator.resolveRequests([v.requestID], for: v.key, now: base.addingTimeInterval(6))
            },
            onFailure: { _ in Issue.record("Unexpected failure") }
        )
        if case .answered(let ans) = denied {
            #expect(!ans.allow && ans.key == homeKey && ans.route == .init(via: "socket", sessionID: "sess_a"))
        } else {
            Issue.record("Expected verified deny to succeed")
        }
        #expect(denyChecked == 0)
        #expect(denySent?.allow == false)
        #expect(coordinator.pendingRequest(id: "req_dup", for: homeKey, at: base.addingTimeInterval(6)) == nil)
    }

    @Test("Cold-start resolution restores focus without leaking override title, answer, face, progress, or stale others")
    func coldStartResolutionCleansOverrideAndRespectsProfileScope() throws {
        let overrideState = TurnActivityState(
            phase: .needsYou,
            step: "Running a command",
            startedAt: base,
            title: "Task A (Ops)",
            progress: .init(done: 2, total: 4),
            command: "git status",
            requestID: "req_a",
            expiresAt: base.addingTimeInterval(120),
            gateway: "Studio Mac",
            answer: .init(via: "run", runID: "run_a"),
            version: 2,
            sessionID: "sess_a",
            profile: "ops",
            bot: "Ops",
            face: FaceLook(shape: .squircle, color: .defaultViolet, style: .classic),
            focusSessionID: "sess_b",
            focusProfile: nil,
            isOverride: true,
            requestKind: .approval,
            surface: nil,
            answerable: true,
            routeUncertain: false,
            shortAction: "Confirm",
            lastStep: "Read files",
            lastStepAt: base.addingTimeInterval(10),
            otherCount: 2,
            others: [
                .init(sessionID: "sess_b", profile: nil, bot: nil, title: "Task B (Focus)", shortAction: "Writing"),
                .init(sessionID: "sess_c", profile: "writer", bot: "Ada", title: "Task C", shortAction: "Thinking"),
            ],
            pendingCount: 1,
            revision: 4,
            updatedAt: base.addingTimeInterval(15)
        )

        // Wrong profile scope must NOT reconcile A's state!
        #expect(overrideState.reconcilingColdStartResolution(
            requestIDs: ["req_a"],
            for: TurnActivityTaskKey(profile: nil, sessionID: "sess_a"),
            fallbackSessionID: "sess_b",
            now: base.addingTimeInterval(20)
        ) == nil)

        // Correct scope restores focus B cleanly without ANY leftover A metadata or answer route!
        let restored = try #require(overrideState.reconcilingColdStartResolution(
            requestIDs: ["req_a"],
            for: TurnActivityTaskKey(profile: "ops", sessionID: "sess_a"),
            fallbackSessionID: "sess_b",
            now: base.addingTimeInterval(20)
        ))
        #expect(restored.phase == .working)
        #expect(restored.sessionID == "sess_b" && restored.profile == nil)
        #expect(restored.focusSessionID == "sess_b" && restored.focusProfile == nil)
        #expect(restored.isOverride == false)
        #expect(restored.title == "Task B (Focus)")
        #expect(restored.bot == nil && restored.face == nil)
        #expect(restored.progress == nil && restored.startedAt == nil)
        #expect(restored.lastStep == nil && restored.lastStepAt == nil)
        #expect(restored.command == nil && restored.requestID == nil && restored.answer == nil && restored.answerable == nil)
        #expect(restored.pendingCount == 0)
        // B must no longer appear in `others`; A takes its place beside C.
        #expect(restored.otherCount == 2)
        #expect(restored.others?.contains(where: { $0.sessionID == "sess_b" }) == false)
        #expect(restored.others?.contains(where: { $0.sessionID == "sess_a" && $0.profile == "ops" }) == true)
        #expect(restored.others?.contains(where: { $0.sessionID == "sess_c" }) == true)

        // When focus B wasn't in the top-2 `others` preview, title/bot still must NOT inherit A's!
        var hiddenFocusOverride = overrideState
        hiddenFocusOverride.others = [.init(sessionID: "sess_c", profile: "writer", bot: "Ada", title: "Task C", shortAction: "Thinking")]
        let restoredUnknownTitle = try #require(hiddenFocusOverride.reconcilingColdStartResolution(
            requestIDs: ["req_a"], for: TurnActivityTaskKey(profile: "ops", sessionID: "sess_a"),
            fallbackSessionID: "sess_b", now: base.addingTimeInterval(20)
        ))
        #expect(restoredUnknownTitle.sessionID == "sess_b")
        #expect(restoredUnknownTitle.title == nil && restoredUnknownTitle.bot == nil && restoredUnknownTitle.answer == nil)

        // When focus B already ended (`otherCount == 0`), never switch back to ended B — stay on A!
        var endedFocusOverride = overrideState
        endedFocusOverride.otherCount = 0
        endedFocusOverride.others = nil
        let stayedOnA = try #require(endedFocusOverride.reconcilingColdStartResolution(
            requestIDs: ["req_a"], for: TurnActivityTaskKey(profile: "ops", sessionID: "sess_a"),
            fallbackSessionID: "sess_b", now: base.addingTimeInterval(20)
        ))
        #expect(stayedOnA.sessionID == "sess_a" && stayedOnA.profile == "ops")
        #expect(stayedOnA.focusSessionID == "sess_a" && stayedOnA.focusProfile == "ops")
        #expect(stayedOnA.answer == nil && stayedOnA.requestID == nil && stayedOnA.isOverride == false)
    }

    // MARK: - Sanitization

    @Test("Sanitized summaries scrub tokens, secrets, paths and respect UTF-8 byte limits")
    func sanitizationScrubsSecretsAndPaths() {
        let dirty = "Read /Users/alice/.hermes/secrets.env with Bearer sk-1234567890abcdef and token=abc123"
        let clean = TurnActivityState.sanitizedSummary(dirty, maxBytes: 80)
        #expect(clean != nil)
        #expect(!clean!.contains("/Users/alice"))
        #expect(!clean!.contains("sk-1234567890abcdef"))
        #expect(!clean!.contains("abc123"))

        let cjk = String(repeating: "整理照片进度", count: 10)
        let clipped = TurnActivityState.clipUTF8(cjk, maxBytes: 24)
        #expect(clipped.utf8.count <= 24)
        #expect(clipped.hasSuffix("…"))
    }

    // MARK: - Deep Links & PushShared Isolation

    @Test("ChatLink supports optional profile and ActivityListLink validates gateway only")
    func linksRoundTripAndValidate() throws {
        let schemes: Set<String> = ["hermesapp", "hermesapp-dev"]
        let gw = UUID(uuidString: "6F1D2C3B-4A59-4E8F-9A1B-2C3D4E5F6A7B")!

        let profiled = ChatLink(gateway: gw, session: "sess_1", profile: "ops-bot")
        let profiledURL = profiled.url(scheme: "hermesapp-dev")
        #expect(ChatLink(url: profiledURL, acceptedSchemes: schemes) == profiled)

        // Default profile normalizes to nil and keeps 2-param URL.
        let defaultChat = ChatLink(gateway: gw, session: "sess_1", profile: "default")
        #expect(defaultChat.profile == nil)
        let defaultItems = try #require(URLComponents(url: defaultChat.url(scheme: "hermesapp"), resolvingAgainstBaseURL: false)?.queryItems)
        #expect(defaultItems.map(\.name) == ["gateway", "session"])

        // ActivityListLink round-trip & refusal.
        let listLink = ActivityListLink(gateway: gw)
        let listURL = listLink.url(scheme: "hermesapp-dev")
        #expect(listURL.host() == "activities")
        #expect(ActivityListLink(url: listURL, acceptedSchemes: schemes) == listLink)
        #expect(ActivityListLink(url: URL(string: "https://activities?gateway=\(gw.uuidString)")!, acceptedSchemes: schemes) == nil)
        #expect(ActivityListLink(url: URL(string: "hermesapp://activities?gateway=bad")!, acceptedSchemes: schemes) == nil)
        #expect(ActivityListLink(url: URL(string: "hermesapp://activities?gateway=\(gw.uuidString)&focus=sess_1")!, acceptedSchemes: schemes) == listLink)
    }

    @Test("PushShared isolates activityFocus and botFaces per gateway")
    func sharedFocusAndFacesIsolatedPerGateway() {
        let shared = PushShared(suiteName: "fusion-tests-\(UUID().uuidString)")
        let gw1 = UUID(), gw2 = UUID()
        let key1 = TurnActivityTaskKey(profile: "ops", sessionID: "s1")
        let key2 = TurnActivityTaskKey(profile: nil, sessionID: "s2")
        shared.setActivityFocus(key1, gateway: gw1)
        shared.setActivityFocus(key2, gateway: gw2)
        #expect(shared.activityFocus(gateway: gw1) == key1)
        #expect(shared.activityFocus(gateway: gw2) == key2)

        let look = FaceLook(shape: .squircle, color: .defaultViolet, style: .classic)
        shared.setBotFaces(["ops": look], gateway: gw1)
        #expect(shared.botFaces(gateway: gw1)["ops"] == look)
        #expect(shared.botFaces(gateway: gw2).isEmpty)
    }

    @Test("NoticeRouting.knownChat disambiguates identical session IDs by profile")
    func noticeRoutingKnownChatProfileScoped() {
        let routing = NoticeRouting(
            botChats: ["bot_sess": "ops"],
            chatKeys: [
                "shared_id": "shared_id",
                "p:ops:shared_id": "p:ops:shared_id",
            ],
            home: "default"
        )
        #expect(routing.knownChat("shared_id", profile: nil) == .chat("shared_id"))
        #expect(routing.knownChat("shared_id", profile: "ops") == .chat("p:ops:shared_id"))
        #expect(routing.knownChat("bot_sess", profile: "ops") == .bot("ops"))
        #expect(routing.knownChat("unknown_id", profile: "ops") == nil)
    }

    @Test("AppPushClient.setActivity sends v2 focus fields while keeping legacy session_id")
    func appPushClientSetActivityV2() async throws {
        actor Capture {
            var args: [String] = []
            func append(_ s: String) { args.append(s) }
        }
        let capture = Capture()
        let client = AppPushClient { _, params in
            if let arg = params["arg"]?.stringValue { await capture.append(arg) }
            return .object(["type": .string("plugin"), "output": .string(#"{"ok": true}"#)])
        }
        try await client.setActivity(
            deviceID: "dev-1",
            token: "abcdef0123456789abcdef0123456789",
            sessionID: "sess_b",
            activityID: "act-1",
            protocolVersion: 2,
            focusSessionID: "sess_b",
            focusProfile: "ops",
            action: "focus"
        )
        let sent = try #require(await capture.args.first)
        #expect(sent.hasPrefix("activity {"))
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(sent.dropFirst("activity ".count).utf8))
        #expect(json["protocol"]?.doubleValue == 2)
        #expect(json["session_id"]?.stringValue == "sess_b")
        #expect(json["focus_session_id"]?.stringValue == "sess_b")
        #expect(json["focus_profile"]?.stringValue == "ops")
        #expect(json["action"]?.stringValue == "focus")
    }
}
