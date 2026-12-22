"""Voice and playback identity follow the chat's profile, not the default profile.

#24 (Talk) is covered as a regression: its fix is already in the tree (373e3112, "fix(talk): use
the conversation profile for speaker name and face"), so its cases must keep passing unchanged.
#34 is the Listen mini player: an ordinary chat in a non-default profile showed the default Bot's
face and name because `ChatScreen.listenContext` only looked at `conversation.botName`. The
mini player wears the reading's captured context, so a reply keeps the face of the chat it came
from when another chat is on screen; audio routing (`backend`, `profile`) stays as before.

    python3 -I -m unittest discover -s Tools/mock-hermes/tests -p test_voice_identity.py
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]


def declaration(source, signature):
    start = source.index(signature)
    cursor = source.index("{", start) + 1
    depth = 1
    while depth:
        char = source[cursor]
        depth += (char == "{") - (char == "}")
        cursor += 1
    return source[start:cursor]


TALK_PROPERTIES = [
    "    private var speaker: BotProfile? {",
    "    var speakerName: String {",
    "    var botAppearance: BotAppearance? {",
    "    var figureAppearance: BotAppearance {",
]


class VoiceIdentityTests(unittest.TestCase):
    def compile_and_run(self, program):
        self.assertTrue(shutil.which("xcrun"), "requires the macOS Swift toolchain")
        with tempfile.TemporaryDirectory(prefix="voice-identity-", dir=os.environ.get("TMPDIR")) as temp:
            temp_path = Path(temp)
            cache = temp_path / "module-cache"
            cache.mkdir()
            env = os.environ.copy()
            env["CLANG_MODULE_CACHE_PATH"] = str(cache)
            env["SWIFT_MODULECACHE_PATH"] = str(cache)
            env["TMPDIR"] = str(temp_path)
            path = temp_path / "main.swift"
            path.write_text(program)
            result = subprocess.run(["/usr/bin/xcrun", "swift", str(path)], capture_output=True,
                                    text=True, timeout=120, env=env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def test_talk_identity_follows_the_conversation_profile_and_never_sticks(self):
        talk_source = (ROOT / "App/Model/TalkSession.swift").read_text()
        extracted = "\n".join(declaration(talk_source, signature) for signature in TALK_PROPERTIES)
        program = STUBS + "\n" + TALK_PROBE + "\n" + extracted + "\n}\n" + TALK_RUN
        scenarios = self.compile_and_run(program)
        self.assertEqual({row["case"] for row in scenarios}, {
            "non-default", "switch-to-default", "switch-back-without-residue", "bot-chat",
            "roster-loading", "unknown-profile", "home-profile-default",
        })
        for row in scenarios:
            with self.subTest(case=row["case"]):
                self.assertEqual(row["speaker"], row["expected_speaker"])
                self.assertEqual(row["appearance"], row["expected_appearance"])

    def test_listen_mini_player_identity_follows_the_reading_chat_profile(self):
        chat_source = (ROOT / "App/Views/Chat/ChatScreen.swift").read_text()
        listen_source = (ROOT / "App/Audio/ListenPlayer.swift").read_text()
        model = (ROOT / "App/Model/ConversationModel.swift").read_text()
        rows = (ROOT / "Packages/HermesKit/Sources/HermesKit/Inbox/ProfileRows.swift").read_text()
        # The gateway's own rows have no profile prefix. Resolve the chat and its audio
        # route using the app's getters, including when the gateway serves a named home.
        routing = "\n".join(declaration(model, signature) for signature in [
            "    private var gatewayProfile: String? {",
            "    var chatProfile: String? {",
            "    var audioBackend: (client: BackendClient, profile: String?)? {",
        ])
        listen = declaration(listen_source, "struct ListenContext: Equatable {")
        chat = declaration(chat_source, "    private var listenContext: ListenContext {")
        program = "\n".join([
            STUBS, listen, declaration(rows, "public enum ProfileRowKey {"),
            "enum ProfileRows {", declaration(rows, "    public static func isHome("), "}",
            LISTEN_CONVERSATION, routing, "}", CHAT_PROBE, chat, "}", CHAT_RUN,
        ])
        scenarios = self.compile_and_run(program)
        self.assertEqual({row["case"] for row in scenarios}, {
            "non-default", "switch-to-default", "switch-profile-without-residue",
            "independent-rail-selection", "bot-chat", "unknown-profile", "roster-loading",
            "home-profile-default", "home-profile-by-default-bot", "missing-bot-chat",
            "named-home-default-only", "named-home-cached", "named-home-offline", "named-home-loaded",
            "default-from-named-home",
        })
        for row in scenarios:
            with self.subTest(case=row["case"]):
                self.assertEqual(row["chat_profile"], row["expected_chat_profile"])
                self.assertEqual((row["speaker"], row["appearance"]),
                                 (row["expected_speaker"], row["expected_appearance"]))
                self.assertEqual(row["title"], row["expected_title"])
                self.assertEqual(row["audio_profile"], row["expected_audio_profile"])
                self.assertTrue(row["audio_backend_matches"], row)
                self.assertEqual(row["setup_note"], row["expected_setup_note"])

    def test_mini_player_wears_the_readings_context_not_the_screen_or_clip_audio(self):
        listen_views = (ROOT / "App/Views/Chat/ListenViews.swift").read_text()
        mini = declaration(listen_views, "struct ListenMiniPlayer: View {")
        strip = declaration(listen_views, "struct ReplyListenStrip: View {")
        # The mini player follows what is being read (where the reply came from), not the chat
        # on screen, so a reply keeps its own Bot when another chat or profile is opened.
        self.assertIn("BotFace(appearance: reading.context.appearance, size: 30)", mini)
        self.assertNotIn("listenContext", mini)
        self.assertIn("Text(reading.isPrivate ? reading.context.title : player.currentText ?? \"\")", mini)
        # The reply's inline strip has no Bot face, and audio clips/voice messages keep their own
        # players: only Listen's reply reading wears an identity here.
        self.assertNotIn("BotFace(", strip)
        clips = (ROOT / "App/Views/Chat/VoiceMessageViews.swift").read_text()
        self.assertNotIn("BotFace(", clips)
        self.assertIn("struct VoiceMessageBubble: View", clips)
        self.assertIn("struct ListenStrip: View", clips)

    def test_listen_context_keeps_the_reading_source_across_chats(self):
        listen_source = (ROOT / "App/Audio/ListenPlayer.swift").read_text()
        context = declaration(listen_source, "struct ListenContext: Equatable {")
        reading = declaration(listen_source, "    struct Reading: Equatable {")
        # The reading holds the context it started with; switching the chat on screen does not
        # rewrite it, so Now Playing and the mini player keep the source chat's Bot.
        program = STUBS + "\n" + context + """
