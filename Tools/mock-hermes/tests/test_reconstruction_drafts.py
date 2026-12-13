"""Exercise actual workspace draft, waiting and adoption methods with isolated objects."""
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


class ReconstructionDraftTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("xcrun"), "requires Swift")
    def test_switch_and_waiting_success_or_failure_preserve_profile_drafts(self):
        workspace = (ROOT / "App/Model/BotWorkspace.swift").read_text()
        book = (ROOT / "Packages/HermesKit/Sources/HermesKit/Inbox/ProfileDraftBook.swift").read_text()
        methods = "\n".join(declaration(workspace, signature) for signature in [
            "    private func rememberScreen(under profile: String) {",
            "    func keepWaiting(_ chat: WaitingChat, in conversation: ConversationModel) {",
            "    func adopt(_ conversation: ConversationModel, session: HermesSession) {",
            "    func forgetWaiting(_ chat: WaitingChat) {",
        ])
        program = STUBS + book + "\nfinal class Probe {\n" + FIELDS + methods + "\n" + CHECKS + "\n}\nProbe().run()\n"
        with tempfile.TemporaryDirectory(prefix="draft-probe-", dir=os.environ.get("TMPDIR")) as temp:
            path = Path(temp) / "main.swift"
            path.write_text(program)
            result = subprocess.run(["xcrun", "swift", str(path)], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("success and failure preserved A and B", result.stdout)


STUBS = r'''
import Foundation
final class ConversationModel {
    let name: String
    var preservesProfileDraft: Bool
    var newChatProfile: String? = "A"
    init(_ name: String, temporary: Bool = false) { self.name = name; preservesProfileDraft = temporary }
    init(workspace: Probe) { name = "fresh"; preservesProfileDraft = false }
}
enum Selection: Equatable { case session(String) }
struct ProfileSessions {
    mutating func remember(_ selection: Selection?, for profile: String) {}
    func save(gatewayID: UUID) {}
}
struct WaitingChat: Equatable {
    let key: String
    var rowKey: String { key }
    static func isKey(_ key: String) -> Bool { key.hasPrefix("waiting-") }
}
enum WaitingChatStore { static func save(_ chats: [WaitingChat], gateway: UUID) {} }
struct HermesSession { let stableID: String; var lastActive: Date? }
struct Bot { var profileName: String? = "home" }
enum ProfileRows {
    static func profileName(_ profile: String?, home: String?) -> String { profile ?? home ?? "default" }
}
'''
FIELDS = r'''
    var selection: Selection? = nil
    var draft = ConversationModel("initial")
    var draftsByProfile = ProfileDraftBook<ConversationModel>()
    var profileSessions = ProfileSessions()
    let id = UUID()
    let bot = Bot()
    var waitingChats: [WaitingChat] = []
    var conversations: [String: ConversationModel] = [:]
    var conversationAskedAt: [String: Date] = [:]
    var backgroundChats: [ConversationModel] = []
    var allSessions: [HermesSession] = []
    func reselect(_ value: Selection?) { selection = value }
    func hold(_ model: ConversationModel, forKey key: String) { conversations[key] = model }
    func keepDraft(_ model: ConversationModel, for profile: String) { draftsByProfile[profile] = model }
'''
CHECKS = r'''
    func run() {
        for success in [true, false] {
            let original = ConversationModel("A original")
            let other = ConversationModel("B original")
            let temporary = ConversationModel("reconstruction", temporary: true)
            let waiting = WaitingChat(key: "waiting-1")
            selection = nil
            conversations = [:]; waitingChats = []; allSessions = []
            draftsByProfile["A"] = original
            draftsByProfile["B"] = other
            draft = temporary
            rememberScreen(under: "A")
            precondition(draftsByProfile["A"] === original, "switch overwrote A")
            keepWaiting(waiting, in: temporary)
            precondition(draft === original, "parking did not restore A")
            precondition(conversations[waiting.key] === temporary, "waiting send was lost")
            draft = other
            selection = .session("B-chat")
            if success {
                adopt(temporary, session: HermesSession(stableID: "A-new"))
                precondition(conversations["A-new"] === temporary, "created chat was lost")
            } else {
                forgetWaiting(waiting)
                precondition(conversations[waiting.key] === temporary, "failed send was lost")
            }
            precondition(draftsByProfile["A"] === original, "outcome overwrote A")
            precondition(draftsByProfile["B"] === other && draft === other, "outcome overwrote B")
        }
        print("success and failure preserved A and B")
    }
'''

if __name__ == "__main__":
    unittest.main()
