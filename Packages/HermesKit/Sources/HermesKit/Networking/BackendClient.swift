import Foundation
import os

/// How the app authenticates to a `hermes serve` backend.
public enum BackendCredential: Sendable, Equatable, Codable {
    /// Ungated (loopback) backend: the per-start session token.
    case sessionToken(String)
    /// Gated backend: the sign-in cookies the backend reads back (`BackendSessionCookie`:
    /// `hermes_session_at` / `_rt` and the rest, prefixed and suffixed as Hermes names them),
    /// refreshed by the server on use.
    case cookies([String: String])
}

/// Public facts a backend reports before sign-in (`GET /api/status`).
public struct BackendStatus: Sendable, Equatable {
    public var version: String?
    public var authRequired: Bool
    public var authProviders: [String]
    public var installID: String?
    public var gatewayRunning: Bool?
    public var gatewayPID: Int?
    /// Hermes is rebuilding its search index (`fts_rebuild`, present only while it does).
    public var searchIndexRebuilding = false
    /// Hermes Agent 1.0's backend is still starting the gateway its chats run on
    /// (`session_relay.state` is `starting`; older backends don't send it).
    public var gatewayStarting = false

    public var supportsPassword: Bool { authProviders.contains("basic") }

    init(json: JSONValue) {
        version = json["version"]?.stringValue
        authRequired = json["auth_required"]?.boolValue ?? false
        if case .array(let providers)? = json["auth_providers"] {
            authProviders = providers.compactMap { $0.stringValue ?? $0["name"]?.stringValue }
        } else {
            authProviders = []
        }
        installID = json["install_id"]?.stringValue
        gatewayRunning = json["gateway_running"]?.boolValue
        gatewayPID = Self.parseGatewayPID(json["gateway_pid"])
        if case .object? = json["fts_rebuild"] { searchIndexRebuilding = true }
        gatewayStarting = json["session_relay"]?["state"]?.stringValue == "starting"
    }

    private static func parseGatewayPID(_ value: JSONValue?) -> Int? {
        switch value {
        case .number(let number):
            guard number.isFinite, number.rounded() == number, let pid = Int(checking: number), pid > 0 else { return nil }
            return pid
        case .string(let text):
            guard let pid = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
            return pid
        default:
            return nil
        }
    }
}

