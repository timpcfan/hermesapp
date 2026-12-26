"""The same receipt must settle the same turn at completion and during a later reload."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


def declaration(source, signature):
    start = source.index(signature)
    indent = signature[:len(signature) - len(signature.lstrip())]
    end = source.index('\n' + indent + '}', start) + len(indent) + 2
    return source[start:end]


def program(root):
    kit = root / 'Packages/HermesKit/Sources/HermesKit'
    app = (root / 'App/Model/ConversationModel.swift').read_text()
    builder = (kit / 'Transcript/Transcript.swift').read_text()
    # Exercise the actual completion predicate, including the nil-receipt fallback.
    marker = app.index('// By the rows Hermes said it stored the turn in')
    start = app.index('guard ', marker) + len('guard ')
    condition = app[start:app.index(' else { continue }', start)]
    rebuild_handover = next(line for line in app.splitlines() if 'handOverIdentity(shown: stored.shown' in line)
    finish_handover = next(line for line in app.splitlines() if 'handOverIdentity(shown: shownRows' in line)
    return '\n'.join([
        (kit / 'Support/JSONValue.swift').read_text(), TYPES,
        declaration((kit / 'Networking/GatewaySocket.swift').read_text(), 'public struct GatewayEvent:'),
        declaration((kit / 'Transcript/LiveTurn.swift').read_text(), 'public struct EventReplay:'),
        (kit / 'Transcript/ReplayCursor.swift').read_text(),
        'public enum TranscriptBuilder {',
        declaration(builder, '    public static func holdsTurn('),
        '}',
        (kit / 'Transcript/PersistedTurn.swift').read_text(),
        (kit / 'Transcript/TurnPlacement.swift').read_text(),
        (kit / 'Transcript/IdentityHandOver.swift').read_text(),
        'enum SessionMutation {',
        declaration((kit / 'Networking/SessionMutation.swift').read_text(), '    public static func storedMessageID('),
        '}',
        'final class Probe {', declaration(app, '    private struct HeldTurn {'),
        '    var items: [TranscriptItem] = [], rowAliases: [String: String] = [:]',
        EXTRAS,
        declaration(app, '    private struct TurnOverlay {'),
        declaration(app, '    private struct ToolOverlay {'),
        declaration(app, '    private func storedTurnRange('),
        declaration(app, '    private func carryOverExtras('),
        declaration(app, '    private func applyOverlays('),
        declaration(app, '    private func handOverIdentity('),

        '    func handover(_ receipt: PersistedTurn, existing: Set<String>) {',
        '        let stored = HeldTurn(shown: [.assistant(AssistantTurn(id: "live"))], after: 9, before: [], persisted: receipt, endUnheard: false)',
        rebuild_handover,
        '    }',
        '    func finishHandover(_ receipt: PersistedTurn, existing: Set<String>) {',
        '        let shownRows: [TranscriptItem] = [.assistant(AssistantTurn(id: "live"))]',
        '        let rowsBefore: Set<String>? = []',
        '        let finished = HeldTurn(shown: shownRows, after: 9, before: rowsBefore, persisted: receipt, endUnheard: false)',
        '        _ = finished',
        finish_handover,
        '    }',
        '    static func stored(_ receipt: PersistedTurn?, _ messages: [SessionMessage], stoppedByUser: Bool = false) -> (Bool, Bool) {',
        '        let finished = HeldTurn(shown: [], after: 9, persisted: receipt, endUnheard: false)',
        '        let fetched = Page(messages: messages), newestBefore = finished.after',
        '        return ((' + condition + '), finished.isStored(in: messages))',
        '    }', '}', RUN,
    ])


class PartialTurnReceiptTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which('swiftc'), 'requires Swift')
    def test_receipt_and_replay(self):
        with tempfile.TemporaryDirectory(prefix='partial-receipt-') as tmp:
            source = Path(tmp) / 'Probe.swift'
            source.write_text(program(ROOT))
            binary = Path(tmp) / 'probe'
            build = subprocess.run(['swiftc', '-swift-version', '6', '-warnings-as-errors',
                                    '-parse-as-library', str(source), '-o', str(binary)],
                                   text=True, capture_output=True, timeout=90)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            run = subprocess.run([str(binary)], text=True, capture_output=True, timeout=20)
        print(run.stdout, end='')
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn('receipt checks passed', run.stdout)


TYPES = r"""
public struct SessionMessage: Sendable {
    var id: Int?
    var role: String
    var displayKind: String?
    var toolCalls: [String] = []
}
struct Page { var messages: [SessionMessage] }
struct SettledQuestion: Equatable { let id: String }
typealias PlanItem = String
typealias ModelsProgress = String
typealias TokenUsage = Int
typealias ToolRisk = String
struct Tool: Equatable { var callID: String?, diff: String?, output: String?, risk: String?, result: String?; enum Status { case failed }; var status: Status? }
enum Step: Equatable { case tool(Tool), other }
public struct Entry { let id: String; var isSteer = false; var isFromPerson = true }
public struct AssistantTurn: Equatable {
    var usage: Int?, review: String?, warning: String?, models: String?, replyMessageID: Int?
    var id: String, answer = "", steps: [Step] = [], plan: [String] = [], questions: [SettledQuestion] = []
    enum State { case complete, stopped }
    var state = State.complete
}
public enum TranscriptItem {
    case user(Entry), assistant(AssistantTurn), notice(String)
    var id: String {
        switch self { case let .user(q): q.id; case let .assistant(a): a.id; case let .notice(id): id }
    }
}
"""

EXTRAS = r"""
    private var turnOverlays: [String: TurnOverlay] = [:], toolOverlays: [String: ToolOverlay] = [:], toolOverlayOrder: [String] = []
    private static let maxOverlayOutput = 65536, maxToolOverlays = 10
    func extras(_ held: Bool, _ receipt: PersistedTurn) {
        let live = AssistantTurn(usage: 15, warning: "first only", id: "live", plan: ["first-plan"])
        if held { carryOverExtras(from: live, persisted: receipt, heldAs: live.id) }
        else { carryOverExtras(from: live, persisted: receipt, stopped: true) }
    }
    func state(_ id: String) -> (Int?, String?, Bool) {
        let o = turnOverlays[id];return (o?.usage, o?.warning, o?.stopped ?? false)
    }
    func plan(_ id: String) -> [String] { turnOverlays[id]?.plan ?? [] }
