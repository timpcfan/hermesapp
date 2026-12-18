import Foundation
import Synchronization
import Testing
@testable import HermesKit

@Suite("Prompt history filtering and matching")
struct PromptHistoryMatchingTests {
    private static func readyGate(for text: String) -> PromptHistoryGateState {
        let utf16 = (text as NSString).length
        return PromptHistoryGateState(
            isMainChatComposer: true,
            isFocused: true,
            isEnabled: true,
            caretUTF16: utf16,
            selectionLengthUTF16: 0,
            documentLengthUTF16: utf16
        )
    }

    @Test func matchesCaseSensitivePrefixOnLastLineMostRecentFirstAndSkipsExact() {
        let local = [
            "deploy staging",
            "deploy staging --dry-run",
            "Deploy staging --prod",
            "deploy staging --verbose",
        ]
        // Newest matching non-exact line wins; exact match "deploy staging" is skipped.
        let match1 = PromptHistoryMatcher.match(
            text: "deploy staging",
            gate: Self.readyGate(for: "deploy staging"),
            localEntries: local,
            remoteEntries: ["deploy staging --remote"]
        )
        #expect(match1 == PromptHistorySuggestion(prefix: "deploy staging", suffix: " --dry-run"))

        // Case-sensitive: uppercase prefix only matches uppercase candidate.
        let match2 = PromptHistoryMatcher.match(
            text: "Deploy ",
            gate: Self.readyGate(for: "Deploy "),
            localEntries: local,
            remoteEntries: []
        )
        #expect(match2 == PromptHistorySuggestion(prefix: "Deploy ", suffix: "staging --prod"))

        // Exact match with no longer candidate yields nil.
        let exactOnly = PromptHistoryMatcher.match(
            text: "deploy staging --verbose",
            gate: Self.readyGate(for: "deploy staging --verbose"),
            localEntries: ["deploy staging --verbose"],
            remoteEntries: []
        )
        #expect(exactOnly == nil)
    }

    @Test func prefersCurrentConversationOverRemoteHistory() {
        let match = PromptHistoryMatcher.match(
            text: "run tests",
            gate: Self.readyGate(for: "run tests"),
            localEntries: ["run tests in HermesKit"],
            remoteEntries: ["run tests in remote profile"]
        )
        #expect(match == PromptHistorySuggestion(prefix: "run tests", suffix: " in HermesKit"))
    }