/// REST calls to a `hermes serve` backend (the dashboard API Hermes Desktop uses).
public actor BackendClient {
    public enum Failure: Error, LocalizedError, Equatable {
        case notHermes
        case tokenNotFound
        case signInRequired
        case invalidCredentials
        case rateLimited
        case http(Int, String?)

        public var errorDescription: String? {
            switch self {
            case .notHermes: "That address isn't a Hermes backend (`hermes serve`)."
            case .tokenNotFound: "Couldn't read the session token. Is `hermes serve` running on this Mac?"
            case .signInRequired: "The backend refused Bot Mode's sign-in. Check the username and password, or the session token."
            case .invalidCredentials: "The username or password is wrong."
            case .rateLimited: "Too many sign-in attempts. Wait a minute and try again."
            case .http(404, let message?) where HermesVersionGap.isMissingRoute(message):
                HermesVersionGap.message
            case .http(let status, let message):
                if let message { message }
                // A proxy in front of the dashboard (Tailscale's, or a Mac's own) answers these when
                // the dashboard doesn't answer in time: it's busy, not broken.
                else if Self.busyStatuses.contains(status) { "Hermes didn't answer in time: it's busy right now. Try again in a moment." }
                else { "The Hermes backend answered \(status)." }
            }
        }

        static let busyStatuses: Set<Int> = [502, 503, 504]

        /// Alias for `signInRequired` (401 after single-flight auth recovery retries are exhausted).
        public static var unauthorized: Failure { .signInRequired }

        /// True when this 404 says the route itself does not exist on the backend (an older or
        /// headless `hermes serve`), rather than a missing session, profile or job.
        public var isUnroutedPath: Bool {
            if case .http(404, let detail?) = self { return BackendClient.isUnroutedPath(detail) }
            return false
        }
    }

    /// The backend is there but too slow to answer in time: a proxy's 502, 503 or 504, a request
    /// or socket handshake that timed out. Not a refusal, a wrong address or a network that's gone.
    /// Hermes's dashboard freezes for seconds to minutes on a loaded Mac ("event loop stalled …"),
    /// then carries on: the app waits it out rather than calling the Bots offline.
    public static func isSlowAnswer(_ error: any Error) -> Bool {
        switch error {
        case Failure.http(let status, _):
            return Failure.busyStatuses.contains(status)
        case GatewaySocket.Failure.handshakeTimedOut, GatewaySocket.Failure.timedOut:
            return true
        case let error as HermesError:
            return error.isTimeout || { if case .server(let status, _, _) = error { Failure.busyStatuses.contains(status) } else { false } }()
        case let error as URLError:
            return error.code == .timedOut
        default:
            return false
        }
    }

    public nonisolated let baseURL: URL
    public nonisolated let signInMode: BackendLink.SignIn
    public private(set) var credential: BackendCredential?
    /// The backend refused this credential. Until the credential changes or `allowRequests()`,
    /// signed-in requests and `/api/ws` fail here without reaching the backend: a refused sign-in
    /// never turns into a request or a socket every few seconds (`docs/setup.md` §4.1).
    public private(set) var isRefused = false
    private let session: URLSession
    private let authCoordinator: BackendAuthCoordinator
    private let onCredentialChange: (@Sendable (BackendCredential) -> Void)?
    private static let authLogger = Logger(subsystem: "co.caffeinatedcode.hermes", category: "backend-auth")
    /// An Automatic link: the session token comes from the backend's start page, and Hermes mints
    /// a new one each time `hermes serve` starts. A signed-in 401 reads the page again and asks
    /// once more before it counts as a refusal (`docs/setup.md` §4.1).
    private let rereadsSessionToken: Bool
    /// How many page re-reads have finished, so a 401 to a request sent before the last one
    /// doesn't stop requests the new token is already making.
    private var tokenRereads = 0
    /// How many times `absorbCookies` changed the saved cookie jar, so a 401 that carried a
    /// rotated `Set-Cookie` retries once while an unchanged refusal stops immediately.
    private var cookieUpdates = 0
    /// The re-read in flight: every refusal that arrives meanwhile waits for this one.
    private var tokenReread: Task<Bool, Never>?
    /// No signed-in call has succeeded since the last re-read, so a 401 now refuses the token it
    /// found and is no reason to read the page again. False at launch, so the first 401 still
    /// re-reads after a restart that rotated the token.
    private var rereadAwaitsSuccess = false
    /// Cached result of `detectSurface()` for this connection (only conclusive `.webapp`/`.headless`
    /// results are cached; `.unknown` retries on the next call).
    private var cachedSurface: BackendSurface?
    /// Single-flight surface probe so concurrent callers share one `GET /`.
    private var surfaceProbe: Task<BackendSurface, Never>?

    /// How a signed-in request was turned away, for `send` to decide whether a rotated cookie or
    /// a re-read of the session token gets it one more try. Never leaves this type.
    private enum Refusal: Error {
        /// Held back by the stop without reaching the backend.
        case latched
        /// The backend answered 401 to a request sent after `sentAt` re-reads.
        case answered(sentAt: Int, cookiesChanged: Bool)
    }

    public init(
        baseURL: URL,
        credential: BackendCredential?,
        signInMode: BackendLink.SignIn? = nil,
        rereadsSessionToken: Bool? = nil,
        onCredentialChange: (@Sendable (BackendCredential) -> Void)? = nil
    ) {
        let configuration = URLSessionConfiguration.ephemeral
        // Bot Mode on a busy Mac answers late, not never.
        configuration.timeoutIntervalForRequest = 60
        // Cookies are handled explicitly so they can live in the Keychain.
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        // The session token and cookie only ever go to Bot Mode: redirects elsewhere aren't followed.
        let session = URLSession(configuration: configuration, delegate: SameOriginRedirects.shared, delegateQueue: nil)
        self.init(
            baseURL: baseURL,
            credential: credential,
            session: session,
            signInMode: signInMode,
            rereadsSessionToken: rereadsSessionToken,
            onCredentialChange: onCredentialChange
        )
    }

    init(
        baseURL: URL,
        credential: BackendCredential?,
        session: URLSession,
        signInMode: BackendLink.SignIn? = nil,
        rereadsSessionToken: Bool? = nil,
        authCoordinator: BackendAuthCoordinator = BackendAuthCoordinator(),
        onCredentialChange: (@Sendable (BackendCredential) -> Void)? = nil
    ) {
        let resolvedSignInMode = signInMode ?? Self.inferredSignInMode(baseURL: baseURL, credential: credential)
        self.baseURL = baseURL
        self.signInMode = resolvedSignInMode
        self.rereadsSessionToken = rereadsSessionToken ?? (resolvedSignInMode == .automatic && Self.isLoopbackURL(baseURL))
        self.credential = credential
        self.authCoordinator = authCoordinator
        self.onCredentialChange = onCredentialChange
        self.session = session
    }

    private static func inferredSignInMode(baseURL: URL, credential: BackendCredential?) -> BackendLink.SignIn {
        if case .cookies? = credential { return .password }
        // A stored session token is a pasted Token link unless the link says Automatic.
        if case .sessionToken? = credential { return .token }
        return isLoopbackURL(baseURL) ? .automatic : .token
    }

    /// True only for loopback addresses (`localhost`, `127.0.0.0/8`, `::1`, `::ffff:127.0.0.0/8`).
    public static func isLoopbackURL(_ url: URL) -> Bool {
        let host = (url.host() ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" { return true }
        switch HostAddresses.literal(host) {
        case .v4(let octets)?:
            return octets.first == 127
        case .v6(let bytes)?:
            guard bytes.count == 16 else { return false }
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127 { return true }
            return false
        case nil:
            return false
        }
    }

    private var canAutoDiscoverLoopbackToken: Bool {
        signInMode == .automatic && Self.isLoopbackURL(baseURL)
    }

    /// Resets consecutive `signIn` backoff failures (e.g. after the user edits credentials).
    public func resetSignInBackoff() async {
        await authCoordinator.resetSignInBackoff()
    }

    /// Internal diagnostics for auth state machine unit tests (counts only, never secrets).
    func authDiagnostics() async -> (cookieRefreshes: Int, loopbackRefreshes: Int, consecutiveSignInFailures: Int) {
        await (
            authCoordinator.cookieRefreshCount,
            authCoordinator.loopbackRefreshCount,
            authCoordinator.consecutiveSignInFailures
        )
    }

    deinit {
        // A session with a delegate lives until it's invalidated: one per notification reply and
        // pairing probe stayed behind, connections and all.
        session.finishTasksAndInvalidate()
    }

    /// Back from the background: new connections for the next requests (`HermesClient.recycleConnections`).
    public func recycleConnections() async {
        await session.flush()
    }

    /// Lets signed-in requests through again after a refusal: Check Again, a reconnect the
    /// person asked for.
    public func allowRequests() {
        isRefused = false
        rereadAwaitsSuccess = false
    }

    /// Holds signed-in requests back as a refusal would: the address turned out not to be a
    /// backend, so nothing sent there can work until the person changes it.
    public func refuse() {
        isRefused = true
    }

    // MARK: - Discovery

    /// What this address is to Bot Mode (`docs/setup.md` §4.1): a backend and the sign-ins it
    /// takes, or, when `/api/status` isn't there, whether Hermes's API server (the gateway)
    /// answered instead (`GET /health`, `"platform": "hermes-agent"`). Throws only when cancelled.
    public func check() async throws -> BackendCheck {
        do {
            return BackendCheck.classify(try await status())
        } catch is CancellationError {
            throw CancellationError()
        } catch Failure.notHermes {
            return try await answersAsAPIServer() ? .apiServer : .notHermes
        } catch Failure.http(let status, _) where !Failure.busyStatuses.contains(status) {
            return try await answersAsAPIServer() ? .apiServer : .notHermes
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    private func answersAsAPIServer() async throws -> Bool {
        do {
            let (data, _) = try await send(path: "health", authenticated: false)
            return JSONValue.parse(data)?["platform"]?.stringValue == "hermes-agent"
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    public func status() async throws -> BackendStatus {
        let (data, _) = try await send(path: "api/status", authenticated: false)
        guard let json = JSONValue.parse(data), json["auth_required"] != nil || json["version"] != nil else {
            throw Failure.notHermes
        }
        return BackendStatus(json: json)
    }

    /// Reads the token an ungated backend injects into its start page — the way Hermes
    /// Desktop attaches to a local `hermes serve`. Only works over loopback.
    ///
    /// A gateway's Webapp (Hermes 0.23 and later) never puts it there. Its page has none, and
    /// while its page isn't built it answers 404, or 503 with its own reason when `hermes update`
    /// couldn't rebuild it. All of these throw `tokenNotFound`. A proxy's 503 carries no reason.
    public func discoverSessionToken() async throws -> String {
        let data: Data
        do {
            (data, _) = try await send(path: "", authenticated: false, accept: "text/html")
        } catch Failure.http(let status, let reason) where status == 404 || (status == 503 && reason != nil) {
            throw Failure.tokenNotFound
        }
        let html = String(decoding: data, as: UTF8.self)
        guard let token = Self.sessionToken(inHTML: html) else { throw Failure.tokenNotFound }
        updateCredential(.sessionToken(token))
        return token
    }

    static func sessionToken(inHTML html: String) -> String? {
        guard let range = html.range(of: #"window\.__HERMES_SESSION_TOKEN__\s*=\s*"((?:\\.|[^"\\])*)""#, options: .regularExpression) else {
            return nil
        }
        let assignment = String(html[range])
        guard let open = assignment.firstIndex(of: "\"") else { return nil }
        let literal = String(assignment[open...])
        return (try? JSONDecoder().decode(String.self, from: Data(literal.utf8))).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The reason on the page Hermes serves a browser in place of its own when it can't
    /// (`_bundle_unavailable` in hermes_cli/web_server_dashboard.py@v0.23.6), so its 404 and 503
    /// read apart from a proxy's.
    static func unavailableReason(inPage html: String) -> String? {
        guard let range = html.range(of: #"<h1>Hermes is unavailable</h1><p>[^<]*</p>"#, options: .regularExpression) else {
            return nil
        }
        let paragraph = html[range].dropFirst("<h1>Hermes is unavailable</h1><p>".count).dropLast("</p>".count)
        let reason = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#x27;", "'"), ("&amp;", "&")]
            .reduce(String(paragraph)) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        return reason.isEmpty ? nil : reason
    }

    // MARK: - Sign-in

    public func useSessionToken(_ token: String) {
        updateCredential(.sessionToken(token))
    }

    /// Username/password sign-in (the `basic` dashboard auth provider).
    ///
    /// Applies exponential backoff (0.5 s / 1 s / 2 s, max 3 backed-off retries) across consecutive
    /// failures without ever caching the password plaintext.
    public func signIn(username: String, password: String, provider: String = "basic") async throws {
        try await authCoordinator.waitBeforeSignIn()
        let body: JSONValue = .object([
            "provider": .string(provider), "username": .string(username), "password": .string(password), "next": .string(""),
        ])
        do {
            let (_, response) = try await send(path: "auth/password-login", method: "POST", body: body, authenticated: false, captureCookies: true)
            // This answer's own cookies decide it: a session saved earlier must not pass for one.
            guard BackendSessionCookie.startsSession(Self.cookies(in: response)) else {
                throw Failure.http(response.statusCode, "Signed in, but the backend didn't start a session.")
            }
            await authCoordinator.recordSignInSuccess()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await authCoordinator.recordSignInFailure(error)
            throw error
        }
    }

    // MARK: - Gateway socket

    /// The `/api/ws` URL with this credential attached (`?token=` or a one-time `?ticket=`).
    public func gatewaySocketURL() async throws -> URL {
        try await socketURL(path: "api/ws")
    }

    /// Opens `/api/ws` under the same stop as every signed-in request (`docs/setup.md` §4.1): a
    /// sign-in the socket refuses (close 4401) stops requests and sockets alike until the
    /// credential changes or `allowRequests()`. An Automatic link reads the start page again once
    /// first, for a token `hermes serve` rotated on restart; a handshake refused before the socket
    /// opened gets that one re-read too, but isn't counted as a refusal. Throws
    /// `Failure.signInRequired` once refused.
    public func connectGatewaySocket() async throws -> GatewaySocket {
        func attempt() async throws -> GatewaySocket {
            try Task.checkCancellation()
            if isRefused { throw Refusal.latched }
            let sentAt = tokenRereads
            let socket = GatewaySocket(url: try await gatewaySocketURL())
            do {
                try await socket.connect()
            } catch let failure as GatewaySocket.Failure where Self.socketRefusedSignIn(failure) {
                try Task.checkCancellation()
                throw recordRefusal(sentAt: sentAt)
            }
            if sentAt == tokenRereads { rereadAwaitsSuccess = false }
            return socket
        }
        do {
            return try await attempt()
        } catch let refusal as Refusal {
            guard rereadsSessionToken, await rereadSessionToken(after: refusal) else { throw Failure.signInRequired }
        } catch let error as URLError where error.code == .badServerResponse && rereadsSessionToken {
            guard !isRefused, await rereadSessionToken(after: .answered(sentAt: tokenRereads, cookiesChanged: false))
            else { throw error }
        }
        do {
            return try await attempt()
        } catch is Refusal {
            throw Failure.signInRequired
        }
    }

    /// Whether a socket closed because the backend refused the sign-in (close 4401). This fork's
    /// `GatewaySocket.Failure` carries the reason as words, not a kind, so the 4401 wording it
    /// writes itself is what identifies it.
    private static func socketRefusedSignIn(_ failure: GatewaySocket.Failure) -> Bool {
        guard case .closed(let reason) = failure else { return false }
        return reason.contains("rejected the sign-in")
    }

    /// Mints a fresh `/api/ws` URL for roster reconnect paths (e.g. after a 4401 close or
    /// expired single-use ws-ticket).
    ///
    /// - Cookie sessions mint a fresh single-use `/api/auth/ws-ticket`.
    /// - Automatic loopback sessions re-read the start-page token (single-flight) first.
    /// - Static token sessions reuse the configured token.
    /// Never runs automatically inside `GatewaySocket` and never stores or replays passwords.
    public func refreshGatewaySocketURL() async throws -> URL {
        switch credential {
        case .cookies:
            Self.authLogger.info("refreshGatewaySocketURL: minting fresh ws-ticket")
            return try await socketURL(path: "api/ws")
        case .sessionToken:
            if canAutoDiscoverLoopbackToken {
                let currentGeneration = await authCoordinator.currentGeneration
                let refresh = await authCoordinator.refresh(stage: .loopbackToken, failedGeneration: currentGeneration) {
                    await self.refreshLoopbackSessionToken()
                }
                try Task.checkCancellation()
                guard refresh.shouldRetry else {
                    Self.authLogger.warning("refreshGatewaySocketURL: loopback token refresh failed")
                    throw Failure.unauthorized
                }
                Self.authLogger.info("refreshGatewaySocketURL: refreshed loopback token URL")
                return try await socketURL(path: "api/ws")
            }
            Self.authLogger.info("refreshGatewaySocketURL: reusing static session token")
            return try await socketURL(path: "api/ws")
        case nil:
            if canAutoDiscoverLoopbackToken {
                let currentGeneration = await authCoordinator.currentGeneration
                let refresh = await authCoordinator.refresh(stage: .loopbackToken, failedGeneration: currentGeneration) {
                    await self.refreshLoopbackSessionToken()
                }
                try Task.checkCancellation()
                guard refresh.shouldRetry else {
                    Self.authLogger.warning("refreshGatewaySocketURL: loopback token discovery failed")
                    throw Failure.unauthorized
                }
                Self.authLogger.info("refreshGatewaySocketURL: discovered loopback token URL")
                return try await socketURL(path: "api/ws")
            }
            Self.authLogger.warning("refreshGatewaySocketURL: no credential; sign-in required")
            throw Failure.unauthorized
        }
    }

    /// A WebSocket URL on this backend with the credential attached: the session token, or a
    /// one-time ticket (30 s, single use) minted with the login cookies.
    func socketURL(path: String, query: [URLQueryItem] = []) async throws -> URL {
        var components = URLComponents(url: endpoint(path), resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        switch credential {
        case .sessionToken(let token):
            components.queryItems = query + [URLQueryItem(name: "token", value: token)]
        case .cookies:
            let (data, _) = try await send(path: "api/auth/ws-ticket", method: "POST", body: .object([:]))
            guard let ticket = (JSONValue.parse(data))?["ticket"]?.stringValue else {
                throw Failure.signInRequired
            }
            components.queryItems = query + [URLQueryItem(name: "ticket", value: ticket)]
        case nil:
            throw Failure.signInRequired
        }
        return components.url!
    }

    /// A WebSocket on this backend (the audio routes, `docs/voice.md` §10), credential attached,
    /// on the backend's own URL session.
    func webSocket(path: String, query: [URLQueryItem] = []) async throws -> URLSessionWebSocketTask {
        var request = URLRequest(url: try await socketURL(path: path, query: query))
        request.timeoutInterval = 15
        GatewayAccessRegistry.shared.prepare(&request)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        return task
    }

    /// A WebSocket to a URL on this backend, on the backend's own URL session: its upgrade never
    /// follows a redirect to another server, and the token or ticket in its URL stays here.
    func webSocketTask(with url: URL) -> URLSessionWebSocketTask {
        session.webSocketTask(with: GatewayAccessRegistry.shared.prepared(URLRequest(url: url)))
    }

    /// The headers a gateway file needs (`/api/files/stream` takes no token in the URL).
    func authorizationHeaders() -> [String: String] {
        switch credential {
        case .sessionToken(let token): ["X-Hermes-Session-Token": token]
        case .cookies(let cookies): ["Cookie": cookies.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")]
        case nil: [:]
        }
    }

    // MARK: - Sessions

    /// A profile's transcript, the authority Desktop renders from.
    public func transcript(
        storedSessionID: String, profile: String?, limit: Int = SessionTranscript.firstPage, offset: Int = 0,
        order: String = "latest"
    ) async throws -> SessionTranscript {
        var query = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "order", value: order),
            URLQueryItem(name: "include_compacted", value: "true"),
        ]
        if let profile { query.append(URLQueryItem(name: "profile", value: profile)) }
        let (data, _) = try await send(path: "api/sessions/\(Self.escape(storedSessionID))/messages", query: query)
        let envelope = try JSONDecoder().decode(BackendMessagesEnvelope.self, from: data)
        return SessionTranscript(sessionID: envelope.sessionID ?? storedSessionID, messages: envelope.messages, hasEarlier: envelope.messages.count >= limit)
    }

    /// A stored session's metadata row (`GET /api/sessions/{id}`).
    public func session(id: String, profile: String? = nil) async throws -> HermesSession {
        let (data, _) = try await send(path: "api/sessions/\(Self.escape(id))", query: Self.profileQuery(profile))
        return try JSONDecoder().decode(HermesSession.self, from: data)
    }

    /// Edits a stored session's metadata (`PATCH /api/sessions/{id}`). Only non-nil fields are
    /// sent in the JSON body. Returns the backend's receipt.
    @discardableResult
    public func patchSession(
        id: String,
        title: String? = nil,
        archived: Bool? = nil,
        hidden: Bool? = nil,
        pinned: Bool? = nil,
        unread: Bool? = nil,
        profile: String? = nil,
        requestID: String? = nil,
        expectedRevision: Int? = nil,
        expectedGeneration: Int? = nil
    ) async throws -> JSONValue {
        var body: [String: JSONValue] = [:]
        if let title { body["title"] = .string(title) }
        if let archived { body["archived"] = .bool(archived) }
        if let hidden { body["hidden"] = .bool(hidden) }
        if let pinned { body["pinned"] = .bool(pinned) }
        if let unread { body["unread"] = .bool(unread) }
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        if let requestID, !requestID.isEmpty { body["request_id"] = .string(requestID) }
        if let expectedRevision { body["expected_revision"] = .number(Double(expectedRevision)) }
        if let expectedGeneration { body["expected_generation"] = .number(Double(expectedGeneration)) }
        let (data, _) = try await send(
            path: "api/sessions/\(Self.escape(id))",
            method: "PATCH",
            body: .object(body)
        )
        return (JSONValue.parse(data)) ?? .null
    }

    /// Edits a stored session with optimistic revision fencing (`GET /api/sessions/{id}/mutation-snapshot`
    /// followed by `PATCH /api/sessions/{id}`), retrying once on `revision_conflict` or `stale_generation`.
    /// Falls back to a plain `patchSession` when the backend has no `mutation-snapshot` route.
    @discardableResult
    public func fencedPatchSession(
        id: String,
        title: String? = nil,
        archived: Bool? = nil,
        hidden: Bool? = nil,
        pinned: Bool? = nil,
        unread: Bool? = nil,
        profile: String? = nil
    ) async throws -> JSONValue {
        let escaped = Self.escape(id)
        let profileQuery = Self.profileQuery(profile)
        for attempt in 0..<2 {
            let data: Data
            do {
                (data, _) = try await send(path: "api/sessions/\(escaped)/mutation-snapshot", query: profileQuery)
            } catch Failure.http(404, let detail?) where Self.isUnroutedPath(detail) {
                return try await patchSession(
                    id: id, title: title, archived: archived, hidden: hidden,
                    pinned: pinned, unread: unread, profile: profile
                )
            }
            let snapshot = try JSONValue.decode(data)
            guard snapshot["exists"]?.boolValue == true,
                  let revision = snapshot["runtime_revision"]?.truncatedIntValue else {
                throw Failure.http(404, "Session not found")
            }
            let generation = snapshot["runtime_generation"]?.truncatedIntValue
            do {
                return try await patchSession(
                    id: id, title: title, archived: archived, hidden: hidden,
                    pinned: pinned, unread: unread, profile: profile,
                    requestID: UUID().uuidString,
                    expectedRevision: revision,
                    expectedGeneration: generation
                )
            } catch Failure.http(409, let detail?) where ["revision_conflict", "stale_generation"].contains(detail) && attempt == 0 {
                continue
            }
        }
        throw Failure.http(409, "revision_conflict")
    }

    /// Deletes a stored session (`DELETE /api/sessions/{id}`).
    public func deleteSession(id: String, profile: String? = nil) async throws {
        _ = try await send(
            path: "api/sessions/\(Self.escape(id))",
            method: "DELETE",
            query: Self.profileQuery(profile)
        )
    }

    // MARK: - Read state

    /// A stored session's read mark (`last_read_at`, the one Hermes Desktop keeps): the session
    /// detail is the raw row, without the computed `unread`.
    public func readMark(storedSessionID: String, profile: String) async throws -> ReadMark {
        let (data, _) = try await send(path: "api/sessions/\(Self.escape(storedSessionID))",
                                       query: [URLQueryItem(name: "profile", value: profile)])
        return ReadMark(lastReadAt: try JSONValue.decode(data)["last_read_at"]?.doubleValue)
    }

    /// Marks a stored session read for every device, as Hermes Desktop does: the session's
    /// current revision, then an edit fenced on it. A turn landing in between moves the revision;
    /// that conflict is retried once with a fresh one. A Hermes without fenced edits (no
    /// `mutation-snapshot` route, like the one from 2026-10-16) takes the plain edit.
    public func markRead(storedSessionID: String, profile: String?) async throws {
        try await setUnread(false, storedSessionID: storedSessionID, profile: profile)
    }

    /// Marks a stored session unread for every device (`last_read_at` = 0; `docs/inbox.md` §1).
    public func markUnread(storedSessionID: String, profile: String?) async throws {
        try await setUnread(true, storedSessionID: storedSessionID, profile: profile)
    }

    private func setUnread(_ unread: Bool, storedSessionID: String, profile: String?) async throws {
        try await editSession(storedSessionID: storedSessionID, profile: profile, fields: ["unread": .bool(unread)])
    }

    /// A sidebar edit of a stored session in any profile (`PATCH /api/sessions/{id}`: `title`,
    /// `pinned`, `archived`, `unread`), as Hermes Desktop makes it: the session's current revision,
    /// then an edit fenced on it. A turn landing in between moves the revision; that conflict is
    /// retried once with a fresh one. A Hermes without fenced edits (no `mutation-snapshot` route,
    /// like the one from 2026-10-16) takes the plain edit. The profile goes in the query and the
    /// body: Hermes reads the body's, and its proxies route on the query's.
    public func editSession(storedSessionID: String, profile: String?, fields: [String: JSONValue]) async throws {
        let id = Self.escape(storedSessionID)
        let profileQuery = Self.profileQuery(profile)
        var plain = fields
        if let profile { plain["profile"] = .string(profile) }
        for attempt in 0..<2 {
            let data: Data
            do {
                (data, _) = try await send(path: "api/sessions/\(id)/mutation-snapshot", query: profileQuery)
            } catch Failure.http(404, let detail?) where Self.isUnroutedPath(detail) {
                _ = try await send(path: "api/sessions/\(id)", method: "PATCH", query: profileQuery, body: .object(plain))
                return
            }
            let snapshot = try JSONValue.decode(data)
            guard snapshot["exists"]?.boolValue == true, let revision = snapshot["runtime_revision"]?.doubleValue else { return }
            var body = plain
            body["request_id"] = .string(UUID().uuidString)
            body["expected_revision"] = .number(revision)
            if let generation = snapshot["runtime_generation"]?.doubleValue { body["expected_generation"] = .number(generation) }
            do {
                _ = try await send(path: "api/sessions/\(id)", method: "PATCH", query: profileQuery, body: .object(body))
                return
            } catch Failure.http(409, let detail?) where ["revision_conflict", "stale_generation"].contains(detail) && attempt == 0 {
                continue
            }
        }
    }

    /// Deletes a stored session in any profile (`DELETE /api/sessions/{id}?profile=`), the same
    /// revision protocol as the sidebar edits — with one fence difference: the delete route reads
    /// the fence from the URL's query, the edit route from the body (`web_routers/sessions.py`).
    /// The session's current `mutation-snapshot`, then a delete fenced on it; a turn landing in
    /// between moves the revision, and that conflict is retried once with a fresh one. A Hermes
    /// without fenced writes (no `mutation-snapshot` route, like the one from 2026-10-16) takes
    /// the plain delete. A row another device already deleted is gone: the delete is a no-op.
    public func deleteSession(storedSessionID: String, profile: String?) async throws {
        let id = Self.escape(storedSessionID)
        let profileQuery = Self.profileQuery(profile)
        for attempt in 0..<2 {
            let data: Data
            do {
                (data, _) = try await send(path: "api/sessions/\(id)/mutation-snapshot", query: profileQuery)
            } catch Failure.http(404, let detail?) where Self.isUnroutedPath(detail) {
                _ = try await send(path: "api/sessions/\(id)", method: "DELETE", query: profileQuery)
                return
            }
            let snapshot = try JSONValue.decode(data)
            guard snapshot["exists"]?.boolValue == true, let revision = snapshot["runtime_revision"]?.doubleValue else { return }
            var query = profileQuery
            query.append(URLQueryItem(name: "request_id", value: UUID().uuidString))
            query.append(URLQueryItem(name: "expected_revision", value: String(Int(revision))))
            if let generation = snapshot["runtime_generation"]?.doubleValue {
                query.append(URLQueryItem(name: "expected_generation", value: String(Int(generation))))
            }
            do {
                _ = try await send(path: "api/sessions/\(id)", method: "DELETE", query: query)
                return
            } catch Failure.http(409, let detail?) where ["revision_conflict", "stale_generation"].contains(detail) && attempt == 0 {
                continue
            }
        }
    }

    /// Whether to leave a sidebar edit's archive filter: every chat, or only the settled ones.
    public enum ArchivedRows: String, Sendable {
        case exclude, only
    }

    /// A page of every profile's chats, or one profile's with `profile`, newest activity first,
    /// each row tagged with its profile (`GET /api/profiles/sessions`, `docs/inbox.md` §9). A Hermes
    /// without the route answers 404 (`isMissingRoute`): the caller lists the gateway's own instead.
    /// `limit` and `offset` page the merged list; Hermes reads each profile's newest `limit + offset`
    /// before merging, so the request over-fetches (its own cap, 200 per profile) and skips only the
    /// merged rows before this page.
    public func profileSessions(profile: String? = nil, archived: ArchivedRows, limit: Int, offset: Int) async throws -> ProfileSessionsPage {
        let limit = min(200, max(1, limit))
        let offset = max(0, offset)
        let query = [
            URLQueryItem(name: "profile", value: profile ?? "all"), URLQueryItem(name: "order", value: "recent"),
            URLQueryItem(name: "archived", value: archived.rawValue),
            URLQueryItem(name: "limit", value: String(min(400, limit + offset))),
            URLQueryItem(name: "offset", value: String(offset)),
        ]
        let (data, _) = try await send(path: "api/profiles/sessions", query: query)
        return try JSONDecoder().decode(ProfileSessionsPage.self, from: data)
    }

    /// A 404 that says every profile's list isn't there (an older Hermes), not that it failed.
    public static func isMissingRoute(_ error: any Error) -> Bool {
        if case Failure.http(404, let detail)? = error as? Failure { return detail.map(isUnroutedPath) ?? true }
        if case Failure.http(405, _)? = error as? Failure { return true }
        return false
    }

    /// A paginated slice of chats ordered by most recent activity (`GET /api/sessions?order=recent`).
    /// The dashboard caps `limit` at 100 (`le=100`); larger requests are clamped here.
    public func sessionPage(limit: Int, offset: Int, profile: String?) async throws -> SessionPage {
        let clampedLimit = min(100, max(1, limit))
        let clampedOffset = max(0, offset)
        let query = [
            URLQueryItem(name: "order", value: "recent"),
            URLQueryItem(name: "limit", value: String(clampedLimit)),
            URLQueryItem(name: "offset", value: String(clampedOffset)),
        ] + Self.profileQuery(profile)
        let (data, _) = try await send(path: "api/sessions", query: query)
        let page = try JSONDecoder().decode(DashboardSessionPage.self, from: data)
        let hasMore: Bool
        if let total = page.total {
            hasMore = clampedOffset + page.sessions.count < total
        } else {
            hasMore = page.sessions.count == clampedLimit
        }
        return SessionPage(sessions: page.sessions, hasMore: hasMore)
    }

    /// The newest chats with Hermes' read marks (`GET /api/sessions?order=recent`, the
    /// dashboard's rows carry `last_read_at`; the API server's don't). At most 100 a page.
    public func recentSessions(limit: Int = 100, profile: String?) async throws -> [HermesSession] {
        let query = [
            URLQueryItem(name: "order", value: "recent"), URLQueryItem(name: "limit", value: String(min(100, limit))),
        ] + Self.profileQuery(profile)
        let (data, _) = try await send(path: "api/sessions", query: query)
        return try JSONDecoder().decode(DashboardSessionPage.self, from: data).sessions
    }

    /// A page of the settled chats (Hermes' archived ones), most recently active first, and how
    /// many there are (`GET /api/sessions?archived=only&order=recent`, `docs/inbox.md` §2a). Hermes
    /// back-fills pinned chats into every page whatever their `archived` (its pinned query doesn't
    /// inherit the filter), so only rows that say they are archived are kept.
    public func archivedSessions(limit: Int, offset: Int, profile: String?) async throws -> SettledPage {
        let query = [
            URLQueryItem(name: "archived", value: "only"), URLQueryItem(name: "order", value: "recent"),
            URLQueryItem(name: "limit", value: String(min(100, max(1, limit)))), URLQueryItem(name: "offset", value: String(max(0, offset))),
        ] + Self.profileQuery(profile)
        let (data, _) = try await send(path: "api/sessions", query: query)
        return SettledPage(dashboard: try JSONDecoder().decode(DashboardSessionPage.self, from: data))
    }

    // MARK: - Snoozed

    /// Every chat set aside in one profile (`GET /api/plugins/hermes-snooze/list`,
    /// `docs/inbox.md` §2a Snoozed). A 404 means the plugin isn't installed for that profile; a
    /// 5xx or a timeout means the gateway is away, which is not the same thing.
    public func snoozedList(profile: String) async throws -> SnoozedPage {
        let (data, _) = try await send(path: "api/plugins/hermes-snooze/list",
                                       query: [URLQueryItem(name: "profile", value: profile)])
        var page = try JSONDecoder().decode(SnoozedPage.self, from: data)
        page.entries = page.entries.map { entry in
            var entry = entry
            if entry.profile.isEmpty { entry.profile = profile }
            return entry
        }
        return page
    }

    /// Sets a chat aside (`POST /api/plugins/hermes-snooze/snooze`). The plugin answers its entry:
    /// `since` and `updated_at` are its clock, so the app adopts them instead of guessing.
    ///
    /// `profile` rides the query as well as the body: the gateway picks the profile whose plugin
    /// host runs the request by `?profile=` (`web_server_plugin_profiles.forward_secondary_plugin_request`),
    /// and the plugin stores under that host's `HERMES_HOME`. A body-only profile is served by the
    /// launch profile's host, so the record lands in another profile's store than `/list` reads —
    /// the chat is archived, no Snoozed row ever appears, and it shows in Settled instead.
    public func snooze(stableID: String, sessionID: String, profile: String, until: Date?) async throws -> SnoozedEntry {
        let body: [String: JSONValue] = [
            "profile": .string(profile),
            "stable_id": .string(stableID),
            "session_id": .string(sessionID),
            "until": until.map { .number(Double(Int($0.timeIntervalSince1970))) } ?? .null,
        ]
        let (data, _) = try await send(path: "api/plugins/hermes-snooze/snooze", method: "POST",
                                       query: Self.profileQuery(profile), body: .object(body))
        let envelope = try JSONDecoder().decode(SnoozeEnvelope.self, from: data)
        guard envelope.ok, var entry = envelope.entry else {
            throw Failure.http(500, "The snooze plugin didn't answer with an entry.")
        }
        entry.profile = profile
        return entry
    }

    /// Brings a chat back (`POST /api/plugins/hermes-snooze/unsnooze`). `expectedUntil` is the
    /// countdown the app read: the plugin answers 409 when another device changed it, and the
    /// current list is read so the caller can adopt the newer one. The profile rides the query for
    /// the same reason as `snooze`: it is what the gateway routes the plugin host by.
    public func unsnooze(stableID: String, profile: String, expectedUntil: Date?) async throws -> UnsnoozeOutcome {
        let body: [String: JSONValue] = [
            "profile": .string(profile),
            "stable_id": .string(stableID),
            "expected_until": expectedUntil.map { .number(Double(Int($0.timeIntervalSince1970))) } ?? .null,
        ]
        do {
            let (data, _) = try await send(path: "api/plugins/hermes-snooze/unsnooze", method: "POST",
                                           query: Self.profileQuery(profile), body: .object(body))
            let envelope = try JSONDecoder().decode(UnsnoozeEnvelope.self, from: data)
            return .deleted(envelope.deleted ?? false)
        } catch Failure.http(409, _) {
            let page = try? await snoozedList(profile: profile)
            return .conflict(page?.entries.first { $0.stableID == stableID })
        }
    }

    /// The id a compressed chat lives under now (`GET /api/sessions/{id}/latest-descendant`), or
    /// nil when Hermes has no descendant for it.
    public func latestDescendant(sessionID: String, profile: String) async throws -> String? {
        do {
            let (data, _) = try await send(
                path: "api/sessions/\(Self.escape(sessionID))/latest-descendant",
                query: Self.profileQuery(profile)
            )
            let json = try JSONValue.decode(data)
            return json["session_id"]?.stringValue ?? json["id"]?.stringValue
        } catch Failure.http(404, _) {
            return nil
        }
    }

    /// A stored session's revision and runtime generation
    /// (`GET /api/sessions/{id}/mutation-snapshot`), the fence a sidebar edit names.
    public func mutationSnapshot(sessionID: String, profile: String) async throws -> MutationSnapshot {
        let (data, _) = try await send(
            path: "api/sessions/\(Self.escape(sessionID))/mutation-snapshot",
            query: Self.profileQuery(profile)
        )
        let json = try JSONValue.decode(data)
        return MutationSnapshot(
            exists: json["exists"]?.boolValue ?? false,
            revision: json["runtime_revision"]?.truncatedIntValue,
            generation: json["runtime_generation"]?.truncatedIntValue
        )
    }

    /// A 404 that says the route itself is missing (Hermes' catch-all for unmatched `/api/*`, or a
    /// headless `hermes serve`), not that the session or profile is unknown: Desktop's test.
    public static func isUnroutedPath(_ detail: String) -> Bool {
        let detail = detail.lowercased()
        return detail.contains("no such api endpoint") || detail.contains("endpoint is likely missing")
            || detail.contains("web ui disabled")
    }

    // MARK: - Models, skills & toolsets

    /// `GET /api/model/options` as the backend sent it, isomorphic to `HermesClient.modelOptionsJSON`
    /// so callers reuse `ModelOptions.read(_:)`.
    public func modelOptionsJSON(refresh: Bool = false, profile: String? = nil) async throws -> Data {
        var query = [URLQueryItem(name: "include_unconfigured", value: "false")]
        if refresh { query.append(URLQueryItem(name: "refresh", value: "1")) }
        query += Self.profileQuery(profile)
        return try await send(path: "api/model/options", query: query).0
    }

    public func modelOptions(refresh: Bool = false, profile: String? = nil) async throws -> ModelOptions {
        try ModelOptions.read(try await modelOptionsJSON(refresh: refresh, profile: profile))
    }

    /// Skills for a profile (`GET /api/skills`, top-level JSON array with `enabled`/`locked`/`usage`/`provenance`).
    public func skills(profile: String? = nil) async throws -> [Skill] {
        let (data, _) = try await send(path: "api/skills", query: Self.profileQuery(profile))
        return try JSONDecoder().decode([LossyElement<Skill>].self, from: data).compactMap(\.value)
    }

    /// Enables or disables a skill (`PUT /api/skills/toggle`).
    public func setSkillEnabled(_ enabled: Bool, name: String, profile: String? = nil) async throws {
        var body: [String: JSONValue] = ["name": .string(name), "enabled": .bool(enabled)]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(path: "api/skills/toggle", method: "PUT", query: Self.profileQuery(profile), body: .object(body))
    }

    /// Configurable toolsets (`GET /api/tools/toolsets`, top-level JSON array).
    public func toolsets(profile: String? = nil) async throws -> [Toolset] {
        let (data, _) = try await send(path: "api/tools/toolsets", query: Self.profileQuery(profile))
        return try JSONDecoder().decode([LossyElement<Toolset>].self, from: data).compactMap(\.value)
    }

    /// Enables or disables a configurable toolset (`PUT /api/tools/toolsets/{name}`).
    public func setToolsetEnabled(_ enabled: Bool, name: String, profile: String? = nil) async throws {
        var body: [String: JSONValue] = ["enabled": .bool(enabled)]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(
            path: "api/tools/toolsets/\(Self.escape(name))", method: "PUT",
            query: Self.profileQuery(profile), body: .object(body)
        )
    }

    // MARK: - Routines & cron

    /// Scheduled jobs (`GET /api/cron/jobs`, top-level JSON array). Nil `profile` lists across all
    /// profiles as the backend does (`profile=all`).
    public func cronJobs(profile: String? = nil) async throws -> [CronJob] {
        let (data, _) = try await send(path: "api/cron/jobs", query: Self.profileQuery(profile))
        return try JSONDecoder().decode([LossyElement<CronJob>].self, from: data).compactMap(\.value)
    }

    /// Creates a scheduled job (`POST /api/cron/jobs`, bare job object).
    public func createCronJob(_ job: NewCronJob, profile: String? = nil) async throws -> CronJob {
        var body: [String: JSONValue] = [
            "name": .string(job.name),
            "schedule": .string(job.schedule),
            "prompt": .string(job.prompt),
        ]
        if let skills = job.skills { body["skills"] = .array(skills.map(JSONValue.string)) }
        let (data, _) = try await send(path: "api/cron/jobs", method: "POST", query: Self.profileQuery(profile), body: .object(body))
        return try JSONDecoder().decode(CronJob.self, from: data)
    }

    /// Updates a scheduled job (`PUT /api/cron/jobs/{id}`, body `{"updates": {...}}`, bare job object).
    public func updateCronJob(id: String, updates: [String: JSONValue], profile: String? = nil) async throws -> CronJob {
        let (data, _) = try await send(
            path: "api/cron/jobs/\(Self.escape(id))", method: "PUT",
            query: Self.profileQuery(profile), body: .object(["updates": .object(updates)])
        )
        return try JSONDecoder().decode(CronJob.self, from: data)
    }

    /// Pauses a scheduled job (`POST /api/cron/jobs/{id}/pause`, bare job object).
    public func pauseCronJob(id: String, profile: String? = nil) async throws -> CronJob {
        let (data, _) = try await send(
            path: "api/cron/jobs/\(Self.escape(id))/pause", method: "POST",
            query: Self.profileQuery(profile), body: .object([:])
        )
        return try JSONDecoder().decode(CronJob.self, from: data)
    }

    /// Resumes a paused job (`POST /api/cron/jobs/{id}/resume`, bare job object).
    public func resumeCronJob(id: String, profile: String? = nil) async throws -> CronJob {
        let (data, _) = try await send(
            path: "api/cron/jobs/\(Self.escape(id))/resume", method: "POST",
            query: Self.profileQuery(profile), body: .object([:])
        )
        return try JSONDecoder().decode(CronJob.self, from: data)
    }

    /// Triggers a job to run now (`POST /api/cron/jobs/{id}/trigger`, bare job object).
    @discardableResult
    public func triggerCronJob(id: String, profile: String? = nil) async throws -> CronJob {
        let (data, _) = try await send(
            path: "api/cron/jobs/\(Self.escape(id))/trigger", method: "POST",
            query: Self.profileQuery(profile), body: .object([:])
        )
        return try JSONDecoder().decode(CronJob.self, from: data)
    }

    /// Deletes a scheduled job (`DELETE /api/cron/jobs/{id}`).
    public func deleteCronJob(id: String, profile: String? = nil) async throws {
        _ = try await send(path: "api/cron/jobs/\(Self.escape(id))", method: "DELETE", query: Self.profileQuery(profile))
    }

    /// Runs a routine now (REST only; there is no RPC for it).
    public func triggerRoutine(id: String, profile: String) async throws {
        _ = try await send(
            path: "api/cron/jobs/\(Self.escape(id))/trigger", method: "POST",
            query: [URLQueryItem(name: "profile", value: profile)], body: .object([:])
        )
    }

    // MARK: - Gateway

    /// Restarts the gateway (`POST /api/gateway/restart`: `hermes gateway restart` in the
    /// background; requests within 10 s join the one already running). Running replies finish
    /// first. REST only; the gateway protocol has no call for it.
    public func restartGateway() async throws {
        _ = try await send(path: "api/gateway/restart", method: "POST", body: .object([:]))
    }

    // MARK: - Git

    /// A repo's checkouts: the main one and its linked worktrees (`GET /api/git/worktrees`, the
    /// REST mirror Hermes Desktop uses for remote gateways; the gateway protocol has no git calls).
    public func gitWorktrees(repo: String) async throws -> [GitWorktree] {
        let (data, _) = try await send(path: "api/git/worktrees", query: [URLQueryItem(name: "path", value: repo)])
        let json = try JSONValue.decode(data)
        guard case .array(let rows)? = json["worktrees"] else { return [] }
        return rows.compactMap(GitWorktree.init(json:))
    }

    /// Adds a worktree on a new branch under `<repo>/.worktrees/` (`POST /api/git/worktree/add`).
    public func addGitWorktree(repo: String, name: String? = nil) async throws -> GitWorktree {
        var body: [String: JSONValue] = ["path": .string(repo)]
        if let name, !name.isEmpty { body["name"] = .string(name) }
        let (data, _) = try await send(path: "api/git/worktree/add", method: "POST", body: .object(body))
        let json = try JSONValue.decode(data)
        guard let path = json["path"]?.stringValue else { throw Failure.http(200, "The gateway didn't say where it made the worktree.") }
        return GitWorktree(path: path, branch: json["branch"]?.stringValue, isMain: false)
    }

    // MARK: - Credentials

    /// Stores a secret in the profile's `.env` (`PUT /api/env`, the dashboard's credential route):
    /// where plugin settings of `type: secret` live. Write-only: nothing reads it back, and the
    /// value is never logged.
    public func setEnv(key: String, value: String, profile: String?) async throws {
        var body: [String: JSONValue] = ["key": .string(key), "value": .string(value)]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(path: "api/env", method: "PUT", body: .object(body))
    }

    /// The env keys a profile has set (`GET /api/env`): names only. Hermes sends a redacted
    /// preview beside each, which the app never reads.
    public func envKeysSet(profile: String?) async throws -> Set<String> {
        let query = profile.flatMap { $0.isEmpty ? nil : [URLQueryItem(name: "profile", value: $0)] } ?? []
        let (data, _) = try await restData("api/env", query: query)
        guard case .object(let rows) = try JSONValue.decode(data) else { return [] }
        return Set(rows.compactMap { key, row in row["is_set"]?.boolValue == true ? key : nil })
    }

    /// Chats that mention `query` (`GET /api/sessions/search`): one per chat, ID matches first,
    /// then message content (words prefix-matched, quoted phrases exact), then titles. `profile`
    /// searches a Bot's chats; `sources` / `excludeSources` filter by where a chat came from.
    public func searchSessions(
        _ query: String, limit: Int = SessionSearch.defaultLimit, profile: String? = nil,
        sources: [String] = [], excludeSources: [String] = []
    ) async throws -> [SessionSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var items = [URLQueryItem(name: "q", value: trimmed), URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let profile, !profile.isEmpty { items.append(URLQueryItem(name: "profile", value: profile)) }
        if !sources.isEmpty { items.append(URLQueryItem(name: "sources", value: sources.joined(separator: ","))) }
        if !excludeSources.isEmpty { items.append(URLQueryItem(name: "exclude_sources", value: excludeSources.joined(separator: ","))) }
        let (data, _) = try await send(path: "api/sessions/search", query: items)
        let json = try JSONValue.decode(data)
        let found = json["results"].items.compactMap(SessionSearchResult.init(json:))
        // A profile asked for by name answers for that profile.
        return profile.map { name in found.map { var result = $0; result.profile = result.profile ?? name; return result } } ?? found
    }

    /// A task's runs, newest first (`GET /api/cron/jobs/{id}/runs`): agent runs are chats, script
    /// runs only have output.
    public func cronRuns(jobID: String, profile: String? = nil, limit: Int = 20) async throws -> [CronRun] {
        var items = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let profile, !profile.isEmpty { items.append(URLQueryItem(name: "profile", value: profile)) }
        let (data, _) = try await send(path: "api/cron/jobs/\(Self.escape(jobID))/runs", query: items)
        let json = try JSONValue.decode(data)
        return json["runs"].items.map(CronRun.init(json:))
    }

    /// Turns checkpoints on or off in the profile's config (`PUT /api/config`, deep-merged).
    /// `config.set` doesn't take this key. A chat's agent reads it when it is built, so open chats
    /// keep the old value until they are reattached.
    public func setCheckpointsEnabled(_ enabled: Bool, profile: String?) async throws {
        var body: [String: JSONValue] = ["config": .object(["checkpoints": .object(["enabled": .bool(enabled)])])]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(path: "api/config", method: "PUT", body: .object(body))
    }

    // MARK: Memory (`docs/memory.md` §1)

    private static func profileQuery(_ profile: String?) -> [URLQueryItem] {
        guard let profile, !profile.isEmpty else { return [] }
        return [URLQueryItem(name: "profile", value: profile)]
    }

    /// Every entry of About You and Hermes's Notes, in file order (`GET /api/learning/graph`).
    public func memoryEntries(profile: String?) async throws -> MemoryList {
        let (data, _) = try await send(path: "api/learning/graph", query: Self.profileQuery(profile))
        return MemoryList(graph: try JSONValue.decode(data))
    }

    /// An entry's whole text, for editing (`GET /api/learning/node`). Fails when the entry
    /// changed since it was listed.
    public func memoryEntryText(id: String, profile: String?) async throws -> String {
        let (data, _) = try await send(path: "api/learning/node", query: [URLQueryItem(name: "id", value: id)] + Self.profileQuery(profile))
        return try JSONValue.decode(data)["content"]?.stringValue ?? ""
    }

    /// Rewrites an entry (`PUT /api/learning/node`). The gateway refuses a stale id and an edit
    /// over the store's size cap with a message to show.
    public func editMemoryEntry(id: String, content: String, profile: String?) async throws {
        var body: [String: JSONValue] = ["id": .string(id), "content": .string(content)]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(path: "api/learning/node", method: "PUT", query: Self.profileQuery(profile), body: .object(body))
    }

    /// Removes an entry (`DELETE /api/learning/node`). The gateway has no undo.
    public func forgetMemoryEntry(id: String, profile: String?) async throws {
        var body: [String: JSONValue] = ["id": .string(id)]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(path: "api/learning/node", method: "DELETE", query: Self.profileQuery(profile), body: .object(body))
    }

    /// The provider in use, the ones on the gateway, the files' sizes (`GET /api/memory`).
    public func memoryStatus(profile: String?) async throws -> MemoryStatus {
        let (data, _) = try await send(path: "api/memory", query: Self.profileQuery(profile))
        return MemoryStatus(json: try JSONValue.decode(data))
    }

    /// Switches the provider (`PUT /api/memory/provider`); "" is built-in. Only ready providers.
    public func setMemoryProvider(_ provider: String, profile: String?) async throws {
        _ = try await send(path: "api/memory/provider", method: "PUT", query: Self.profileQuery(profile), body: .object(["provider": .string(provider)]))
    }

    /// Deletes the files (`POST /api/memory/reset`): `all`, `memory` or `user`. The backend
    /// refuses an unnamed profile while it serves several, so the default one is named.
    public func resetMemory(target: String, profile: String?) async throws {
        let named = (profile?.isEmpty ?? true) ? "default" : profile
        _ = try await send(path: "api/memory/reset", method: "POST", query: Self.profileQuery(named), body: .object(["target": .string(target)]))
    }

    /// Read only the selected profile's configured default, never the live conversation override.
    public func defaultEffort(profile: String?, model: String) async throws -> ReasoningEffort? {
        let (data, _) = try await send(path: "api/config", query: Self.profileQuery(profile))
        return Self.defaultEffort(in: try JSONValue.decode(data), model: model)
    }

    static func defaultEffort(in config: JSONValue, model: String) -> ReasoningEffort? {
        guard !model.isEmpty, let agent = config["agent"] else { return nil }
        let configured = config["model"]?.stringValue ?? config["model"]?["default"]?.stringValue
        if let configured, configured != model { return nil }
        let raw = agent["reasoning_overrides"]?[model] ?? agent["reasoning_effort"]
        guard let value = raw?.stringValue?.lowercased() else { return nil }
        return ReasoningEffort(rawValue: value)
    }

    /// The `memory` section of the profile's config (`GET /api/config`).
    public func memorySettings(profile: String?) async throws -> MemorySettings {
        let (data, _) = try await send(path: "api/config", query: Self.profileQuery(profile))
        return MemorySettings(config: try JSONValue.decode(data))
    }

    /// The configured language for automatic chat titles (`auxiliary.title_generation.language`
    /// in `GET /api/config?profile=`), or nil when unset.
    public func titleGenerationLanguage(profile: String?) async throws -> String? {
        let (data, _) = try await send(path: "api/config", query: Self.profileQuery(profile))
        return AutoTitle.language(from: try JSONValue.decode(data))
    }

    /// A profile's `SOUL.md` as the gateway's profiles endpoint reports it: the file's text, and
    /// whether the profile has one at all (a profile without one answers `exists == false`).
    public struct ProfileSoul: Sendable {
        public let content: String
        public let exists: Bool
    }

    /// A profile's `SOUL.md` (`GET /api/profiles/{name}/soul`). The dedicated endpoint resolves
    /// the file inside that profile's own directory; reading a relative `SOUL.md` through
    /// `/api/fs/read-text` instead lands on the gateway process's cwd (the launch profile) for
    /// every profile (issue #10). A profile with no file answers `exists == false`, not an error;
    /// an unknown profile throws the gateway's 404.
    public func profileSoul(_ profile: String) async throws -> ProfileSoul {
        let json = try await rest("api/profiles/\(Self.escape(profile))/soul")
        return ProfileSoul(
            content: json["content"]?.stringValue ?? "",
            exists: json["exists"]?.boolValue ?? false
        )
    }

    /// Sets `memory.<key>` in the profile's config (`PUT /api/config`, deep-merged):
    /// `memory_enabled`, `user_profile_enabled`, `write_approval`. `config.set` has no memory
    /// keys, and `/memory approval` through `command.dispatch` ignores `profile` without a
    /// session, so a Bot's gate would land on the launch profile.
    public func setMemorySetting(_ key: String, to value: Bool, profile: String?) async throws {
        var body: [String: JSONValue] = ["config": .object(["memory": .object([key: .bool(value)])])]
        if let profile, !profile.isEmpty { body["profile"] = .string(profile) }
        _ = try await send(path: "api/config", method: "PUT", query: Self.profileQuery(profile), body: .object(body))
    }

    /// A provider sign-in by device code (`POST /api/providers/oauth/<provider>/start`): Nous for
    /// the Apps tab. The person approves at `url`; `pollProviderSignIn` says when they have.
    public func startProviderSignIn(provider: String, profile: String?) async throws -> (sessionID: String, url: URL, userCode: String, interval: Int) {
        var query: [URLQueryItem] = []
        if let profile, !profile.isEmpty { query.append(URLQueryItem(name: "profile", value: profile)) }
        let (data, _) = try await send(path: "api/providers/oauth/\(Self.escape(provider))/start", method: "POST", query: query, body: .object([:]))
        let json = try JSONValue.decode(data)
        guard let id = json["session_id"]?.stringValue, let url = json["verification_url"]?.stringValue.flatMap(URL.init(string:)) else {
            throw Failure.http(200, "The gateway started no sign-in.")
        }
        return (id, url, json["user_code"]?.stringValue ?? "", json["poll_interval"]?.truncatedIntValue ?? 3)
    }

    /// `pending`, `approved`, `expired`, `error` or `cancelled`.
    public func pollProviderSignIn(provider: String, sessionID: String, profile: String?) async throws -> String {
        var query: [URLQueryItem] = []
        if let profile, !profile.isEmpty { query.append(URLQueryItem(name: "profile", value: profile)) }
        let (data, _) = try await send(path: "api/providers/oauth/\(Self.escape(provider))/poll/\(Self.escape(sessionID))", query: query)
        return try JSONValue.decode(data)["status"]?.stringValue ?? "pending"
    }

    /// How many cards the kanban dispatcher runs at once (`kanban.max_in_progress` in the
    /// gateway's config); nil when it's left to the gateway (a memory-derived default).
    public func boardRunLimit() async throws -> Int? {
        let (data, _) = try await send(path: "api/config")
        let kanban = try JSONValue.decode(data)["kanban"]
        return kanban?["max_in_progress"]?.truncatedIntValue
    }

    /// The newest chat a card's worker ran in, for Watch. Workers' chats are tagged `kanban`, run
    /// in the card's folder, and live in the assignee's profile (`GET /api/sessions`); the
    /// project tree leaves them out.
    public func boardWorkerChat(folder: String, profile: String?) async throws -> String? {
        let query = [
            URLQueryItem(name: "source", value: "kanban"), URLQueryItem(name: "cwd_prefix", value: folder),
            URLQueryItem(name: "order", value: "recent"), URLQueryItem(name: "limit", value: "1"),
        ] + Self.profileQuery(profile)
        let (data, _) = try await send(path: "api/sessions", query: query)
        guard case .array(let rows)? = try JSONValue.decode(data)["sessions"] else { return nil }
        return rows.first?["id"]?.stringValue
    }

    // MARK: - Plumbing

    /// A JSON call to the backend (the Inspector's `/api/fs/*`, `/api/git/*`; see
    /// `WorkspaceAPI.swift`).
    /// `timeout` is for the few calls Hermes answers only when it's done (an install).
    func rest(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: JSONValue? = nil,
              timeout: TimeInterval? = nil) async throws -> JSONValue {
        let (data, _) = try await send(path: path, method: method, query: query, body: body, timeout: timeout)
        return (JSONValue.parse(data)) ?? .null
    }

    /// Raw bytes from the backend (a gateway file for the Preview, with its content type).
    func restData(_ path: String, query: [URLQueryItem] = []) async throws -> (Data, String?) {
        let (data, response) = try await send(path: path, query: query, accept: "*/*")
        return (data, response.value(forHTTPHeaderField: "Content-Type"))
    }

    /// Raw bytes and the whole answer, for a read that needs its headers: a Range read, a HEAD.
    func restResponse(
        _ path: String, method: String = "GET", query: [URLQueryItem] = [], headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        try await send(path: path, method: method, query: query, accept: "*/*", headers: headers)
    }

    /// A call to the kanban plugin (`/api/plugins/kanban/<path>`); the Board's calls are in
    /// `BoardAPI.swift`.
    func kanban(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: JSONValue? = nil) async throws -> JSONValue {
        let (data, _) = try await send(path: "api/plugins/kanban/" + path, method: method, query: query, body: body)
        return (JSONValue.parse(data)) ?? .null
    }

    private func endpoint(_ path: String) -> URL {
        path.isEmpty ? baseURL : baseURL.appending(path: path)
    }

    static func escape(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? component
    }

    /// A signed-in request the backend refused is asked once more after the session token is
    /// read again, on an Automatic link only; a second refusal stops (`docs/setup.md` §4.1).
    /// Hermes checks the token before the route runs, so a refused request did nothing.
    private func send(
        path: String, method: String = "GET", query: [URLQueryItem] = [], body: JSONValue? = nil,
        authenticated: Bool = true, accept: String = "application/json", captureCookies: Bool = false,
        timeout: TimeInterval? = nil, headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        func attempt() async throws -> (Data, HTTPURLResponse) {
            try await sendRetryingBusy(path: path, method: method, query: query, body: body, authenticated: authenticated,
                                       accept: accept, captureCookies: captureCookies, timeout: timeout, headers: headers)
        }
        let initialGeneration = await authCoordinator.currentGeneration
        do {
            return try await attempt()
        } catch let refusal as Refusal {
            if case .answered(_, let cookiesChanged) = refusal, cookiesChanged {
                let cookieRefresh = await authCoordinator.refresh(stage: .cookies, failedGeneration: initialGeneration) {
                    await self.reloadAbsorbedCookies()
                }
                try Task.checkCancellation()
                guard cookieRefresh.shouldRetry else { throw Failure.signInRequired }
            } else {
                guard rereadsSessionToken, await rereadSessionToken(after: refusal) else { throw Failure.signInRequired }
            }
        }
        do {
            return try await attempt()
        } catch is Refusal {
            throw Failure.signInRequired
        }
    }

    /// Whether a refused request is worth one more try: the session token was read again since
    /// it was sent, by this call or by another refusal's re-read. Concurrent refusals share one
    /// page read, and a refusal after a re-read that nothing has succeeded with since starts no
    /// other. A read that finds the same token still lifts the stop, since a 401 can pass (a
    /// backend restarting with a fixed token); one that finds no token keeps it.
    private func rereadSessionToken(after refusal: Refusal) async -> Bool {
        if let tokenReread { return await tokenReread.value }
        switch refusal {
        case .latched:
            return false
        case .answered(let sentAt, _) where sentAt != tokenRereads:
            return !isRefused
        case .answered where rereadAwaitsSuccess:
            return false
        case .answered:
            let reread = Task { await self.readSessionTokenAgain() }
            tokenReread = reread
            return await reread.value
        }
    }

    /// The backend refused a request or socket sent after `sentAt` re-reads. It stops what follows
    /// only when no re-read finished since: a refusal of a token since read again says nothing
    /// about the new one. A 401 that rotated cookies doesn't stop newer calls either, since the
    /// cookies it cleared would otherwise lift the stop at once.
    private func recordRefusal(sentAt: Int, cookiesChanged: Bool = false) -> Refusal {
        if !cookiesChanged, sentAt == tokenRereads { isRefused = true }
        return .answered(sentAt: sentAt, cookiesChanged: cookiesChanged)
    }

    private func readSessionTokenAgain() async -> Bool {
        defer {
            tokenRereads += 1
            tokenReread = nil
            rereadAwaitsSuccess = true
        }
        let currentGeneration = await authCoordinator.currentGeneration
        let result = await authCoordinator.refresh(stage: .loopbackToken, failedGeneration: currentGeneration) {
            await self.discoverSessionTokenForReread()
        }
        return result.shouldRetry
    }

    private func discoverSessionTokenForReread() async -> Bool {
        do {
            _ = try await discoverSessionToken()
            // `discoverSessionToken` lifts the stop only when the token changed.
            isRefused = false
            return true
        } catch {
            return false
        }
    }

    /// A read that came back 502, 503 or 504 (the dashboard was too busy to answer its proxy in
    /// time) is asked again after 2 s and then 5 s before it fails.
    private func sendRetryingBusy(
        path: String, method: String, query: [URLQueryItem], body: JSONValue?,
        authenticated: Bool, accept: String, captureCookies: Bool,
        timeout: TimeInterval?, headers: [String: String]
    ) async throws -> (Data, HTTPURLResponse) {
        let rereadable = method == "GET" || method == "HEAD"
        for wait in rereadable ? [2.0, 5.0] : [] {
            do {
                return try await executeHTTP(path: path, method: method, query: query, body: body, authenticated: authenticated,
                                             accept: accept, captureCookies: captureCookies, timeout: timeout, headers: headers)
            } catch Failure.http(let status, _) where Failure.busyStatuses.contains(status) {
                try await Task.sleep(for: .seconds(wait))
            }
        }
        return try await executeHTTP(path: path, method: method, query: query, body: body, authenticated: authenticated,
                                     accept: accept, captureCookies: captureCookies, timeout: timeout, headers: headers)
    }

    private func reloadAbsorbedCookies() -> Bool {
        let hasCookies: Bool = if case .cookies(let jar)? = credential { !jar.isEmpty } else { false }
        Self.authLogger.info("401 cookie refresh: reloading absorbed cookies (hasCookies=\(hasCookies, privacy: .public))")
        return true
    }

    private func refreshLoopbackSessionToken() async -> Bool {
        Self.authLogger.info("401 loopback refresh: re-reading start-page session token")
        do {
            let token = try await discoverSessionToken()
            useSessionToken(token)
            Self.authLogger.info("401 loopback refresh: applied refreshed session token")
            return true
        } catch {
            let nsError = error as NSError
            Self.authLogger.warning("401 loopback refresh failed: \(nsError.domain, privacy: .public) (\(nsError.code, privacy: .public))")
            return false
        }
    }

    private func executeHTTP(
        path: String, method: String, query: [URLQueryItem], body: JSONValue?,
        authenticated: Bool, accept: String, captureCookies: Bool, timeout: TimeInterval? = nil,
        headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        var url = endpoint(path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let sentAt = tokenRereads
        let sentCookieGen = cookieUpdates
        if authenticated {
            if isRefused { throw Refusal.latched }
            switch credential {
            case .sessionToken(let token):
                request.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token")
            case .cookies(let cookies):
                request.setValue(cookies.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; "), forHTTPHeaderField: "Cookie")
            case nil:
                throw Failure.unauthorized
            }
        }
        // After the session's own cookie, so an access gateway's sign-in cookie joins it.
        GatewayAccessRegistry.shared.prepare(&request)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await HermesClient.load(request, in: session)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw HermesError.from(urlError: error, host: baseURL.host() ?? baseURL.absoluteString)
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.notHermes }
        absorbCookies(from: http, force: captureCookies)
        if !(200..<300).contains(http.statusCode), let refusal = AccessRefusal.classify(http, body: data, to: url) {
            throw HermesError.accessRefused(host: baseURL.host() ?? baseURL.absoluteString, refusal)
        }

        switch http.statusCode {
        case 200..<300:
            // Only a call sent with the token the last re-read found vouches for it.
            if authenticated, sentAt == tokenRereads { rereadAwaitsSuccess = false }
            return (data, http)
        case 401:
            if path == "auth/password-login" { throw Failure.invalidCredentials }
            guard authenticated else { throw Failure.signInRequired }
            let cookiesChanged = cookieUpdates != sentCookieGen
            // After `absorbCookies`, whose cleared cookies would otherwise lift the stop at once.
            // A 401 that rotated cookies or used a token since read again does not stop newer calls.
            throw recordRefusal(sentAt: sentAt, cookiesChanged: cookiesChanged)
        case 429:
            throw Failure.rateLimited
        default:
            let json = JSONValue.parse(data)
            let message = json?["detail"]?.stringValue ?? json?["error"]?.stringValue ?? json?["error"]?["message"]?.stringValue
                ?? (json == nil ? Self.unavailableReason(inPage: String(decoding: data, as: UTF8.self)) : nil)
            throw Failure.http(http.statusCode, message)
        }
    }

    /// Keeps the session cookies current: the gate refreshes them in place, and a sign-in
    /// (`force`) replaces the saved set with the one it started.
    private func absorbCookies(from response: HTTPURLResponse, force: Bool) {
        var saved: [String: String] = [:]
        if case .cookies(let existing)? = credential { saved = existing } else if !force { return }
        guard let cookies = BackendSessionCookie.updated(saved, with: Self.cookies(in: response), signingIn: force) else { return }
        let next: BackendCredential = .cookies(cookies)
        if next != credential { cookieUpdates += 1 }
        updateCredential(next)
    }

    private static func cookies(in response: HTTPURLResponse) -> [HTTPCookie] {
        guard let url = response.url else { return [] }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            if let key = pair.key as? String, let value = pair.value as? String { result[key] = value }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
    }

    private func updateCredential(_ new: BackendCredential) {
        guard new != credential else { return }
        credential = new
        isRefused = false
        onCredentialChange?(new)
    }

    // MARK: - Official Web App (Server Web)

    /// Probes whether this backend serves the official Hermes Web App (`GET /`, unauthenticated,
    /// `Accept: text/html`) and caches conclusive results for the lifetime of the connection.
    public func detectSurface() async -> BackendSurface {
        await detectSurface(forceRefresh: false)
    }

    /// Probes the backend's web surface, optionally bypassing the cached result (e.g. Check Again).
    public func detectSurface(forceRefresh: Bool) async -> BackendSurface {
        if !forceRefresh, let cachedSurface { return cachedSurface }
        if !forceRefresh, let surfaceProbe { return await surfaceProbe.value }

        let probe = Task { await self.performSurfaceProbe() }
        surfaceProbe = probe
        let result = await probe.value
        surfaceProbe = nil
        if result != .unknown {
            cachedSurface = result
        }
        return result
    }

    private func performSurfaceProbe() async -> BackendSurface {
        var request = URLRequest(url: BackendSurface.probeURL(for: baseURL))
        request.httpMethod = "GET"
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        GatewayAccessRegistry.shared.prepare(&request)

        do {
            let (data, response) = try await session.data(for: request, delegate: SurfaceProbeDelegate.shared)
            guard let http = response as? HTTPURLResponse else { return .unknown }
            return BackendSurface.classify(
                statusCode: http.statusCode,
                headers: http.allHeaderFields,
                body: data,
                finalURL: http.url,
                baseURL: baseURL
            )
        } catch {
            return .unknown
        }
    }

    /// Reconstructs `HTTPCookie` values for `WKHTTPCookieStore` injection from this connection's
    /// stored session cookies and any `GatewayAccess.browserSignIn` access cookies for `baseURL`.
    public func webappCookies(for baseURL: URL) -> [HTTPCookie] {
        webappCookies(for: baseURL, accessRegistry: .shared)
    }

    func webappCookies(for baseURL: URL, accessRegistry: GatewayAccessRegistry) -> [HTTPCookie] {
        let sessionCookies: [String: String] = if case .cookies(let jar)? = credential { jar } else { [:] }
        let accessCredentials = accessRegistry.credentials(for: baseURL)
        let accessCookies = accessCredentials?.method == .browserSignIn ? (accessCredentials?.cookies ?? [:]) : [:]
        return BackendSurface.webappCookies(from: sessionCookies, for: baseURL, accessCookies: accessCookies)
    }

    /// Builds a HashRouter deep-link URL for the official Web App (`{base}/#<path>[?<query>]`).
    public nonisolated func webappURL(base: URL, path: String, query: [String: String] = [:]) -> URL {
        BackendSurface.webappURL(base: base, path: path, query: query)
    }

    /// Builds a HashRouter deep-link URL for the official Web App (`{base}/#<path>[?<query>]`).
    public nonisolated static func webappURL(base: URL, path: String, query: [String: String] = [:]) -> URL {
        BackendSurface.webappURL(base: base, path: path, query: query)
    }

    /// Exchanges the current loopback session token for a 30-second one-time launch ticket
    /// (`POST /api/webapp/window-ticket`, `hermes_cli/web_routers/webapp.py:157-164`).
    public func requestWebappWindowTicket() async throws -> String {
        let (data, _) = try await send(path: "api/webapp/window-ticket", method: "POST", body: .object([:]))
        guard let ticket = JSONValue.parse(data)?["ticket"]?.stringValue, !ticket.isEmpty else {
            throw Failure.signInRequired
        }
        return ticket
    }

    /// Syncs rotated or cleared Hermes session cookies observed from an in-app `WKWebView`
    /// back into this client and Keychain callback (no-op unless currently cookie-authenticated).
    public func absorbWebViewCookies(_ cookies: [HTTPCookie]) {
        guard case .cookies(let saved)? = credential else { return }
        let kept = cookies.filter { BackendSessionCookie.isKept($0.name) }
        guard let updated = BackendSessionCookie.updated(saved, with: kept, signingIn: false) else { return }
        let next: BackendCredential = .cookies(updated)
        if next != credential { cookieUpdates += 1 }
        updateCredential(next)
    }
}

private struct BackendMessagesEnvelope: Decodable {
    var sessionID: String?
    var messages: [SessionMessage]

    enum CodingKeys: String, CodingKey {
        case messages
        case sessionID = "session_id"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try? c.decodeIfPresent(String.self, forKey: .sessionID)
        messages = try c.decode([LossyElement<SessionMessage>].self, forKey: .messages).compactMap(\.value)
    }
}
