import Foundation
import Synchronization
import Testing
@testable import HermesKit

@Suite("Backend auth 401/4401 state machine", .serialized)
struct BackendAuthTests {
    private func makeClient(
        host: String,
        credential: BackendCredential?,
        signInMode: BackendLink.SignIn? = nil,
        authCoordinator: BackendAuthCoordinator = BackendAuthCoordinator(),
        onCredentialChange: (@Sendable (BackendCredential) -> Void)? = nil,
        handler: @escaping @Sendable (URLRequest) -> StubProtocol.Response
    ) -> BackendClient {
        StubProtocol.lock.withLock { StubProtocol.routes[host] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return BackendClient(
            baseURL: URL(string: "http://\(host):9119")!,
            credential: credential,
            session: URLSession(configuration: configuration),
            signInMode: signInMode,
            authCoordinator: authCoordinator,
            onCredentialChange: onCredentialChange
        )
    }

    @Test func concurrentFive401sInAutomaticLoopbackCoalesceIntoSingleRefresh() async throws {
        let host = "127.0.0.21"
        defer { StubProtocol.removeRoute(host) }

        let startPageHits = Mutex(0)
        let skills401Hits = Mutex(0)
        let skills200Hits = Mutex(0)

        let client = makeClient(
            host: host,
            credential: .sessionToken("stale-token"),
            signInMode: .automatic
        ) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                startPageHits.withLock { $0 += 1 }
                // Slight delay so concurrent waiters genuinely pile onto the in-flight refresh task.
                Thread.sleep(forTimeInterval: 0.05)
                let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="fresh-loopback-token";</script></html>"#
                return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            }
            let token = request.value(forHTTPHeaderField: "X-Hermes-Session-Token")
            if token == "fresh-loopback-token" {
                skills200Hits.withLock { $0 += 1 }
                return .init(status: 200, body: Data("[]".utf8))
            }
            skills401Hits.withLock { $0 += 1 }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated","reason":"no_cookie"}"#.utf8))
        }

        let results = try await withThrowingTaskGroup(of: [Skill].self) { group in
            for _ in 0..<5 {
                group.addTask { try await client.skills() }
            }
            var collected: [[Skill]] = []
            for try await skills in group {
                collected.append(skills)
            }
            return collected
        }

        #expect(results.count == 5)
        #expect(startPageHits.withLock { $0 } == 1)
        #expect(skills200Hits.withLock { $0 } == 5)
        // Once the first 401 latches `isRefused` and starts the single-flight re-read, remaining
        // tasks wait for that re-read instead of sending extra 401 requests.
        let initial401s = skills401Hits.withLock { $0 }
        #expect(initial401s >= 1 && initial401s <= 5)
        #expect(await client.credential == .sessionToken("fresh-loopback-token"))