"""

RUN = r"""
@main struct Checks {
    static func main() {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", name)
        }
        let user = SessionMessage(id: 10, role: "user")
        let next = SessionMessage(id: 12, role: "user")
        let later = SessionMessage(id: 13, role: "assistant")
        let own = SessionMessage(id: 11, role: "assistant")
        let pending = [user, next, later]
        let arrived = [user, own, next, later]
        let receipt = PersistedTurn(userRowID: 10, rowIDs: [10])
        let exact = PersistedTurn(userRowID: 10, rowIDs: [10, 11], finalAssistantRowID: 11, complete: true)
        check("other turn cannot settle user 10", Probe.stored(receipt, pending) == (false, false))
        check("absent anchor waits", Probe.stored(receipt, [next, later]) == (false, false))
        check("only own answer in the earlier turn", Probe.stored(receipt, [user, own, next]) == (true, true))
        check("late reply before user 12", Probe.stored(receipt, arrived) == (true, true))
        check("own tool call is incomplete", Probe.stored(receipt, [user, SessionMessage(id: 11, role: "assistant", toolCalls: ["call"]), next, later]) == (false, false))
        check("unrelated failure", Probe.stored(receipt, [user, next, SessionMessage(id: 13, role: "user", displayKind: "failed_turn")]) == (false, false))
        check("steer remains in turn", Probe.stored(receipt, [user, SessionMessage(id: 11, role: "user", displayKind: "steer"), later]) == (true, true))
        check("stopped waits for own user", !Probe.stored(receipt, [next], stoppedByUser: true).0)
        check("stopped with own user", Probe.stored(receipt, [user], stoppedByUser: true).0)
        check("final ID outranks another answer", Probe.stored(exact, pending) == (false, false))
        check("final lands", Probe.stored(exact, arrived) == (true, true))
        check("legacy fallback", Probe.stored(nil, [user, own]) == (true, true))
        check("receipt alone remains inconclusive", receipt.isStored(in: pending) == nil)
        let complete = GatewayEvent(type: "message.complete", sessionID: "s", seq: 41, payload: .object([
            "persisted_turn": .object(["user_row_id": .number(10), "row_ids": .array([.number(10)]), "complete": .bool(false)])
        ]), replayEpoch: "e")
        var cursor = ReplayCursor(seq: 40, epoch: "e")
        let buffered = EventIntake.decide(catchingUp: true, event: complete, cursor: &cursor)
        var accepted = 0, seen: [String] = []
        for frame in [complete, complete] where EventIntake.decide(catchingUp: false, event: frame, cursor: &cursor) == .apply {
            accepted += 1
            let receipt = PersistedTurn(frame.payload["persisted_turn"])
            let built: [TranscriptItem] = [.user(Entry(id: "m10")), .user(Entry(id: "m12")), .assistant(AssistantTurn(id: "tm13"))]
            if !Probe.stored(receipt, pending).1 {
                seen = TurnPlacement.place([.assistant(AssistantTurn(id: "live"))], userRowID: receipt?.userRowID,
                                           after: 9, in: built, messages: pending).map(\.id)
            }
        }
        check("buffered completion and replay leave one held reply", buffered == .buffer && accepted == 1 && seen == ["m10", "live", "m12", "tm13"])
        for existing: Set<String> in [[], ["m10", "live", "m12", "tm13"]] {
            let p = Probe()
            p.items = [.user(Entry(id: "m10")), .assistant(AssistantTurn(id: "tm11")),
                       .user(Entry(id: "m12")), .assistant(AssistantTurn(id: "tm13"))]
            p.handover(receipt, existing: existing)
            check("late final keeps live key on 11 when later reply was \(existing.isEmpty ? "new" : "shown")",
                  p.rowAliases["tm11"] == "live" && p.rowAliases["tm13"] == nil)
        }
        let redirect = PersistedTurn(userRowID: 10, rowIDs: [10, 12])
        check("declared redirect stays in turn", Probe.stored(redirect, pending) == (true, true))
        check("own failure", Probe.stored(receipt, [user, SessionMessage(id: 11, role: "user", displayKind: "failed_turn")]) == (true, true))
        // Additional checks beyond baseline 18: finishTurn handover call & redirect handover boundary.
        for existing: Set<String> in [[], ["m10", "live", "m12", "tm13"]] {
            let p = Probe()
            p.items = [.user(Entry(id: "m10")), .assistant(AssistantTurn(id: "tm11")),
                       .user(Entry(id: "m12")), .assistant(AssistantTurn(id: "tm13"))]
            p.finishHandover(receipt, existing: existing)
            check("finishTurn handover keeps live key on 11 when later reply was \(existing.isEmpty ? "new" : "shown")",
                  p.rowAliases["tm11"] == "live" && p.rowAliases["tm13"] == nil)
        }
        do {
            let p = Probe()
            p.items = [.user(Entry(id: "m10")), .user(Entry(id: "m12")), .assistant(AssistantTurn(id: "tm13")),
                       .user(Entry(id: "m14")), .assistant(AssistantTurn(id: "tm15"))]
            p.handover(redirect, existing: [])
            check("redirect handover stays in turn and stops before next independent user",
                  p.rowAliases["tm13"] == "live" && p.rowAliases["tm15"] == nil)
        }

