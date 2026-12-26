"""Exercise the app's actual loaded-page application without building its UI target.

A cached transcript can show first, the person can scroll up (an earlier page rebuilds
the rows), and the catch-up page can arrive while that earlier page is being prepared.
The latest page must still land instead of being dropped by the generation guard, and
an older page must never roll back rows a completed turn already stored.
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


class TranscriptLoadRaceTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("xcrun"), "requires Swift")
    def test_catch_up_page_survives_an_earlier_page_rebuild(self):
        conversation = (ROOT / "App/Model/ConversationModel.swift").read_text()
        models = (ROOT / "Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift").read_text()
        transcript = declaration(models, "public struct SessionTranscript: Sendable {")
        members = "\n".join(declaration(conversation, signature) for signature in [
            "    private func applyLoaded(",
            "    private struct FoldedPage {",
            "    private func fold(_ transcript:",
            "    private func commitPage(",
        ])
        members = "\n".join(line for line in members.splitlines() if 'ConnectionLog.logger' not in line)
        stub = STUBS.replace('// SAME_MESSAGE', declaration(models, '    public func isSameMessage(as other:'))
        program = stub + "\n" + transcript + "\nfinal class Probe {\n" + FIELDS + members + "\n}\n" + RUN
        with tempfile.TemporaryDirectory(prefix="transcript-race-", dir=os.environ.get("TMPDIR")) as temp:
            path = Path(temp) / "main.swift"
            path.write_text(program)
            result = subprocess.run(["xcrun", "swift", str(path)], capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("transcript race checks passed", result.stdout)


STUBS = r'''
import Foundation
public struct SessionMessage: Equatable, Sendable {
    var id: Int?
    var role: String = "user"
    var content: String = ""
    var timestamp: Date?
    struct Call: Equatable, Sendable { var id: String? }
    var toolCalls: [Call] = []
    var displayKind: String?, toolCallID: String?, toolName: String?
    // SAME_MESSAGE
}
extension String { var text: String { self } }
func row(_ id: Int, _ role: String) -> SessionMessage {
    SessionMessage(id: id, role: role, content: "m\(id)")
}
'''

FIELDS = r'''
    var rawMessages: [SessionMessage] = []
    var items: [String] = []
    var turnReceipts: [String] = []
    var sessionID: String? = "s1"
    var hasEarlierMessages = false
    var lastFetchedAt: Date?
    var rowsGeneration = 0, historyRead = 0, acceptedHistoryRead = 0
    var rowsSessionID: String? = "s1", runtimeSessionID: String?
    var isTornDown = false
    var isWorking = false
    var isFinishing = false
    var live: String?
    var botName: String?
    var rebuilt: [[SessionMessage]] = []
    var saved = 0
    static var onPrepare: (() -> Void)?
    static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [String] {
        onPrepare?()
        return messages.map { "\($0.id ?? -1)" }
    }
    func preloadImages(for built: [String]) async {}
    func rebuild(from messages: [SessionMessage], built: [String]? = nil) {
        rowsGeneration += 1
        rawMessages = messages
        rebuilt.append(messages)
    }
    func saveCache() { saved += 1 }
    func applyPage(_ transcript: SessionTranscript) async {
        historyRead += 1
        _ = await applyLoaded(transcript, startedAt: rowsGeneration, read: historyRead)
    }
'''

RUN = r'''
Task {
    let cached = (101...200).map { row($0, $0 % 2 == 0 ? "assistant" : "user") }
    let earlier = (1...100).map { row($0, $0 % 2 == 0 ? "assistant" : "user") }
    let newer = (187...210).map { row($0, $0 % 2 == 0 ? "assistant" : "user") }

    // Normal case: the catch-up page goes in after the cached rows.
    do {
        let probe = Probe()
        probe.rawMessages = cached
        probe.items = ["cached"]
        probe.hasEarlierMessages = true
        probe.rowsGeneration = 1
        Probe.onPrepare = nil
        await probe.applyPage(SessionTranscript(sessionID: "s1", messages: newer, hasEarlier: true))
        precondition(probe.rawMessages.map(\.id) == Array(101...210), "normal catch-up lost rows")
        precondition(probe.hasEarlierMessages)
        precondition(probe.rebuilt.count == 1 && probe.saved == 1)
    }

    // Race: an earlier page rebuilds while this page is being prepared off the main actor.
    // The catch-up page still goes after the earlier page just loaded.
    do {
        let probe = Probe()
        probe.rawMessages = cached
        probe.items = ["cached"]
        probe.hasEarlierMessages = true
        probe.rowsGeneration = 1
        var hookCalls = 0
        Probe.onPrepare = {
            if hookCalls == 0 {
                hookCalls += 1
                probe.rowsGeneration += 1
                probe.rawMessages = earlier + cached
                probe.hasEarlierMessages = false
            }
        }
        await probe.applyPage(SessionTranscript(sessionID: "s1", messages: newer, hasEarlier: true))
        Probe.onPrepare = nil
        precondition(probe.rawMessages.map(\.id) == Array(1...210),
                     "earlier page or catch-up latest page dropped; newest is \(probe.rawMessages.last?.id ?? -1)")
        precondition(!probe.hasEarlierMessages, "the earlier page's hasEarlier=false was lost")
        precondition(probe.rebuilt.count == 1, "rebuilt \(probe.rebuilt.count) times")
        precondition(probe.saved == 1)
    }

    // Race: a turn ended and stored newer rows while this older page was being prepared.
    // The older page must not take the newer rows away.
    do {
        let probe = Probe()
        probe.rawMessages = cached
        probe.items = ["cached"]
        probe.hasEarlierMessages = true
        probe.rowsGeneration = 1
        var hookCalls = 0
        Probe.onPrepare = {
            if hookCalls == 0 {
                hookCalls += 1
                probe.rowsGeneration += 1
                probe.rawMessages = cached + (201...214).map { row($0, $0 % 2 == 0 ? "assistant" : "user") }
            }
        }
        await probe.applyPage(SessionTranscript(sessionID: "s1", messages: newer, hasEarlier: true))
        Probe.onPrepare = nil
        precondition(probe.rawMessages.map(\.id) == Array(101...214),
                     "a newer completed turn was rolled back to \(probe.rawMessages.last?.id ?? -1)")
        precondition(probe.rebuilt.count == 0, "stale page rebuilt \(probe.rebuilt.count) times")
        precondition(probe.saved == 0, "stale page saved \(probe.saved) times")
    }

    // Race: a full history page (hasEarlier == false) was fetched before a turn ended.
    // It must not replace the rows now held.
    do {
        let probe = Probe()
        probe.rawMessages = cached
        probe.items = ["cached"]
        probe.hasEarlierMessages = true
        probe.rowsGeneration = 1
        let fullPage = (51...200).map { row($0, $0 % 2 == 0 ? "assistant" : "user") }
        var hookCalls = 0
        Probe.onPrepare = {
            if hookCalls == 0 {
                hookCalls += 1
                probe.rowsGeneration += 1
                probe.rawMessages = cached + (201...204).map { row($0, $0 % 2 == 0 ? "assistant" : "user") }
            }
        }
        await probe.applyPage(SessionTranscript(sessionID: "s1", messages: fullPage, hasEarlier: false))
        Probe.onPrepare = nil
        precondition(probe.rawMessages.map(\.id) == Array(101...204),
                     "a stale full page dropped newer rows; newest is \(probe.rawMessages.last?.id ?? -1)")
        precondition(probe.rebuilt.count == 0, "stale full page rebuilt \(probe.rebuilt.count) times")
        precondition(probe.saved == 0, "stale full page saved \(probe.saved) times")
    }
    print("transcript race checks passed")
    exit(0)
}
dispatchMain()
'''


if __name__ == "__main__":
    unittest.main()