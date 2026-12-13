"""Exercise the app's actual prefill and draft reopening methods with isolated objects."""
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
    def test_prefill_switch_reopen_and_failed_send(self):
        workspace = (ROOT / "App/Model/BotWorkspace.swift").read_text()
        book = (ROOT / "Packages/HermesKit/Sources/HermesKit/Inbox/ProfileDraftBook.swift").read_text()
        methods = "\n".join(declaration(workspace, signature) for signature in [
            "    private func rememberScreen(under profile: String) {",
            "    func startReconstruction(profile: String?, prompt: String) {",
            "    var availableDrafts: [ConversationModel] {",
            "    func openDraft(_ conversation: ConversationModel) {",
            "    func restoreUnsentDraft(_ conversation: ConversationModel) {",
            "    func keepWaiting(_ chat: WaitingChat, in conversation: ConversationModel) {",
            "    func adopt(_ conversation: ConversationModel, session: HermesSession) {",
            "    func forgetWaiting(_ chat: WaitingChat) {",
        ])
        view = (ROOT / "App/Views/Chat/ChatScreen.swift").read_text()
        self.assertIn('workspace.availableDrafts', view)
        self.assertIn('workspace.openDraft(item)', view)
        self.assertIn('chat.drafts', view)
        start = workspace.index("        draft = ConversationModel(workspace: self)", workspace.index("    init(bot:"))
        end = workspace.index("        projects = ProjectsModel", start)
        cold_start = workspace[start:end]
        start = workspace.index("            draftsByProfile = ProfileDraftBook()", workspace.index("    func update("))
        end = workspace.index("            hasFetchedSessions = false", start)
        gateway_reset = workspace[start:end]
        program = (STUBS + book + "\nfinal class Probe {\n" + FIELDS + methods
                   + "\nfunc coldStart() { let home = \"home\"\n" + cold_start + "}\n"
                   + "\nfunc gatewayReset() {\n" + gateway_reset + "}\n"
                   + CHECKS + "\n}\nProbe().run()\n")
        with tempfile.TemporaryDirectory(prefix="draft-probe-", dir=os.environ.get("TMPDIR")) as temp:
            path = Path(temp) / "main.swift"
            path.write_text(program)
            result = subprocess.run(["xcrun", "swift", str(path)], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("prefill, switch, reopen, failure and success passed", result.stdout)


STUBS = r'''
import Foundation
final class ConversationModel {
    var draft: String
    var preservesProfileDraft = false
    var newChatProfile: String? = "A"
    var pendingUser: String? = nil
    var sessionID: String? = nil
    init(_ text: String) { draft = text }
    init(workspace: Probe) { draft = ""; newChatProfile = workspace.preferredNewChatProfile }
    func sendMessage(_ text: String) { fatalError("prefill sent a message") }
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
struct Navigation { mutating func show() {} }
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
    var homeProfileName: String { bot.profileName ?? "default" }
    var navigation = Navigation()
    var selectedProfile = "A"
    var preferredNewChatProfile: String? = "A"
    var waitingChats: [WaitingChat] = []
    var conversations: [String: ConversationModel] = [:]
    var conversationAskedAt: [String: Date] = [:]
    var backgroundChats: [ConversationModel] = []
    var allSessions: [HermesSession] = []
    func reselect(_ value: Selection?) { selection = value }
    func hold(_ model: ConversationModel, forKey key: String) { conversations[key] = model }
    func keepDraft(_ model: ConversationModel, for profile: String) { draftsByProfile[profile] = model }
    func setStartsIn(_ profile: String, on model: ConversationModel) { model.newChatProfile = profile }
    func loadModelOptions(for profile: String?) async {}
'''
CHECKS = r'''
    func run() {
        // Run the actual gateway-address reset statements with an existing foreign preference.
        preferredNewChatProfile = "B"
        selectedProfile = "B"
        gatewayReset()
        let resetOriginal = draft
        precondition(resetOriginal.newChatProfile == "B")
        precondition(draftsByProfile["B"] === resetOriginal && draftsByProfile["home"] == nil,
                     "gateway-reset draft registered under the wrong profile")
        resetOriginal.draft = "B after gateway reset"
        selection = .session("B-history")
        startReconstruction(profile: "B", prompt: "B reset prefill")
        precondition(availableDrafts.contains { $0 === resetOriginal }, "gateway-reset original absent from B drafts")
        openDraft(resetOriginal)
        precondition(draft.draft == "B after gateway reset", "gateway-reset original cannot be reopened")
        preferredNewChatProfile = nil
        gatewayReset()
        precondition(draftsByProfile["home"] === draft, "home fallback missing after gateway reset")
        preferredNewChatProfile = "B"
        selectedProfile = "B"
        coldStart()
        let restored = draft
        restored.draft = "B cold-start original"
        selection = .session("B-history")
        startReconstruction(profile: "B", prompt: "B prefill")
        precondition(availableDrafts.contains { $0 === restored }, "cold-start original absent from B drafts")
        openDraft(restored)
        precondition(draft.draft == "B cold-start original", "cold-start original cannot be reopened")
        draftsByProfile = ProfileDraftBook<ConversationModel>()
        preferredNewChatProfile = "A"
        selection = nil
        selectedProfile = "A"
        let original = ConversationModel("A original")
        let other = ConversationModel("B original")
        other.newChatProfile = "B"
        draftsByProfile["A"] = original
        draftsByProfile["B"] = other
        draft = original
        startReconstruction(profile: "A", prompt: "editable 50879")
        let reconstruction = draft
        precondition(reconstruction.draft == "editable 50879")
        precondition(availableDrafts.contains { $0 === original } && availableDrafts.contains { $0 === reconstruction })
        reconstruction.draft += " changed"
        rememberScreen(under: "A")
        draft = other; selectedProfile = "B"
        rememberScreen(under: "B")
        draft = reconstruction; selectedProfile = "A"
        precondition(availableDrafts.contains { $0 === reconstruction })
        openDraft(original)
        precondition(draft === original && draft.draft == "A original")
        openDraft(reconstruction)
        precondition(draft === reconstruction && draft.draft == "editable 50879 changed")
        let waiting = WaitingChat(key: "waiting-1")
        keepWaiting(waiting, in: reconstruction)
        precondition(draft === original)
        draft = other; selectedProfile = "B"; selection = .session("B-chat")
        forgetWaiting(waiting)
        restoreUnsentDraft(reconstruction)
        selection = nil; draft = original; selectedProfile = "A"
        precondition(availableDrafts.contains { $0 === reconstruction })
        openDraft(reconstruction)
        precondition(draft.draft == "editable 50879 changed")
        adopt(reconstruction, session: HermesSession(stableID: "A-new"))
        precondition(draft === original && draftsByProfile["B"] === other)
        print("prefill, switch, reopen, failure and success passed")
    }
'''

if __name__ == "__main__":
    unittest.main()
