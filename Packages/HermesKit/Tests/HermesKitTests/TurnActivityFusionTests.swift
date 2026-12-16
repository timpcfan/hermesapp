import Foundation
import Testing
@testable import HermesKit
@testable import HermesPush

@Suite("Turn Activity Fusion 02")
struct TurnActivityFusionTests {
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

        let v1ApprovalJSON = #"{"phase":"needsYou","command":"pwd","request_id":"a1","expires_at":1792000300}"#
        let v1Approval = try JSONDecoder().decode(TurnActivityState.self, from: Data(v1ApprovalJSON.utf8))
        #expect(v1Approval.version == nil)
        #expect(v1Approval.resolvedSessionID(fallback: "sess_v1") == "sess_v1")
        #expect(v1Approval.canQuickApprove(fallbackSessionID: "sess_v1", hidesDetails: false, isStale: false, at: base))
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
            requestKind: TurnActivityState.RequestKind? = .approval
        ) -> TurnActivityState {
            TurnActivityState(
                phase: .needsYou,
                command: command,
                requestID: requestID,
                expiresAt: expiresAt,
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
        // Invisible bidi override characters are rendered visible on decode/init.
        let bidi = makeApproval(command: "echo \u{202E}txt")
        #expect(bidi.command?.contains("⟨U+202E⟩") == true)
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
