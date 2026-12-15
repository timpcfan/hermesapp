import Foundation
import Security
import Synchronization
import Testing
@testable import HermesKit

@Suite("Bot configuration")
struct BotConfigurationTests {
    @Test(arguments: [
        ("localhost", "http://localhost:8642"),
        ("localhost:9000", "http://localhost:9000"),
        ("mac-mini.local", "http://mac-mini.local:8642"),
        ("192.168.1.20", "http://192.168.1.20:8642"),
        ("100.101.102.103:8642", "http://100.101.102.103:8642"),
        ("hermes.example.com", "https://hermes.example.com"),
        ("https://hermes.example.com/p/research/", "https://hermes.example.com/p/research"),
        ("http://127.0.0.1:8642/v1", "http://127.0.0.1:8642"),
        ("http://127.0.0.1:8642/v1/chat/completions", "http://127.0.0.1:8642"),
        ("  HTTP://Box.lan  ", "http://box.lan:8642"),
    ])
    func normalizesTypedAddresses(input: String, expected: String) {
        #expect(BotConfiguration.normalizedURL(from: input)?.absoluteString.lowercased() == expected.lowercased())
    }

    /// At the largest text sizes the address wraps in Settings: never inside the port, and never
    /// with the port alone on a line.
    @Test func theWrappingAddressKeepsThePortWhole() throws {
        let studioURL = try #require(URL(string: "http://studio-mac.tail1234.ts.net:8642/p/research"))
        let bot = BotConfiguration(name: "Studio", baseURL: studioURL, accent: "gold")
        let wrapping = bot.wrappingDisplayAddress
        #expect(wrapping.replacing("\u{200B}", with: "").replacing("\u{2060}", with: "") == bot.displayAddress)
        #expect(wrapping.contains("net\u{2060}:\u{2060}8\u{2060}6\u{2060}4\u{2060}2"))
        #expect(wrapping.hasPrefix("studio-\u{200B}mac.\u{200B}tail1234.\u{200B}ts.\u{200B}net"))
        #expect(wrapping.hasSuffix("\u{200B}/p\u{200B}/research"))
        let plainURL = try #require(URL(string: "https://box.example.com"))
        let plain = BotConfiguration(name: "Box", baseURL: plainURL, accent: "gold")
        #expect(plain.wrappingDisplayAddress == "box.\u{200B}example.\u{200B}com")
    }

    @Test(arguments: ["", "   ", "ftp://x.y", "not a url", "http://"])
    func rejectsGarbage(_ input: String) {
        #expect(BotConfiguration.normalizedURL(from: input) == nil)
    }

    @Test func localNetworkDetection() {
        for host in ["localhost", "10.0.0.2", "172.20.1.1", "192.168.0.10", "100.88.1.2", "box.ts.net", "nas", "::1", "fd12::1"] {
            #expect(BotConfiguration.looksLocal(host), "\(host) should be local")
        }
        for host in ["8.8.8.8", "172.32.0.1", "hermes.example.com", "fdroid.org", "100.200.1.1"] {
            #expect(!BotConfiguration.looksLocal(host), "\(host) should be public")
        }
    }

    /// An address counts only when the whole host is one; IPv4 written as IPv6 is still IPv4.
    @Test func addressLiteralsAreReadWhole() {
        for host in ["10.0.0.1.attacker.example", "192.168.1.1.nip.io", "127.0.0.1x", "1.2.3.4.5", "010.0.0.1", "::ffff:8.8.8.8", "2001:db8::1", "64:ff9b::8.8.8.8"] {
            #expect(!BotConfiguration.looksLocal(host), "\(host) should be public")
        }
        for host in ["::ffff:192.168.1.1", "[::ffff:c0a8:101]", "::ffff:127.0.0.1", "0.0.0.0", "::", "[::1]", "fe80::1%en0", "febf::1", "0.0.0.0",
                     "64:ff9b::192.168.1.1", "[64:ff9b::a9fe:a9fe]"] {
            #expect(BotConfiguration.looksLocal(host), "\(host) should be local")
        }
        #expect(HostAddresses.literal("10.0.0.1.attacker.example") == nil)
        #expect(HostAddresses.literal("192.168.1.20") == .v4([192, 168, 1, 20]))
        #expect(HostAddresses.literal("256.1.1.1") == nil)
    }

    @Test func aNameIsJudgedByWhatItResolvesTo() async {
        #expect(await HostAddresses.resolvesLocal("localhost"))
        #expect(await HostAddresses.resolvesLocal("127.0.0.1"))
        #expect(!(await HostAddresses.resolvesLocal("8.8.8.8")))
        #expect(!(await HostAddresses.resolvesLocal("no-such-host.invalid")))
    }

    /// A Bot's key goes only where the app saved it for: an address changed in bots.json by
    /// something else is put back.
    @Test(.realKeychain) func bots_jsonCantSendTheKeyElsewhere() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bots-\(UUID().uuidString)")
        let keychain = KeychainStore(service: "co.caffeinatedcode.hermes.tests.\(UUID().uuidString)")
        let store = BotStore(fileURL: directory.appending(path: "bots.json"), keychain: keychain)
        let bot = BotConfiguration(
            name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        )
        defer {
            try? store.removeAPIKey(for: bot.id)
            try? FileManager.default.removeItem(at: directory)
        }
        try store.save([bot], edited: bot)
        #expect(try store.load() == [bot])

        var forged = bot
        forged.baseURL = URL(string: "https://attacker.example")!
        forged.backend = BackendLink(url: URL(string: "https://attacker.example")!, signIn: .token)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode([forged]).write(to: store.fileURL)
        #expect(try store.load() == [bot])
        #expect(try BotStore(fileURL: store.fileURL, keychain: keychain).load() == [bot]) // and the file was put back

