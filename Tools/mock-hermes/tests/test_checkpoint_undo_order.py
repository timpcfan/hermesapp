"""Offline Swift replay of the app's actual whole-checkpoint and transcript methods."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


def method(source, signature):
    start = source.index('    ' + signature)
    return source[start:source.index('\n    }', start) + 6]


def program():
    app = (ROOT / 'App/Model/ConversationModel.swift').read_text()
    checkpoints = (ROOT / 'App/Model/CheckpointsModel.swift').read_text()
    kit = ROOT / 'Packages/HermesKit/Sources/HermesKit'
    mutation = (kit / 'Networking/SessionMutation.swift').read_text()
    visit = ''
    session = '    private(set) var sessionID: String?'
    if session + ' {' in app:
        session = method(app, 'private(set) var sessionID:')
    if 'var checkpointVisit:' in app:
        visit = method(app, 'var checkpointVisit:')
    return '\n'.join([
        SUPPORT, 'enum SessionMutation {', method(mutation, 'public static func storedMessageID('), '}',
        '@MainActor final class Conversation {', session, visit, CHAT,
        method(app, 'func applyUndo('), method(app, 'func dismissUndoneMessage('),
        method(app, 'func runtimeForCheckpoints('), '}',
        CHECKPOINTS, method(checkpoints, 'func restoreAll('), '}', RUN,
    ])


class CheckpointOrderTests(unittest.TestCase):
    def test_undo_order(self):
        with tempfile.TemporaryDirectory(prefix='undo-order-') as folder:
            source = Path(folder) / 'Probe.swift'
            source.write_text(program())
            subprocess.run(['swiftc', '-swift-version', '6', '-parse-as-library', '-warnings-as-errors',
                            str(source), '-o', 'probe'], cwd=folder, check=True, timeout=90)
            result = subprocess.run(['./probe'], cwd=folder, text=True, capture_output=True, timeout=20)
            print(result.stdout, end='')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('undo checks passed', result.stdout)


SUPPORT = r"""
import Foundation
struct Row { var id: Int?; var role: String }
struct Item { let id: String; static func notice(_ n: Notice) -> Self { Item(id: n.id) } }
struct Local { let item: Item }
struct Notice { let id: String, kind: String, text: String }
struct Note { let title = "restored" }
typealias RestoredNote = Note
struct Span { let userID: String, text: String }
struct Point { var date: Date? }
struct Target { let checkpoint = Point() }
struct Result { var success = true; var historyRemoved: Int? = 2; var error: String? }
enum CheckpointFailure { case busy, refused(String); init?(error: any Error) { return nil } }
enum Value { case number(Double) }
struct Mutation {
    func apply(sessionID: String, operation: String, payload: [String:Value]) async throws -> Bool { true }
}
struct Roster { func sessionMutation(profile: String?) async throws -> Mutation? { nil } }
"""

CHAT = r"""
    var checkpointGeneration = 0
    var checkpointRowsGeneration: Int { rowsGeneration }
    var rowsSessionID: String?, runtimeSessionID: String?
    var isWorking = false, isFinishing = false, isSwitchingBotSession = false, isTornDown = false
    var usesGateway = true, gatewayRosterForCheckpoints: Roster?, gatewayProfileForCheckpoints: String?
    var rawMessages: [Row] = [], items: [Item] = [], localItems: [Local] = []
    var draft = "mine", draftReferences = ["quote"], hasUndoneMessage = false
    var hasDraftText: Bool { !draft.isEmpty }
    var draftBeforeUndo: (text: String, references: [String])?
    var restoredNotes: [String:Note] = [:]
    var rowsGeneration = 1, acceptedHistoryRead = 1, historyRead = 2
    var loadEarlierTask: Task<Bool, Never>?, hasEarlierMessages = false
    var offline: [Int] = [], reloads = 0, saves = 0
    func open(_ name: String) {
        sessionID = name
        rowsSessionID = name
        runtimeSessionID = "rt-" + name
        items = (1...4).map { Item(id:"m\($0)") }
        rawMessages = (1...4).map { Row(id:$0, role:$0 % 2 == 0 ? "assistant" : "user") }
        offline = [1,2,3,4]
        draft = "mine-" + name
        rowsGeneration += 1
    }
    func animateRows(_ action: () -> Void) { action() }
    func appendLocal(_ item: Item) { items.append(item) }
    func attachGatewayChat() async -> Bool { false }
    var cacheKey: String? = "scope"
    enum TranscriptCache {
        @MainActor static var removedSession: String?
        @MainActor static func remove(_ key: String, sessionID: String?) { removedSession = sessionID }
    }
    func saveCache() {
        if rawMessages.isEmpty && hasEarlierMessages { return }
        offline = rawMessages.compactMap(\.id)
        saves += 1
    }
    func refreshLocalPromptHistory() {}
    func reload() { reloads += 1 } // follow-up read fails offline
