import Foundation
import Security
import Synchronization

/// A Hermes server the app can talk to.
///
/// Sign-in credentials are deliberately not properties: they live in the Keychain under
/// ``id`` and never touch the JSON file this type is saved to.
public struct BotConfiguration: Identifiable, Hashable, Codable, Sendable {
    public static let currentSchemaVersion = 3

    /// Pending migration state for a v1/v2 legacy-only record whose API server (port 8642) was
    /// removed. The record is preserved intact until the user enters its Hermes backend address.
    public struct BackendMigration: Hashable, Codable, Sendable {
        /// Host (and port when present) from the removed legacy API server URL.
        public var oldHost: String
        /// Original legacy URL, kept solely to prefill `BackendLink.suggestedURL(forGateway:)`.
        public var legacyURL: URL?

        public init(oldHost: String, legacyURL: URL? = nil) {
            self.oldHost = oldHost
            self.legacyURL = legacyURL
        }

        /// Suggested Hermes backend URL derived from the removed API server host/URL.
        public var suggestedBackendURL: URL? {
            if let legacyURL {
                return BackendLink.suggestedURL(forGateway: legacyURL)
            }
            guard !oldHost.isEmpty else { return nil }
            return BotConfiguration.normalizedURL(from: oldHost).flatMap(BackendLink.suggestedURL(forGateway:))
        }

        /// Orange banner copy shown for a preserved legacy-only server record.
        public func bannerMessage(serverName: String) -> String {
            String(localized: "\(serverName) used the removed API server (port 8642). Enter its Hermes backend address to reconnect.")
        }
    }

    /// 1 = legacy gateway-first record (default when omitted in older files);
    /// 2 = backend-first record with optional legacy fallback;
    /// 3 = backend-only record (legacy API server removed; legacy-only records carry `needsBackendMigration`).
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    /// Legacy API server URL decoded from v1/v2 files before migration. Always `nil` on migrated v3
    /// records (omitted from JSON).
    public var baseURL: URL?
    /// Name of the avatar accent colour.
    public var accent: String
    public var createdAt: Date
    /// The `hermes serve` backend behind this connection. Required on new connections; optional
    /// only for preserved v1/v2 records awaiting backend migration.
    public var backend: BackendLink?
    /// How the app passes an access gateway in front of this server; nil is none
    /// (`docs/connecting-and-voice.md` §11). Its secret is in the Keychain (`BotStore.accessSecret`).
    public var access: GatewayAccess?
    /// Explicit Hermes profile name (e.g. migrated from `/p/<name>`). Nil means the primary profile.
    public var profile: String?
    /// Legacy flag kept only for decoding v1/v2 records during migration; always `false` on v3.
    public var legacy: Bool
    /// Non-nil when this record was migrated from a removed legacy-only v1/v2 configuration and
    /// needs the user to enter its Hermes backend address before reconnecting.
    public var needsBackendMigration: BackendMigration?

    /// Convenience alias for `legacy`.
    public var isLegacy: Bool {
        get { legacy }
        set { legacy = newValue }
    }

    /// True when this record was migrated from a legacy-only configuration and has no backend yet.
    public var isAwaitingBackendMigration: Bool {
        needsBackendMigration != nil && backend == nil
    }

    /// Transport shape of this connection (derived, not persisted).
    public enum ConnectionKind: Equatable, Sendable {
        /// Hermes backend connection (`hermes serve` or Hermes Desktop).
        case backend
        /// Preserved record from a removed v1/v2 legacy-only configuration; awaiting a backend address.
        case needsBackendMigration(oldHost: String)
    }

    public var connectionKind: ConnectionKind {
        if backend != nil {
            return .backend
        }
        if let migration = needsBackendMigration {
            return .needsBackendMigration(oldHost: migration.oldHost)
        }
        return .needsBackendMigration(oldHost: Self.legacyHostLabel(for: baseURL))
    }

    public init(
        id: UUID = UUID(),
        name: String,
        baseURL: URL? = nil,
        accent: String,
        createdAt: Date = .now,
        backend: BackendLink? = nil,
        access: GatewayAccess? = nil,
        profile: String? = nil,
        legacy: Bool? = nil,
        needsBackendMigration: BackendMigration? = nil,
        schemaVersion: Int = BotConfiguration.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.accent = accent
        self.createdAt = createdAt
        self.backend = backend
        self.access = access
        let trimmedProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.profile = (trimmedProfile?.isEmpty == true) ? nil : trimmedProfile
        self.legacy = legacy ?? (baseURL != nil)
        self.needsBackendMigration = backend == nil ? needsBackendMigration : nil
    }