        // The app's own edit moves where the key may go.
        var moved = bot
        moved.baseURL = URL(string: "https://hermes.example.com")!
        try store.save([moved], edited: moved)
        #expect(try store.load() == [moved])
    }

    /// The Keychain is locked as the app loads, and bots.json then names other addresses: once it
    /// opens, the key and the sign-in still go only where they were saved for.
    @Test(.realKeychain) func aBotLoadedWhileTheKeychainIsLockedGetsNoSecretsForOtherAddresses() throws {
        let fixture = KeychainFixture()
        let bot = BotConfiguration(
            name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        )
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot], edited: bot)
        try store.setAPIKey("gateway-key", for: bot.id)
        try store.setBackendCredential(.sessionToken("session-token"), for: bot.id)

        fixture.fail { _, _ in errSecInteractionNotAllowed }
        var other = bot
        other.baseURL = URL(string: "https://elsewhere.example")!
        other.backend = BackendLink(url: URL(string: "https://elsewhere.example")!, signIn: .token)
        try fixture.rewrite([other])
        #expect(try store.load() == [other])
        #expect(!store.isVerified(other))
        #expect(throws: BotStore.Refusal.unverified) { try store.apiKey(for: other) }
        #expect(throws: BotStore.Refusal.unverified) { try store.backendCredential(for: other) }

        fixture.fail(nil)
        #expect(throws: BotStore.Refusal.putBack(bot)) { try store.apiKey(for: other) }
        #expect(throws: BotStore.Refusal.putBack(bot)) { try store.backendCredential(for: other) }
        #expect(!store.isVerified(other))
        #expect(try BotStore(fileURL: store.fileURL, keychain: fixture.keychain).load() == [bot]) // the file too
        #expect(try store.apiKey(for: bot) == "gateway-key")
        #expect(try store.backendCredential(for: bot) == .sessionToken("session-token"))
        #expect(store.isVerified(bot))
    }

    /// A Bot saved before addresses were pinned, while the Keychain finds no pin and won't take
    /// one: it stays unverified, and none of its secrets is read until the pin is written.
    @Test(.realKeychain) func aBotWhosePinCantBeWrittenGetsNoSecrets() throws {
        let fixture = KeychainFixture()
        let bot = BotConfiguration(
            name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        )
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot])
        try store.setAPIKey("gateway-key", for: bot.id)
        try store.setBackendCredential(.sessionToken("session-token"), for: bot.id)

        fixture.fail { account, writing in
            guard account.hasSuffix(".destinations") else { return nil }
            return writing ? errSecInteractionNotAllowed : errSecItemNotFound
        }
        #expect(try store.load() == [bot])
        #expect(!store.isVerified(bot))
        #expect(throws: BotStore.Refusal.unverified) { try store.apiKey(for: bot) }
        #expect(throws: BotStore.Refusal.unverified) { try store.backendCredential(for: bot) }
        #expect(!store.isVerified(bot))

        fixture.fail(nil)
        #expect(try store.apiKey(for: bot) == "gateway-key")
        #expect(try store.backendCredential(for: bot) == .sessionToken("session-token"))
        #expect(store.isVerified(bot))
    }

    /// A Bot with no key says so; one whose addresses can't be checked yet says the Keychain can't
    /// be read, and tries again by itself.
    @Test(.realKeychain) func aMissingKeyAndAnUnreadableKeychainAreToldApart() throws {
        let fixture = KeychainFixture()
        let bot = BotConfiguration(name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold")
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot], edited: bot)
        #expect(try store.apiKey(for: bot) == nil)
        #expect(store.missingKey(for: bot) == .missingAPIKey)

        fixture.fail { _, _ in errSecInteractionNotAllowed }
        #expect(throws: BotStore.Refusal.unverified) { try store.apiKey(for: bot) }
        #expect(store.missingKey(for: bot) == .keychainUnavailable)
        #expect(HermesError.keychainUnavailable.isTransient)
        #expect(!HermesError.missingAPIKey.isTransient)
        #expect(BotStore.Refusal.unverified.errorDescription == HermesError.keychainUnavailable.errorDescription)
    }

    /// The addresses check out but the key's own read is refused (an item that needs the device
    /// unlocked, read at a locked wake; or the Keychain failing for a moment): the saved key isn't
    /// called missing, the Bot keeps trying, and it reads the key once the Keychain answers.
    @Test(arguments: [errSecInteractionNotAllowed, errSecMissingEntitlement, errSecNotAvailable])
    func aSavedKeyTheKeychainWontReadYetIsntCalledMissing(status: OSStatus) throws {
        let fixture = KeychainFixture(inMemory: true)
        let bot = BotConfiguration(
            name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        )
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot], edited: bot)
        try store.setAPIKey("gateway-key", for: bot.id)
        try store.setBackendCredential(.sessionToken("session-token"), for: bot.id)
        try store.setAccessSecret("access-secret", for: bot.id)

        fixture.fail { account, writing in writing || account.hasSuffix(".destinations") ? nil : status }
        #expect(throws: KeychainStore.Failure.unexpectedStatus(status)) { try store.apiKey(for: bot) }
        #expect(store.isVerified(bot))
        #expect(store.missingKey(for: bot) == .keychainUnavailable)
        #expect(store.missingKey(for: bot).keepsChecking)
        #expect(throws: KeychainStore.Failure.unexpectedStatus(status)) { try store.backendCredential(for: bot) }
        #expect(!store.foundNone(.backendCredential, for: bot))
        #expect(throws: KeychainStore.Failure.unexpectedStatus(status)) { try store.accessSecret(for: bot) }
        #expect(store.needsAnotherRead(bot))

        fixture.fail(nil)
        #expect(try store.apiKey(for: bot) == "gateway-key")
        #expect(try store.backendCredential(for: bot) == .sessionToken("session-token"))
        #expect(store.needsAnotherRead(bot)) // until the access secret is read again too
        #expect(try store.accessSecret(for: bot) == "access-secret")
        #expect(!store.needsAnotherRead(bot))
    }

    /// A key that isn't saved is still called missing, with the way to add it, once the Keychain
    /// answers: before a refused read and after one.
    @Test func aKeyThatIsntSavedIsStillCalledMissing() throws {
        let fixture = KeychainFixture(inMemory: true)
        let bot = BotConfiguration(
            name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        )
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot], edited: bot)
        #expect(try store.apiKey(for: bot) == nil)
        #expect(store.missingKey(for: bot) == .missingAPIKey)
        #expect(try store.backendCredential(for: bot) == nil)
        #expect(store.foundNone(.backendCredential, for: bot))
        #expect(!store.needsAnotherRead(bot))

        fixture.fail { account, writing in writing || account.hasSuffix(".destinations") ? nil : errSecInteractionNotAllowed }
        #expect(throws: KeychainStore.Failure.unexpectedStatus(errSecInteractionNotAllowed)) { try store.apiKey(for: bot) }
        #expect(store.missingKey(for: bot) == .keychainUnavailable)

        fixture.fail(nil)
        #expect(try store.apiKey(for: bot) == nil)
        #expect(store.missingKey(for: bot) == .missingAPIKey)
        #expect(!store.needsAnotherRead(bot))
    }

    /// The person moves a Bot to a new address with a new key, and the new address can't be
    /// pinned: the edit fails, and the new key never goes to the old address.
    @Test(.realKeychain) func aNewKeyWaitsForItsAddressToBePinned() throws {
        let fixture = KeychainFixture()
        let bot = BotConfiguration(name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold")
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot], edited: bot)
        try store.setAPIKey("old-key", for: bot.id)

        var moved = bot
        moved.baseURL = URL(string: "https://hermes.example.com")!
        fixture.fail { account, writing in writing && account.hasSuffix(".destinations") ? errSecInteractionNotAllowed : nil }
        #expect(throws: KeychainStore.Failure.unexpectedStatus(errSecInteractionNotAllowed)) {
            try store.save([moved], edited: moved, previous: [bot]) { try store.setAPIKey("new-key", for: bot.id) }
        }
        fixture.fail(nil)
        #expect(try store.apiKey(for: bot) == "old-key")
        #expect(throws: BotStore.Refusal.putBack(bot)) { try store.apiKey(for: moved) }

        // A key that can't be written undoes the edit, pin and all.
        fixture.fail { account, writing in writing && account == bot.id.uuidString ? errSecInteractionNotAllowed : nil }
        #expect(throws: KeychainStore.Failure.unexpectedStatus(errSecInteractionNotAllowed)) {
            try store.save([moved], edited: moved, previous: [bot]) { try store.setAPIKey("new-key", for: bot.id) }
        }
        fixture.fail(nil)
        #expect(try store.load() == [bot])
        #expect(try store.apiKey(for: bot) == "old-key")
    }

    /// Saving the list after the person edits one Bot moves that Bot's pin alone: another Bot's
    /// addresses, changed in bots.json while the Keychain was locked, stay unverified.
    @Test(.realKeychain) func theAppsOwnEditMovesThePinOfTheBotItEdited() throws {
        let fixture = KeychainFixture()
        let home = BotConfiguration(name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!, accent: "gold")
        let studio = BotConfiguration(name: "Studio", baseURL: URL(string: "http://studio.local:8642")!, accent: "ocean")
        defer { fixture.tearDown([home, studio]) }
        let store = fixture.store
        try store.save([home], edited: home)
        try store.save([home, studio], edited: studio)
        try store.setAPIKey("home-key", for: home.id)
        try store.setAPIKey("studio-key", for: studio.id)

        fixture.fail { _, _ in errSecInteractionNotAllowed }
        var other = home
        other.baseURL = URL(string: "https://elsewhere.example")!
        try fixture.rewrite([other, studio])
        #expect(try store.load() == [other, studio])
        fixture.fail(nil)

        var moved = studio
        moved.baseURL = URL(string: "https://studio.example.com")!
        try store.save([other, moved], edited: moved)
        #expect(try store.apiKey(for: moved) == "studio-key")
        #expect(throws: BotStore.Refusal.putBack(moved)) { try store.apiKey(for: studio) }
        #expect(throws: BotStore.Refusal.putBack(home)) { try store.apiKey(for: other) }
        #expect(try BotStore(fileURL: store.fileURL, keychain: fixture.keychain).load() == [home, moved])
    }

    @Test func insecureOverInternet() {
        let local = BotConfiguration(name: "a", baseURL: URL(string: "http://10.0.0.2:8642")!, accent: "gold")
        let remote = BotConfiguration(name: "b", baseURL: URL(string: "http://hermes.example.com")!, accent: "gold")
        let tls = BotConfiguration(name: "c", baseURL: URL(string: "https://hermes.example.com")!, accent: "gold")
        #expect(!local.isInsecureOverInternet)
        #expect(remote.isInsecureOverInternet)
        #expect(!tls.isInsecureOverInternet)
    }

    @Test(.realKeychain) func storeRoundTripsWithoutSecrets() throws {
        // A space in the path, like "Application Support", must survive percent-encoding.
        let directory = FileManager.default.temporaryDirectory.appending(path: "Hermes Store \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BotStore(fileURL: directory.appending(path: "bots.json"), keychain: KeychainStore(service: "test"))
        let bot = BotConfiguration(name: "Home", baseURL: URL(string: "http://localhost:8642")!, accent: "ocean")
        #expect(try store.load().isEmpty)
        try store.save([bot])
        #expect(try store.load() == [bot])
        #expect(try BotStore(fileURL: store.fileURL, keychain: store.keychain).load() == [bot])
        let json = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(!json.localizedCaseInsensitiveContains("key"))
    }

    @Test func backendLinks() throws {
        #expect(BackendLink.normalizedURL(from: "127.0.0.1")?.absoluteString == "http://127.0.0.1:9119")
        #expect(BackendLink.normalizedURL(from: "https://hermes.example.com/")?.absoluteString == "https://hermes.example.com")
        #expect(BackendLink.suggestedURL(forGateway: URL(string: "http://mac-mini.local:8642")!)?.absoluteString == "http://mac-mini.local:9119")
        #expect(BackendLink(url: URL(string: "http://127.0.0.1:9119")!, signIn: .automatic).isLoopback)
        #expect(!BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token).isLoopback)

        // Older files have no `backend` key.
        let old = #"[{"id":"6F1C2C5E-8B1D-4C55-9E2A-1F2B3C4D5E6F","name":"Hermes","baseURL":"http://127.0.0.1:8642","accent":"gold","createdAt":0}]"#
        let bots = try JSONDecoder().decode([BotConfiguration].self, from: Data(old.utf8))
        #expect(bots.first?.backend == nil)
        var bot = try #require(bots.first)
        bot.backend = BackendLink(url: URL(string: "http://127.0.0.1:9119")!, signIn: .password, username: "admin")
        let decoded = try JSONDecoder().decode(BotConfiguration.self, from: JSONEncoder().encode(bot))
        #expect(decoded.backend == bot.backend)
    }

    /// Clearing a legacy API key deletes `<id>` while keeping `<id>.destinations` pinned
    /// and `<id>.backend` intact, so tampering with `bots.json` is still rejected.
    @Test(.realKeychain) func clearLegacyAPIKeyPreservesDestinationsPinAndBackendCredential() throws {
        let fixture = KeychainFixture()
        let bot = BotConfiguration(
            name: "Home",
            baseURL: URL(string: "http://mac-mini.local:8642")!,
            accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .password, username: "admin")
        )
        defer { fixture.tearDown([bot]) }
        let store = fixture.store
        try store.save([bot], edited: bot)
        try store.setAPIKey("legacy-gateway-key", for: bot.id)
        try store.setBackendCredential(.cookies(["hermes_session_at": "session-cookie"]), for: bot.id)

        try store.clearLegacyAPIKey(for: bot)

        #expect(try store.apiKey(for: bot) == nil)
        #expect(try store.destinations(for: bot.id) == BotStore.Destinations(bot))
        #expect(store.isVerified(bot))
        #expect(try store.backendCredential(for: bot) == .cookies(["hermes_session_at": "session-cookie"]))

        // Address pinning still protects the backend credential against bots.json tampering.
        var forged = bot
        forged.backend = BackendLink(url: URL(string: "https://attacker.example")!, signIn: .password, username: "admin")
        #expect(throws: BotStore.Refusal.putBack(bot)) {
            try store.backendCredential(for: forged)
        }
    }

    /// v1 → v3 migration upgrades dual and legacy-only records in place, extracts `/p/<name>` into
    /// `profile`, preserves UUIDs, writes `bots.v2.backup.json` once, re-pins Keychain destinations
    /// before clearing `baseURL`, deletes old 8642 API keys, preserves legacy-only records with
    /// `needsBackendMigration`, and is idempotent on subsequent loads.
    @Test(.realKeychain) func migratesV1ToV3PreservingLegacyOnlyAndCleaningDualLegacy() throws {
        let fixture = KeychainFixture()
        let dualID = UUID()
        let legacyOnlyID = UUID()
        let dualBaseURL = URL(string: "https://hermes.example.com/p/research")!
        let dualBackend = BackendLink(url: URL(string: "https://hermes.example.com/backend")!, signIn: .password, username: "alice")
        let legacyOnlyURL = URL(string: "http://mac-mini.local:8642")!

        // Seed Keychain as an existing v1 install would have it: API key, backend cookie, and destinations pin.
        let seededDual = BotConfiguration(id: dualID, name: "Research", baseURL: dualBaseURL, accent: "gold", createdAt: Date(timeIntervalSinceReferenceDate: 100), backend: dualBackend, schemaVersion: 1)
        let seededLegacy = BotConfiguration(id: legacyOnlyID, name: "Home", baseURL: legacyOnlyURL, accent: "ocean", createdAt: Date(timeIntervalSinceReferenceDate: 200), schemaVersion: 1)
        defer { fixture.tearDown([seededDual, seededLegacy]) }

        let store = fixture.store
        try store.save([seededDual], edited: seededDual)
        try store.save([seededDual, seededLegacy], edited: seededLegacy)
        try store.setAPIKey("dual-legacy-key", for: dualID)
        try store.setBackendCredential(.cookies(["hermes_session_at": "cookie-val"]), for: dualID)
        try store.setAPIKey("home-legacy-key", for: legacyOnlyID)

        // Overwrite bots.json with authentic v1 JSON (no schemaVersion, no legacy, no profile).
        let v1JSON = """
        [
          {
            "accent" : "gold",
            "backend" : {
              "signIn" : "password",
              "url" : "https://hermes.example.com/backend",
              "username" : "alice"
            },
            "baseURL" : "https://hermes.example.com/p/research",
            "createdAt" : 100,
            "id" : "\(dualID.uuidString)",
            "name" : "Research"
          },
          {
            "accent" : "ocean",
            "baseURL" : "http://mac-mini.local:8642",
            "createdAt" : 200,
            "id" : "\(legacyOnlyID.uuidString)",
            "name" : "Home"
          }
        ]
        """
        let v1Data = Data(v1JSON.utf8)
        try v1Data.write(to: store.fileURL)

        let first = try store.loadWithStatus()
        #expect(first.migrationWarning == nil)
        #expect(first.bots.count == 2)

        let migratedDual = try #require(first.bots.first { $0.id == dualID })
        #expect(migratedDual.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migratedDual.id == dualID)
        #expect(migratedDual.name == "Research")
        #expect(migratedDual.baseURL == nil)
        #expect(migratedDual.backend == dualBackend)
        #expect(migratedDual.profile == "research")
        #expect(migratedDual.profileName == "research")
        #expect(!migratedDual.legacy)
        #expect(migratedDual.needsBackendMigration == nil)
        #expect(migratedDual.connectionKind == .backend)
        #expect(migratedDual.displayAddress == "hermes.example.com/backend")

        let migratedLegacy = try #require(first.bots.first { $0.id == legacyOnlyID })
        #expect(migratedLegacy.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migratedLegacy.id == legacyOnlyID)
        #expect(migratedLegacy.name == "Home")
        #expect(migratedLegacy.accent == "ocean")
        #expect(migratedLegacy.baseURL == nil)
        #expect(migratedLegacy.backend == nil)
        #expect(migratedLegacy.profile == nil)
        #expect(!migratedLegacy.legacy)
        #expect(migratedLegacy.isAwaitingBackendMigration)
        #expect(migratedLegacy.needsBackendMigration?.oldHost == "mac-mini.local:8642")
        #expect(migratedLegacy.needsBackendMigration?.suggestedBackendURL == URL(string: "http://mac-mini.local:9119"))
        #expect(migratedLegacy.connectionKind == .needsBackendMigration(oldHost: "mac-mini.local:8642"))

        // Backup contains exact original bytes in bots.v2.backup.json.
        #expect(store.backupFileURL.lastPathComponent == "bots.v2.backup.json")
        #expect(FileManager.default.fileExists(atPath: store.backupFileURL.path(percentEncoded: false)))
        #expect(try Data(contentsOf: store.backupFileURL) == v1Data)

        // Second load is idempotent: neither bots.json nor bots.v2.backup.json is modified.
        let v3MtimeBefore = try FileManager.default.attributesOfItem(atPath: store.fileURL.path(percentEncoded: false))[.modificationDate] as? Date
        let backupMtimeBefore = try FileManager.default.attributesOfItem(atPath: store.backupFileURL.path(percentEncoded: false))[.modificationDate] as? Date
        let second = try BotStore(fileURL: store.fileURL, keychain: fixture.keychain).loadWithStatus()
        #expect(second.bots == first.bots)
        #expect(second.migrationWarning == nil)
        let v3MtimeAfter = try FileManager.default.attributesOfItem(atPath: store.fileURL.path(percentEncoded: false))[.modificationDate] as? Date
        let backupMtimeAfter = try FileManager.default.attributesOfItem(atPath: store.backupFileURL.path(percentEncoded: false))[.modificationDate] as? Date
        #expect(v3MtimeBefore == v3MtimeAfter)
        #expect(backupMtimeBefore == backupMtimeAfter)

        // Keychain: destinations re-pinned, old 8642 API keys deleted, backend credential preserved.
        #expect(try store.destinations(for: dualID) == BotStore.Destinations(migratedDual))
        #expect(try store.destinations(for: dualID)?.gateway == nil)
        #expect(try store.destinations(for: dualID)?.backend == dualBackend)
        #expect(try store.apiKey(for: migratedDual) == nil)
        #expect(try store.backendCredential(for: migratedDual) == .cookies(["hermes_session_at": "cookie-val"]))
        #expect(try store.apiKey(for: migratedLegacy) == nil)
    }

    /// Pure-backend v2 records upgrade to v3 with zero field changes, zero Keychain writes
    /// (succeeding even with a locked Keychain), and preserve any existing `bots.v2.backup.json`.
    @Test func v2BackendOnlyUpgradesToV3WithZeroFieldChangesAndPreservesExistingBackup() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let backend = BackendLink(url: URL(string: "https://hermes.example.com/app")!, signIn: .token)
        let access = GatewayAccess(method: .serviceToken, clientID: "cf-client")
        let v2Bot = BotConfiguration(
            id: id, name: "Cloud", baseURL: nil, accent: "ocean",
            createdAt: Date(timeIntervalSinceReferenceDate: 500),
            backend: backend, access: access, profile: "ops", legacy: false, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Bot]) }

        let store = fixture.store
        try store.save([v2Bot], edited: v2Bot)
        try store.setBackendCredential(.sessionToken("tok-v2"), for: id)
        let originalBackup = Data("{\"sentinel\":\"original-v2-backup\"}".utf8)
        try originalBackup.write(to: store.backupFileURL)

        // Lock every Keychain read and write.
        let keychainWrites = Mutex<Int>(0)
        fixture.fail { _, writing in
            if writing { keychainWrites.withLock { $0 += 1 } }
            return errSecInteractionNotAllowed
        }

        let loaded = try store.loadWithStatus()
        #expect(loaded.migrationWarning == nil)
        #expect(loaded.bots.count == 1)
        let upgraded = loaded.bots[0]
        #expect(upgraded.schemaVersion == 3)
        #expect(upgraded.id == v2Bot.id)
        #expect(upgraded.name == v2Bot.name)
        #expect(upgraded.accent == v2Bot.accent)
        #expect(upgraded.createdAt == v2Bot.createdAt)
        #expect(upgraded.backend == v2Bot.backend)
        #expect(upgraded.access == v2Bot.access)
        #expect(upgraded.profile == v2Bot.profile)
        #expect(upgraded.baseURL == nil)
        #expect(!upgraded.legacy)
        #expect(upgraded.needsBackendMigration == nil)
        #expect(upgraded.connectionKind == .backend)
        #expect(keychainWrites.withLock { $0 } == 0)
        #expect(try Data(contentsOf: store.backupFileURL) == originalBackup)

        fixture.fail(nil)
        #expect(try store.backendCredential(for: upgraded) == .sessionToken("tok-v2"))
    }

    /// v2 dual-legacy migration MUST re-pin `<id>.destinations` (backend-only) BEFORE deleting the
    /// old 8642 Keychain `<id>` API key and clearing `baseURL`, while preserving `/p/<name>` in
    /// `profile` and writing `bots.v2.backup.json`.
    @Test func v2DualLegacyRePinsBeforeDeletingKeyAndPreservesProfile() throws {
        let log = Mutex<[(op: String, account: String)]>([])
        let directory = FileManager.default.temporaryDirectory.appending(path: "bots-dual-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = "co.caffeinatedcode.hermes.tests.\(UUID().uuidString)"
        let calls = KeychainStore.Calls.inMemoryRecording { op, account in
            log.withLock { $0.append((op, account)) }
        }
        let keychain = KeychainStore(service: service, macFallback: .legacyKeychain, calls: calls)
        let store = BotStore(fileURL: directory.appending(path: "bots.json"), keychain: keychain)

        let id = UUID()
        let oldGateway = URL(string: "https://hermes.example.com/p/research")!
        let backend = BackendLink(url: URL(string: "https://hermes.example.com/backend")!, signIn: .token)
        let v2Dual = BotConfiguration(
            id: id, name: "Studio", baseURL: oldGateway, accent: "gold",
            createdAt: Date(timeIntervalSinceReferenceDate: 300),
            backend: backend, profile: nil, legacy: true, schemaVersion: 2
        )
        try store.save([v2Dual], edited: v2Dual)
        try store.setAPIKey("legacy-8642-secret", for: id)
        try store.setBackendCredential(.sessionToken("backend-tok"), for: id)
        let preMigrationBytes = try Data(contentsOf: store.fileURL)

        log.withLock { $0.removeAll() }
        let result = try store.loadWithStatus()
        #expect(result.migrationWarning == nil)
        #expect(result.bots.count == 1)

        let migrated = result.bots[0]
        #expect(migrated.schemaVersion == 3)
        #expect(migrated.baseURL == nil)
        #expect(!migrated.legacy)
        #expect(migrated.profile == "research")
        #expect(migrated.backend == backend)
        #expect(migrated.needsBackendMigration == nil)
        #expect(migrated.connectionKind == .backend)

        // Backup file bots.v2.backup.json generated with exact pre-migration bytes.
        #expect(FileManager.default.fileExists(atPath: store.backupFileURL.path(percentEncoded: false)))
        #expect(try Data(contentsOf: store.backupFileURL) == preMigrationBytes)

        // Keychain destinations pinned to backend only, legacy API key removed, backend token kept.
        let destinations = try #require(try store.destinations(for: id))
        #expect(destinations.gateway == nil)
        #expect(destinations.backend == backend)
        #expect(try store.apiKey(for: migrated) == nil)
        #expect(try store.backendCredential(for: migrated) == .sessionToken("backend-tok"))

        // Verify strict ordering: re-pinning `<id>.destinations` occurred BEFORE deleting `<id>`.
        let ops = log.withLock { $0 }
        let repinIndex = try #require(ops.firstIndex { $0.op == "write" && $0.account == "\(id.uuidString).destinations" })
        let deleteIndex = try #require(ops.firstIndex { $0.op == "delete" && $0.account == id.uuidString })
        #expect(repinIndex < deleteIndex)
    }

    /// Proof that Keychain re-pinning order is mandatory: clearing `baseURL` on a dual-legacy
    /// record in `bots.json` WITHOUT first re-pinning `<id>.destinations` causes `BotStore.examine`
    /// to treat it as external tampering and roll `baseURL` back.
    @Test func v2DualLegacyWithoutRePinningFirstIsRolledBackByExamine() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let oldGateway = URL(string: "http://mac-mini.local:8642")!
        let backend = BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        let v2Dual = BotConfiguration(
            id: id, name: "Studio", baseURL: oldGateway, accent: "gold",
            backend: backend, legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Dual]) }

        let store = fixture.store
        try store.save([v2Dual], edited: v2Dual)
        try store.setAPIKey("legacy-8642-secret", for: id)

        // Simulate the WRONG migration order: clear baseURL and bump to v3 in bots.json WITHOUT
        // re-pinning `<id>.destinations` first.
        var clearedWithoutRepin = v2Dual
        clearedWithoutRepin.schemaVersion = BotConfiguration.currentSchemaVersion
        clearedWithoutRepin.baseURL = nil
        clearedWithoutRepin.legacy = false
        try fixture.rewrite([clearedWithoutRepin])

        // `examine` detects the mismatch against the old `{gateway, backend}` pin and rolls back!
        let loaded = try store.load()
        #expect(loaded.count == 1)
        #expect(loaded[0].baseURL == oldGateway)
        #expect(loaded[0].backend == backend)

        // And `bots.json` on disk was rolled back too.
        let disk = try JSONDecoder().decode([BotConfiguration].self, from: Data(contentsOf: store.fileURL))
        #expect(disk.first?.baseURL == oldGateway)
    }

    /// v2 legacy-only records are NEVER silently deleted: `id`, `name`, `accent`, `access`, and
    /// `profile` are preserved, `needsBackendMigration` is set with the old host and suggested
    /// backend URL, old 8642 API key is deleted, `bots.v2.backup.json` is kept, and saving a new
    /// backend later re-pins `destinations` cleanly.
    @Test func v2LegacyOnlyIsPreservedWithMigrationGuideAndReconnectsCleanly() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let oldGateway = URL(string: "http://mac-mini.local:8642/p/studio")!
        let access = GatewayAccess(method: .serviceToken, clientID: "cf-id")
        let v2Legacy = BotConfiguration(
            id: id, name: "Studio Mac", baseURL: oldGateway, accent: "ember",
            createdAt: Date(timeIntervalSinceReferenceDate: 400),
            backend: nil, access: access, profile: nil, legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Legacy]) }

        let store = fixture.store
        try store.save([v2Legacy], edited: v2Legacy)
        try store.setAPIKey("old-8642-key", for: id)
        try store.setAccessSecret("cf-secret", for: id)

        let result = try store.loadWithStatus()
        #expect(result.migrationWarning == nil)
        #expect(result.bots.count == 1)

        let preserved = result.bots[0]
        #expect(preserved.schemaVersion == 3)
        #expect(preserved.id == id)
        #expect(preserved.name == "Studio Mac")
        #expect(preserved.accent == "ember")
        #expect(preserved.access == access)
        #expect(preserved.profile == "studio")
        #expect(preserved.baseURL == nil)
        #expect(preserved.backend == nil)
        #expect(!preserved.legacy)
        #expect(preserved.isAwaitingBackendMigration)
        #expect(preserved.connectionKind == .needsBackendMigration(oldHost: "mac-mini.local:8642"))

        let migration = try #require(preserved.needsBackendMigration)
        #expect(migration.oldHost == "mac-mini.local:8642")
        #expect(migration.suggestedBackendURL == URL(string: "http://mac-mini.local:9119"))
        #expect(migration.bannerMessage(serverName: preserved.name) == "Studio Mac used the removed API server (port 8642). Enter its Hermes backend address to reconnect.")

        // Old 8642 API key cleared; backup preserved; access secret preserved.
        #expect(try store.apiKey(for: preserved) == nil)
        #expect(try store.accessSecret(for: preserved) == "cf-secret")
        #expect(FileManager.default.fileExists(atPath: store.backupFileURL.path(percentEncoded: false)))

        // User enters backend address and saves -> re-pins destinations to backend and clears migration state.
        var reconnected = preserved
        let newBackend = BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token)
        reconnected.backend = newBackend
        reconnected.needsBackendMigration = nil
        try store.save([reconnected], edited: reconnected)

        let afterReconnect = try BotStore(fileURL: store.fileURL, keychain: fixture.keychain).load()
        #expect(afterReconnect.first?.connectionKind == .backend)
        #expect(afterReconnect.first?.needsBackendMigration == nil)
        #expect(try store.destinations(for: id) == BotStore.Destinations(reconnected))
    }

    /// When Keychain is locked, a v2 dual-legacy record is NOT corrupted or cleared; migration
    /// warns and defers until the Keychain is unlocked on a subsequent load.
    @Test func lockedKeychainDefersDualLegacyMigrationUntilUnlocked() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let v2Dual = BotConfiguration(
            id: id, name: "Locked Dual",
            baseURL: URL(string: "http://mac-mini.local:8642")!,
            accent: "gold",
            backend: BackendLink(url: URL(string: "http://mac-mini.local:9119")!, signIn: .token),
            legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Dual]) }

        let store = fixture.store
        try store.save([v2Dual], edited: v2Dual)
        try store.setAPIKey("old-key", for: id)

        fixture.fail { _, _ in errSecInteractionNotAllowed }
        let deferred = try store.loadWithStatus()
        #expect(deferred.migrationWarning != nil)
        #expect(deferred.bots.count == 1)
        #expect(deferred.bots[0].schemaVersion == 2)
        #expect(deferred.bots[0].baseURL == v2Dual.baseURL)

        // Once unlocked, migration completes cleanly.
        fixture.fail(nil)
        let completed = try store.loadWithStatus()
        #expect(completed.migrationWarning == nil)
        #expect(completed.bots[0].schemaVersion == 3)
        #expect(completed.bots[0].baseURL == nil)
        #expect(try store.apiKey(for: completed.bots[0]) == nil)
    }

    /// If `bots.v1.backup.json` cannot be written, migration aborts writing `bots.json`, keeps the
    /// original v1 bytes on disk, and surfaces a warning while still returning the loaded bots.
    @Test func backupFailureAbortsMigrationWriteAndPreservesV1File() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bots-backup-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BotStore(fileURL: directory.appending(path: "bots.json"), keychain: KeychainStore(service: "test-\(UUID().uuidString)") { _, _ in errSecInteractionNotAllowed })
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let id = UUID()
        let v1Data = Data(#"[{"id":"\#(id.uuidString)","name":"Readonly","baseURL":"http://127.0.0.1:8642","accent":"gold","createdAt":0}]"#.utf8)
        try v1Data.write(to: store.fileURL)
        // Make the parent directory read-only so writing `bots.v1.backup.json` fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path(percentEncoded: false)) }

        let result = try store.loadWithStatus()
        #expect(result.bots.count == 1)
        #expect(result.bots[0].id == id)
        #expect(result.migrationWarning != nil)
        // Original v1 bots.json is untouched on disk.
        #expect(try Data(contentsOf: store.fileURL) == v1Data)
    }

    /// If writing the migrated `bots.json` fails after the legacy API keys were removed, the keys
    /// and address pins are put back with the old file, the load warns, and a later load retries
    /// the migration and cleans the old keys up.
    @Test func writeFailureDuringMigrationRestoresLegacyKeysAndPinsThenRetries() throws {
        let fixture = KeychainFixture(inMemory: true)
        let dualID = UUID()
        let legacyID = UUID()
        let oldGateway = URL(string: "https://hermes.example.com/p/research")!
        let backend = BackendLink(url: URL(string: "https://hermes.example.com/backend")!, signIn: .token)
        let v2Dual = BotConfiguration(
            id: dualID, name: "Research", baseURL: oldGateway, accent: "gold",
            createdAt: Date(timeIntervalSinceReferenceDate: 100),
            backend: backend, legacy: true, schemaVersion: 2
        )
        let v2Legacy = BotConfiguration(
            id: legacyID, name: "Home", baseURL: URL(string: "https://mac-mini.local:8642")!,
            accent: "ocean", createdAt: Date(timeIntervalSinceReferenceDate: 200),
            backend: nil, legacy: true, schemaVersion: 2
        )
        let directory = fixture.directory
        defer { fixture.tearDown([v2Dual, v2Legacy]) }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path(percentEncoded: false)) }

        let store = fixture.store
        try store.save([v2Dual], edited: v2Dual)
        try store.save([v2Dual, v2Legacy], edited: v2Legacy)
        try store.setAPIKey("dual-legacy-key", for: dualID)
        try store.setAPIKey("home-legacy-key", for: legacyID)
        try store.setBackendCredential(.sessionToken("dual-backend-token"), for: dualID)
        let originalData = try Data(contentsOf: store.fileURL)
        try originalData.write(to: store.backupFileURL)

        // A backup already exists, so only the migrated `bots.json` write fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path(percentEncoded: false))
        let failed = try store.loadWithStatus()
        #expect(failed.migrationWarning != nil)
        #expect(failed.bots == [v2Dual, v2Legacy])
        #expect(try Data(contentsOf: store.fileURL) == originalData)
        #expect(try store.destinations(for: dualID) == BotStore.Destinations(v2Dual))
        #expect(try store.destinations(for: legacyID) == BotStore.Destinations(v2Legacy))
        #expect(try store.apiKey(for: v2Dual) == "dual-legacy-key")
        #expect(try store.apiKey(for: v2Legacy) == "home-legacy-key")
        #expect(try store.backendCredential(for: v2Dual) == .sessionToken("dual-backend-token"))
        #expect(store.isVerified(v2Dual))
        #expect(store.isVerified(v2Legacy))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path(percentEncoded: false))
        let retried = BotStore(fileURL: store.fileURL, keychain: fixture.keychain)
        let completed = try retried.loadWithStatus()
        #expect(completed.migrationWarning == nil)
        #expect(completed.bots.count == 2)
        let migratedDual = try #require(completed.bots.first { $0.id == dualID })
        #expect(migratedDual.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migratedDual.baseURL == nil)
        #expect(migratedDual.backend == backend)
        #expect(migratedDual.profile == "research")
        #expect(try retried.destinations(for: dualID) == BotStore.Destinations(migratedDual))
        #expect(try retried.apiKey(for: migratedDual) == nil)
        #expect(try retried.backendCredential(for: migratedDual) == .sessionToken("dual-backend-token"))
        let migratedLegacy = try #require(completed.bots.first { $0.id == legacyID })
        #expect(migratedLegacy.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migratedLegacy.isAwaitingBackendMigration)
        #expect(try retried.destinations(for: legacyID) == BotStore.Destinations(migratedLegacy))
        #expect(try retried.apiKey(for: migratedLegacy) == nil)
        #expect(try Data(contentsOf: store.backupFileURL) == originalData)
    }

    /// A failed legacy API key deletion rolls its address pin back, keeps the key usable, warns,
    /// and retries on the next load.
    @Test func legacyKeyRemovalFailureRestoresPinKeepsKeyAndRetries() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let v2Legacy = BotConfiguration(
            id: id, name: "Home", baseURL: URL(string: "http://mac-mini.local:8642")!,
            accent: "gold", createdAt: Date(timeIntervalSinceReferenceDate: 300),
            legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Legacy]) }
        let store = fixture.store
        try store.save([v2Legacy], edited: v2Legacy)
        try store.setAPIKey("old-key", for: id)
        let originalData = try Data(contentsOf: store.fileURL)

        fixture.fail { account, writing in
            writing && account == id.uuidString ? errSecInteractionNotAllowed : nil
        }
        let result = try store.loadWithStatus()
        #expect(result.migrationWarning != nil)
        #expect(result.bots == [v2Legacy])
        #expect(try Data(contentsOf: store.fileURL) == originalData)
        #expect(try store.destinations(for: id) == BotStore.Destinations(v2Legacy))
        #expect(try store.apiKey(for: v2Legacy) == "old-key")
        #expect(store.isVerified(v2Legacy))

        fixture.fail(nil)
        let retried = BotStore(fileURL: store.fileURL, keychain: fixture.keychain)
        let completed = try retried.loadWithStatus()
        #expect(completed.migrationWarning == nil)
        #expect(completed.bots.count == 1)
        let migrated = completed.bots[0]
        #expect(migrated.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migrated.baseURL == nil)
        #expect(migrated.isAwaitingBackendMigration)
        #expect(try retried.destinations(for: id) == BotStore.Destinations(migrated))
        #expect(try retried.apiKey(for: migrated) == nil)
    }

    /// If the legacy API key can't be read before deletion (for a safe rollback), that record is
    /// left untouched with a warning and migrated once the Keychain answers again.
    @Test func legacyKeyReadFailureDefersMigrationAndRetries() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let endpoint = BackendLink(url: URL(string: "https://hermes.example.com/backend")!, signIn: .token)
        let v2Dual = BotConfiguration(
            id: id, name: "Studio", baseURL: URL(string: "https://hermes.example.com/p/research")!,
            accent: "gold", createdAt: Date(timeIntervalSinceReferenceDate: 350),
            backend: endpoint, legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Dual]) }
        let store = fixture.store
        try store.save([v2Dual], edited: v2Dual)
        try store.setAPIKey("old-key", for: id)
        let originalData = try Data(contentsOf: store.fileURL)

        fixture.fail { account, writing in
            !writing && account == id.uuidString ? errSecInteractionNotAllowed : nil
        }
        let result = try store.loadWithStatus()
        #expect(result.migrationWarning != nil)
        #expect(result.bots == [v2Dual])
        #expect(try Data(contentsOf: store.fileURL) == originalData)
        #expect(try store.destinations(for: id) == BotStore.Destinations(v2Dual))

        fixture.fail(nil)
        #expect(try store.apiKey(for: v2Dual) == "old-key")
        let retried = BotStore(fileURL: store.fileURL, keychain: fixture.keychain)
        let completed = try retried.loadWithStatus()
        #expect(completed.migrationWarning == nil)
        let migrated = try #require(completed.bots.first)
        #expect(migrated.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migrated.baseURL == nil)
        #expect(try retried.destinations(for: id) == BotStore.Destinations(migrated))
        #expect(try retried.apiKey(for: migrated) == nil)
    }

    /// A failed pin write during migration leaves the legacy key and old configuration intact,
    /// warns, and retries on the next load.
    @Test func pinFailureDuringMigrationLeavesLegacyKeyAndRetries() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let backend = BackendLink(url: URL(string: "https://hermes.example.com/backend")!, signIn: .token)
        let v2Dual = BotConfiguration(
            id: id, name: "Studio", baseURL: URL(string: "https://hermes.example.com/p/research")!,
            accent: "gold", createdAt: Date(timeIntervalSinceReferenceDate: 375),
            backend: backend, legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([v2Dual]) }
        let store = fixture.store
        try store.save([v2Dual], edited: v2Dual)
        try store.setAPIKey("old-key", for: id)
        let originalData = try Data(contentsOf: store.fileURL)

        fixture.fail { account, writing in
            writing && account.hasSuffix(".destinations") ? errSecInteractionNotAllowed : nil
        }
        let result = try store.loadWithStatus()
        #expect(result.migrationWarning != nil)
        #expect(result.bots == [v2Dual])
        #expect(try Data(contentsOf: store.fileURL) == originalData)
        #expect(try store.destinations(for: id) == BotStore.Destinations(v2Dual))
        #expect(try store.apiKey(for: v2Dual) == "old-key")

        fixture.fail(nil)
        let retried = BotStore(fileURL: store.fileURL, keychain: fixture.keychain)
        let completed = try retried.loadWithStatus()
        #expect(completed.migrationWarning == nil)
        let migrated = try #require(completed.bots.first)
        #expect(migrated.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(try retried.destinations(for: id) == BotStore.Destinations(migrated))
        #expect(try retried.apiKey(for: migrated) == nil)
    }

    /// When one record's Keychain migration fails and another's succeeds, the good record is
    /// written, each pin matches its record's configuration, the load warns, and the next load
    /// retries only what is left.
    @Test func partialMigrationFailureWarnsKeepsPinsConsistentAndRetries() throws {
        let fixture = KeychainFixture(inMemory: true)
        let firstID = UUID()
        let secondID = UUID()
        let firstBackend = BackendLink(url: URL(string: "https://a.example/backend")!, signIn: .token)
        let first = BotConfiguration(
            id: firstID, name: "First", baseURL: URL(string: "https://a.example/p/one")!,
            accent: "gold", createdAt: Date(timeIntervalSinceReferenceDate: 400),
            backend: firstBackend, legacy: true, schemaVersion: 2
        )
        let second = BotConfiguration(
            id: secondID, name: "Second", baseURL: URL(string: "http://mac-mini.local:8642")!,
            accent: "ocean", createdAt: Date(timeIntervalSinceReferenceDate: 500),
            backend: nil, legacy: true, schemaVersion: 2
        )
        defer { fixture.tearDown([first, second]) }
        let store = fixture.store
        try store.save([first], edited: first)
        try store.save([first, second], edited: second)
        try store.setAPIKey("first-key", for: firstID)
        try store.setAPIKey("second-key", for: secondID)
        try store.setBackendCredential(.sessionToken("first-token"), for: firstID)

        fixture.fail { account, writing in
            writing && account == secondID.uuidString ? errSecInteractionNotAllowed : nil
        }
        let partial = try store.loadWithStatus()
        #expect(partial.migrationWarning != nil)
        #expect(partial.bots.count == 2)
        let migratedFirst = try #require(partial.bots.first { $0.id == firstID })
        let pendingSecond = try #require(partial.bots.first { $0.id == secondID })
        #expect(migratedFirst.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(migratedFirst.baseURL == nil)
        #expect(pendingSecond.schemaVersion == 2)
        #expect(pendingSecond.baseURL == second.baseURL)
        #expect(try store.destinations(for: firstID) == BotStore.Destinations(migratedFirst))
        #expect(try store.destinations(for: secondID) == BotStore.Destinations(second))
        #expect(try store.apiKey(for: migratedFirst) == nil)
        #expect(try store.apiKey(for: second) == "second-key")
        #expect(try store.backendCredential(for: migratedFirst) == .sessionToken("first-token"))
        let disk = try JSONDecoder().decode([BotConfiguration].self, from: Data(contentsOf: store.fileURL))
        #expect(disk == partial.bots)

        fixture.fail(nil)
        let retried = BotStore(fileURL: store.fileURL, keychain: fixture.keychain)
        let completed = try retried.loadWithStatus()
        #expect(completed.migrationWarning == nil)
        #expect(completed.bots.allSatisfy { $0.schemaVersion == BotConfiguration.currentSchemaVersion })
        let migratedSecond = try #require(completed.bots.first { $0.id == secondID })
        #expect(try retried.destinations(for: secondID) == BotStore.Destinations(migratedSecond))
        #expect(try retried.apiKey(for: migratedSecond) == nil)
        #expect(try retried.backendCredential(for: migratedFirst) == .sessionToken("first-token"))
    }

    /// Pure-backend v2 records omit `"baseURL"`, encode `"signIn"` explicitly, round-trip cleanly,
    /// and support address matching across backend URLs, profiles, and legacy gateway URLs.
    @Test(.realKeychain) func v2BackendOnlyRoundTripsWithoutBaseURLAndMatchesAddresses() throws {
        let fixture = KeychainFixture()
        let backend = BackendLink(url: URL(string: "https://hermes.example.com/app")!, signIn: .token)
        let bot = BotConfiguration(name: "Cloud", accent: "ocean", backend: backend, profile: "ops")
        defer { fixture.tearDown([bot]) }

        #expect(bot.schemaVersion == BotConfiguration.currentSchemaVersion)
        #expect(bot.baseURL == nil)
        #expect(!bot.legacy)
        #expect(bot.connectionKind == .backend)
        #expect(bot.primaryURL == backend.url)
        #expect(bot.profileName == "ops")
        #expect(bot.displayAddress == "hermes.example.com/app")
        #expect(bot.hosts == ["hermes.example.com"])
        #expect(!bot.isInsecureOverInternet)

        let store = fixture.store
        try store.save([bot], edited: bot)
        try store.setBackendCredential(.sessionToken("tok-123"), for: bot.id)

        let jsonText = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(!jsonText.contains("\"baseURL\""))
        #expect(jsonText.contains("\"schemaVersion\" : 3"))
        #expect(jsonText.contains("\"legacy\" : false"))
        #expect(jsonText.contains("\"signIn\" : \"token\""))
        #expect(jsonText.contains("\"profile\" : \"ops\""))

        let reloaded = try BotStore(fileURL: store.fileURL, keychain: fixture.keychain).load()
        #expect(reloaded == [bot])
        #expect(try store.backendCredential(for: bot) == .sessionToken("tok-123"))
        #expect(try store.apiKey(for: bot) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.backupFileURL.path(percentEncoded: false)))

        // Address matching: matches same backend + profile, rejects different profile, matches legacy gateway URL.
        #expect(bot.matches(backendURL: backend.url, gatewayURL: nil, profile: "ops"))
        #expect(!bot.matches(backendURL: backend.url, gatewayURL: nil, profile: "other"))
        #expect(!bot.matches(backendURL: backend.url, gatewayURL: nil, profile: nil))

        let dual = BotConfiguration(
            name: "Dual",
            baseURL: URL(string: "http://127.0.0.1:8642")!,
            accent: "gold",
            backend: BackendLink(url: URL(string: "http://127.0.0.1:9119")!, signIn: .automatic)
        )
        #expect(dual.matches(backendURL: URL(string: "http://127.0.0.1:9119")!, gatewayURL: nil))
        #expect(dual.matches(backendURL: nil, gatewayURL: URL(string: "http://127.0.0.1:8642")!))
        #expect(!dual.matches(backendURL: URL(string: "http://10.0.0.9:9119")!, gatewayURL: URL(string: "http://10.0.0.9:8642")!))
    }

    /// `BackendProbeError.classify` keeps sign-in, unreachable, and outdated-version errors distinct.
    @Test func backendProbeErrorDistinguishesSignInUnreachableAndOldVersion() {
        let url = URL(string: "http://127.0.0.1:9119")!

        let auth = BackendProbeError.classify(BackendClient.Failure.signInRequired, url: url)
        guard case .signInRequired = auth else {
            Issue.record("Expected signInRequired, got \(auth)")
            return
        }

        let badCreds = BackendProbeError.classify(BackendClient.Failure.invalidCredentials, url: url)
        guard case .signInRequired = badCreds else {
            Issue.record("Expected signInRequired for invalidCredentials, got \(badCreds)")
            return
        }

        let unreachable = BackendProbeError.classify(URLError(.cannotConnectToHost), url: url)
        guard case .unreachable(let msg, let suggestion) = unreachable else {
            Issue.record("Expected unreachable, got \(unreachable)")
            return
        }
        #expect(msg.contains("127.0.0.1"))
        #expect(suggestion?.contains("hermes serve") == true)

        let withheld = BackendProbeError.classify(BackendClient.Failure.tokenNotFound, url: url)
        guard case .signInRequired(let tokenMessage, let tokenSuggestion) = withheld else {
            Issue.record("Expected signInRequired for a withheld token, got \(withheld)")
            return
        }
        #expect(tokenMessage == BotModeStop.tokenWithheldSteps)
        #expect(tokenSuggestion == nil)

        let unrouted404 = BackendProbeError.classify(BackendClient.Failure.http(404, "No such API endpoint"), url: url)
        guard case .unsupportedVersion(let oldMsg, let oldSuggestion) = unrouted404 else {
            Issue.record("Expected unsupportedVersion for unrouted 404, got \(unrouted404)")
            return
        }
        #expect(oldMsg.contains("too old"))
        #expect(oldSuggestion?.contains("hermes update") == true)

        let missingRPC = BackendProbeError.classify(GatewayRPCError(code: -32601, message: "Method not found", data: nil), url: url)
        guard case .unsupportedVersion = missingRPC else {
            Issue.record("Expected unsupportedVersion for -32601, got \(missingRPC)")
            return
        }
    }

    @Test func removingAGatewaysCredentialsRemovesEverySecretTheKeychainKeeps() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let bot = BotConfiguration(
            id: id, name: "Home", baseURL: URL(string: "http://127.0.0.1:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://127.0.0.1:9119")!, signIn: .token),
            access: GatewayAccess(method: .serviceToken, clientID: "access-client")
        )
        defer { fixture.tearDown([]) }
        try fixture.store.save([bot], edited: bot)
        try fixture.store.setAPIKey("key", for: id)
        try fixture.store.setBackendCredential(.sessionToken("backend"), for: id)
        try fixture.store.setAccessSecret("secret", for: id)
        try fixture.store.setAccessSession(
            AccessSession(cookies: ["CF_Authorization": "cookie"], expires: nil, email: nil, signedInAt: .now),
            for: id
        )

        try fixture.store.removeCredentials(for: id)

        for account in [id.uuidString, "\(id.uuidString).backend", "\(id.uuidString).access",
                        "\(id.uuidString).access-session", "\(id.uuidString).destinations"] {
            #expect(try fixture.keychain.string(for: account) == nil)
        }
    }

    /// A secret that couldn't be deleted says so, and the API key is still there: the gateway stays
    /// in the app, so removing it again can finish the job.
    @Test func aFailedCredentialRemovalKeepsTheAPIKeyAndThrows() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let bot = BotConfiguration(
            id: id, name: "Home", baseURL: URL(string: "http://127.0.0.1:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://127.0.0.1:9119")!, signIn: .token),
            access: GatewayAccess(method: .serviceToken, clientID: "access-client")
        )
        defer { fixture.tearDown([]) }
        try fixture.store.save([bot], edited: bot)
        try fixture.store.setAPIKey("key", for: id)
        try fixture.store.setBackendCredential(.sessionToken("backend"), for: id)
        try fixture.store.setAccessSecret("secret", for: id)

        fixture.fail { account, writing in
            writing && account == "\(id.uuidString).access" ? errSecInteractionNotAllowed : nil
        }
        #expect(throws: KeychainStore.Failure.unexpectedStatus(errSecInteractionNotAllowed)) {
            try fixture.store.removeCredentials(for: id)
        }
        #expect(try fixture.keychain.string(for: id.uuidString) == "key")
        #expect(try fixture.keychain.string(for: "\(id.uuidString).access") == "secret")
        #expect(try fixture.keychain.string(for: "\(id.uuidString).backend") == nil)
    }

    /// Once the Keychain answers again, removing the gateway's credentials finishes what the
    /// failed attempt left behind: its API key stayed for this retry.
    @Test func removingCredentialsAgainFinishesAfterAFailedAttempt() throws {
        let fixture = KeychainFixture(inMemory: true)
        let id = UUID()
        let bot = BotConfiguration(
            id: id, name: "Home", baseURL: URL(string: "http://127.0.0.1:8642")!, accent: "gold",
            backend: BackendLink(url: URL(string: "http://127.0.0.1:9119")!, signIn: .token),
            access: GatewayAccess(method: .serviceToken, clientID: "access-client")
        )
        defer { fixture.tearDown([]) }
        try fixture.store.save([bot], edited: bot)
        try fixture.store.setAPIKey("key", for: id)
        try fixture.store.setBackendCredential(.sessionToken("backend"), for: id)
        try fixture.store.setAccessSecret("secret", for: id)
        try fixture.store.setAccessSession(
            AccessSession(cookies: ["CF_Authorization": "cookie"], expires: nil, email: nil, signedInAt: .now),
            for: id
        )

        fixture.fail { account, writing in
            writing && account == "\(id.uuidString).access" ? errSecInteractionNotAllowed : nil
        }
        #expect(throws: KeychainStore.Failure.unexpectedStatus(errSecInteractionNotAllowed)) {
            try fixture.store.removeCredentials(for: id)
        }
        fixture.fail(nil)
        try fixture.store.removeCredentials(for: id)

        for account in [id.uuidString, "\(id.uuidString).backend", "\(id.uuidString).access",
                        "\(id.uuidString).access-session", "\(id.uuidString).destinations"] {
            #expect(try fixture.keychain.string(for: account) == nil)
        }
    }
}

