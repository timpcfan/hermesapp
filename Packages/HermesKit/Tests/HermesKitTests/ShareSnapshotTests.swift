import Foundation
import Testing
@testable import HermesKit

/// What the app tells its share extension about where a share can go (`docs/share.md` §3): only
/// non-secret fields, a clear rule for when the snapshot is too old to trust, and the share's own
/// memory of the profile it last went to.
@Suite("Share snapshot")
struct ShareSnapshotTests {
    private let gateway = UUID(uuidString: "6F1D2C3B-4A59-4E8F-9A1B-2C3D4E5F6A7B")!
    private let now = Date(timeIntervalSince1970: 1_796_450_000)

    private func profile(_ name: String, isHome: Bool = false, botTitle: String? = nil) -> ShareSnapshot.Profile {
        .init(name: name, isHome: isHome, botTitle: botTitle)
    }

    private func snapshot(
        writtenAt: Date? = nil,
        version: Int = ShareSnapshot.currentVersion,
        lastShareProfile: String? = nil,
        profiles: [ShareSnapshot.Profile]? = nil
    ) -> ShareSnapshot {
        ShareSnapshot(
            version: version,
            writtenAt: writtenAt ?? now,
            appBuild: "1",
            gateways: [
                .init(
                    id: gateway,
                    name: "studio",
                    homeProfile: "paimon",
                    lastShareProfile: lastShareProfile,
                    profiles: profiles ?? [profile("work"), profile("money"), profile("paimon", isHome: true)]
                )
            ]
        )
    }