    @Test func matchesEveryLineOfMultiLineHistoryAndPreservesPriorLinesWithChineseAndEmoji() {
        let draft = "第一行保留 🎉\n请帮我检查"
        let remote = [
            "先看概览\n请帮我检查构建日志 🚀\n其他收尾",
            "请帮我检查旧日志",
        ]
        let match = PromptHistoryMatcher.match(
            text: draft,
            gate: Self.readyGate(for: draft),
            localEntries: [],
            remoteEntries: remote
        )
        #expect(match == PromptHistorySuggestion(prefix: "请帮我检查", suffix: "构建日志 🚀"))

        // Trailing newline means empty last line -> no match.
        let trailingNewline = "第一行\n"
        #expect(PromptHistoryMatcher.match(
            text: trailingNewline,
            gate: Self.readyGate(for: trailingNewline),
            localEntries: ["第一行继续"],
            remoteEntries: []
        ) == nil)

        // Never splits inside a multi-scalar ZWJ emoji.
        let family = "👨‍👩‍👧‍👦 一起去旅行"
        #expect(PromptHistoryMatcher.match(
            text: "👨",
            gate: Self.readyGate(for: "👨"),
            localEntries: [family],
            remoteEntries: []
        ) == nil)
        #expect(PromptHistoryMatcher.match(
            text: "👨‍👩‍👧‍👦",
            gate: Self.readyGate(for: "👨‍👩‍👧‍👦"),
            localEntries: [family],
            remoteEntries: []
        ) == PromptHistorySuggestion(prefix: "👨‍👩‍👧‍👦", suffix: " 一起去旅行"))

        // Multi-line entry with multiple matching lines picks the most recent line first,
        // and skips exact match to find an earlier matching line.
        let multiMatch = ["deploy staging\ndeploy production\ndeploy "]
        #expect(PromptHistoryMatcher.match(
            text: "deploy ",
            gate: Self.readyGate(for: "deploy "),
            localEntries: multiMatch,
            remoteEntries: []
        ) == PromptHistorySuggestion(prefix: "deploy ", suffix: "production"))
    }

    @Test func gatesSuppressCompletionForFocusCaretSelectionIMEAndSpecialInputs() {
        let base = "check build"
        let history = ["check build logs"]

        func match(_ mutate: (inout PromptHistoryGateState) -> Void) -> PromptHistorySuggestion? {
            var gate = Self.readyGate(for: base)
            mutate(&gate)
            return PromptHistoryMatcher.match(text: base, gate: gate, localEntries: history, remoteEntries: [])
        }

        #expect(match { _ in } != nil)
        #expect(match { $0.isMainChatComposer = false } == nil)
        #expect(match { $0.isFocused = false } == nil)
        #expect(match { $0.isEnabled = false } == nil)
        #expect(match { $0.caretUTF16 = 3 } == nil)
        #expect(match { $0.selectionLengthUTF16 = 2 } == nil)
        #expect(match { $0.hasMarkedText = true } == nil)
        #expect(match { $0.isMenuOpen = true } == nil)
        #expect(match { $0.hasActiveQuery = true } == nil)
        #expect(match { $0.hasDraftCommand = true } == nil)
        #expect(match { $0.hasReferences = true } == nil)
        #expect(match { $0.hasAttachments = true } == nil)
        #expect(match { $0.isEditingQueued = true } == nil)
        #expect(match { $0.isEditingMessage = true } == nil)
        #expect(match { $0.isReplyingWithQuotes = true } == nil)
        #expect(match { $0.hasHelperSteerTarget = true } == nil)
        #expect(match { $0.isAnsweringRequest = true } == nil)
        #expect(match { $0.isDictatingOrRecording = true } == nil)
        #expect(match { $0.isQuoteCommentOpen = true } == nil)
        #expect(match { $0.isDismissedForCurrentInput = true } == nil)

        // Slash prefix yields to slash commands.
        #expect(PromptHistoryMatcher.match(
            text: "/mod",
            gate: Self.readyGate(for: "/mod"),
            localEntries: ["/model sonnet"],
            remoteEntries: []
        ) == nil)
    }

    @Test func filtersOutAssistantSystemWrappersQuotesAttachmentsToolsAndSensitiveValues() {
        let sensitiveSamples = [
            "use api_key=sk-proj-1234567890abcdefghij",
            "token: ghp_1234567890abcdefghij1234567890abcdef",
            "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123def456",
            "password = superSecretValue123",
            "密码：Abcd123456",
            "https://admin:hunter2pass@db.example.com/app",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAB3NzaC1yc2E",
            "AKIAIOSFODNN7EXAMPLE is my aws key",
            "hermesapp://connect?token=secret1234567890",
        ]
        for sample in sensitiveSamples {
            #expect(PromptHistoryFilter.containsSensitiveValue(sample))
            #expect(!PromptHistoryFilter.isSafePlainUserPrompt(sample))
        }

        // Normal developer prompts remain safe.
        let safeSamples = [
            "Fix the token count display in composer",
            "How does password reset flow work?",
            "请帮我检查构建日志 🚀",
            "Run swift test for HermesKit",
        ]
        for sample in safeSamples {
            #expect(!PromptHistoryFilter.containsSensitiveValue(sample))
            #expect(PromptHistoryFilter.isSafePlainUserPrompt(sample))
        }

        // Reject assistant, tool, hidden, steer, system wrappers, quotes, attachments, and oversized entries.
        let quoted = QuotedReply(quote: "quoted text", message: "follow up").text
        let oversized = String(repeating: "a", count: PromptHistoryFilter.maxEntryCharacters + 1)
        let imageParts = (try? JSONDecoder().decode(
            MessageContent.self,
            from: Data(#"[{"type":"text","text":"with image"},{"type":"image_url","image_url":"data:image/png;base64,AAA"}]"#.utf8)
        )) ?? .none
        let messages: [SessionMessage] = [
            SessionMessage(id: 1, role: "assistant", content: .text("assistant reply")),
            SessionMessage(id: 2, role: "tool", content: .text("tool output"), toolCallID: "c1", toolName: "terminal"),
            SessionMessage(id: 3, role: "user", content: .text("[System: recovery nudge]")),
            SessionMessage(id: 4, role: "user", content: .text(quoted)),
            SessionMessage(id: 5, role: "user", content: imageParts),
            SessionMessage(id: 6, role: "user", content: .text("hidden message"), displayKind: "hidden"),
            SessionMessage(id: 7, role: "user", content: .text("[Cron delivery: daily]\nhello")),
            SessionMessage(id: 8, role: "user", content: .text("api_key=sk-1234567890abcdefghijklmnop")),
            SessionMessage(id: 9, role: "user", content: .text(oversized)),
            SessionMessage(id: 10, role: "user", content: .text("check @file:/tmp/notes.md")),
            SessionMessage(id: 11, role: "user", content: .text("first safe prompt")),
            SessionMessage(id: 12, role: "user", content: .text("second safe prompt")),
        ]
        let extracted = PromptHistoryFilter.localCandidates(from: messages)
        #expect(extracted == ["second safe prompt", "first safe prompt"])
    }

    @Test func sanitizeEntriesEnforces1000EntryCap2000CharLimitAndSecretFiltering() {
        var raw = (0..<1050).map { "prompt item \($0)" }
        raw.insert("password: mySecretPassword123", at: 0)
        raw.insert(String(repeating: "x", count: 2001), at: 1)
        let sanitized = PromptHistoryFilter.sanitizeEntries(raw)
        #expect(sanitized.count == PromptHistoryFilter.maxEntries)
        #expect(sanitized.first == "prompt item 0")
        #expect(sanitized.last == "prompt item 999")
    }

    @Test func localCandidatesFromTranscriptItemsExcludesLocalPendingSteerHiddenDeliveriesAndStructuredParts() {
        var steer = UserEntry(id: "m1", text: "steer text")
        steer.isSteer = true
        var hidden = UserEntry(id: "m2", text: "hidden text")
        hidden.isHidden = true
        var delivered = UserEntry(id: "m3", text: "routine text")
        delivered.delivery = .routine("daily")
        let fromBot = UserEntry(id: "m4", text: "bot msg", sender: AgentSender(name: "Ops", handle: "ops"))
        let withFiles = UserEntry(id: "m5", text: "attached file", fileNames: ["notes.txt"])
        let withSkills = UserEntry(id: "m6", text: "skill prompt", skillNames: ["deploy"])
        let withImages = UserEntry(id: "m7", text: "image prompt", imagePlaceholderCount: 1)
        let localPending = UserEntry(id: "local-1", text: "unconfirmed local prompt")
        let safe = UserEntry(id: "m8", text: "confirmed plain prompt")

        let items: [TranscriptItem] = [
            .user(steer),
            .user(hidden),
            .user(delivered),
            .user(fromBot),
            .user(withFiles),
            .user(withSkills),
            .user(withImages),
            .assistant(AssistantTurn(id: "t1", answer: "assistant answer")),
            .notice(Notice(id: "n1", kind: "model_switch", text: "switched")),
            .user(safe),
            .user(localPending),
        ]
        #expect(PromptHistoryFilter.localCandidates(from: items) == ["confirmed plain prompt"])
    }
}