/// A Bot store on a Keychain whose reads and writes a test can make fail, as a locked or refusing
/// one does. What the rule lets through reaches the real Keychain, so its tests carry
/// `.realKeychain`, unless the fixture keeps its items in memory.
private struct KeychainFixture {
    typealias Rule = @Sendable (_ account: String, _ writing: Bool) -> OSStatus?

    private final class Faults: Sendable {
        let rule = Mutex<Rule?>(nil)
    }

    private let faults = Faults()
    let directory = FileManager.default.temporaryDirectory.appending(path: "bots-\(UUID().uuidString)")
    let keychain: KeychainStore
    let store: BotStore

    init(inMemory: Bool = false) {
        let faults = faults
        let service = "co.caffeinatedcode.hermes.tests.\(UUID().uuidString)"
        let fault: Rule = { account, writing in faults.rule.withLock { $0 }?(account, writing) }
        keychain = inMemory
            ? KeychainStore(service: service, macFallback: .legacyKeychain, calls: .inMemory(), fault: fault)
            : KeychainStore(service: service, fault: fault)
        store = BotStore(fileURL: directory.appending(path: "bots.json"), keychain: keychain)
    }

    /// Nil lets every read and write through again.
    func fail(_ rule: Rule?) {
        faults.rule.withLock { $0 = rule }
    }

