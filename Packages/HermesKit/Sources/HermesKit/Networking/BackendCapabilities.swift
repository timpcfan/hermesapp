import Foundation

// MARK: - Design Notes: BackendCapabilities (Domain-Level Gate & Router)
//
// Purpose
// -------
// Replaces api_server's `/v1/capabilities` boolean feature map for backend-first clients.
// Per P0 Spike findings (`_brief/spike/capabilities.md`), `hermes serve`'s `GET /api/status`
// does NOT expose a per-route capability table (and `webapp` surface trims it to 9 keys
// while signed out). Rather than guessing from version strings or falling back per request
// (which causes read/write split-brain and 409 conflicts), routing is decided atomically
// per feature domain.
//
// Feature Domains (9)
// -------------------
// - `sessions`: list, transcript, search, read marks, rename/pin/archive/delete, create/branch
// - `turns`:    prompt submit, attachments, steer, interrupt, approvals (socket)
// - `models`:   model options list and provider key config
// - `skills`:   skill list, content, toggle, create, lock
// - `toolsets`: toolset list and enable/disable toggles
// - `cron`:     scheduled jobs CRUD, pause/resume/trigger/cancel, runs
// - `media`:    file streaming, download, workspace fs read, image upload, previews
// - `voice`:    transcribe, speak, voice-live, voice-config (backend-only; api_server has no voice)
// - `widgets`:  app-widgets device keys and session marks (socket-backed)
//
// Three-Layer Snapshot Sources
// ----------------------------
// 1. `GET /api/status` (`version`):
//    Advisory / fallback metadata only. Older or trimmed backends that omit `version` record
//    `serverVersion = nil` (treated as unknown) and are never hard-blocked on version strings.
// 2. Socket `/api/ws` (`gateway.ready` + `client.capabilities`):
//    `replay_epoch` and `heartbeat` from `gateway.ready` track connection liveness state only.
//    `client.capabilities` (e.g. `server_requests`) is a client-side declaration, never proof
//    that REST routes exist.
// 3. Per-domain first-access probe cache (`BackendCapabilities` actor):
//    Caches each domain's observed outcome in memory:
//    - `.available`: 2xx response, or a resource-level 404 (e.g. "Job not found") that proves
//      the route exists.
//    - `.missing`: HTTP 404 matching `BackendClient.isUnroutedPath` (or RPC `-32601` unknown method).
//    - `.unauthorized`: HTTP 401 after auth recovery failed.
//    - `.transientFailure`: 5xx or transient network error (never downgraded to `.missing`).
//
// Degradation & Fallback Rules
// ----------------------------
// - Signed-in backend (`hasBackendSession == true`):
//   Default route for every domain is `.backend`.
//   * `.unprobed`, `.available`, `.transientFailure(5xx)` -> `.backend`
//   * `.missing` (404 unrouted / -32601):
//       - Dual-configured record (`hasLegacyAPIKey == true`) on a legacy-capable domain ->
//         explicit `.legacy` fallback for the ENTIRE domain (reads and writes move together).
//       - Pure backend record (`hasLegacyAPIKey == false`), or a backend-only domain (`voice`) ->
//         `.missing`; callers throwing via `requireTransport(for:)` raise
//         `Failure.backendUpgradeRequired` instead of failing silently.
// - Unsigned backend (`hasBackendSession == false`):
//   * With `hasLegacyAPIKey == true` on a legacy-capable domain -> `.legacy` (compatibility mode).
//   * Without legacy key (or backend-only `voice`) -> `.needsSignIn`.
//
// Why 401 NEVER Falls Back to Legacy
// ----------------------------------
// A 401 means the backend exists and owns this domain, but the session credential expired or
// was revoked. Silently routing a 401 to the legacy 8642 API server would:
// 1. Cause read/write split-brain (some domains reading/writing backend, others hitting legacy
//    or failing mid-workflow with 409 conflicts);
// 2. Mask expired backend credentials behind a stale legacy key instead of prompting sign-in;
// 3. Violate backend-only's zero-8642 guarantee for signed-in records.
// Therefore, `.unauthorized` ALWAYS resolves to `.needsSignIn` regardless of `hasLegacyAPIKey`.