@Suite("Prompt history IME and shortcut gates")
struct PromptHistoryShortcutTests {
    @Test func macAcceptsBareRightArrowAndEndOnlyWithoutMarkedTextOrModifiers() {
        #expect(PromptHistoryKeyGate.accepts(
            trigger: .rightArrow,
            hasSuggestion: true,
            hasMarkedText: false,
            hasModifierKeys: false
        ))
        #expect(PromptHistoryKeyGate.accepts(
            trigger: .endKey,
            hasSuggestion: true,
            hasMarkedText: false,
            hasModifierKeys: false
        ))
        #expect(!PromptHistoryKeyGate.accepts(
            trigger: .rightArrow,
            hasSuggestion: true,
            hasMarkedText: true,
            hasModifierKeys: false
        ))
        #expect(!PromptHistoryKeyGate.accepts(
            trigger: .rightArrow,
            hasSuggestion: true,
            hasMarkedText: false,
            hasModifierKeys: true
        ))
        #expect(!PromptHistoryKeyGate.accepts(
            trigger: .endKey,
            hasSuggestion: true,
            hasMarkedText: false,
            hasModifierKeys: true
        ))
        #expect(!PromptHistoryKeyGate.accepts(
            trigger: .rightArrow,
            hasSuggestion: false,
            hasMarkedText: false,
            hasModifierKeys: false
        ))
    }

    @Test func escapePriorityDismissesQueryThenCommandThenPromptSuggestion() {
        #expect(ComposerEscape.action(hasQuery: true, hasCommand: true, hasPromptSuggestion: true) == .dismissQuery)
        #expect(ComposerEscape.action(hasQuery: false, hasCommand: true, hasPromptSuggestion: true) == .leaveCommand)
        #expect(ComposerEscape.action(hasQuery: false, hasCommand: false, hasPromptSuggestion: true) == .dismissPromptSuggestion)
        #expect(ComposerEscape.action(hasQuery: false, hasCommand: false, hasPromptSuggestion: false) == .none)
    }
}