    /// bots.json as something other than the app writes it.
    func rewrite(_ bots: [BotConfiguration]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(bots).write(to: store.fileURL)
    }

    func tearDown(_ bots: [BotConfiguration]) {
        fail(nil)
        for bot in bots {
            try? store.setBackendCredential(nil, for: bot.id)
            try? store.removeAPIKey(for: bot.id)
        }
        try? FileManager.default.removeItem(at: directory)
    }
}

private extension KeychainStore.Calls {
    /// A Keychain that keeps its items in a table, by keychain and account.
    static func inMemory() -> Self {
        inMemoryRecording { _, _ in }
    }

    static func inMemoryRecording(_ record: @escaping @Sendable (_ op: String, _ account: String) -> Void) -> Self {
        let table = MemoryTable()
        return Self(
            copyMatching: { query in
                let account = query[kSecAttrAccount as String] as? String ?? ""
                record("read", account)
                return table.items.withLock { $0[MemoryTable.key(query)] }.map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
            },
            update: { query, attributes in
                let account = query[kSecAttrAccount as String] as? String ?? ""
                return table.items.withLock { items in
                    guard items[MemoryTable.key(query)] != nil else { return errSecItemNotFound }
                    record("write", account)
                    if let data = attributes[kSecValueData as String] as? Data { items[MemoryTable.key(query)] = data }
                    return errSecSuccess
                }
            },
            add: { item in
                let account = item[kSecAttrAccount as String] as? String ?? ""
                record("write", account)
                table.items.withLock { $0[MemoryTable.key(item)] = item[kSecValueData as String] as? Data }
                return errSecSuccess
            },
            delete: { query in
                let account = query[kSecAttrAccount as String] as? String ?? ""
                record("delete", account)
                return table.items.withLock { $0.removeValue(forKey: MemoryTable.key(query)) } == nil ? errSecItemNotFound : errSecSuccess
            }
        )
    }
}