final class Probe {
    struct Holder {
""" + "\n".join("        " + line for line in reading.splitlines()) + """
    }
    static func run() -> [String: Any] {
        let a = ListenContext(title: "Chat A", speaker: "Paimon",
            appearance: BotAppearance(profile: "paimon", shape: "flower", color: "hsl(210 70% 60%)", image: "paimon-avatar"))
        let b = ListenContext(title: "Chat B", speaker: "Hermes",
            appearance: BotAppearance(profile: "default", shape: "hexagon", color: "hsl(150 68% 58%)", image: "default-avatar"))
        let reading = Holder.Reading(id: "turn-1", text: "spoken reply", context: a)
        return ["speaker": reading.context.speaker,
                "appearance": reading.context.appearance.id,
                "screen": b.speaker,
                "screen_appearance": b.appearance.id]
    }
}
print(String(data: try! JSONSerialization.data(withJSONObject: [Probe.run()]), encoding: .utf8)!)
"""
        rows = self.compile_and_run(program)
        self.assertEqual(rows, [{"speaker": "Paimon", "appearance": "paimon",
                                 "screen": "Hermes", "screen_appearance": "default"}])


STUBS = r"""
import Foundation

struct BotAppearance: Equatable {
    var id: String
    var shape: String?
    var color: String?
    var image: String?
    init(profile: String, shape storedShape: String? = nil, color storedColor: String? = nil,
         style storedStyle: String? = nil, image: String? = nil, customized: Bool = false) {
        id = profile
        shape = storedShape
        color = storedColor
        self.image = image
    }
}

