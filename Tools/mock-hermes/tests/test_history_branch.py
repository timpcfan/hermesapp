"""Exercise the app's actual branching transitions without building its UI target.

Branching must not send `omit_messages` on the old gateway protocol, must skip hidden
rows in both the old count and the authority endpoint, must report a missing target
instead of opening a blank new chat, and must refuse the old count when earlier pages
did not all load.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


def declaration(source, signature):
    start = source.index(signature)
    index = source.index("{", start) + 1
    depth = 1
    while depth:
        depth += (source[index] == "{") - (source[index] == "}")
        index += 1
    return source[start:index]


class HistoryBranchTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("xcrun"), "requires Swift")
    def test_branch_requests_and_missing_targets(self):
        conversation = (ROOT / "App/Model/ConversationModel.swift").read_text()
        branch = (ROOT / "Packages/HermesKit/Sources/HermesKit/Transcript/SessionBranch.swift").read_text()
        members = "\n".join(declaration(conversation, signature) for signature in [
            "    func branch(at point: BranchPoint, thenSend text: String? = nil) {",
            "    private static func branchBanner(_ error: any Error) -> HermesError {",
            "    private func loadAllEarlier() async -> Bool {",
        ])
        helper = declaration(branch, "public enum SessionBranch {")
        program = STUBS + "\n" + helper + "\nfinal class Probe {\n" + FIELDS + members + "\n}\n" + RUN
        with tempfile.TemporaryDirectory(prefix="branch-probe-", dir=os.environ.get("TMPDIR")) as temp:
            path = Path(temp) / "main.swift"
            path.write_text(program)
            result = subprocess.run(["xcrun", "swift", str(path)], capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("branch checks passed", result.stdout)


STUBS = r'''
import Foundation
public indirect enum JSONValue {
    case string(String), number(Double), bool(Bool), object([String: JSONValue])
    var stringValue: String? { if case .string(let value) = self { return value }; return nil }
    var numberValue: Double? { if case .number(let value) = self { return value }; return nil }
    subscript(key: String) -> JSONValue? { if case .object(let value) = self { return value[key] }; return nil }
}
public struct SessionMessage: Equatable {
    struct Content: Equatable { var text: String }
    var id: Int?
    var role: String
    var content: Content
    var displayKind: String?
}
enum HermesError: Error, Equatable {
    case invalidResponse(String)
    case server(status: Int, code: String?, message: String?)
    var errorDescription: String? {
        switch self {
        case .invalidResponse(let detail): return detail
        case .server(_, _, let message): return message ?? ""
        }
    }
    static func botMode(_ error: any Error) -> HermesError {
        if let error = error as? HermesError { return error }
        return .server(status: 0, code: nil, message: "\(error)")
    }
}
struct GatewayRPCError: Error { var message: String }
struct SessionMutation {
    struct Refusal: Error { var message: String; var localizedDescription: String { message } }
    var body: (String, String, [String: JSONValue]) async throws -> JSONValue
    func apply(sessionID: String, operation: String, payload: [String: JSONValue]) async throws -> JSONValue {
        try await body(sessionID, operation, payload)
    }
}
struct HermesSession { var stableID: String }
struct DraftBox { var draft = "" }
final class Workspace {
    var draft = DraftBox()
    var startsNewChat = 0
    var opened: [(storedID: String, title: String?, thenSend: String?)] = []
    var sessions: [String: HermesSession] = [:]
    func startNewChat() { startsNewChat += 1; draft = DraftBox() }
    func session(forKey key: String) -> HermesSession? { sessions[key] }
    func openBranch(storedID: String, title: String?, from parent: HermesSession?, thenSend text: String?) {
        opened.append((storedID, title, text))
    }
}
final class Roster {
    var authority = false
    var requests: [(method: String, params: [String: JSONValue])] = []
    var mutationCalls = 0
    var mutationPayload: [String: JSONValue] = [:]
    var branchResult: JSONValue = .object([
        "stored_session_id": .string("stored-1"), "title": .string("Branch"),
    ])
    var mutateResult: JSONValue = .object(["branched_session_id": .string("stored-2")])
    func sessionMutation(profile: String?) async throws -> SessionMutation? {
        guard authority else { return nil }
        return SessionMutation { [weak self] _, operation, payload in
            guard let self else { throw GatewayRPCError(message: "gone") }
            self.mutationCalls += 1
            self.mutationPayload = payload
            _ = operation
            return self.mutateResult
        }
    }
    func request(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        requests.append((method, params))
        return branchResult
    }
}
func row(_ id: Int?, _ role: String, _ text: String, kind: String? = nil) -> SessionMessage {
    SessionMessage(id: id, role: role, content: .init(text: text), displayKind: kind)
}
func waitUntil(_ timeout: Double = 2, _ condition: @escaping () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    return condition()
}
'''

FIELDS = r'''
    typealias BranchPoint = SessionBranch.Point
    var canBranchFromPoint = true
    var gatewayRoster: Roster?
    var gatewayProfile: String? = "default"
    var rawMessages: [SessionMessage] = []
    var workspace: Workspace?
    var banner: HermesError?
    var draft = ""
    var stableKey: String?
    var runtime = "runtime-1"
    var hasEarlierMessages = false
    var loadEarlierPages = 0
    var loadEarlierBody: (() async -> Void)?
    var branchCalls = 0
    func branch() { branchCalls += 1 }
    func ensureRuntime() async throws -> String { runtime }
    @discardableResult
    func loadEarlier() async -> Bool {
        let before = rawMessages.count
        loadEarlierPages += 1
        if let loadEarlierBody { await loadEarlierBody() }
        return rawMessages.count > before || !hasEarlierMessages
    }
    func loadAllPages() async -> Bool { await loadAllEarlier() }
'''

RUN = r'''
Task {
    // 1. Hidden rows never count or become the authority endpoint, and omit_messages is gone.
    let hiddenRows = [
        row(1, "user", "One"),
        row(2, "assistant", "Reply"),
        row(3, "user", "Hidden nudge", kind: "hidden"),
        row(4, "assistant", "", kind: "hidden"),
        row(5, "user", "Next"),
    ]
    do {
        let roster = Roster()
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.rawMessages = hiddenRows
        probe.branch(at: .through("tm2"))
        let requested = await waitUntil { !roster.requests.isEmpty }
        precondition(requested, "old branch request missing")
        let params = roster.requests[0].params
        precondition(Set(params.keys) == ["session_id", "count", "idempotency_key"],
                     "unexpected session.branch params: \(params.keys)")
        precondition(params["omit_messages"] == nil, "session.branch sent omit_messages")
        precondition(params["count"]?.numberValue == 2, "hidden row counted: \(String(describing: params["count"]))")
        precondition(params["session_id"]?.stringValue == "runtime-1")
    }
    do {
        let roster = Roster()
        roster.authority = true
        let workspace = Workspace()
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.workspace = workspace
        probe.rawMessages = hiddenRows
        probe.branch(at: .before("m5"))
        let branched = await waitUntil { roster.mutationCalls == 1 }
        precondition(branched, "authority branch not sent")
        precondition(roster.mutationPayload["through_message_id"]?.numberValue == 2,
                     "hidden row became through_message_id: \(roster.mutationPayload)")
        precondition(workspace.opened.first?.storedID == "stored-2")
    }

    // 2. A missing target is reported, never treated as "before the first message".
    do {
        let roster = Roster()
        roster.authority = true
        let workspace = Workspace()
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.workspace = workspace
        probe.rawMessages = [row(1, "user", "One"), row(2, "assistant", "Reply")]
        probe.branch(at: .through("tm404"), thenSend: "edited")
        let reported = await waitUntil { probe.banner != nil }
        precondition(reported, "missing target reported nothing")
        precondition(workspace.startsNewChat == 0, "missing target opened a blank new chat")
        precondition(workspace.opened.isEmpty && roster.mutationCalls == 0)
        precondition(probe.draft == "edited", "edited text was not kept on failure")
        precondition(probe.banner?.errorDescription == SessionBranch.Failure.messageNotFound.localizedDescription)
    }
    do {
        let roster = Roster()
        let workspace = Workspace()
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.workspace = workspace
        probe.rawMessages = [row(1, "user", "One"), row(2, "assistant", "Reply")]
        probe.branch(at: .before("m404"))
        let legacyReported = await waitUntil { probe.banner != nil }
        precondition(legacyReported, "missing legacy target reported nothing")
        precondition(roster.requests.isEmpty)
        precondition(probe.banner?.errorDescription == SessionBranch.Failure.messageNotFound.localizedDescription)
    }
    // Edit and Resend on the first message still starts a new chat with the edited text.
    do {
        let roster = Roster()
        roster.authority = true
        let workspace = Workspace()
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.workspace = workspace
        probe.rawMessages = [row(1, "user", "One"), row(2, "assistant", "Reply")]
        probe.branch(at: .before("m1"), thenSend: "edited")
        let started = await waitUntil { workspace.startsNewChat == 1 }
        precondition(started, "before-first did not start a new chat")
        precondition(workspace.draft.draft == "edited")
        precondition(roster.mutationCalls == 0)
    }

    // 3. The old count refuses partial history instead of silently branching it.
    do {
        let roster = Roster()
        let workspace = Workspace()
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.workspace = workspace
        probe.rawMessages = [row(1, "user", "One"), row(2, "assistant", "Reply")]
        probe.hasEarlierMessages = true
        probe.branch(at: .through("tm2"), thenSend: "edited")
        let refused = await waitUntil { probe.banner != nil }
        precondition(refused, "incomplete history reported nothing")
        precondition(roster.requests.isEmpty, "old branch used an incomplete count")
        precondition(probe.draft == "edited")
        precondition(probe.banner?.errorDescription == SessionBranch.Failure.incompleteHistory.localizedDescription)
    }
    // An already-loaded authority endpoint can branch without loading earlier pages.
    do {
        let roster = Roster()
        roster.authority = true
        let probe = Probe()
        probe.gatewayRoster = roster
        probe.rawMessages = [row(1, "user", "One"), row(2, "assistant", "Reply")]
        probe.hasEarlierMessages = true
        probe.branch(at: .through("tm2"))
        let authorityBranched = await waitUntil { roster.mutationCalls == 1 }
        precondition(authorityBranched, "authority branch waited for earlier pages")
        precondition(probe.loadEarlierPages == 0, "authority branch fetched earlier pages")
    }
    // loadAllEarlier: failure and more than 50 pages both report incomplete.
    do {
        let probe = Probe()
        probe.rawMessages = [row(1, "user", "One")]
        probe.hasEarlierMessages = true
        let failed = await probe.loadAllPages()
        precondition(failed == false, "failed earlier page reported complete")
        precondition(probe.loadEarlierPages == 1)
    }
    do {
        let probe = Probe()
        probe.rawMessages = [row(1, "user", "One")]
        probe.hasEarlierMessages = true
        probe.loadEarlierBody = {
            let next = (probe.rawMessages.last?.id ?? 0) + 1
            probe.rawMessages.append(row(next, "assistant", "Reply \(next)"))
        }
        let capped = await probe.loadAllPages()
        precondition(capped == false, "50-page cap reported complete")
        precondition(probe.loadEarlierPages == 50, "paged \(probe.loadEarlierPages) times")
        precondition(probe.rawMessages.count == 51)
    }
    do {
        let probe = Probe()
        probe.rawMessages = [row(1, "user", "One")]
        probe.hasEarlierMessages = true
        probe.loadEarlierBody = {
            let next = (probe.rawMessages.last?.id ?? 0) + 1
            probe.rawMessages.append(row(next, "assistant", "Reply \(next)"))
            if probe.loadEarlierPages >= 2 { probe.hasEarlierMessages = false }
        }
        let complete = await probe.loadAllPages()
        precondition(complete == true, "complete history reported incomplete")
        precondition(probe.loadEarlierPages == 2)
    }
    print("branch checks passed")
    exit(0)
}
dispatchMain()
'''


if __name__ == "__main__":
    unittest.main()