    private func defaults() -> UserDefaults {
        let suite = "hermes-share-snapshot-\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    // MARK: Reading and writing

    @Test func aSnapshotReadsBackAsItWasWritten() throws {
        let store = defaults()
        try ShareSnapshotStore.write(snapshot(), to: store)
        #expect(ShareSnapshotStore.read(from: store) == snapshot())
        store.removePersistentDomain(forName: store.description)
    }

    @Test func nothingWrittenReadsAsNoSnapshot() {
        #expect(ShareSnapshotStore.read(from: defaults()) == nil)
    }

    @Test func aSnapshotFromANewerAppIsNotRead() throws {
        let store = defaults()
        try ShareSnapshotStore.write(snapshot(version: ShareSnapshot.currentVersion + 1), to: store)
        #expect(ShareSnapshotStore.read(from: store) == nil)
        store.removePersistentDomain(forName: store.description)
    }

    @Test func garbageInTheDefaultsIsNotASnapshot() {
        let store = defaults()
        store.set(Data("not json".utf8), forKey: "share.snapshot")
        #expect(ShareSnapshotStore.read(from: store) == nil)
        store.removePersistentDomain(forName: store.description)
    }

    // MARK: Going stale

    @Test func aSnapshotIsGoodForAWeek() {
        #expect(!snapshot().isStale(at: now))
        #expect(!snapshot(writtenAt: now.addingTimeInterval(-ShareSnapshot.lifetime + 1)).isStale(at: now))
        #expect(snapshot(writtenAt: now.addingTimeInterval(-ShareSnapshot.lifetime)).isStale(at: now), "a week old is stale")
        #expect(snapshot(writtenAt: now.addingTimeInterval(-ShareSnapshot.lifetime - 1)).isStale(at: now))
    }

    @Test func aSnapshotFromTheFutureIsStaleToo() {
        // A clock that moved back, or a device whose date is wrong: as little to trust as an old one.
        #expect(snapshot(writtenAt: now.addingTimeInterval(60)).isStale(at: now))
    }

    @Test func aStaleSnapshotOffersNothing() {
        let old = snapshot(writtenAt: now.addingTimeInterval(-8 * 24 * 60 * 60))
        #expect(old.offeredGateways(at: now).isEmpty)
        #expect(!snapshot().offeredGateways(at: now).isEmpty)
    }

    @Test func anUnreadableSnapshotOffersNothing() {
        #expect(snapshot(version: ShareSnapshot.currentVersion + 1).offeredGateways(at: now).isEmpty)
    }

    @Test func availabilitySaysWhyASnapshotCannotBeOffered() throws {
        let store = defaults()
        #expect(ShareSnapshotStore.availability(in: store, at: now) == .missing)
        store.set(Data("not json".utf8), forKey: "share.snapshot")
        #expect(ShareSnapshotStore.availability(in: store, at: now) == .unreadable)
        let staleAt = now.addingTimeInterval(-ShareSnapshot.lifetime - 1)
        try ShareSnapshotStore.write(snapshot(writtenAt: staleAt), to: store)
        #expect(ShareSnapshotStore.availability(in: store, at: now) == .stale(writtenAt: staleAt))
        #expect(ShareSnapshotStore.availability(in: store, at: now).gateways.isEmpty)
        let future = now.addingTimeInterval(60)
        try ShareSnapshotStore.write(snapshot(writtenAt: future), to: store)
        #expect(ShareSnapshotStore.availability(in: store, at: now) == .stale(writtenAt: future))
        try ShareSnapshotStore.write(snapshot(version: ShareSnapshot.currentVersion + 1), to: store)
        #expect(ShareSnapshotStore.availability(in: store, at: now) == .unreadable)
        try ShareSnapshotStore.write(snapshot(), to: store)
        #expect(ShareSnapshotStore.availability(in: store, at: now) == .ready(snapshot().gateways))
        #expect(ShareSnapshotStore.availability(in: store, at: now).gateways == snapshot().gateways)
        store.removePersistentDomain(forName: store.description)
    }

    // MARK: The starting profile

    @Test func aShareStartsInTheProfileTheLastOneWentTo() {
        #expect(snapshot(lastShareProfile: "money").gateways[0].defaultProfile == "money")
    }

    @Test func aShareStartsInTheGatewaysOwnProfileWithoutAMemory() {
        #expect(snapshot().gateways[0].defaultProfile == "paimon")
    }

    @Test func aRememberedProfileThatIsGoneFallsBackToTheGatewaysOwn() {
        #expect(snapshot(lastShareProfile: "retired").gateways[0].defaultProfile == "paimon")
    }

    @Test func aGatewayWithNoNamedHomeStartsInTheProfileMarkedAsItsOwn() {
        // The picker has nothing to show for a profile it doesn't list, so a gateway whose address
        // names none starts on the one the snapshot marks as its own.
        var gateway = snapshot().gateways[0]
        gateway.homeProfile = nil
        #expect(gateway.defaultProfile == "paimon")
    }

    @Test func aShareForTheOwnProfileOfAGatewayThatNamesNoneCarriesNoProfile() throws {
        var gateway = snapshot().gateways[0]
        gateway.homeProfile = nil
        let manifest = gateway.manifest(
            inbox: "f824bf5c-467b-4284-816e-a72a294a7b5c",
            writtenAt: now,
            destination: .newChat,
            profile: "paimon",
            note: "",
            items: []
        )
        #expect(manifest.profile == nil)
        #expect(manifest.destination == .newChat)
    }

    @Test func theLastShareProfileIsKeptApartPerGateway() {
        let store = defaults()
        let other = UUID()
        ShareSnapshotStore.rememberLastShareProfile("money", for: gateway, in: store)
        ShareSnapshotStore.rememberLastShareProfile("work", for: other, in: store)
        #expect(ShareSnapshotStore.lastShareProfile(for: gateway, in: store) == "money")
        #expect(ShareSnapshotStore.lastShareProfile(for: other, in: store) == "work")
        ShareSnapshotStore.rememberLastShareProfile(nil, for: gateway, in: store)
        #expect(ShareSnapshotStore.lastShareProfile(for: gateway, in: store) == nil)
        store.removePersistentDomain(forName: store.description)
    }

    @Test func theShareMemoryNeverTouchesTheNewChatProfile() {
        let store = defaults()
        let newChatKey = "newChatProfile.\(gateway.uuidString)"
        store.set("work", forKey: newChatKey)
        ShareSnapshotStore.rememberLastShareProfile("money", for: gateway, in: store)
        #expect(store.string(forKey: newChatKey) == "work")
        #expect(ShareSnapshotStore.lastShareProfile(for: gateway, in: store) == "money")
        store.removePersistentDomain(forName: store.description)
    }

    // MARK: What it carries

    @Test func aSnapshotCarriesNoAddressKeyOrMessageText() throws {
        let text = String(decoding: try snapshot().encoded(), as: UTF8.self)
        for secret in ["http://", "https://", "apiKey", "api_key", "token", "Bearer", "password", "127.0.0.1", "baseURL", "backend"] {
            #expect(!text.contains(secret), "snapshot holds \(secret)")
        }
    }

    @Test func aSnapshotNamesTheGatewayByIdAndNameOnly() throws {
        let data = try snapshot().encoded()
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["version", "writtenAt", "appBuild", "gateways"])
        let gateways = try #require(json["gateways"] as? [[String: Any]])
        // `lastShareProfile` is nil for a gateway no share has gone to yet, so the key is absent.
        #expect(Set(gateways[0].keys) == ["id", "name", "homeProfile", "profiles"])
        let remembered = try #require(try JSONSerialization.jsonObject(with: snapshot(lastShareProfile: "money").encoded()) as? [String: Any])
        let gateway = try #require((remembered["gateways"] as? [[String: Any]])?[0])
        #expect(Set(gateway.keys) == ["id", "name", "homeProfile", "lastShareProfile", "profiles"])
    }