@Suite("Prompt history store, isolation, legacy fallback and send deduplication")
struct PromptHistoryStoreTests {
    @Test func coalescesLoadsWithin60SecondsAndRefreshesAfter() async {
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let store = PromptHistoryStore(clock: { clock.withLock { $0 } })
        let scope = PromptHistoryScope(connectionID: "conn-1", profile: "paimon")
        let calls = Mutex<[(String, [String: JSONValue])]>([])

        await store.loadIfNeeded(scope: scope) { method, params in
            calls.withLock { $0.append((method, params)) }
            return .object(["entries": .array([.string("check deploy"), .string("api_key=sk-1234567890abcdefghijklmnop")])])
        }
        let firstCalls = calls.withLock { $0 }
        #expect(firstCalls.count == 1)
        #expect(firstCalls[0].0 == "prompt.history.list")
        #expect(firstCalls[0].1 == ["profile": .string("paimon")])
        #expect(await store.entries(for: scope) == ["check deploy"])

        // Within 60s -> coalesced, zero new requests.
        clock.withLock { $0 = $0.addingTimeInterval(59) }
        await store.loadIfNeeded(scope: scope) { method, params in
            calls.withLock { $0.append((method, params)) }
            return .object(["entries": .array([.string("later")])])
        }
        #expect(calls.withLock { $0.count } == 1)

        // Past 60s -> refreshes once.
        clock.withLock { $0 = $0.addingTimeInterval(2) }
        await store.loadIfNeeded(scope: scope) { method, params in
            calls.withLock { $0.append((method, params)) }
            return .object(["entries": .array([.string("refreshed entry")])])
        }
        #expect(calls.withLock { $0.count } == 2)
        #expect(await store.entries(for: scope) == ["refreshed entry"])
    }

    @Test func rejectsCrossProfileLateResponseAndClearsOnSwitchOrDisconnect() async {
        let store = PromptHistoryStore()
        let scopeA = PromptHistoryScope(connectionID: "conn-1", profile: "alpha")
        let scopeB = PromptHistoryScope(connectionID: "conn-1", profile: "beta")

        let gateA = AsyncGate()
        let loadA = Task {
            await store.loadIfNeeded(scope: scopeA) { _, _ in
                await gateA.wait()
                return .object(["entries": .array([.string("alpha secret history")])])
            }
        }
        await gateA.waitUntilEntered()

        // Switch to profile B before A responds.
        await store.loadIfNeeded(scope: scopeB) { _, _ in
            return .object(["entries": .array([.string("beta prompt")])])
        }
        #expect(await store.entries(for: scopeB) == ["beta prompt"])
        #expect(await store.entries(for: scopeA).isEmpty)

        // Release A's late response: must be rejected and never pollute B or revive A.
        await gateA.release()
        _ = await loadA.value

        #expect(await store.entries(for: scopeB) == ["beta prompt"])
        #expect(await store.entries(for: scopeA).isEmpty)

        // Disconnect clears all cached entries.
        await store.clear()
        #expect(await store.entries(for: scopeB).isEmpty)
    }