/// Atomic feature domains routed between `hermes serve` (backend) and the legacy API server.
public enum BackendDomain: String, CaseIterable, Hashable, Sendable, Codable {
    case sessions
    case turns
    case models
    case skills
    case toolsets
    case cron
    case media
    case voice
    case widgets

    /// Whether the legacy API server (port 8642) has an equivalent fallback surface.
    ///
    /// `voice` has no API-server routes (`audio_api = false` in `api_server.py`), so even a
    /// dual-configured record cannot fall back to legacy for voice.
    public var supportsLegacyFallback: Bool {
        switch self {
        case .voice: false
        case .sessions, .turns, .models, .skills, .toolsets, .cron, .media, .widgets: true
        }
    }

    /// Maps a backend REST path or socket JSON-RPC method name to its owning feature domain.
    ///
    /// P2 call sites can ask `BackendCapabilities.domain(for:)` (or `route(forPath:)`) to route
    /// any path without duplicating prefix tables.
    public static func domain(for pathOrMethod: String) -> BackendDomain? {
        let raw = pathOrMethod.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        // Strip query string if a caller passed a path+query fragment.
        let withoutQuery = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? raw
        let normalized = withoutQuery.hasPrefix("/") ? String(withoutQuery.dropFirst()) : withoutQuery
        let lower = normalized.lowercased()

        // REST routes (`/api/...` or `api/...`)
        if lower == "api/sessions" || lower.hasPrefix("api/sessions/")
            || lower == "api/profiles/sessions" || lower.hasPrefix("api/profiles/sessions/")
        {
            return .sessions
        }
        if lower == "api/model/options" || lower.hasPrefix("api/model/") || lower.hasPrefix("api/models") {
            return .models
        }
        if lower == "api/skills" || lower.hasPrefix("api/skills/") {
            return .skills
        }
        if lower == "api/tools/toolsets" || lower.hasPrefix("api/tools/toolsets/") || lower == "api/toolsets" {
            return .toolsets
        }
        if lower == "api/cron/jobs" || lower.hasPrefix("api/cron/") {
            return .cron
        }
        if lower == "api/media" || lower.hasPrefix("api/media/")
            || lower == "api/files" || lower.hasPrefix("api/files/")
            || lower == "api/fs" || lower.hasPrefix("api/fs/")
            || lower == "api/chat/image-upload"
        {
            return .media
        }
        if lower == "api/audio" || lower.hasPrefix("api/audio/") {
            return .voice
        }
        if lower == "api/widgets" || lower.hasPrefix("api/widgets/") || lower.hasPrefix("api/plugins/widgets") {
            return .widgets
        }

        // Socket JSON-RPC method names
        if lower.hasPrefix("prompt.") || lower == "image.attach_bytes" || lower == "image.detach"
            || lower == "pdf.attach" || lower == "file.attach" || lower == "media.attach_bytes"
            || lower == "session.interrupt" || lower == "session.steer" || lower == "session.redirect"
        {
            return .turns
        }
        if lower.hasPrefix("session.") {
            return .sessions
        }
        if lower.hasPrefix("model.") {
            return .models
        }
        if lower.hasPrefix("skills.") {
            return .skills
        }
        if lower.hasPrefix("toolsets.") {
            return .toolsets
        }
        if lower.hasPrefix("cron.") {
            return .cron
        }
        if lower.hasPrefix("voice.") || lower.hasPrefix("audio.") {
            return .voice
        }
        if lower.hasPrefix("widget.") || lower.hasPrefix("widgets.") || lower.contains("app-widgets") {
            return .widgets
        }

        return nil
    }
}

/// First-access probe result recorded for a single feature domain on the current backend connection.
public enum BackendDomainProbe: Equatable, Sendable {
    /// No call in this domain has been observed yet.
    case unprobed
    /// The backend route responded (2xx or a resource-level 404 proving the route exists).
    case available
    /// The backend returned 404 matching `BackendClient.isUnroutedPath` (or RPC `-32601`).
    case missing(detail: String?)
    /// The backend returned 401 (authentication required / expired).
    case unauthorized
    /// The backend returned 5xx or another transient error; never cached as `.missing`.
    case transientFailure(status: Int?)
}