    @Test func aProfileIsItsNameWhetherItIsTheGatewaysOwnAndItsBotsName() throws {
        let data = try snapshot(profiles: [
            profile("work", botTitle: "Ada"),
            profile("money"),
            profile("paimon", isHome: true, botTitle: "Hermes"),
        ]).encoded()
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let gateways = try #require(json["gateways"] as? [[String: Any]])
        let profiles = try #require(gateways[0]["profiles"] as? [[String: Any]])
        #expect(profiles.map { $0["name"] as? String } == ["work", "money", "paimon"])
        #expect(profiles.map { $0["isHome"] as? Bool } == [false, false, true])
        #expect(profiles.map { $0["botTitle"] as? String } == ["Ada", nil, "Hermes"])
        // Nothing else is offered: no chat, no title, no date. A profile without a Bot Chat says so
        // with a nil, so the key is absent rather than holding an empty name.
        #expect(Set(profiles[0].keys) == ["name", "isHome", "botTitle"])
        #expect(Set(profiles[1].keys) == ["name", "isHome"])
    }

    @Test func aProfileWithoutABotChatIsStillListed() throws {
        // The extension offers a new chat for it, so it has to be there to pick.
        let profiles = snapshot().gateways[0].profiles
        #expect(profiles.map(\.name) == ["work", "money", "paimon"])
        #expect(profiles.allSatisfy { $0.botTitle == nil })
    }

    @Test func theBotsNameIsNotAnAddressOrAKey() throws {
        let text = String(decoding: try snapshot(profiles: [
            profile("work", botTitle: "Ada"),
            profile("paimon", isHome: true, botTitle: "Hermes"),
        ]).encoded(), as: UTF8.self)
        for secret in ["http://", "https://", "apiKey", "api_key", "token", "Bearer", "password", "127.0.0.1", "baseURL", "backend"] {
            #expect(!text.contains(secret), "snapshot holds \(secret)")
        }
    }

    // MARK: The Bot Chat "Send to" offers

    private func gatewayWithBotChats() -> ShareSnapshot.Gateway {
        snapshot(profiles: [
            profile("work", botTitle: "Ada"),
            profile("money"),
            profile("paimon", isHome: true, botTitle: "Hermes"),
        ]).gateways[0]
    }

    @Test func aProfileWithABotChatOffersItUnderTheBotsName() {
        #expect(gatewayWithBotChats().botChat(for: "work")?.profile == "work")
        #expect(gatewayWithBotChats().botChat(for: "work")?.title == "Ada")
        #expect(gatewayWithBotChats().botChat(for: "paimon")?.title == "Hermes")
    }

    @Test func aProfileWithoutABotChatOffersNone() {
        #expect(gatewayWithBotChats().botChat(for: "money") == nil)
        #expect(snapshot().gateways[0].botChat(for: "work") == nil)
    }

    @Test func aPickerThatNamesNoProfileIsOnTheGatewaysOwn() {
        #expect(gatewayWithBotChats().botChat(for: nil)?.profile == "paimon")
        // A gateway that names no home of its own still has one profile, marked as its own.
        var unnamed = gatewayWithBotChats()
        unnamed.homeProfile = nil
        #expect(unnamed.botChat(for: nil)?.profile == "paimon")
        #expect(unnamed.botChat(for: "money") == nil)
    }