    @Test func rejectsCrossConnectionLateResponseAfterReconnect() async {
        let store = PromptHistoryStore()
        let conn1 = PromptHistoryScope(connectionID: "conn-1|gen-1", profile: "paimon")
        let conn2 = PromptHistoryScope(connectionID: "conn-1|gen-2", profile: "paimon")

        let gate1 = AsyncGate()
        let load1 = Task {
            await store.loadIfNeeded(scope: conn1) { _, _ in
                await gate1.wait()
                return .object(["entries": .array([.string("stale connection prompt")])])
            }
        }
        await gate1.waitUntilEntered()

        await store.clear()
        await store.loadIfNeeded(scope: conn2) { _, _ in
            return .object(["entries": .array([.string("fresh connection prompt")])])
        }
        await gate1.release()
        _ = await load1.value

        #expect(await store.entries(for: conn2) == ["fresh connection prompt"])
        #expect(await store.entries(for: conn1).isEmpty)
    }

    @Test func legacyGatewayAndPermissionRefusalSilentlySuppressWithoutBorrowingDefault() async {
        let store = PromptHistoryStore()
        let legacyScope = PromptHistoryScope(connectionID: "conn-legacy", profile: "paimon")
        let legacyCalls = Mutex(0)
        await store.loadIfNeeded(scope: legacyScope) { _, _ in
            legacyCalls.withLock { $0 += 1 }
            throw GatewayRPCError(code: -32601, message: "Method not found")
        }
        #expect(legacyCalls.withLock { $0 } == 1)
        #expect(await store.entries(for: legacyScope).isEmpty)

        // Subsequent load and add on the same legacy connection are suppressed.
        await store.loadIfNeeded(scope: legacyScope) { _, _ in
            legacyCalls.withLock { $0 += 1 }
            return .object(["entries": .array([.string("should not run")])])
        }
        await store.recordAcceptedSend(text: "hello world", route: legacyScope, submissionID: "sub-legacy") { _, _ in
            legacyCalls.withLock { $0 += 1 }
            return .object(["ok": .bool(true), "remembered": .bool(true)])
        }
        #expect(legacyCalls.withLock { $0 } == 1)

        // Permission / owner refusal on profile B suppresses B without ever borrowing "default".
        let forbiddenScope = PromptHistoryScope(connectionID: "conn-auth", profile: "restricted")
        let requestedProfiles = Mutex<[String?]>([])
        await store.loadIfNeeded(scope: forbiddenScope) { _, params in
            requestedProfiles.withLock { $0.append(params["profile"]?.stringValue) }
            throw GatewayRPCError(code: 4001, message: "Permission denied", data: .object(["reason": .string("permission_denied")]))
        }
        await store.loadIfNeeded(scope: forbiddenScope) { _, params in
            requestedProfiles.withLock { $0.append(params["profile"]?.stringValue) }
            return .object(["entries": .array([])])
        }
        #expect(requestedProfiles.withLock { $0 } == ["restricted"])
        #expect(await store.entries(for: forbiddenScope).isEmpty)

        // Profile mismatch / not found also suppresses without falling back to default.
        let mismatchScope = PromptHistoryScope(connectionID: "conn-auth", profile: "foreign")
        let mismatchCalls = Mutex(0)
        await store.loadIfNeeded(scope: mismatchScope) { _, _ in
            mismatchCalls.withLock { $0 += 1 }
            throw GatewayRPCError(code: 4001, message: "Profile mismatch", data: .object(["reason": .string("profile_mismatch")]))
        }
        await store.loadIfNeeded(scope: mismatchScope) { _, _ in
            mismatchCalls.withLock { $0 += 1 }
            return .object(["entries": .array([])])
        }
        #expect(mismatchCalls.withLock { $0 } == 1)

        // Owner / 4003 / 4064 errors are classified as forbiddenOrUnavailable.
        #expect(PromptHistoryRPC.classifyFailure(GatewayRPCError(code: 4003, message: "Forbidden")) == .forbiddenOrUnavailable)
        #expect(PromptHistoryRPC.classifyFailure(GatewayRPCError(code: 4064, message: "Profile not found")) == .forbiddenOrUnavailable)
        #expect(PromptHistoryRPC.classifyFailure(GatewayRPCError(code: 4001, message: "Owner only", data: .object(["reason": .string("not_owner")]))) == .forbiddenOrUnavailable)
        #expect(PromptHistoryRPC.classifyFailure(GatewayRPCError(code: -32601, message: "Method not found")) == .unsupportedByGateway)
    }