        let diag = await client.authDiagnostics()
        #expect(diag.cookieRefreshes == 0)
        #expect(diag.loopbackRefreshes == 1)
    }

    @Test func concurrentFive401sWithAbsorbedSetCookieCoalesceAndRetryOnce() async throws {
        let host = "backend-auth-cookie-sf.test"
        defer { StubProtocol.removeRoute(host) }

        let persisted = Mutex<[BackendCredential]>([])
        let startPageHits = Mutex(0)
        let okHits = Mutex(0)

        let client = makeClient(
            host: host,
            credential: .cookies(["hermes_session_at": "expired-cookie"]),
            signInMode: .password,
            onCredentialChange: { cred in persisted.withLock { $0.append(cred) } }
        ) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                startPageHits.withLock { $0 += 1 }
                return .init(status: 404, body: Data())
            }
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            if cookie.contains("hermes_session_at=rotated-cookie") {
                okHits.withLock { $0 += 1 }
                return .init(status: 200, body: Data("[]".utf8))
            }
            return .init(
                status: 401,
                headers: [
                    "Content-Type": "application/json",
                    "Set-Cookie": "hermes_session_at=rotated-cookie; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600",
                ],
                body: Data(#"{"error":"unauthenticated","reason":"expired"}"#.utf8)
            )
        }

        let results = try await withThrowingTaskGroup(of: [Skill].self) { group in
            for _ in 0..<5 {
                group.addTask { try await client.skills() }
            }
            var collected: [[Skill]] = []
            for try await skills in group {
                collected.append(skills)
            }
            return collected
        }

        #expect(results.count == 5)
        #expect(okHits.withLock { $0 } == 5)
        #expect(startPageHits.withLock { $0 } == 0)
        #expect(await client.credential == .cookies(["hermes_session_at": "rotated-cookie"]))
        #expect(persisted.withLock { $0.last } == .cookies(["hermes_session_at": "rotated-cookie"]))

        let diag = await client.authDiagnostics()
        #expect(diag.cookieRefreshes == 1)
        #expect(diag.loopbackRefreshes == 0)
    }

    @Test func consecutive401sStopAfterAtMostTwoRetriesInAutomaticLoopback() async {
        let host = "127.0.0.22"
        defer { StubProtocol.removeRoute(host) }

        let apiHits = Mutex(0)
        let startPageHits = Mutex(0)

        let client = makeClient(
            host: host,
            credential: .sessionToken("always-rejected"),
            signInMode: .automatic
        ) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                startPageHits.withLock { $0 += 1 }
                let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="still-rejected";</script></html>"#
                return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            }
            apiHits.withLock { $0 += 1 }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated"}"#.utf8))
        }

        await #expect(throws: BackendClient.Failure.unauthorized) {
            _ = try await client.skills()
        }

        // 1 initial attempt + 1 loopback-token retry = 2 total hits (no cookie rotation on 401).
        #expect(apiHits.withLock { $0 } == 2)
        #expect(startPageHits.withLock { $0 } == 1)
    }

    @Test func consecutive401sInNonAutomaticModeNeverTouchStartPageAndThrowUnauthorized() async {
        let host = "backend-auth-nonauto.test"
        defer { StubProtocol.removeRoute(host) }

        let apiHits = Mutex(0)
        let startPageHits = Mutex(0)

        let client = makeClient(
            host: host,
            credential: .cookies(["hermes_session_at": "revoked"]),
            signInMode: .password
        ) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                startPageHits.withLock { $0 += 1 }
                return .init(status: 200, body: Data())
            }
            apiHits.withLock { $0 += 1 }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated"}"#.utf8))
        }

        await #expect(throws: BackendClient.Failure.unauthorized) {
            _ = try await client.skills()
        }

        // 1 initial attempt; no rotated Set-Cookie was absorbed, so it stops at the first refusal.
        #expect(apiHits.withLock { $0 } == 1)
        #expect(startPageHits.withLock { $0 } == 0)
    }

    @Test func refreshGatewaySocketURLMintsIncrementingTicketsForCookieSessions() async throws {
        let host = "backend-auth-ticket.test"
        defer { StubProtocol.removeRoute(host) }

        let ticketCounter = Mutex(0)
        let client = makeClient(
            host: host,
            credential: .cookies(["hermes_session_at": "valid-cookie"]),
            signInMode: .password
        ) { request in
            if request.url?.path() == "/api/auth/ws-ticket", request.httpMethod == "POST" {
                let seq = ticketCounter.withLock { count -> Int in
                    count += 1
                    return count
                }
                return .init(status: 200, body: Data(#"{"ticket":"ws-ticket-\#(seq)","ttl_seconds":30}"#.utf8))
            }
            return .init(status: 404, body: Data())
        }

        let url1 = try await client.gatewaySocketURL()
        let url2 = try await client.refreshGatewaySocketURL()
        let url3 = try await client.refreshGatewaySocketURL()

        #expect(url1.absoluteString == "ws://backend-auth-ticket.test:9119/api/ws?ticket=ws-ticket-1")
        #expect(url2.absoluteString == "ws://backend-auth-ticket.test:9119/api/ws?ticket=ws-ticket-2")
        #expect(url3.absoluteString == "ws://backend-auth-ticket.test:9119/api/ws?ticket=ws-ticket-3")
        #expect(ticketCounter.withLock { $0 } == 3)
    }

    @Test func refreshGatewaySocketURLRefreshesLoopbackTokenInAutomaticMode() async throws {
        let host = "127.0.0.23"
        defer { StubProtocol.removeRoute(host) }

        let tokenCounter = Mutex(0)
        let client = makeClient(
            host: host,
            credential: .sessionToken("tok-0"),
            signInMode: .automatic
        ) { _ in
            let seq = tokenCounter.withLock { count -> Int in
                count += 1
                return count
            }
            let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="tok-\#(seq)";</script></html>"#
            return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
        }

        let refreshed = try await client.refreshGatewaySocketURL()
        #expect(refreshed.absoluteString == "ws://127.0.0.23:9119/api/ws?token=tok-1")
        #expect(await client.credential == .sessionToken("tok-1"))
    }

    @Test func signInExponentialBackoffScheduleAndErrorClassification() async throws {
        // Pure schedule verification: 0.5s, 1s, 2s, max 3 retries.
        let policy = BackendSignInBackoff.standard
        #expect(policy.delay(forConsecutiveFailures: 0) == .zero)
        #expect(policy.delay(forConsecutiveFailures: 1) == .milliseconds(500))
        #expect(policy.delay(forConsecutiveFailures: 2) == .seconds(1))
        #expect(policy.delay(forConsecutiveFailures: 3) == .seconds(2))
        #expect(policy.delay(forConsecutiveFailures: 4) == nil)

        let host = "backend-auth-signin-backoff.test"
        defer { StubProtocol.removeRoute(host) }

        let recordedSleeps = Mutex<[Duration]>([])
        let loginHits = Mutex(0)
        let coordinator = BackendAuthCoordinator(backoff: .standard) { duration in
            recordedSleeps.withLock { $0.append(duration) }
        }

        let client = makeClient(
            host: host,
            credential: nil,
            signInMode: .password,
            authCoordinator: coordinator
        ) { _ in
            let attempt = loginHits.withLock { count -> Int in
                count += 1
                return count
            }
            switch attempt {
            case 1:
                // 401 invalid credentials
                return .init(status: 401, body: Data(#"{"detail":"Invalid username or password"}"#.utf8))
            case 2:
                // Network failure
                return .init(status: 0, body: Data(), error: .cannotConnectToHost)
            case 3:
                // 5xx server failure
                return .init(status: 503, body: Data(#"{"detail":"Upstream busy"}"#.utf8))
            case 4:
                // 500 server failure
                return .init(status: 500, body: Data())
            default:
                // Success after reset
                return .init(
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "hermes_session_at=good-session; Path=/; HttpOnly",
                    ],
                    body: Data(#"{"ok":true}"#.utf8)
                )
            }
        }

        // Failure 1: 401 unauthorized (immediate, no sleep)
        do {
            try await client.signIn(username: "admin", password: "wrong")
            Issue.record("Expected 401 invalidCredentials")
        } catch {
            #expect(error as? BackendClient.Failure == .invalidCredentials)
            #expect(BackendSignInFailureKind.classify(error) == .unauthorized)
        }

        // Failure 2: network error (waited 0.5 s)
        do {
            try await client.signIn(username: "admin", password: "wrong")
            Issue.record("Expected network error")
        } catch {
            #expect(BackendSignInFailureKind.classify(error) == .network)
        }

        // Failure 3: 503 server error (waited 1 s)
        do {
            try await client.signIn(username: "admin", password: "wrong")
            Issue.record("Expected 503 error")
        } catch {
            #expect(error as? BackendClient.Failure == .http(503, "Upstream busy"))
            #expect(BackendSignInFailureKind.classify(error) == .server(status: 503))
        }

        // Failure 4: 500 server error (waited 2 s)
        do {
            try await client.signIn(username: "admin", password: "wrong")
            Issue.record("Expected 500 error")
        } catch {
            #expect(error as? BackendClient.Failure == .http(500, nil))
            #expect(BackendSignInFailureKind.classify(error) == .server(status: 500))
        }

        // Attempt 5: exceeds 3 backed-off retries -> rejected locally with .rateLimited without hitting server
        await #expect(throws: BackendClient.Failure.rateLimited) {
            try await client.signIn(username: "admin", password: "wrong")
        }

        #expect(loginHits.withLock { $0 } == 4)
        #expect(recordedSleeps.withLock { $0 } == [.milliseconds(500), .seconds(1), .seconds(2)])

        // Reset backoff and verify sign-in succeeds and clears failure count
        await client.resetSignInBackoff()
        try await client.signIn(username: "admin", password: "correct")
        #expect(await client.credential == .cookies(["hermes_session_at": "good-session"]))
        #expect(await client.authDiagnostics().consecutiveSignInFailures == 0)
    }

    @Test(arguments: [
        ("http://127.0.0.1:9119", true),
        ("http://127.0.0.42:9119", true),
        ("http://localhost:9119", true),
        ("http://[::1]:9119", true),
        ("http://192.168.1.20:9119", false),
        ("http://100.64.0.1:9119", false),
        ("https://hermes.example.com", false),
    ])
    func loopbackDetectionMatchesOnlyLoopbackHosts(urlString: String, expected: Bool) throws {
        let url = try #require(URL(string: urlString))
        #expect(BackendClient.isLoopbackURL(url) == expected)
    }

    /// Explicit `.token` and `.password` sign-in modes must never be overwritten by
    /// `inferredSignInMode` on loopback hosts (which otherwise defaults to `.automatic`
    /// and scrapes the start page HTML on 401 / socket refresh).
    @Test func explicitSignInModePreventsLoopbackAutomaticOverride() async {
        let tokenHost = "127.0.0.24"
        let passwordHost = "127.0.0.25"
        defer {
            StubProtocol.removeRoute(tokenHost)
            StubProtocol.removeRoute(passwordHost)
        }

        let tokenStartPageHits = Mutex(0)
        let tokenClient = makeClient(
            host: tokenHost,
            credential: .sessionToken("static-token"),
            signInMode: .token
        ) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                tokenStartPageHits.withLock { $0 += 1 }
                let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="scraped";</script></html>"#
                return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated"}"#.utf8))
        }
        #expect(tokenClient.signInMode == .token)
        await #expect(throws: BackendClient.Failure.unauthorized) {
            _ = try await tokenClient.skills()
        }
        #expect(tokenStartPageHits.withLock { $0 } == 0)

        let passwordStartPageHits = Mutex(0)
        let passwordClient = makeClient(
            host: passwordHost,
            credential: nil,
            signInMode: .password
        ) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                passwordStartPageHits.withLock { $0 += 1 }
                let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="scraped";</script></html>"#
                return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated"}"#.utf8))
        }
        #expect(passwordClient.signInMode == .password)
        await #expect(throws: BackendClient.Failure.unauthorized) {
            _ = try await passwordClient.refreshGatewaySocketURL()
        }
        #expect(passwordStartPageHits.withLock { $0 } == 0)
    }

    /// A pasted session token without an explicit sign-in mode is inferred as a Token link, even
    /// on loopback, so it stops at the first refusal and never reads the start page.
    @Test func pastedTokenWithoutExplicitSignInModeStopsAtTheFirstRefusal() async throws {
        let host = "127.0.0.26"
        defer { StubProtocol.removeRoute(host) }

        let startPageHits = Mutex(0)
        let apiHits = Mutex(0)
        let client = makeClient(host: host, credential: .sessionToken("pasted"), signInMode: nil) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                startPageHits.withLock { $0 += 1 }
                let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="new-token";</script></html>"#
                return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            }
            apiHits.withLock { $0 += 1 }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated"}"#.utf8))
        }

        #expect(client.signInMode == .token)
        await #expect(throws: BackendClient.Failure.unauthorized) {
            _ = try await client.skills()
        }
        #expect(startPageHits.withLock { $0 } == 0)
        #expect(apiHits.withLock { $0 } == 1)
        #expect(await client.isRefused)
        #expect(await client.credential == .sessionToken("pasted"))

        await #expect(throws: BackendClient.Failure.unauthorized) {
            _ = try await client.skills()
        }
        #expect(apiHits.withLock { $0 } == 1)
    }

    /// A loopback client with no credential infers Automatic sign-in, and its re-read gate follows
    /// that inferred mode: a 401 after a token is set reads the start page once and retries.
    @Test func inferredAutomaticLoopbackClientRereadsSessionToken() async throws {
        let host = "127.0.0.27"
        defer { StubProtocol.removeRoute(host) }

        let startPageHits = Mutex(0)
        let apiHits = Mutex(0)
        let client = makeClient(host: host, credential: nil, signInMode: nil) { request in
            let path = request.url?.path() ?? ""
            if path == "/" || path.isEmpty {
                startPageHits.withLock { $0 += 1 }
                let html = #"<html><script>window.__HERMES_SESSION_TOKEN__="inferred-token";</script></html>"#
                return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            }
            apiHits.withLock { $0 += 1 }
            if request.value(forHTTPHeaderField: "X-Hermes-Session-Token") == "inferred-token" {
                return .init(status: 200, body: Data("[]".utf8))
            }
            return .init(status: 401, body: Data(#"{"error":"unauthenticated"}"#.utf8))
        }

        #expect(client.signInMode == .automatic)
        await client.useSessionToken("stale-token")
        _ = try await client.skills()
        #expect(startPageHits.withLock { $0 } == 1)
        #expect(apiHits.withLock { $0 } == 2)
        #expect(await client.credential == .sessionToken("inferred-token"))
    }
}