struct BotProfile: Equatable {
    var name: String
    var title: String
    var isDefault: Bool
    var shape: String?
    var color: String?
    var image: String?
}

final class Roster {
    var profiles: [BotProfile]
    var visibleBots: [BotProfile]
    init(_ profiles: [BotProfile], visible: [BotProfile]? = nil) {
        self.profiles = profiles
        self.visibleBots = visible ?? profiles
    }
    func bot(named name: String) -> BotProfile? { profiles.first { $0.name == name } }
    func appearance(for bot: BotProfile) -> BotAppearance {
        BotAppearance(profile: bot.name, shape: bot.shape, color: bot.color, image: bot.image)
    }
}

final class Workspace {
    var roster: Roster?
    var home: String?
    var selectedProfile: String = "default"
    init(roster: Roster?, home: String? = "default") {
        self.roster = roster
        self.home = home
    }
    func isHomeProfile(named profile: String?) -> Bool {
        guard let profile, !profile.isEmpty else { return true }
        if let home { return profile == home }
        return profile == "default"
    }
}

final class BackendClient {}

struct SetupStatus: Equatable {
    enum State: Equatable { case ok, limited }
    var state: State
}

final class VoiceSetup {
    static func of(_ workspace: Workspace) -> VoiceSetup { VoiceSetup() }
    func status(_ key: String, profile: String?) -> SetupStatus? { nil }
    func noteSpeechFailure(_ why: String, profile: String?) {}
}

final class Conversation {
    var botName: String?
    var chatProfile: String?
    var audioBackend: (client: BackendClient, profile: String?)?
    var isBotChat: Bool { botName != nil }
    init(botName: String? = nil, chatProfile: String? = nil,
         audio: (client: BackendClient, profile: String?)? = nil) {
        self.botName = botName
        self.chatProfile = chatProfile
        self.audioBackend = audio
    }
}

func bot(_ name: String, _ title: String, _ isDefault: Bool, _ shape: String, _ color: String, _ image: String) -> BotProfile {
    BotProfile(name: name, title: title, isDefault: isDefault, shape: shape, color: color, image: image)
}

func allProfiles() -> [BotProfile] {
    [bot("default", "Hermes", true, "hexagon", "hsl(150 68% 58%)", "default-avatar"),
     bot("paimon", "Paimon", false, "flower", "hsl(210 70% 60%)", "paimon-avatar"),
     bot("work", "Work Buddy", false, "cloud", "hsl(330 68% 58%)", "work-avatar")]
}

func appearance(_ id: String, _ shape: String?, _ color: String?, _ image: String?) -> String {
    [id, shape ?? "", color ?? "", image ?? ""].joined(separator: "|")
}

func profileColor(_ id: String) -> String? {
    switch id {
    case "paimon": "hsl(210 70% 60%)"
    case "work": "hsl(330 68% 58%)"
    case "hermes", "default": "hsl(150 68% 58%)"
    default: nil
    }
}

