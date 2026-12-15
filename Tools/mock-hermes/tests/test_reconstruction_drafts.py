"""Exercise the app's actual reconstruction prefill with isolated objects.

The reconstruction entry opens a new-chat draft in the source profile and writes the
editable request over it: no extra draft is kept, nothing is sent, and the person can
still change the text or the model before sending. An earlier command, attachments,
skills, references, quotes or title in that draft never carry over.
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


class ReconstructionDraftTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("xcrun"), "requires Swift")
    def test_prefill_overwrites_the_profiles_draft_and_sends_nothing(self):
        workspace = (ROOT / "App/Model/BotWorkspace.swift").read_text()
        conversation = (ROOT / "App/Model/ConversationModel.swift").read_text()
        view = (ROOT / "App/Views/Chat/ChatScreen.swift").read_text()
        self.assertNotIn("availableDrafts", view)
        self.assertNotIn("chat.drafts", view)
        self.assertNotIn("openDraft(item)", view)
        methods = "\n".join(declaration(workspace, signature) for signature in [
            "    func startReconstruction(profile: String?, prompt: String) {",
        ])
        reset = declaration(conversation, "    func replaceDraft(with text: String) {")
        program = (STUBS.replace("REPLACE_DECLARATION", reset) + "\nfinal class Probe {\n" + FIELDS + methods
                   + CHECKS + "\n}\nProbe().run()\n")
        with tempfile.TemporaryDirectory(prefix="draft-probe-", dir=os.environ.get("TMPDIR")) as temp:
            path = Path(temp) / "main.swift"
            path.write_text(program)
            result = subprocess.run(["xcrun", "swift", str(path)], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("prefill overwrote the draft without sending", result.stdout)


STUBS = r'''
import Foundation
struct Quotes {
    var items: [String] = []
    mutating func removeAll() { items.removeAll() }
}
final class ConversationModel {
    var draft: String
    var newChatProfile: String? = nil
    var pendingUser: String? = nil
    var sessionID: String? = nil
    var draftCommand: String? = nil
    var draftReferences: [String] = []
    var attachments: [String] = []
    var files: [String] = []
    var skills: [String] = []
    var replyingTo = Quotes()
    var quoteEdit: String? = nil
    var editing: String? = nil
    var helperSteerTarget: String? = nil
    var newChatTitle: String? = nil
    init(_ text: String) { draft = text }
    init(workspace: Probe) { draft = "" }
    func sendMessage(_ text: String) { fatalError("prefill sent a message") }
REPLACE_DECLARATION
}
enum Selection: Equatable { case session(String) }
struct Bot { var profileName: String? = "home" }
struct Navigation { mutating func show() {} }
enum ProfileRows {
    static func profileName(_ profile: String?, home: String?) -> String { profile ?? home ?? "default" }
}
'''

FIELDS = r'''
    var selection: Selection? = nil
    var draft = ConversationModel("initial")
    var draftsByProfile: [String: ConversationModel] = [:]
    let bot = Bot()
    var navigation = Navigation()
    func keepDraft(_ model: ConversationModel, for profile: String) { draftsByProfile[profile] = model }
    func setStartsIn(_ profile: String, on model: ConversationModel) { model.newChatProfile = profile }
    func loadModelOptions(for profile: String?) async {}
'''

CHECKS = r'''
    func run() {
        // The draft on screen belongs to the source profile: write the request over it,
        // clearing the older command, attachments, skills, references, quotes and title.
        let onScreen = ConversationModel("typed earlier")
        onScreen.newChatProfile = "A"
        onScreen.draftCommand = "model"
        onScreen.draftReferences = ["@writer"]
        onScreen.attachments = ["image"]
        onScreen.files = ["file.pdf"]
        onScreen.skills = ["review"]
        onScreen.replyingTo.items = ["quote"]
        onScreen.quoteEdit = "edit"
        onScreen.editing = "entry"
        onScreen.helperSteerTarget = "helper"
        onScreen.newChatTitle = "Old title"
        draft = onScreen
        selection = .session("A-history")
        startReconstruction(profile: "A", prompt: "editable 50879")
        precondition(draft === onScreen, "the on-screen draft should be reused")
        precondition(draft.draft == "editable 50879", "the request should replace the text")
        precondition(draft.newChatProfile == "A", "the reconstruction changed profile")
        precondition(draft.draftCommand == nil, "old command kept")
        precondition(draft.draftReferences.isEmpty, "old references kept")
        precondition(draft.attachments.isEmpty, "old attachments kept")
        precondition(draft.files.isEmpty, "old files kept")
        precondition(draft.skills.isEmpty, "old skills kept")
        precondition(draft.replyingTo.items.isEmpty, "old quotes kept")
        precondition(draft.quoteEdit == nil, "quote editor kept")
        precondition(draft.editing == nil, "old editing state kept")
        precondition(draft.helperSteerTarget == nil, "old helper steer target kept")
        precondition(draft.newChatTitle == nil, "old new-chat title kept")
        precondition(selection == nil, "the reconstruction should open the draft")

        // The profile's draft is off screen: write over that stored one, not a second copy.
        let stored = ConversationModel("off-screen text")
        stored.newChatProfile = "B"
        stored.draftCommand = "compact"
        stored.attachments = ["image"]
        draftsByProfile["B"] = stored
        selection = .session("B-history")
        startReconstruction(profile: "B", prompt: "B request")
        precondition(draft === stored, "the stored draft should be reused")
        precondition(draft.draft == "B request")
        precondition(draft.draftCommand == nil && draft.attachments.isEmpty)
        precondition(draftsByProfile["B"] === stored && draftsByProfile["A"] == nil || draftsByProfile["A"] === onScreen,
                     "only the source profile's draft should change")
        precondition(stored.newChatProfile == "B")

        // No draft for that profile yet: one is made, still without sending anything.
        selection = .session("C-history")
        startReconstruction(profile: "C", prompt: "C request")
        precondition(draft.draft == "C request")
        precondition(draft.newChatProfile == "C")
        precondition(draftsByProfile["C"] === draft)
        precondition(draftsByProfile["B"] === stored)
        print("prefill overwrote the draft without sending")
    }
'''

if __name__ == "__main__":
    unittest.main()