    @Test func aProfileTheSnapshotDoesNotListOffersNoBotChat() {
        #expect(gatewayWithBotChats().botChat(for: "retired") == nil)
    }

    @Test func aPickedBotChatFollowsTheProfileRow() {
        let gateway = gatewayWithBotChats()
        // The Bot of the profile the row moves to, never the one that was picked before.
        #expect(gateway.sendTo(.botChat("work"), for: "paimon") == .botChat("paimon"))
        #expect(gateway.sendTo(.botChat("work"), for: "work") == .botChat("work"))
    }

    @Test func aProfileWithoutABotChatGoesBackToANewChat() {
        let gateway = gatewayWithBotChats()
        #expect(gateway.sendTo(.botChat("work"), for: "money") == .newChat)
        #expect(gateway.sendTo(.botChat("work"), for: "retired") == .newChat)
    }

    @Test func aNewChatStaysANewChat() {
        let gateway = gatewayWithBotChats()
        #expect(gateway.sendTo(.newChat, for: "work") == .newChat)
        #expect(gateway.sendTo(.newChat, for: "money") == .newChat)
    }

    @Test func aBotChatIsAlwaysTheOneOfTheProfileOnTheRow() {
        // The Bot named in the destination is never trusted: the row's profile decides, so a Bot
        // Chat picked before the row moved (to another profile, or with another gateway) follows it.
        let gateway = gatewayWithBotChats()
        #expect(gateway.sendTo(.botChat("ops"), for: "work") == .botChat("work"))
        #expect(gateway.sendTo(.botChat("ops"), for: "paimon") == .botChat("paimon"))
        #expect(gateway.sendTo(.botChat("ops"), for: "money") == .newChat)
        #expect(snapshot().gateways[0].sendTo(.botChat("ops"), for: "paimon") == .newChat)
    }

    @Test func aShareForABotChatReadsBackAsABotChat() throws {
        // What the extension writes for a Bot Chat, and what the app reads back.
        let manifest = gatewayWithBotChats().manifest(
            inbox: "f824bf5c-467b-4284-816e-a72a294a7b5c",
            writtenAt: now,
            destination: .botChat("work"),
            profile: "work",
            note: "look at this",
            items: [.text("some words")]
        )
        let read = try ShareManifest.decode(manifest.encoded(), inbox: manifest.inbox)
        #expect(read == manifest)
        #expect(read.destination == .botChat("work"))
        #expect(read.profile == "work")
        #expect(read.gateway == gateway)
    }

    @Test func aShareForANewChatReadsBackAsANewChat() throws {
        let manifest = gatewayWithBotChats().manifest(
            inbox: "f824bf5c-467b-4284-816e-a72a294a7b5c",
            writtenAt: now,
            destination: .newChat,
            profile: "work",
            note: "",
            items: [.link("https://example.com/a")]
        )
        let read = try ShareManifest.decode(manifest.encoded(), inbox: manifest.inbox)
        #expect(read.destination == .newChat)
        #expect(read.profile == "work")
    }

    @Test func aShareForTheGatewaysOwnProfileCarriesNoProfile() throws {
        let manifest = gatewayWithBotChats().manifest(
            inbox: "f824bf5c-467b-4284-816e-a72a294a7b5c",
            writtenAt: now,
            destination: .botChat("paimon"),
            profile: "paimon",
            note: "",
            items: []
        )
        #expect(manifest.profile == nil)
        #expect(manifest.destination == .botChat("paimon"))
    }

    @Test func aShareThatSaysABotChatForAProfileWithoutOneIsWrittenAsANewChat() throws {
        // The row couldn't have offered it; what is written is still a share that lands.
        let manifest = gatewayWithBotChats().manifest(
            inbox: "f824bf5c-467b-4284-816e-a72a294a7b5c",
            writtenAt: now,
            destination: .botChat("work"),
            profile: "money",
            note: "",
            items: []
        )
        #expect(manifest.destination == .newChat)
        #expect(manifest.profile == "money")
    }
}