/// Atomic routing decision for a feature domain.
public enum BackendRouteDecision: Equatable, Sendable {
    /// Route the entire domain through `BackendClient` / `GatewaySocket`.
    case backend
    /// Explicitly fall back the entire domain to the legacy API server (`HermesClient`).
    case legacy
    /// Domain is absent on a pure-backend connection (or has no legacy equivalent): requires upgrading backend.
    case missing
    /// Backend requires sign-in (401 or unsigned pure-backend record); never falls back to legacy.
    case needsSignIn
}

/// Concrete transport returned by `BackendCapabilities.requireTransport(for:)`.
public enum BackendTransport: Equatable, Sendable {
    case backend
    case legacy
}

/// Connection-level facts reported by `/api/ws` `gateway.ready` (never REST domain proofs).
public struct BackendSocketState: Equatable, Sendable {
    public var isConnected: Bool
    public var replayEpoch: String?
    public var hasHeartbeat: Bool

    public init(isConnected: Bool = false, replayEpoch: String? = nil, hasHeartbeat: Bool = false) {
        self.isConnected = isConnected
        self.replayEpoch = replayEpoch
        self.hasHeartbeat = hasHeartbeat
    }
}

/// Immutable point-in-time view of `BackendCapabilities` for inspection, diagnostics, and tests.
public struct BackendCapabilitiesSnapshot: Equatable, Sendable {
    /// Version from `GET /api/status`; `nil` when omitted by an older or trimmed backend (unknown).
    public var serverVersion: String?
    /// Connection state from `gateway.ready` (`replay_epoch` / `heartbeat`).
    public var socketState: BackendSocketState
    /// Capabilities declared by this client via `client.capabilities` (not server domain probes).
    public var declaredClientCapabilities: Set<String>
    public var hasBackendSession: Bool
    public var hasLegacyAPIKey: Bool
    public var probes: [BackendDomain: BackendDomainProbe]

    public init(
        serverVersion: String? = nil,
        socketState: BackendSocketState = BackendSocketState(),
        declaredClientCapabilities: Set<String> = [],
        hasBackendSession: Bool = false,
        hasLegacyAPIKey: Bool = false,
        probes: [BackendDomain: BackendDomainProbe] = [:]
    ) {
        self.serverVersion = serverVersion
        self.socketState = socketState
        self.declaredClientCapabilities = declaredClientCapabilities
        self.hasBackendSession = hasBackendSession
        self.hasLegacyAPIKey = hasLegacyAPIKey
        self.probes = probes
    }

    public func probe(for domain: BackendDomain) -> BackendDomainProbe {
        probes[domain] ?? .unprobed
    }
}

