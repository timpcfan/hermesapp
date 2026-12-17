import Foundation
import Testing
@testable import HermesKit

@Suite("Backend capabilities domain gate")
struct BackendCapabilitiesTests {
    @Test func definesAllNineFeatureDomains() {
        #expect(Set(BackendDomain.allCases) == [
            .sessions, .turns, .models, .skills, .toolsets, .cron, .media, .voice, .widgets,
        ])
        #expect(BackendDomain.allCases.count == 9)
        #expect(BackendDomain.voice.supportsLegacyFallback == false)
        for domain in BackendDomain.allCases where domain != .voice {
            #expect(domain.supportsLegacyFallback == true)
        }
    }

    @Test(arguments: [
        // Signed in, pure backend (no legacy API key)
        (BackendDomain.skills, BackendDomainProbe.unprobed, true, false, BackendRouteDecision.backend),
        (BackendDomain.skills, BackendDomainProbe.available, true, false, BackendRouteDecision.backend),
        (BackendDomain.skills, BackendDomainProbe.transientFailure(status: 503), true, false, BackendRouteDecision.backend),
        (BackendDomain.skills, BackendDomainProbe.missing(detail: "No such API endpoint: /api/skills"), true, false, BackendRouteDecision.missing),
        (BackendDomain.skills, BackendDomainProbe.unauthorized, true, false, BackendRouteDecision.needsSignIn),

        // Signed in, dual-configured (has legacy API key)
        (BackendDomain.cron, BackendDomainProbe.unprobed, true, true, BackendRouteDecision.backend),
        (BackendDomain.cron, BackendDomainProbe.available, true, true, BackendRouteDecision.backend),
        (BackendDomain.cron, BackendDomainProbe.transientFailure(status: 500), true, true, BackendRouteDecision.backend),
        (BackendDomain.cron, BackendDomainProbe.missing(detail: "No such API endpoint: /api/cron/jobs"), true, true, BackendRouteDecision.legacy),
        // Critical invariant: 401 NEVER falls back to legacy even when legacy API key exists.
        (BackendDomain.cron, BackendDomainProbe.unauthorized, true, true, BackendRouteDecision.needsSignIn),
        (BackendDomain.sessions, BackendDomainProbe.unauthorized, true, true, BackendRouteDecision.needsSignIn),
        (BackendDomain.models, BackendDomainProbe.unauthorized, true, true, BackendRouteDecision.needsSignIn),

        // Voice is backend-only (api_server has no voice endpoints): missing stays missing even with legacy key.
        (BackendDomain.voice, BackendDomainProbe.unprobed, true, true, BackendRouteDecision.backend),
        (BackendDomain.voice, BackendDomainProbe.missing(detail: "No such API endpoint: /api/audio/speak"), true, true, BackendRouteDecision.missing),
        (BackendDomain.voice, BackendDomainProbe.unauthorized, true, true, BackendRouteDecision.needsSignIn),
        (BackendDomain.voice, BackendDomainProbe.unprobed, false, true, BackendRouteDecision.needsSignIn),

        // Unsigned backend: legacy-capable domains fall back to legacy only when legacy API key exists.
        (BackendDomain.models, BackendDomainProbe.unprobed, false, true, BackendRouteDecision.legacy),
        (BackendDomain.models, BackendDomainProbe.missing(detail: nil), false, true, BackendRouteDecision.legacy),
        (BackendDomain.models, BackendDomainProbe.unauthorized, false, true, BackendRouteDecision.needsSignIn),
        (BackendDomain.models, BackendDomainProbe.unprobed, false, false, BackendRouteDecision.needsSignIn),
        (BackendDomain.models, BackendDomainProbe.missing(detail: nil), false, false, BackendRouteDecision.needsSignIn),
    ])
    func pureDecisionMatrix(
        domain: BackendDomain,
        probe: BackendDomainProbe,
        hasBackendSession: Bool,
        hasLegacyAPIKey: Bool,
        expected: BackendRouteDecision
    ) {
        let decision = BackendCapabilities.decide(
            domain: domain,
            probe: probe,
            hasBackendSession: hasBackendSession,
            hasLegacyAPIKey: hasLegacyAPIKey
        )
        #expect(decision == expected)
    }

    @Test(arguments: [
        ("/api/sessions", BackendDomain.sessions),
        ("api/sessions/abc/messages?limit=50", BackendDomain.sessions),
        ("/api/profiles/sessions", BackendDomain.sessions),
        ("session.create", BackendDomain.sessions),
        ("session.branch_stored", BackendDomain.sessions),
        ("prompt.submit", BackendDomain.turns),
        ("image.attach_bytes", BackendDomain.turns),
        ("media.attach_bytes", BackendDomain.turns),
        ("pdf.attach", BackendDomain.turns),
        ("file.attach", BackendDomain.turns),
        ("session.interrupt", BackendDomain.turns),
        ("session.steer", BackendDomain.turns),
        ("/api/model/options?refresh=1", BackendDomain.models),
        ("model.save_key", BackendDomain.models),
        ("/api/skills", BackendDomain.skills),
        ("api/skills/toggle", BackendDomain.skills),
        ("/api/tools/toolsets", BackendDomain.toolsets),
        ("/api/tools/toolsets/browser", BackendDomain.toolsets),
        ("toolsets.list", BackendDomain.toolsets),
        ("/api/cron/jobs?profile=default", BackendDomain.cron),
        ("/api/cron/jobs/job_1/trigger", BackendDomain.cron),
        ("cron.manage", BackendDomain.cron),
        ("/api/files/stream?path=/tmp/a.wav", BackendDomain.media),
        ("/api/fs/download", BackendDomain.media),
        ("/api/media", BackendDomain.media),
        ("/api/chat/image-upload", BackendDomain.media),
        ("/api/audio/transcribe", BackendDomain.voice),
        ("/api/audio/voice-live/status", BackendDomain.voice),
        ("/api/widgets/state", BackendDomain.widgets),
        ("app-widgets", BackendDomain.widgets),
        ("/api/status", nil),
        ("/api/unknown/route", nil),
        ("", nil),
    ])
    func mapsPathsAndRPCMethodsToFeatureDomains(pathOrMethod: String, expected: BackendDomain?) {
        #expect(BackendCapabilities.domain(for: pathOrMethod) == expected)
    }

    @Test func pureBackendThrowsUpgradeErrorOnMissingRouteAndNeverSilent() async {
        let capabilities = BackendCapabilities(hasBackendSession: true, hasLegacyAPIKey: false)
        #expect(await capabilities.route(for: .skills) == .backend)

        let probe = await capabilities.recordFailure(
            BackendClient.Failure.http(404, "No such API endpoint: /api/skills"),
            for: .skills
        )
        #expect(probe == .missing(detail: "No such API endpoint: /api/skills"))
        #expect(await capabilities.route(for: .skills) == .missing)
        #expect(await capabilities.route(forPath: "/api/skills/toggle") == .missing)

        await #expect(throws: BackendCapabilities.Failure.backendUpgradeRequired(
            domain: .skills,
            detail: "No such API endpoint: /api/skills"
        )) {
            _ = try await capabilities.requireTransport(for: .skills)
        }
    }

    @Test func dualRecordFallsBackExplicitlyOnMissingButNotOn401Or5xx() async throws {
        let capabilities = BackendCapabilities(hasBackendSession: true, hasLegacyAPIKey: true)

        // 5xx transient error stays on backend (no split-brain fallback)
        await capabilities.recordFailure(BackendClient.Failure.http(503, "Gateway busy"), for: .toolsets)
        #expect(await capabilities.route(for: .toolsets) == .backend)
        #expect(try await capabilities.requireTransport(for: .toolsets) == .backend)

        // Resource-level 404 proves the route exists, so domain stays on backend
        let jobNotFound = await capabilities.recordFailure(BackendClient.Failure.http(404, "Job not found"), for: .cron)
        #expect(jobNotFound == .available)
        #expect(await capabilities.route(for: .cron) == .backend)

        // Unrouted 404 falls back the entire domain to legacy
        await capabilities.recordFailure(BackendClient.Failure.http(404, "No such API endpoint: /api/skills"), for: .skills)
        #expect(await capabilities.route(for: .skills) == .legacy)
        #expect(try await capabilities.requireTransport(for: .skills) == .legacy)

        // 401 never falls back to legacy even when legacy API key exists
        await capabilities.recordFailure(BackendClient.Failure.signInRequired, for: .models)
        #expect(await capabilities.route(for: .models) == .needsSignIn)
        await #expect(throws: BackendCapabilities.Failure.needsSignIn(domain: .models)) {
            _ = try await capabilities.requireTransport(for: .models)
        }

        // Clearing unauthorized after refresh/re-login restores backend routing
        await capabilities.clearUnauthorized()
        #expect(await capabilities.route(for: .models) == .backend)
        // Missing probe on skills remains cached
        #expect(await capabilities.route(for: .skills) == .legacy)
    }

    @Test func statusVersionAndSocketStateFollowThreeLayerSeparation() async {
        let capabilities = BackendCapabilities(hasBackendSession: true, hasLegacyAPIKey: false)

        // Old backend omitting `version` in /api/status is recorded as unknown (nil), never hard-blocked.
        let statusMissingVersion = BackendStatus(json: .object(["auth_required": .bool(true)]))
        await capabilities.updateStatus(statusMissingVersion)
        #expect(await capabilities.snapshot().serverVersion == nil)
        #expect(await capabilities.route(for: .cron) == .backend)

        let statusWithVersion = BackendStatus(json: .object(["version": .string("0.23.3"), "auth_required": .bool(true)]))
        await capabilities.updateStatus(statusWithVersion)
        #expect(await capabilities.snapshot().serverVersion == "0.23.3")

        // `gateway.ready` and `client.capabilities` track connection state / client declarations only.
        await capabilities.updateSocketState(connected: true, replayEpoch: "ep-1", hasHeartbeat: true)
        await capabilities.declareClientCapabilities(["server_requests"])
        let snap1 = await capabilities.snapshot()
        #expect(snap1.socketState == BackendSocketState(isConnected: true, replayEpoch: "ep-1", hasHeartbeat: true))
        #expect(snap1.declaredClientCapabilities == ["server_requests"])
        #expect(snap1.probe(for: .skills) == .unprobed)

        // A missing probe is invalidated when replay_epoch changes (backend restarted / upgraded).
        await capabilities.recordFailure(BackendClient.Failure.http(404, "No such API endpoint: /api/skills"), for: .skills)
        await capabilities.recordSuccess(for: .models)
        #expect(await capabilities.route(for: .skills) == .missing)

        await capabilities.updateSocketState(connected: true, replayEpoch: "ep-2", hasHeartbeat: true)
        let snap2 = await capabilities.snapshot()
        #expect(snap2.probe(for: .skills) == .unprobed)
        #expect(snap2.probe(for: .models) == .available)
        #expect(await capabilities.route(for: .skills) == .backend)
    }

    @Test func transientFailureDoesNotOverwriteKnownAvailableOrMissingProbe() async {
        let capabilities = BackendCapabilities(hasBackendSession: true, hasLegacyAPIKey: false)
        await capabilities.recordSuccess(for: .sessions)
        await capabilities.recordFailure(BackendClient.Failure.http(502, "Bad Gateway"), for: .sessions)
        #expect(await capabilities.snapshot().probe(for: .sessions) == .available)

        await capabilities.recordFailure(GatewayRPCError(code: -32601, message: "unknown method"), for: .widgets)
        #expect(await capabilities.snapshot().probe(for: .widgets) == .missing(detail: "unknown method"))
        await capabilities.recordFailure(BackendClient.Failure.http(503, nil), for: .widgets)
        #expect(await capabilities.snapshot().probe(for: .widgets) == .missing(detail: "unknown method"))
    }
}
