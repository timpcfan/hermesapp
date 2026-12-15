import Foundation
import HermesKit
import Testing

@Suite("Chat local data")
struct ChatLocalDataTests {
    private func defaults() -> UserDefaults {
        let suite = "chat-local-data-\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    @Test func keysCoverEveryChatTheGatewayCouldHaveKept() {
        let gateway = UUID()
        var waiting = WaitingChat(title: "Waiting", key: "waiting-home", requestedID: "api_1_home")
        waiting.created("api_1_home")
        var profiled = WaitingChat(
            title: "Profiled", profile: "research", key: "waiting-research", requestedID: "api_2_research"
        )
        profiled.created("api_2_research")

        let keys = ChatLocalData.keys(
            gateway: gateway,
            sessions: ["session-a", "p:research:session-b"],
            waiting: [waiting, profiled],
            bots: ["hermes", "CORE"],
            extras: ["released"]
        )

        #expect(keys == [
            "session-a", "p:research:session-b", "released",
            "waiting-home", "api_1_home",
            "waiting-research", "p:research:api_2_research",
            "bot:hermes", "bot-\(gateway.uuidString)-hermes",
            "bot:CORE", "bot-\(gateway.uuidString)-CORE",
        ])
    }

    @Test func forgettingKeysClearsPartsGoalsQueuesAndOutboxes() {
        let defaults = defaults()
        let keys: Set<String> = ["session-a", "bot:hermes", "bot-\(UUID().uuidString)-hermes"]
        for key in keys {
            defaults.set("parts", forKey: "parts.\(key)")
            defaults.set("goal", forKey: "goal.\(key)")
        }
        defaults.set("keep", forKey: "parts.other")
        defaults.set("keep", forKey: "goal.other")

        var queued: [String] = []
        ChatLocalData.forget(keys, defaults: defaults) { queued.append($0) }

        #expect(Set(queued) == keys)
        for key in keys {
            #expect(defaults.object(forKey: "parts.\(key)") == nil)
            #expect(defaults.object(forKey: "goal.\(key)") == nil)
        }
        #expect(defaults.string(forKey: "parts.other") == "keep")
        #expect(defaults.string(forKey: "goal.other") == "keep")
    }
}