/// Per-connection memory cache and atomic domain-level router for a Hermes backend.
public actor BackendCapabilities {
    public typealias Domain = BackendDomain
    public typealias Probe = BackendDomainProbe
    public typealias Decision = BackendRouteDecision

    /// Explicit errors surfaced when a domain cannot be routed to a concrete transport.
    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        /// Pure backend record (or backend-only domain) hit a missing route: never fail silently.
        case backendUpgradeRequired(domain: BackendDomain, detail: String?)
        /// Backend returned 401 or has no active sign-in: never fall back to legacy.
        case needsSignIn(domain: BackendDomain)

        public var errorDescription: String? {
            switch self {
            case .backendUpgradeRequired(let domain, _):
                "This Hermes backend doesn't support \(domain.rawValue) yet. \(HermesVersionGap.message)"
            case .needsSignIn:
                BackendClient.Failure.signInRequired.errorDescription
            }
        }
    }

    private var serverVersion: String?
    private var socketState: BackendSocketState
    private var declaredClientCapabilities: Set<String>
    private var hasBackendSession: Bool
    private var hasLegacyAPIKey: Bool
    private var probes: [BackendDomain: BackendDomainProbe] = [:]

    public init(
        serverVersion: String? = nil,
        socketState: BackendSocketState = BackendSocketState(),
        declaredClientCapabilities: Set<String> = [],
        hasBackendSession: Bool = false,
        hasLegacyAPIKey: Bool = false
    ) {
        self.serverVersion = serverVersion
        self.socketState = socketState
        self.declaredClientCapabilities = declaredClientCapabilities
        self.hasBackendSession = hasBackendSession
        self.hasLegacyAPIKey = hasLegacyAPIKey
    }

    // MARK: - Pure routing functions (no I/O, unit-testable)

    /// Maps a backend REST path or socket JSON-RPC method to its owning feature domain.
    public static func domain(for pathOrMethod: String) -> BackendDomain? {
        BackendDomain.domain(for: pathOrMethod)
    }

    /// Pure domain routing decision from credential state and cached first-access probe.
    ///
    /// Rules:
    /// 1. `.unauthorized` (401) ALWAYS returns `.needsSignIn`, even when `hasLegacyAPIKey` is true,
    ///    to prevent read/write split-brain between backend and legacy API server.
    /// 2. With `hasBackendSession == true`:
    ///    - `.unprobed`, `.available`, `.transientFailure` -> `.backend`
    ///    - `.missing`: `.legacy` iff `hasLegacyAPIKey && domain.supportsLegacyFallback`, else `.missing`.
    /// 3. With `hasBackendSession == false`:
    ///    - `hasLegacyAPIKey && domain.supportsLegacyFallback` -> `.legacy` (compatibility mode)
    ///    - otherwise -> `.needsSignIn`.
    public static func decide(
        domain: BackendDomain,
        probe: BackendDomainProbe = .unprobed,
        hasBackendSession: Bool,
        hasLegacyAPIKey: Bool
    ) -> BackendRouteDecision {
        // 401 never falls back to legacy regardless of whether a legacy API key exists.
        if case .unauthorized = probe {
            return .needsSignIn
        }

        if hasBackendSession {
            switch probe {
            case .unprobed, .available, .transientFailure:
                return .backend
            case .missing:
                return (hasLegacyAPIKey && domain.supportsLegacyFallback) ? .legacy : .missing
            case .unauthorized:
                return .needsSignIn
            }
        }

        // No backend sign-in yet: dual/legacy records use legacy compatibility mode where available.
        if hasLegacyAPIKey && domain.supportsLegacyFallback {
            return .legacy
        }
        return .needsSignIn
    }

    /// Evaluates the pure decision against a full snapshot (version and socket state are advisory only).
    public static func decide(
        domain: BackendDomain,
        snapshot: BackendCapabilitiesSnapshot
    ) -> BackendRouteDecision {
        decide(
            domain: domain,
            probe: snapshot.probe(for: domain),
            hasBackendSession: snapshot.hasBackendSession,
            hasLegacyAPIKey: snapshot.hasLegacyAPIKey
        )
    }

    /// Classifies a backend error into the corresponding `BackendDomainProbe` state.
    public static func classifyProbe(from error: any Error) -> BackendDomainProbe {
        if let failure = error as? BackendClient.Failure {
            switch failure {
            case .signInRequired, .invalidCredentials, .tokenNotFound:
                return .unauthorized
            case .http(404, let detail?):
                if BackendClient.isUnroutedPath(detail) {
                    return .missing(detail: detail)
                }
                // A resource-level 404 ("Job not found", "Session not found") proves the route exists.
                return .available
            case .http(let status, _) where status >= 500:
                return .transientFailure(status: status)
            case .http(let status, _):
                // Other 4xx (e.g. 400 validation, 409 conflict, 403) prove the route is mounted.
                return status == 401 ? .unauthorized : .available
            case .rateLimited, .notHermes:
                return .transientFailure(status: nil)
            }
        }
        if let rpc = error as? GatewayRPCError {
            if rpc.code == -32601 {
                return .missing(detail: rpc.message)
            }
            return .transientFailure(status: nil)
        }
        return .transientFailure(status: nil)
    }

    // MARK: - Layer 1 & 2 updates (status & socket metadata)

    /// Records `/api/status` version metadata. Missing `version` stays `nil` (unknown).
    public func updateStatus(_ status: BackendStatus) {
        serverVersion = status.version?.isEmpty == false ? status.version : nil
    }

    /// Records socket `gateway.ready` connection state (`replay_epoch`, `heartbeat`).
    /// Does not modify per-domain REST probe results.
    public func updateSocketState(connected: Bool, replayEpoch: String? = nil, hasHeartbeat: Bool = false) {
        let epochChanged = replayEpoch != nil && socketState.replayEpoch != nil && replayEpoch != socketState.replayEpoch
        socketState = BackendSocketState(isConnected: connected, replayEpoch: replayEpoch, hasHeartbeat: hasHeartbeat)
        if epochChanged {
            // Backend restarted (possibly upgraded): drop cached missing/transient probes so they re-probe.
            probes = probes.filter { _, value in
                if case .available = value { return true }
                return false
            }
        }
    }

    /// Records capabilities declared by this client (`client.capabilities`).
    /// Strictly a client declaration; never implies server domain availability.
    public func declareClientCapabilities(_ capabilities: Set<String>) {
        declaredClientCapabilities = capabilities
    }

    /// Updates credential availability. When a backend session becomes active, clears stale `.unauthorized` probes.
    public func updateCredentials(hasBackendSession: Bool, hasLegacyAPIKey: Bool) {
        let becameSignedIn = hasBackendSession && !self.hasBackendSession
        self.hasBackendSession = hasBackendSession
        self.hasLegacyAPIKey = hasLegacyAPIKey
        if becameSignedIn {
            clearUnauthorized()
        }
    }

    // MARK: - Layer 3: Per-domain probe cache

    /// Records a successful access in `domain`.
    public func recordSuccess(for domain: BackendDomain) {
        probes[domain] = .available
    }

    /// Records a classified failure in `domain` and returns the stored probe.
    @discardableResult
    public func recordFailure(_ error: any Error, for domain: BackendDomain) -> BackendDomainProbe {
        let classified = Self.classifyProbe(from: error)
        recordProbe(classified, for: domain)
        return classified
    }

    /// Directly stores a probe result for `domain`.
    public func recordProbe(_ probe: BackendDomainProbe, for domain: BackendDomain) {
        switch probe {
        case .transientFailure:
            // Preserve a known `.available` or `.missing` result across transient 5xx hiccups.
            if case .available = probes[domain] { return }
            if case .missing = probes[domain] { return }
            probes[domain] = probe
        default:
            probes[domain] = probe
        }
    }

    /// Clears `.unauthorized` probes after credentials are refreshed or the user signs in again.
    public func clearUnauthorized() {
        for (domain, probe) in probes where probe == .unauthorized {
            probes[domain] = .unprobed
        }
    }

    /// Clears all cached domain probes (e.g., when switching backend address).
    public func resetProbes() {
        probes.removeAll()
    }

    // MARK: - Routing queries

    /// Returns the atomic routing decision for `domain`.
    public func route(for domain: BackendDomain) -> BackendRouteDecision {
        Self.decide(
            domain: domain,
            probe: probes[domain] ?? .unprobed,
            hasBackendSession: hasBackendSession,
            hasLegacyAPIKey: hasLegacyAPIKey
        )
    }

    /// Convenience for P2 call sites: resolves a REST path or RPC method to its domain's route.
    public func route(forPath pathOrMethod: String) -> BackendRouteDecision? {
        guard let domain = Self.domain(for: pathOrMethod) else { return nil }
        return route(for: domain)
    }

    /// Returns a concrete transport (`.backend` or `.legacy`) for `domain`, or throws an explicit
    /// `Failure.backendUpgradeRequired` / `Failure.needsSignIn` error (never silent).
    public func requireTransport(for domain: BackendDomain) throws -> BackendTransport {
        switch route(for: domain) {
        case .backend:
            return .backend
        case .legacy:
            return .legacy
        case .missing:
            let detail: String? = if case .missing(let text)? = probes[domain] { text } else { nil }
            throw Failure.backendUpgradeRequired(domain: domain, detail: detail)
        case .needsSignIn:
            throw Failure.needsSignIn(domain: domain)
        }
    }

    /// Captures an immutable snapshot of all three layers.
    public func snapshot() -> BackendCapabilitiesSnapshot {
        BackendCapabilitiesSnapshot(
            serverVersion: serverVersion,
            socketState: socketState,
            declaredClientCapabilities: declaredClientCapabilities,
            hasBackendSession: hasBackendSession,
            hasLegacyAPIKey: hasLegacyAPIKey,
            probes: probes
        )
    }
}