    /// The addresses an access gateway's headers may go to.
    public var accessAddresses: [URL] {
        [baseURL, backend?.url].compactMap { $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case name
        case baseURL
        case accent
        case createdAt
        case backend
        case access
        case profile
        case legacy
        case needsBackendMigration
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decodeIfPresent(URL.self, forKey: .baseURL)
        accent = try container.decode(String.self, forKey: .accent)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        backend = try container.decodeIfPresent(BackendLink.self, forKey: .backend)
        access = try container.decodeIfPresent(GatewayAccess.self, forKey: .access)
        let decodedProfile = try container.decodeIfPresent(String.self, forKey: .profile)?.trimmingCharacters(in: .whitespacesAndNewlines)
        profile = (decodedProfile?.isEmpty == true) ? nil : decodedProfile
        legacy = try container.decodeIfPresent(Bool.self, forKey: .legacy) ?? (baseURL != nil)
        needsBackendMigration = try container.decodeIfPresent(BackendMigration.self, forKey: .needsBackendMigration)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(baseURL, forKey: .baseURL)
        try container.encode(accent, forKey: .accent)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(backend, forKey: .backend)
        try container.encodeIfPresent(access, forKey: .access)
        try container.encodeIfPresent(profile, forKey: .profile)
        try container.encode(legacy, forKey: .legacy)
        try container.encodeIfPresent(needsBackendMigration, forKey: .needsBackendMigration)
    }

    /// Returns a v3 copy when decoded from an older schema, leaving current v3 records untouched:
    /// - Pure backend records (`backend != nil`, `baseURL == nil`): bump to v3 with zero field changes.
    /// - Dual records (`backend != nil`, `baseURL != nil`): preserve `/p/<name>` into `profile` when
    ///   nil, then clear `baseURL` and `legacy`.
    /// - Legacy-only records (`backend == nil`): preserve `id`, `name`, `accent`, `access`, and
    ///   `profile` (extracting `/p/<name>` if nil), clear `baseURL`/`legacy`, and tag
    ///   `needsBackendMigration` with the removed host so the UI can guide reconnection.
    public func migratedToCurrentSchema() -> BotConfiguration {
        guard schemaVersion < Self.currentSchemaVersion else { return self }
        var upgraded = self
        upgraded.schemaVersion = Self.currentSchemaVersion
        if upgraded.backend != nil {
            if let oldBaseURL = upgraded.baseURL {
                if upgraded.profile == nil {
                    upgraded.profile = Self.profileFromGatewayURL(oldBaseURL)
                }
                upgraded.baseURL = nil
            }
            upgraded.legacy = false
            upgraded.needsBackendMigration = nil
        } else {
            let oldBaseURL = upgraded.baseURL
            if upgraded.profile == nil, let oldBaseURL {
                upgraded.profile = Self.profileFromGatewayURL(oldBaseURL)
            }
            if upgraded.needsBackendMigration == nil {
                upgraded.needsBackendMigration = BackendMigration(
                    oldHost: Self.legacyHostLabel(for: oldBaseURL),
                    legacyURL: oldBaseURL
                )
            }
            upgraded.baseURL = nil
            upgraded.legacy = false
        }
        return upgraded
    }

    /// Compact `host` or `host:port` extracted from a legacy URL during v2 → v3 migration.
    static func legacyHostLabel(for url: URL?) -> String {
        guard let url else { return "" }
        var text = url.host() ?? url.absoluteString
        if let port = url.port { text += ":\(port)" }
        return text
    }

    /// Primary address for host checks and display: prefers the backend URL, falls back to legacy `baseURL`.
    public var primaryURL: URL? {
        backend?.url ?? baseURL
    }

    /// Extracts `<name>` from a multiplexed legacy `/p/<name>` gateway URL.
    public static func profileFromGatewayURL(_ url: URL) -> String? {
        let parts = url.path.split(separator: "/")
        guard let index = parts.firstIndex(of: "p"), parts.indices.contains(index + 1) else { return nil }
        return String(parts[index + 1])
    }

    /// The Hermes profile this connection targets: explicit `profile` first, falling back to
    /// `/p/<name>` on a legacy gateway URL, or `nil` for the primary profile.
    public var profileName: String? {
        if let profile {
            let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return baseURL.flatMap(Self.profileFromGatewayURL)
    }

    /// Matches an existing connection by backend URL (scoped by profile) or legacy gateway URL.
    public func matches(backendURL: URL?, gatewayURL: URL?, profile: String? = nil) -> Bool {
        let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetProfile = (trimmed?.isEmpty == true) ? nil : trimmed
        if let backendURL, let ownBackend = backend?.url, ownBackend == backendURL, profileName == targetProfile {
            return true
        }
        if let gatewayURL, let ownGateway = baseURL, ownGateway == gatewayURL {
            return true
        }
        return false
    }

    /// Normalises what a person types into a gateway URL.
    ///
    /// Accepts `host`, `host:port`, full URLs, and pasted OpenAI base URLs ending in
    /// `/v1`. A missing scheme becomes `http` for local-looking hosts and `https`
    /// otherwise; a missing port on plain HTTP becomes Hermes' default `8642`.
    public static func normalizedURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") {
            let host = text.split(separator: "/").first.map(String.init) ?? text
            let hostOnly = host.split(separator: ":").first.map(String.init) ?? host
            text = (Self.looksLocal(hostOnly) ? "http://" : "https://") + text
        }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { return nil }
        components.scheme = scheme
        if scheme == "http", components.port == nil, Self.looksLocal(host) {
            components.port = 8642
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        for suffix in ["/v1/chat/completions", "/v1"] where path.hasSuffix(suffix) {
            path.removeLast(suffix.count)
        }
        components.path = path
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Hosts that are reachable without crossing the public internet, judged by the name alone:
    /// an address literal by its range (`HostAddresses`), a name by its suffix. A name can still
    /// resolve anywhere, so this decides how a connection is described, not what the app may reach
    /// without asking (`HostAddresses.resolvesLocal` does that).
    public static func looksLocal(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let address = HostAddresses.literal(host) { return HostAddresses.isLocal(address) }
        if host.contains(":") { return false } // not a valid IPv6 address
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa")
            || host.hasSuffix(".internal") || host.hasSuffix(".ts.net") {
            return true
        }
        return !host.contains(".") // single-label LAN names like "nas"
    }

    /// The gateway's and its backend's host names, lowercased: the only places a reply's picture
    /// loads from by itself (`WebLink.isOnGateway`).
    public var hosts: Set<String> {
        Set([backend?.url.host(), baseURL?.host()].compactMap { $0?.lowercased() })
    }

    /// True when requests (and credentials) would travel unencrypted across the internet.
    public var isInsecureOverInternet: Bool {
        if let backend, backend.isInsecureOverInternet { return true }
        guard let baseURL else { return false }
        return baseURL.scheme == "http" && !Self.looksLocal(baseURL.host() ?? "")
    }

    /// Host, port and path for compact display, preferring the backend address.
    public var displayAddress: String {
        if let backend { return backend.displayAddress }
        if let migration = needsBackendMigration, !migration.oldHost.isEmpty {
            return migration.oldHost
        }
        guard let baseURL else { return "" }
        var text = baseURL.host() ?? baseURL.absoluteString
        if let port = baseURL.port { text += ":\(port)" }
        let path = baseURL.path(percentEncoded: false)
        if !path.isEmpty, path != "/" { text += path }
        return text
    }

    /// `displayAddress` for text that wraps at the largest sizes (`docs/settings.md` §2): lines
    /// may break after a dot or hyphen in the host or before a slash in the path, but the port
    /// stays whole, on the line with the end of the host.
    public var wrappingDisplayAddress: String {
        guard let url = primaryURL ?? needsBackendMigration?.legacyURL else {
            return needsBackendMigration?.oldHost ?? ""
        }
        let breakable = "\u{200B}", joiner = "\u{2060}"
        let host = url.host() ?? url.absoluteString
        var text = host.replacing(".", with: "." + breakable).replacing("-", with: "-" + breakable)
        if let port = url.port {
            text += joiner + (":" + String(port)).map(String.init).joined(separator: joiner)
        }
        let path = url.path(percentEncoded: false)
        if !path.isEmpty, path != "/" { text += path.replacing("/", with: breakable + "/") }
        return text
    }
}

/// Where Bot Mode lives: the Hermes backend (`hermes serve`, the dashboard and
/// Hermes Desktop's server) and how the app signs in to it.
public struct BackendLink: Hashable, Codable, Sendable {
    public enum SignIn: String, Codable, Sendable, CaseIterable {
        /// Read the session token from a local, ungated backend (Hermes Desktop's way).
        case automatic
        /// A pasted session token.
        case token
        /// The dashboard's username and password; the session cookies are kept.
        case password
    }

    public var url: URL
    public var signIn: SignIn
    public var username: String?

    public init(url: URL, signIn: SignIn, username: String? = nil) {
        self.url = url
        self.signIn = signIn
        self.username = username
    }

    private enum CodingKeys: String, CodingKey {
        case url
        case signIn
        case username
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(URL.self, forKey: .url)
        signIn = try container.decode(SignIn.self, forKey: .signIn)
        username = try container.decodeIfPresent(String.self, forKey: .username)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(signIn, forKey: .signIn)
        try container.encodeIfPresent(username, forKey: .username)
    }

    /// The backend's default port.
    public static let defaultPort = 9119

    /// Normalises a typed backend address; a missing port on a local host becomes 9119.
    public static func normalizedURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") {
            let host = text.split(separator: "/").first.map(String.init) ?? text
            let hostOnly = host.split(separator: ":").first.map(String.init) ?? host
            text = (BotConfiguration.looksLocal(hostOnly) ? "http://" : "https://") + text
        }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { return nil }
        components.scheme = scheme
        if scheme == "http", components.port == nil, BotConfiguration.looksLocal(host) {
            components.port = defaultPort
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// The usual backend address for a gateway: same host, port 9119.
    public static func suggestedURL(forGateway gateway: URL) -> URL? {
        guard var components = URLComponents(url: gateway, resolvingAgainstBaseURL: false), components.host != nil else { return nil }
        if gateway.scheme == "http" {
            components.port = defaultPort
        }
        components.path = ""
        return components.url
    }

    /// Only loopback backends hand out their token without a sign-in.
    public var isLoopback: Bool {
        let host = (url.host() ?? "").lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    public var isInsecureOverInternet: Bool {
        url.scheme == "http" && !BotConfiguration.looksLocal(url.host() ?? "")
    }

    public var displayAddress: String {
        var text = url.host() ?? url.absoluteString
        if let port = url.port { text += ":\(port)" }
        let path = url.path(percentEncoded: false)
        if !path.isEmpty, path != "/" { text += path }
        return text
    }
}

/// What an address answers when Bot Mode checks it before signing in (`GET /api/status`,
/// `docs/setup.md` §4.1): the sign-ins Edit Gateway offers there, or why it offers none.
public enum BackendCheck: Hashable, Sendable {
    /// A Hermes backend, with the sign-ins Bot Mode can use on it, in the order they're shown.
    case backend(signIns: [BackendLink.SignIn], version: String?)
    /// Hermes's API server (the gateway) answered, not the backend: no sign-in can work here.
    case apiServer
    /// A Hermes backend whose only sign-ins (Nous, single sign-on) Bot Mode can't use.
    case unsupported(providers: [String])
    /// Something other than Hermes answered.
    case notHermes
    /// Nothing answered, or not in time. The reason is the network's, in words.
    case unreachable(String)

    /// The sign-ins a backend that reported `status` accepts from Bot Mode. An ungated backend
    /// (Hermes binds one only to loopback) hands out its session token: Automatic, or a pasted
    /// token. A gated one takes a token with `session-token` and a password with `basic`, and
    /// none when it signs in only with Nous or single sign-on.
    public static func signIns(for status: BackendStatus) -> [BackendLink.SignIn] {
        guard status.authRequired else { return [.automatic, .token] }
        var signIns: [BackendLink.SignIn] = []
        if status.authProviders.contains("session-token") { signIns.append(.token) }
        if status.supportsPassword { signIns.append(.password) }
        return signIns
    }

    /// What a backend that reported `status` is to Bot Mode.
    public static func classify(_ status: BackendStatus) -> BackendCheck {
        let signIns = signIns(for: status)
        return signIns.isEmpty ? .unsupported(providers: status.authProviders) : .backend(signIns: signIns, version: status.version)
    }

    /// The sign-ins Edit Gateway offers. An address that didn't answer keeps every one on offer,
    /// as before the check; one that can't take Bot Mode offers none.
    public var offeredSignIns: [BackendLink.SignIn] {
        switch self {
        case .backend(let signIns, _): signIns
        case .unreachable: BackendLink.SignIn.allCases
        case .apiServer, .unsupported, .notHermes: []
        }
    }

    /// The sign-in Edit Gateway selects: the current one while it's offered, otherwise
    /// Automatic, then a password, then a token. Password is selected only where the backend
    /// said it has one, never on an address that didn't answer.
    public func preferredSignIn(current: BackendLink.SignIn?) -> BackendLink.SignIn? {
        let offered = offeredSignIns
        if let current, offered.contains(current) { return current }
        if offered.contains(.automatic) { return .automatic }
        if case .backend = self, offered.contains(.password) { return .password }
        return offered.contains(.token) ? .token : nil
    }

    /// Bot Mode can sign in here (or the address didn't answer, so it may yet).
    public var acceptsBotMode: Bool {
        switch self {
        case .backend, .unreachable: true
        case .apiServer, .unsupported, .notHermes: false
        }
    }
}

/// Why Bot Mode stopped trying to connect (`docs/setup.md` §4.1): no retry can get past it, so
/// it waits for the sign-in, the address or Bot Mode to change, or for Check Again.
public enum BotModeStop: Hashable, Sendable {
    /// The backend refused the sign-in, or takes none Bot Mode can use.
    case refused
    /// The address is Hermes's API server (the gateway), not its backend.
    case wrongServer
    /// The backend answers, but keeps its session token to itself, so signing in by itself can
    /// never work: the Webapp a gateway serves (Hermes 0.23 and later) withholds it from its
    /// page. Bot Mode needs the token pasted in Edit Gateway.
    case tokenWithheld

    /// What the person does about `tokenWithheld`, under "Sign in to see your Bots".
    public static var tokenWithheldSteps: String {
        String(localized: "Hermes doesn't share its session token with apps. On the computer running Hermes, copy it from webapp/session-token in its Hermes folder (usually ~/.hermes), then sign in with Session token.")
    }

    /// The code on the error a sign-in check throws for `tokenWithheld`, so the editor can tell
    /// it from a backend that isn't running.
    public static let tokenWithheldCode = "token_withheld"

    /// What a failed connect means once the address was checked. `signInRefused` when the
    /// backend answered 401 to Bot Mode's credential; `tokenNotFound` when Bot Mode signs in by
    /// itself and the backend's page carried no session token. An address that didn't answer,
    /// or a backend that only failed some other way, is retried as before. An address that isn't
    /// Hermes at all keeps its own error, which already stops the retries.
    public static func after(_ check: BackendCheck, signInRefused: Bool, tokenNotFound: Bool = false) -> BotModeStop? {
        switch check {
        case .apiServer: .wrongServer
        case .notHermes: nil
        case .unsupported: .refused
        case .backend(let signIns, _):
            if signInRefused { .refused } else if tokenNotFound, signIns.contains(.automatic) { .tokenWithheld } else { nil }
        case .unreachable: nil
        }
    }
}

/// What Edit Gateway's Save keeps of Bot Mode when its address or sign-in can't work yet
/// (`docs/setup.md` §4.1). Save never waits on Bot Mode: the gateway's edits and Bot Mode's
/// fields are saved as typed, and Bot Mode starts stopped instead of asking the backend again.
public struct BotModeSave: Equatable, Sendable {
    /// Bot Mode's address and sign-in, as typed.
    public var link: BackendLink
    /// The typed session token, so the sign-in that was refused is the one shown and tried
    /// after Check Again; nil for the other sign-ins and when none was typed.
    public var credential: BackendCredential?
    /// Where Bot Mode starts; nil when the fields may yet work, so it connects as usual.
    public var stop: BotModeStop?

    /// `check` is what the address answered on Save (nil when the answer is stale),
    /// `signInRefused` when the backend refused the typed sign-in.
    public init(link: BackendLink, typedToken: String, check: BackendCheck?, signInRefused: Bool) {
        self.link = link
        let token = typedToken.trimmingCharacters(in: .whitespacesAndNewlines)
        credential = link.signIn == .token && !token.isEmpty ? .sessionToken(token) : nil
        var stop = check.flatMap { BotModeStop.after($0, signInRefused: signInRefused) }
        if stop == nil, signInRefused { stop = .refused }
        // A sign-in the backend doesn't take is refused before it's sent.
        if stop == nil, case .backend(let signIns, _)? = check, !signIns.contains(link.signIn) { stop = .refused }
        self.stop = stop
    }
}

/// Persists bot configurations to a JSON file and their keys to the Keychain.
public struct BotStore: Sendable {
    public struct LoadResult: Sendable {
        public var bots: [BotConfiguration]
        public var migrationWarning: String?

        public init(bots: [BotConfiguration], migrationWarning: String? = nil) {
            self.bots = bots
            self.migrationWarning = migrationWarning
        }
    }

    public let fileURL: URL
    public let keychain: KeychainStore
    /// The client certificates proxies ask for, found by the fingerprint each Bot's access names.
    public let identities: ClientIdentityStore
    /// The addresses each Bot was last confirmed for, against its pin read or written then. Shared
    /// by every copy of this store.
    private let verified = Verified()
    /// The secrets whose last read the Keychain refused, by account, with the status it gave:
    /// "none saved" is only said of a secret the Keychain answered for (`foundNone`).
    private let refused = Refused()

    /// One-time pre-migration backup of the original pre-v3 `bots.json`, kept alongside it.
    public var backupFileURL: URL {
        fileURL.deletingLastPathComponent().appending(path: "bots.v2.backup.json")
    }

    public init(fileURL: URL, keychain: KeychainStore, identities: ClientIdentityStore = .keychain) {
        self.fileURL = fileURL
        self.keychain = keychain
        self.identities = identities
    }

    /// The store in the app's Application Support directory. `identities` is the Keychain's, but
    /// for a Debug run on the Mac that keeps certificates in memory (`-HERMES_MEMORY_CERTIFICATES`).
    public static func standard(identities: ClientIdentityStore = .keychain) -> BotStore {
        let directory = HermesStorage.applicationSupport
        return BotStore(
            fileURL: directory.appending(path: "bots.json"),
            // Per bundle id, so the Debug app ("Hermes Dev") never sees the real app's keys.
            keychain: KeychainStore(service: "\(Bundle.main.bundleIdentifier ?? "co.caffeinatedcode.hermes").api-key"),
            identities: identities
        )
    }

    /// The saved Bots. A gateway or backend address that differs from the one its secrets were
    /// saved for (`Destinations`) is put back, and the file with it: `bots.json` is a plain file
    /// any app of this user can rewrite on the Mac, which isn't sandboxed, and a changed address
    /// would otherwise carry the Keychain's key to another server. A Bot whose pin can't be read
    /// yet (the Keychain before the first unlock) stays unverified: its secrets are read only once
    /// a later read finds its addresses pinned (`check`).
    public func load() throws -> [BotConfiguration] {
        try loadWithStatus().bots
    }

    /// Loads saved Bots and runs idempotent v1/v2 → v3 schema migration when needed.
    ///
    /// Migration writes `bots.v2.backup.json` once before updating `bots.json` (never overwriting
    /// an existing backup and never deleting backups while legacy-only records exist). If updating
    /// `bots.json` fails, each migrated record's address pin and legacy API key are put back with
    /// its old configuration, and a later load retries the migration.
    ///
    /// - Pure backend records (`backend != nil`, `baseURL == nil`): bumped to v3 with zero field
    ///   changes and zero Keychain writes.
    /// - Dual records (`backend != nil`, `baseURL != nil`): **first** re-pins `<id>.destinations`
    ///   to backend-only, **second** deletes the legacy 8642 Keychain `<id>` API key, **finally**
    ///   clears `baseURL`/`legacy` (preserving `/p/<name>` in `profile` if nil) and writes v3 JSON.
    ///   Doing this in the wrong order would cause `examine` to treat the cleared `baseURL` as
    ///   tampering and roll it back.
    /// - Legacy-only records (`backend == nil`): never silently deleted. Re-pins `<id>.destinations`
    ///   (clearing the removed 8642 URL), deletes the old `<id>` API key, preserves
    ///   `id`/`name`/`accent`/`access`/`profile`, and marks `needsBackendMigration` so the UI
    ///   prompts the user for the backend address.
    public func loadWithStatus() throws -> LoadResult {
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
            return LoadResult(bots: [])
        }
        let data = try Data(contentsOf: fileURL)
        var bots = try JSONDecoder().decode([BotConfiguration].self, from: data)
        var migrationWarning: String?

        if bots.contains(where: { $0.schemaVersion < BotConfiguration.currentSchemaVersion }) {
            var backupReady = true
            if !FileManager.default.fileExists(atPath: backupFileURL.path(percentEncoded: false)) {
                do {
                    try FileManager.default.createDirectory(
                        at: backupFileURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try data.write(to: backupFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    backupReady = false
                    migrationWarning = "Couldn't back up your saved servers before updating. Your existing settings weren't changed."
                }
            }

            if backupReady {
                var migrated = bots
                var rePinnedOrigins: [(bot: BotConfiguration, legacyAPIKey: String?)] = []
                var anyChanged = false

                for index in bots.indices where bots[index].schemaVersion < BotConfiguration.currentSchemaVersion {
                    let original = bots[index]
                    let upgraded = original.migratedToCurrentSchema()
                    let isPureBackend = original.backend != nil && original.baseURL == nil

                    if isPureBackend {
                        migrated[index] = upgraded
                        anyChanged = true
                        continue
                    }

                    // Keep the legacy API key in memory until the migrated `bots.json` is written,
                    // so a failed write can put the key back together with the old file.
                    let legacyAPIKey: String?
                    do {
                        legacyAPIKey = try keychain.string(for: original.id.uuidString)
                    } catch {
                        migrationWarning = "Couldn't finish updating your saved servers while the Keychain was unavailable. Your existing settings will be updated once it is unlocked."
                        continue
                    }

                    // Dual and legacy-only records MUST re-pin `<id>.destinations` BEFORE deleting
                    // the legacy `<id>` API key and BEFORE clearing `baseURL` in `bots.json`, or
                    // `examine` will reject the cleared `baseURL` as tampering and roll it back.
                    do {
                        try pin(upgraded)
                        do {
                            try keychain.removeValue(for: original.id.uuidString)
                        } catch {
                            restorePin(for: original)
                            throw error
                        }
                        verified.set(Destinations(upgraded), for: upgraded.id)
                        rePinnedOrigins.append((bot: original, legacyAPIKey: legacyAPIKey))
                        migrated[index] = upgraded
                        anyChanged = true
                    } catch {
                        migrationWarning = "Couldn't finish updating your saved servers while the Keychain was unavailable. Your existing settings will be updated once it is unlocked."
                    }
                }

                if anyChanged {
                    do {
                        try write(migrated)
                        bots = migrated
                    } catch {
                        for entry in rePinnedOrigins {
                            restorePin(for: entry.bot)
                            if let legacyAPIKey = entry.legacyAPIKey {
                                try? keychain.setString(legacyAPIKey, for: entry.bot.id.uuidString)
                            }
                        }
                        migrationWarning = "Couldn't save your updated servers (\(error.localizedDescription)). Your existing settings weren't changed."
                    }
                }
            }
        }

        var restored = false
        for index in bots.indices {
            if case .putBack(let pinned) = examine(bots[index]) {
                bots[index] = pinned
                restored = true
            }
        }
        if restored { try save(bots) }
        return LoadResult(bots: bots, migrationWarning: migrationWarning)
    }

    /// Writes the list. `edited` is the Bot the person just added or changed in the app: its
    /// addresses become the ones its key and sign-in may go to, and the save fails when that can't
    /// be recorded. No other Bot's pin moves, so an address the app didn't set stays unverified.
    public func save(_ bots: [BotConfiguration], edited: BotConfiguration? = nil) throws {
        try write(bots)
        if let edited {
            try pin(edited)
            verified.set(Destinations(edited), for: edited.id)
        }
    }

    /// Saves the person's edit of `edited`, then writes its new secrets (`secrets`): a new key
    /// waits for its addresses to be pinned, so it never sits under the old ones. When the secrets
    /// can't be written, the edit is undone: `previous` goes back, and its pin with it.
    public func save(
        _ bots: [BotConfiguration], edited: BotConfiguration, previous: [BotConfiguration], secrets: () throws -> Void
    ) throws {
        try save(bots, edited: edited)
        do {
            try secrets()
        } catch {
            try? save(previous, edited: previous.first { $0.id == edited.id })
            throw error
        }
    }

    private func write(_ bots: [BotConfiguration]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(bots).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Where a Bot's key and Bot Mode sign-in may be sent: the addresses the app itself last saved
    /// for it, kept in the Keychain next to them.
    struct Destinations: Codable, Equatable, Sendable {
        /// Nil on pure-backend records (omitted from JSON); kept non-nil on legacy/dual records so
        /// older app builds still decode the pin intact.
        var gateway: URL?
        var backend: BackendLink?

        init(_ bot: BotConfiguration) {
            gateway = bot.baseURL
            backend = bot.backend
        }
    }

    /// Why no secret was read for a Bot.
    public enum Refusal: Error, Equatable, LocalizedError {
        /// Its pin can't be read (or, saved before pins, written) now, so its addresses can't be
        /// checked.
        case unverified
        /// Its addresses aren't the ones its secrets were saved for: this is the Bot with those
        /// back, as the file now has it too.
        case putBack(BotConfiguration)

        public var errorDescription: String? {
            switch self {
            case .unverified: HermesError.keychainUnavailable.errorDescription
            case .putBack: nil // the app goes on with the saved addresses
            }
        }
    }

    /// Checks `bot`'s addresses against its pin, read now. Throws `Refusal.putBack` with the
    /// pinned addresses (put back in the file too) when they differ, and `Refusal.unverified` when
    /// the pin can't be read.
    public func check(_ bot: BotConfiguration) throws {
        switch examine(bot) {
        case .verified:
            return
        case .unverified:
            throw Refusal.unverified
        case .putBack(let pinned):
            try? putBackInFile(pinned)
            throw Refusal.putBack(pinned)
        }
    }

    /// Whether a read has confirmed `bot`'s addresses since this store last couldn't.
    public func isVerified(_ bot: BotConfiguration) -> Bool {
        verified.destinations(for: bot.id) == Destinations(bot)
    }

    /// Why a read gave no key for `bot`: none is saved, or the Keychain couldn't be read (its
    /// addresses can't be checked yet, or the key's own read was refused).
    public func missingKey(for bot: BotConfiguration) -> HermesError {
        foundNone(.apiKey, for: bot) ? .missingAPIKey : .keychainUnavailable
    }

    /// The secrets the app tells apart "none saved" from "couldn't be read" for.
    public enum Secret: Sendable {
        case apiKey, backendCredential

        func account(for bot: BotConfiguration.ID) -> String {
            switch self {
            case .apiKey: bot.uuidString
            case .backendCredential: "\(bot.uuidString).backend"
            }
        }
    }

    /// Whether the last read of `bot`'s `secret` gave nothing because nothing is saved: its
    /// addresses checked out and the Keychain answered. A read the Keychain refused (a locked
    /// device for an item that needs it unlocked, or any other error) says nothing about what is
    /// saved, so it's never taken for a missing secret.
    public func foundNone(_ secret: Secret, for bot: BotConfiguration) -> Bool {
        isVerified(bot) && refused.status(for: secret.account(for: bot.id)) == nil
    }

    /// Whether a read for `bot` couldn't be made since the last one that could: its addresses
    /// couldn't be checked, or the Keychain refused one of its secrets. Reading again later can
    /// give what this one didn't.
    public func needsAnotherRead(_ bot: BotConfiguration) -> Bool {
        !isVerified(bot) || refused.any(for: bot.id)
    }

    private enum Outcome {
        case verified, unverified, putBack(BotConfiguration)
    }

    private func examine(_ bot: BotConfiguration) -> Outcome {
        let pinned: Destinations
        do {
            if let found = try destinations(for: bot.id) {
                pinned = found
            } else {
                // Saved before addresses were pinned: what's there now is pinned, once that's
                // actually written.
                try pin(bot)
                pinned = Destinations(bot)
            }
        } catch {
            verified.set(nil, for: bot.id)
            return .unverified
        }
        verified.set(pinned, for: bot.id)
        guard pinned != Destinations(bot) else { return .verified }
        var restored = bot
        restored.baseURL = pinned.gateway
        restored.backend = pinned.backend
        return .putBack(restored)
    }

    /// The pinned addresses back in the file, for the Bot alone.
    private func putBackInFile(_ pinned: BotConfiguration) throws {
        var bots = try JSONDecoder().decode([BotConfiguration].self, from: Data(contentsOf: fileURL))
        guard let index = bots.firstIndex(where: { $0.id == pinned.id }) else { return }
        bots[index].baseURL = pinned.baseURL
        bots[index].backend = pinned.backend
        try write(bots)
    }

    /// Nil when none were pinned; throws when the Keychain can't be read.
    func destinations(for bot: BotConfiguration.ID) throws -> Destinations? {
        guard let text = try keychain.string(for: "\(bot.uuidString).destinations") else { return nil }
        return try? JSONDecoder().decode(Destinations.self, from: Data(text.utf8))
    }

    private func pin(_ bot: BotConfiguration) throws {
        let data = try JSONEncoder().encode(Destinations(bot))
        try keychain.setString(String(decoding: data, as: UTF8.self), for: "\(bot.id.uuidString).destinations")
    }

    /// Restores a Bot's address pin and marks it verified only when the Keychain accepted the pin.
    private func restorePin(for bot: BotConfiguration) {
        do {
            try pin(bot)
            verified.set(Destinations(bot), for: bot.id)
        } catch {
            verified.set(nil, for: bot.id)
        }
    }

    /// The key, read only for the addresses it was saved for (`check`).
    public func apiKey(for bot: BotConfiguration) throws -> String? {
        try check(bot)
        return try secret(Secret.apiKey.account(for: bot.id))
    }

    /// A secret's read, noting whether the Keychain refused it (`foundNone`).
    private func secret(_ account: String) throws -> String? {
        do {
            let value = try keychain.string(for: account)
            refused.set(nil, for: account)
            return value
        } catch {
            var status = errSecInternalError
            if case KeychainStore.Failure.unexpectedStatus(let code) = error { status = code }
            refused.set(status, for: account)
            throw error
        }
    }

    public func setAPIKey(_ key: String, for bot: BotConfiguration.ID) throws {
        try keychain.setString(key, for: bot.uuidString)
    }

    /// Forgets everything the Keychain keeps for a removed gateway: its Bot Mode sign-in, its key,
    /// the access gateway's secret and session, and where they could go. Throws when any of them
    /// can't be deleted: the caller keeps the gateway so removal can be tried again.
    public func removeCredentials(for bot: BotConfiguration.ID) throws {
        try setBackendCredential(nil, for: bot)
        try removeAPIKey(for: bot)
    }

    /// Forgets the key, the access gateway's secret and session, and where they could go. The API
    /// key goes last: if deleting another secret fails, the key is still there for a retry.
    public func removeAPIKey(for bot: BotConfiguration.ID) throws {
        verified.set(nil, for: bot)
        refused.forget(bot)
        try keychain.removeValue(for: "\(bot.uuidString).access-session")
        try keychain.removeValue(for: "\(bot.uuidString).access")
        try keychain.removeValue(for: "\(bot.uuidString).destinations")
        try keychain.removeValue(for: bot.uuidString)
    }

    /// Removes only the legacy API server key (`<id>`) and re-pins `<id>.destinations`,
    /// preserving address pinning for the Bot's backend credentials.
    public func clearLegacyAPIKey(for bot: BotConfiguration) throws {
        try pin(bot)
        try keychain.removeValue(for: bot.id.uuidString)
        verified.set(Destinations(bot), for: bot.id)
    }

    /// The service token's secret for the access gateway in front of `bot`, read only for the
    /// addresses it was saved for (`check`), like the key.
    public func accessSecret(for bot: BotConfiguration) throws -> String? {
        try check(bot)
        return try secret("\(bot.id.uuidString).access")
    }

    /// Saves the secret, or removes it when nil or empty.
    public func setAccessSecret(_ secret: String?, for bot: BotConfiguration.ID) throws {
        guard let secret, !secret.isEmpty else {
            try keychain.removeValue(for: "\(bot.uuidString).access")
            return
        }
        try keychain.setString(secret, for: "\(bot.uuidString).access")
    }

    /// The access gateway's session from its sign-in page (`docs/connecting-and-voice.md`
    /// §11.10), read only for the addresses it was saved for (`check`): its cookies are as good as
    /// a password until they run out.
    public func accessSession(for bot: BotConfiguration) throws -> AccessSession? {
        try check(bot)
        guard let text = try secret("\(bot.id.uuidString).access-session") else { return nil }
        return try? JSONDecoder().decode(AccessSession.self, from: Data(text.utf8))
    }

    /// Saves the session, or removes it when nil.
    public func setAccessSession(_ session: AccessSession?, for bot: BotConfiguration.ID) throws {
        guard let session else {
            try keychain.removeValue(for: "\(bot.uuidString).access-session")
            return
        }
        let data = try JSONEncoder().encode(session)
        try keychain.setString(String(decoding: data, as: UTF8.self), for: "\(bot.uuidString).access-session")
    }

    /// What `bot`'s requests carry past its access gateway, or nil when none is set up or its
    /// secret can't be read. A session that ran out is still sent: the access gateway's refusal
    /// of it is what says to sign in again (`AccessRefusal.signInExpired`).
    public func accessCredentials(for bot: BotConfiguration) -> GatewayAccessRegistry.Credentials? {
        guard let access = bot.access else { return nil }
        var token: GatewayAccessRegistry.Credentials?
        if access.method == .serviceToken, !access.clientID.isEmpty,
           let secret = try? accessSecret(for: bot), !secret.isEmpty {
            token = .serviceToken(access, secret: secret)
        } else if access.method == .browserSignIn, let session = try? accessSession(for: bot), !session.cookies.isEmpty {
            token = session.credentials
        }
        guard let certificate = access.clientCertificate, let identity = try? clientIdentity(for: bot) else { return token }
        return (token ?? .init(method: access.method)).presenting(identity, as: certificate)
    }

    /// The client certificate's identity for the proxy in front of `bot`, read only for the
    /// addresses it was saved for (`check`), like the key: `bots.json` names it by fingerprint,
    /// and a rewritten address must not take it to another server.
    public func clientIdentity(for bot: BotConfiguration) throws -> ClientIdentity? {
        guard let fingerprint = bot.access?.clientCertificate?.fingerprint else { return nil }
        try check(bot)
        return try identities.identity(fingerprint: fingerprint)
    }

    /// The Bot Mode sign-in (session token or cookies), next to the API key, read only for the
    /// addresses it was saved for (`check`).
    public func backendCredential(for bot: BotConfiguration) throws -> BackendCredential? {
        try check(bot)
        guard let text = try secret(Secret.backendCredential.account(for: bot.id)) else { return nil }
        return try? JSONDecoder().decode(BackendCredential.self, from: Data(text.utf8))
    }

    public func setBackendCredential(_ credential: BackendCredential?, for bot: BotConfiguration.ID) throws {
        guard let credential else {
            try keychain.removeValue(for: "\(bot.uuidString).backend")
            return
        }
        let data = try JSONEncoder().encode(credential)
        try keychain.setString(String(decoding: data, as: UTF8.self), for: "\(bot.uuidString).backend")
    }

    private final class Verified: Sendable {
        private let state = Mutex<[BotConfiguration.ID: Destinations]>([:])

        func destinations(for bot: BotConfiguration.ID) -> Destinations? {
            state.withLock { $0[bot] }
        }

        func set(_ destinations: Destinations?, for bot: BotConfiguration.ID) {
            state.withLock { $0[bot] = destinations }
        }
    }

    private final class Refused: Sendable {
        private let state = Mutex<[String: OSStatus]>([:])

        func status(for account: String) -> OSStatus? {
            state.withLock { $0[account] }
        }

        func set(_ status: OSStatus?, for account: String) {
            state.withLock { $0[account] = status }
        }

        /// Every account of a Bot's secrets starts with its id.
        func any(for bot: BotConfiguration.ID) -> Bool {
            state.withLock { $0.keys.contains { $0.hasPrefix(bot.uuidString) } }
        }

        func forget(_ bot: BotConfiguration.ID) {
            state.withLock { $0 = $0.filter { !$0.key.hasPrefix(bot.uuidString) } }
        }
    }
}

/// Where this build keeps its files.
///
/// The Mac app is not sandboxed (it ships as a Developer ID DMG), so Application Support is shared
/// with every other app. Folders are named by bundle id, the convention for unsandboxed apps: the
/// real app uses `co.caffeinatedcode.hermes`, Debug's "Hermes Dev" uses `….dev`, so the two run side
/// by side, and neither touches `Hermes/`, which belongs to Hermes Desktop.
public enum HermesStorage {
    public static let releaseBundleIdentifier = "co.caffeinatedcode.hermes"

    /// This build's layout (`StorageLayout`).
    public static let layout: StorageLayout = {
        #if os(macOS)
        let isMac = true
        #else
        let isMac = false
        #endif
        return StorageLayout(applicationSupport: .applicationSupportDirectory, caches: .cachesDirectory,
                             bundleIdentifier: Bundle.main.bundleIdentifier, isMac: isMac)
    }()

    /// Where the app's queues, outbox, waiting chats and group posts live: the system folder on iOS,
    /// this build's own folder in it on the Mac.
    public static var supportRoot: URL { layout.supportRoot }

    /// Where the app's caches live, the same way.
    public static var cachesRoot: URL { layout.cachesRoot }

    /// An item under `supportRoot`, about to be read (`StorageLayout.itemToRead`).
    public static func supportItemToRead(_ relativePath: String, isDirectory: Bool, isOurs: (URL) -> Bool) -> URL {
        layout.itemToRead(relativePath, isDirectory: isDirectory, isOurs: isOurs)
    }

    public static var applicationSupport: URL {
        #if os(macOS)
        let bundle = Bundle.main.bundleIdentifier ?? releaseBundleIdentifier
        let directory = URL.applicationSupportDirectory.appending(path: bundle, directoryHint: .isDirectory)
        migrateIfNeeded(into: directory)
        return directory
        #else
        // iOS and iPadOS give every app its own container, so nothing is shared there.
        return URL.applicationSupportDirectory.appending(path: "Hermes", directoryHint: .isDirectory)
        #endif
    }

    #if os(macOS)
    /// Hermes 1.0 (2610121617) kept its two items in `Application Support/Hermes`, Hermes Desktop's
    /// folder. Move exactly those (and only when they're ours) into this build's own folder, once.
    private static func migrateIfNeeded(into directory: URL) {
        guard Bundle.main.bundleIdentifier == releaseBundleIdentifier else { return }
        let fileManager = FileManager.default
        let legacy = URL.applicationSupportDirectory.appending(path: "Hermes", directoryHint: .isDirectory)
        let legacyBots = legacy.appending(path: "bots.json")
        let newBots = directory.appending(path: "bots.json")
        guard fileManager.fileExists(atPath: legacyBots.path(percentEncoded: false)),
              !fileManager.fileExists(atPath: newBots.path(percentEncoded: false)),
              let data = try? Data(contentsOf: legacyBots),
              (try? JSONDecoder().decode([BotConfiguration].self, from: data)) != nil
        else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fileManager.moveItem(at: legacyBots, to: newBots)
        let legacyImages = legacy.appending(path: "SentImages", directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: legacyImages.path(percentEncoded: false)) {
            try? fileManager.moveItem(at: legacyImages, to: directory.appending(path: "SentImages", directoryHint: .isDirectory))
        }
    }
    #endif
}

/// Where the app's queues and caches go under the system's Application Support and Caches folders.
///
/// On iOS every app has its own container, so they sit straight in the system folders. The Mac app
/// isn't sandboxed, so there they sit in a folder named by bundle id, and Hermes and Hermes Dev
/// never read each other's outbox or Up Next. Up to Hermes 1.0 beta (2611190410) the Mac app kept
/// them straight in the shared folders; the release app carries its own queued items over one at a
/// time, as it reads them (`itemToRead`). Caches aren't carried over: they fill again from the
/// gateway.
public struct StorageLayout: Sendable {
    public var applicationSupport: URL
    public var caches: URL
    public var bundleIdentifier: String?
    public var isMac: Bool

    public init(applicationSupport: URL, caches: URL, bundleIdentifier: String?, isMac: Bool) {
        self.applicationSupport = applicationSupport
        self.caches = caches
        self.bundleIdentifier = bundleIdentifier
        self.isMac = isMac
    }

    public var supportRoot: URL { ownFolder(in: applicationSupport) }
    public var cachesRoot: URL { ownFolder(in: caches) }

    /// A diagnostics log under this build's own support folder: separate builds never append to
    /// one another's log on the Mac, and every app has its own container on iOS.
    public func diagnosticsFile(_ name: String) -> URL {
        supportRoot.appending(path: "Diagnostics", directoryHint: .isDirectory).appending(path: name)
    }

    /// Only the release app carries items over: what Hermes Dev left in the shared folder stays
    /// there for the person to clear.
    public var carriesLegacyItemsOver: Bool {
        isMac && bundleIdentifier == HermesStorage.releaseBundleIdentifier
    }

    private func ownFolder(in root: URL) -> URL {
        guard isMac else { return root }
        return root.appending(path: bundleIdentifier ?? HermesStorage.releaseBundleIdentifier, directoryHint: .isDirectory)
    }

    /// The item at `relativePath` under `supportRoot`, about to be read. When it isn't there but the
    /// shared folder has one that `isOurs` accepts, the release app moves that one item (a folder
    /// with its attachments, or a file) over first. Nothing else in the shared folder is read,
    /// listed or changed.
    public func itemToRead(_ relativePath: String, isDirectory: Bool, isOurs: (URL) -> Bool) -> URL {
        let hint: URL.DirectoryHint = isDirectory ? .isDirectory : .notDirectory
        let item = supportRoot.appending(path: relativePath, directoryHint: hint)
        guard carriesLegacyItemsOver else { return item }
        let fileManager = FileManager.default
        let legacy = applicationSupport.appending(path: relativePath, directoryHint: hint)
        guard !fileManager.fileExists(atPath: item.path(percentEncoded: false)),
              fileManager.fileExists(atPath: legacy.path(percentEncoded: false)),
              isOurs(legacy)
        else { return item }
        try? fileManager.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.moveItem(at: legacy, to: item)
        return item
    }
}