        for held in [false,true] {
            let p = Probe()
            p.items = [.user(Entry(id:"m10")),.assistant(AssistantTurn(id:"tm11")),.user(Entry(id:"m12")),.assistant(AssistantTurn(id:"tm13"))]
            p.handover(receipt,existing:[])
            p.extras(held, receipt)
            check("extras stay with first reply (held=\(held))", p.state("tm11") == (15, "first only", !held) && p.plan("tm11") == ["first-plan"] && p.plan("tm13").isEmpty && p.state("tm13") == (nil,nil,false))
        }
        do {
            let p = Probe()
            p.items = [.assistant(AssistantTurn(replyMessageID: 11,id:"tm11")),.user(Entry(id:"m12")),.assistant(AssistantTurn(id:"tm13"))]
            p.handover(exact,existing:[])
            check("paged-out question, one-part final",p.rowAliases["tm11"] == "live" && p.rowAliases["tm13"] == nil)
        }
        do {
            let p = Probe()
            p.items = [.assistant(AssistantTurn(replyMessageID: 14,id:"tm11")),.user(Entry(id:"m15")),.assistant(AssistantTurn(id:"tm16"))]
            p.handover(PersistedTurn(userRowID:10,rowIDs:[10,11,12,13,14],finalAssistantRowID:14,complete:true),existing:[])
            check("paged-out question, tool reply with different final ID",p.rowAliases["tm11"] == "live" && p.rowAliases["tm16"] == nil)
        }
        do {
            let p = Probe()
            p.items = [.user(Entry(id: "m10")), .assistant(AssistantTurn(id: "tm11")),
                       .user(Entry(id: "m12", isSteer: true)), .assistant(AssistantTurn(id: "tm13")),
                       .user(Entry(id: "m14")), .assistant(AssistantTurn(id: "tm15"))]
            p.handover(receipt, existing: [])
            p.extras(false, receipt)
            check("warning opens a split reply, plan and stop close it", p.state("tm11") == (nil, "first only", false)
                  && p.state("tm13") == (15, nil, true) && p.plan("tm13") == ["first-plan"] && p.state("tm15") == (nil,nil,false))
        }
        do {
            let p = Probe()
            p.items = [.user(Entry(id: "m12")), .assistant(AssistantTurn(id: "tm13"))]
            p.handover(exact, existing: [])
            p.extras(false, exact)
            check("missing target never lends a key or extras to a later reply",
                  p.rowAliases.isEmpty && p.state("tm13") == (nil,nil,false) && p.plan("tm13").isEmpty)
        }

        if failures > 0 { exit(1) }
        print("receipt checks passed")
    }
}
"""

if __name__ == '__main__':
    unittest.main()