    @Test func recordsAcceptedHandTypedSendOnceBoundToRouteAndSkipsRememberedFalseOrSensitive() async {
        let store = PromptHistoryStore()
        let scopeA = PromptHistoryScope(connectionID: "conn-1", profile: "alpha")
        let scopeB = PromptHistoryScope(connectionID: "conn-1", profile: "beta")
        await store.activate(scope: scopeA)

        let added = Mutex<[(String?, String?)]>([])
        // Duplicate confirmations for the same submissionID only write once.
        let first = await store.recordAcceptedSend(text: "check release notes", route: scopeA, submissionID: "msg-1") { method, params in
            #expect(method == "prompt.history.add")
            added.withLock { $0.append((params["profile"]?.stringValue, params["text"]?.stringValue)) }
            return .object(["ok": .bool(true), "remembered": .bool(true)])
        }
        let duplicate = await store.recordAcceptedSend(text: "check release notes", route: scopeA, submissionID: "msg-1") { _, params in
            added.withLock { $0.append((params["profile"]?.stringValue, params["text"]?.stringValue)) }
            return .object(["ok": .bool(true), "remembered": .bool(true)])
        }
        #expect(first == .remembered)
        #expect(duplicate == .fallback)
        let afterFirst = added.withLock { $0 }
        #expect(afterFirst.count == 1)
        #expect(afterFirst[0].0 == "alpha")
        #expect(afterFirst[0].1 == "check release notes")
        #expect(await store.entries(for: scopeA) == ["check release notes"])

        // remembered=false must NOT be echoed into local memory cache.
        let unremembered = await store.recordAcceptedSend(text: "policy skipped prompt", route: scopeA, submissionID: "msg-2") { _, params in
            added.withLock { $0.append((params["profile"]?.stringValue, params["text"]?.stringValue)) }
            return .object(["ok": .bool(true), "remembered": .bool(false)])
        }
        #expect(unremembered == .declined)
        #expect(added.withLock { $0.count } == 2)
        #expect(await store.entries(for: scopeA) == ["check release notes"])

        // Sensitive prompt must NEVER be sent to prompt.history.add.
        let sensitive = await store.recordAcceptedSend(text: "api_key=sk-1234567890abcdefghijklmnop", route: scopeA, submissionID: "msg-3") { _, _ in
            added.withLock { $0.append(("unexpected", "unexpected")) }
            return .object(["ok": .bool(true), "remembered": .bool(true)])
        }
        #expect(sensitive == .fallback)
        #expect(added.withLock { $0.count } == 2)

        // Switching to scopeB while scopeA send finishes still sends to route scopeA,
        // and does NOT echo into scopeB's cache.
        await store.activate(scope: scopeB)
        let crossScope = await store.recordAcceptedSend(text: "sent from alpha", route: scopeA, submissionID: "msg-4") { _, params in
            added.withLock { $0.append((params["profile"]?.stringValue, params["text"]?.stringValue)) }
            return .object(["ok": .bool(true), "remembered": .bool(true)])
        }
        #expect(crossScope == .remembered)
        #expect(added.withLock { $0.last?.0 } == "alpha")
        #expect(await store.entries(for: scopeB).isEmpty)
    }
}

private actor AsyncGate {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enterWaiter = $0 }
    }

    func wait() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if released { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