"""

CHECKPOINTS = r"""
@MainActor final class Store {
    let conversation: Conversation? = Conversation()
    var isOnline = true, gatewayName = "test", working: Set<String> = []
    var alert: String?, refusal: String?, sheet: String?
    var diffs: [String:String] = [:], diffFailures: [String:String] = [:]
    var result = Result(), beforeRestore: (() -> Void)?, onRestore: (() -> Void)?
    var calls = 0, drops = 0, failDrop = false
    var removed = [Span(userID: "m3", text: "last")]
    var client: Store? { self }
    func allKey(_ point: Point) -> String { "target" }
    func turnsRemoved(restoring point: Point) -> [Span] { removed }
    func currentHash(of point: Point, runtime: String) async throws -> String { beforeRestore?(); return "hash" }
    func diff(for point: Point) -> String? { "diff" }
    func loadDiff(_ point: Point) async {}
    func restore(sessionID: String, hash: String) async throws -> Result { calls += 1; onRestore?(); return result }
    func dropLastTurn(sessionID: String) async throws { drops += 1; if failDrop { throw CancellationError() } }
    func refresh(force: Bool) async {}
    static func note(result: Result, diff: String?, at date: Date?, turns: Int, planned: Int) -> Note { Note() }
    static func sentence(_ failure: CheckpointFailure) -> String { "failed" }
"""

RUN = r"""
@main struct Run {
    @MainActor static func main() async {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", name)
        }
        for scenario in ["one", "all", "partial", "zero", "failure", "legacy", "switch", "return", "pending", "before", "torn", "refused"] {
            let store = Store(), c = store.conversation!
            c.open("A")
            if ["partial", "all", "switch", "zero"].contains(scenario) {
                store.removed.insert(Span(userID: "m1", text: "first"), at: 0)
            }
            switch scenario {
            case "partial": store.failDrop = true
            case "zero": store.result.historyRemoved = 0
            case "failure": store.result.success = false
            case "legacy": store.result.historyRemoved = nil
            case "switch": store.onRestore = { c.open("B") }
            case "return": store.onRestore = { c.open("B"); c.open("A") }
            case "before": store.beforeRestore = { c.open("B") }
            case "torn": store.onRestore = { c.isTornDown = true }
            case "pending": store.onRestore = { c.isSwitchingBotSession = true }
            case "refused": c.isSwitchingBotSession = true
            default: break
            }
            await store.restoreAll(Target())
            let ids = c.rawMessages.compactMap(\.id)
            if ["switch", "return", "before", "torn", "refused", "failure", "zero"].contains(scenario) {
                check(scenario + " holds current rows", ids == [1,2,3,4] && c.offline == ids && c.items.prefix(4).map(\.id) == ["m1","m2","m3","m4"])
                check(scenario + " preserves draft", c.draft == "mine-" + c.sessionID! && !c.hasUndoneMessage && c.saves == 0)
                check(scenario + " no extra RPC", store.drops == 0 && store.calls == (["before", "refused"].contains(scenario) ? 0 : 1))
                if scenario != "zero" { check(scenario + " no stale notice", c.restoredNotes.isEmpty && c.reloads == 0) }
            } else {
                let expected = scenario == "all" ? [] : [1,2]
                check(scenario + " only confirmed turns leave", ids == expected && c.items.count == expected.count + 1)
                check(scenario + " offline after failed refresh", c.offline == expected && c.saves == 1)
                check(scenario + " fences reads", c.acceptedHistoryRead == c.historyRead)
                check(scenario + " returns prompt", c.draft == (scenario == "all" ? "first" : "last") && c.hasUndoneMessage)
                c.dismissUndoneMessage()
                check(scenario + " draft and quotes", c.draft == "mine-A" && c.draftReferences == ["quote"])
            }
        }
        do {
            let store = Store(), c = store.conversation!
            c.open("A")
            c.draft = ""
            await store.restoreAll(Target())
            check("old quote stays off restored prompt", c.draftReferences.isEmpty)
            c.dismissUndoneMessage()
            check("reference-only draft returns", c.draft.isEmpty && c.draftReferences == ["quote"])
        }
        do {
            let store = Store(), c = store.conversation!
            c.open("A")
            store.onRestore = {
                c.rawMessages += [Row(id:5,role:"user"),Row(id:6,role:"assistant")]
                c.items += [Item(id:"m5"),Item(id:"m6")]
                c.rowsGeneration += 1
            }
            await store.restoreAll(Target())
            check("another device appended during restore", c.rawMessages.last?.id == 6 && c.items.contains { $0.id == "m6" })
            check("uncertain restore leaves draft alone", c.draft == "mine-A" && c.saves == 0 && c.reloads == 1)
        }
        do {
            let store = Store(), c = store.conversation!
            c.open("A")
            c.hasEarlierMessages = true
            store.removed.insert(Span(userID: "m1", text: "first"), at: 0)
            await store.restoreAll(Target())
            check("rewound visible page invalidates only its offline copy", c.hasEarlierMessages && c.rawMessages.isEmpty && Conversation.TranscriptCache.removedSession == "A")
        }
        if failures != 0 { exit(1) }
        print("undo checks passed")
    }
}
"""

if __name__ == '__main__':
    unittest.main()