private final class MemoryTable: Sendable {
    let items = Mutex<[String: Data]>([:])

    static func key(_ query: [String: Any]) -> String {
        let dataProtection = query[kSecUseDataProtectionKeychain as String] as? Bool ?? false
        return "\(dataProtection)/\(query[kSecAttrAccount as String] as? String ?? "")"
    }
}

@Suite("Bot Mode's address check")
struct BackendCheckTests {
    private func status(_ json: String) throws -> BackendStatus {
        BackendStatus(json: try #require(JSONValue.parse(json)))
    }

    @Test func offersOnlyTheSignInsTheBackendTakes() throws {
        let open = try status(#"{"version":"0.21.6","auth_required":false,"auth_providers":[]}"#)
        #expect(BackendCheck.classify(open) == .backend(signIns: [.automatic, .token], version: "0.21.6"))

        let both = try status(#"{"auth_required":true,"auth_providers":["session-token","basic"]}"#)
        #expect(BackendCheck.signIns(for: both) == [.token, .password])

        let tokenOnly = try status(#"{"auth_required":true,"auth_providers":["session-token"]}"#)
        #expect(BackendCheck.classify(tokenOnly).offeredSignIns == [.token])

        let passwordOnly = try status(#"{"auth_required":true,"auth_providers":[{"name":"basic"}]}"#)
        #expect(BackendCheck.classify(passwordOnly).offeredSignIns == [.password])

        let nousOnly = try status(#"{"auth_required":true,"auth_providers":["nous","oidc"]}"#)
        #expect(BackendCheck.classify(nousOnly) == .unsupported(providers: ["nous", "oidc"]))
        #expect(BackendCheck.classify(nousOnly).offeredSignIns.isEmpty)
    }

    @Test func anAddressThatDidNotAnswerKeepsEverySignInOnOffer() {
        let check = BackendCheck.unreachable("Couldn't connect.")
        #expect(check.offeredSignIns == BackendLink.SignIn.allCases)
        #expect(check.acceptsBotMode)
        // A password is never preselected on an address that didn't say it has one.
        #expect(check.preferredSignIn(current: nil) == .automatic)
    }

    @Test func addressesBotModeCannotUseOfferNothing() {
        for check in [BackendCheck.apiServer, .notHermes, .unsupported(providers: ["nous"])] {
            #expect(check.offeredSignIns.isEmpty)
            #expect(!check.acceptsBotMode)
            #expect(check.preferredSignIn(current: .password) == nil)
        }
    }

    @Test func keepsTheChosenSignInWhileItIsOffered() {
        let both = BackendCheck.backend(signIns: [.token, .password], version: nil)
        #expect(both.preferredSignIn(current: .token) == .token)
        #expect(both.preferredSignIn(current: .password) == .password)
        // Automatic isn't offered on a gated backend: the password it has comes first.
        #expect(both.preferredSignIn(current: .automatic) == .password)

        let tokenOnly = BackendCheck.backend(signIns: [.token], version: nil)
        #expect(tokenOnly.preferredSignIn(current: .password) == .token)

        let open = BackendCheck.backend(signIns: [.automatic, .token], version: nil)
        #expect(open.preferredSignIn(current: .password) == .automatic)
    }

    @Test func whenBotModeStopsTrying() {
        #expect(BotModeStop.after(.apiServer, signInRefused: false) == .wrongServer)
        // Something other than Hermes keeps its own error, which already stops the retries.
        #expect(BotModeStop.after(.notHermes, signInRefused: true) == nil)
        #expect(BotModeStop.after(.unsupported(providers: ["nous"]), signInRefused: false) == .refused)
        #expect(BotModeStop.after(.backend(signIns: [.password], version: nil), signInRefused: true) == .refused)
        // A backend that failed some other way, or an address that didn't answer, is retried.
        #expect(BotModeStop.after(.backend(signIns: [.password], version: nil), signInRefused: false) == nil)
        #expect(BotModeStop.after(.unreachable("Timed out."), signInRefused: true) == nil)
    }

    /// A gateway's Webapp (Hermes 0.23) answers `/api/status` as an ungated backend but keeps its
    /// session token off its page: signing in by itself never works, so Bot Mode stops and asks
    /// for the token instead of retrying behind "Bots offline".
    @Test func aWithheldTokenStopsBotModeAndAsksForIt() {
        let webapp = BackendCheck.backend(signIns: [.automatic, .token], version: "0.23.6")
        #expect(BotModeStop.after(webapp, signInRefused: false, tokenNotFound: true) == .tokenWithheld)
        // A token that was read and then refused is a refusal; any other failure is retried.
        #expect(BotModeStop.after(webapp, signInRefused: true, tokenNotFound: true) == .refused)
        #expect(BotModeStop.after(webapp, signInRefused: false, tokenNotFound: false) == nil)
        // Only where signing in by itself was on offer; the gateway's API server stays wrongServer.
        #expect(BotModeStop.after(.backend(signIns: [.password], version: nil), signInRefused: false, tokenNotFound: true) == nil)
        #expect(BotModeStop.after(.apiServer, signInRefused: false, tokenNotFound: true) == .wrongServer)
        #expect(BotModeStop.tokenWithheldSteps.contains("webapp/session-token"))
        #expect(BotModeStop.tokenWithheldSteps.contains("Session token"))
    }

    @Test func showsTheBackendAddressAsTyped() throws {
        let link = BackendLink(url: try #require(URL(string: "http://studio.local:9119")), signIn: .token)
        #expect(link.displayAddress == "studio.local:9119")
        let https = BackendLink(url: try #require(URL(string: "https://hermes.example.com")), signIn: .password)
        #expect(https.displayAddress == "hermes.example.com")
    }
}