func expectedAppearance(_ id: String, _ shape: String?, _ image: String?) -> String {
    // A profile the roster doesn't know yet gets BotAppearance(profile:) with no stored look.
    guard let shape else { return appearance(id, nil, nil, nil) }
    return appearance(id, shape, profileColor(id), image)
}
"""

TALK_PROBE = r"""
final class TalkProbe {
    let conversation: Conversation
    let workspace: Workspace
    init(_ conversation: Conversation, _ workspace: Workspace) {
        self.conversation = conversation
        self.workspace = workspace
    }
"""

TALK_RUN = r"""
let roster = Roster(allProfiles())
let working = Conversation(chatProfile: "paimon")
let workspace = Workspace(roster: roster, home: "default")
let talk = TalkProbe(working, workspace)
func talkRow(_ name: String, _ expectedSpeaker: String, _ expectedId: String, _ expectedShape: String?, _ expectedImage: String?) -> [String: Any] {
    let look = talk.figureAppearance
    return ["case": name, "speaker": talk.speakerName,
            "appearance": appearance(look.id, look.shape, look.color, look.image),
            "expected_speaker": expectedSpeaker,
            "expected_appearance": expectedAppearance(expectedId, expectedShape, expectedImage)]
}
var rows: [[String: Any]] = []
rows.append(talkRow("non-default", "Paimon", "paimon", "flower", "paimon-avatar"))
working.chatProfile = "default"
rows.append(talkRow("switch-to-default", "Hermes", "default", "hexagon", "default-avatar"))
working.chatProfile = "paimon"
rows.append(talkRow("switch-back-without-residue", "Paimon", "paimon", "flower", "paimon-avatar"))
working.botName = "work"; working.chatProfile = "work"
rows.append(talkRow("bot-chat", "Work Buddy", "work", "cloud", "work-avatar"))
working.botName = nil; working.chatProfile = "paimon"; workspace.roster = nil
rows.append(talkRow("roster-loading", "paimon", "paimon", nil, nil))
workspace.roster = Roster([allProfiles()[0], allProfiles()[2]])
rows.append(talkRow("unknown-profile", "paimon", "paimon", nil, nil))
workspace.roster = roster; working.chatProfile = nil
rows.append(talkRow("home-profile-default", "Hermes", "default", "hexagon", "default-avatar"))
print(String(data: try! JSONSerialization.data(withJSONObject: rows), encoding: .utf8)!)
"""

LISTEN_CONVERSATION = r"""
struct Configuration { var profileName: String? }
extension Workspace {
    var bot: Configuration { Configuration(profileName: home) }
}
struct Waiting { var profile: String? }
final class ListenConversation {
    weak var workspace: Workspace?
    var botName: String?
    var isBotChat: Bool { botName != nil }
    var stableKey: String?
    var sessionID: String? = "session"
    var waitingChat: Waiting?
    var newChatProfile: String?
    var gatewayRoster: (isConnected: Bool, backendClient: BackendClient)?
"""

CHAT_PROBE = r"""
final class ChatProbe {
    let conversation: ListenConversation
    let workspace: Workspace
    var navigationTitle: String
    var roster: Roster? { conversation.isBotChat ? workspace.roster : nil }
    init(_ conversation: ListenConversation, _ workspace: Workspace, title: String = "Chat title") {
        self.conversation = conversation
        self.workspace = workspace
        self.navigationTitle = title
    }
    func listen() -> ListenContext { listenContext }
"""

CHAT_RUN = r"""
let clientDefault = BackendClient()
let clientPaimon = BackendClient()
let clientWork = BackendClient()
let roster = Roster(allProfiles())
let workspace = Workspace(roster: roster, home: "default")
let chat = ListenConversation()
chat.workspace = workspace
let view = ChatProbe(chat, workspace)
func openChat(_ profile: String?, client: BackendClient?) {
    chat.stableKey = ProfileRowKey.key(storedID: "session", profile: profile, home: workspace.home)
    chat.gatewayRoster = client.map { (true, $0) }
}
func check(_ name: String, _ expectedSpeaker: String, _ expectedId: String, _ expectedShape: String?,
           _ expectedImage: String?, _ expectedProfile: String?, _ expectedClient: BackendClient?,
           _ expectedTitle: String = "Chat title", _ setupNote: String? = nil) -> [String: Any] {
    let context = view.listen()
    let audio = context.backend
    return ["case": name,
            "chat_profile": chat.chatProfile ?? "<nil>",
            "expected_chat_profile": expectedProfile ?? "<nil>",
            "speaker": context.speaker,
            "appearance": appearance(context.appearance.id, context.appearance.shape, context.appearance.color, context.appearance.image),
            "expected_speaker": expectedSpeaker,
            "expected_appearance": expectedAppearance(expectedId, expectedShape, expectedImage),
            "title": context.title,
            "expected_title": expectedTitle,
            "audio_profile": context.profile ?? "<nil>",
            "expected_audio_profile": expectedClient == nil ? "<nil>" : expectedProfile ?? "<nil>",
            "audio_backend_matches": audio === expectedClient,
            "setup_note": context.setupNote?.state == .limited ? "limited" : "none",
            "expected_setup_note": setupNote ?? "none"]
}
var rows: [[String: Any]] = []
openChat("paimon", client: clientPaimon)
rows.append(check("non-default", "Paimon", "paimon", "flower", "paimon-avatar", "paimon", clientPaimon))
openChat("default", client: clientDefault)
rows.append(check("switch-to-default", "Hermes", "default", "hexagon", "default-avatar", "default", clientDefault))
openChat("work", client: clientWork)
rows.append(check("switch-profile-without-residue", "Work Buddy", "work", "cloud", "work-avatar", "work", clientWork))
openChat("paimon", client: clientPaimon)
workspace.selectedProfile = "money"
rows.append(check("independent-rail-selection", "Paimon", "paimon", "flower", "paimon-avatar", "paimon", clientPaimon))
chat.botName = "work"; chat.gatewayRoster = (true, clientWork)
rows.append(check("bot-chat", "Work Buddy", "work", "cloud", "work-avatar", "work", clientWork))
workspace.roster = Roster([allProfiles()[0]])
rows.append(check("missing-bot-chat", "work", "work", nil, nil, "work", clientWork))
chat.botName = nil; openChat("paimon", client: clientPaimon)
rows.append(check("unknown-profile", "paimon", "paimon", nil, nil, "paimon", clientPaimon))
workspace.roster = Roster([])
rows.append(check("roster-loading", "paimon", "paimon", nil, nil, "paimon", clientPaimon))
workspace.home = "paimon"; workspace.roster = Roster([allProfiles()[0]])
openChat(nil, client: clientPaimon)
rows.append(check("named-home-default-only", "paimon", "paimon", nil, nil, "paimon", clientPaimon))
chat.gatewayRoster = (false, clientPaimon)
rows.append(check("named-home-cached", "paimon", "paimon", nil, nil, "paimon", nil))
workspace.roster = nil; openChat(nil, client: nil)
rows.append(check("named-home-offline", "paimon", "paimon", nil, nil, "paimon", nil))
workspace.roster = roster; openChat(nil, client: clientPaimon)
rows.append(check("named-home-loaded", "Paimon", "paimon", "flower", "paimon-avatar", "paimon", clientPaimon))
workspace.home = nil; openChat(nil, client: nil)
rows.append(check("home-profile-default", "Hermes", "default", "hexagon", "default-avatar", nil, nil))
workspace.home = "default"
workspace.roster = Roster([bot("hermes", "Hermes", true, "hexagon", "hsl(150 68% 58%)", "default-avatar")])
openChat("default", client: clientDefault)
rows.append(check("home-profile-by-default-bot", "Hermes", "hermes", "hexagon", "default-avatar", "default", clientDefault))
workspace.home = "paimon"; openChat("default", client: clientDefault)
rows.append(check("default-from-named-home", "Hermes", "hermes", "hexagon", "default-avatar", "default", clientDefault))
print(String(data: try! JSONSerialization.data(withJSONObject: rows), encoding: .utf8)!)
"""


if __name__ == "__main__":
    unittest.main()
