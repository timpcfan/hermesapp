import Foundation

public extension PushNotice.Answer {
    /// True only for an explicit, well-formed background approval route:
    /// - `via == "run"` with a non-empty `run_id`, OR
    /// - `via == "socket"` with a non-empty `session_id` matching `expectedSessionID`.
    /// Never guesses or tolerates missing/mismatched routes.
    func isValidActivityRoute(expectedSessionID: String) -> Bool {
        let expected = expectedSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else { return false }
        switch via {
        case "run":
            guard let runID = runID?.trimmingCharacters(in: .whitespacesAndNewlines), !runID.isEmpty else {
                return false
            }
            return true
        case "socket":
            guard let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
                return false
            }
            return sid == expected
        default:
            return false
        }
    }
}

/// Parameters carried by `AnswerFromActivityIntent` when the person taps Deny / Allow Once.
public struct TurnActivityIntentRequest: Equatable, Sendable {
    public var gatewayID: UUID
    public var activityID: String?
    public var sessionID: String
    public var profile: String?
    public var requestID: String
    public var allow: Bool

    public init(
        gatewayID: UUID,
        activityID: String?,
        sessionID: String,
        profile: String? = nil,
        requestID: String,
        allow: Bool
    ) {
        self.gatewayID = gatewayID
        self.activityID = activityID
        self.sessionID = sessionID
        self.profile = profile
        self.requestID = requestID
        self.allow = allow
    }
}

/// Snapshot of the single currently active Live Activity for a gateway, built after authenticating
/// its content state (`verifiedState == nil` when decryption or local-token check failed).
public struct TurnActivityActiveSnapshot: Equatable, Sendable {
    public var id: String
    public var gatewayID: UUID
    public var fallbackSessionID: String
    public var isActive: Bool
    public var isStale: Bool
    public var verifiedState: TurnActivityState?

    public init(
        id: String,
        gatewayID: UUID,
        fallbackSessionID: String,
        isActive: Bool,
        isStale: Bool,
        verifiedState: TurnActivityState?
    ) {
        self.id = id
        self.gatewayID = gatewayID
        self.fallbackSessionID = fallbackSessionID
        self.isActive = isActive
        self.isStale = isStale
        self.verifiedState = verifiedState
    }
}

public enum TurnActivityAnswerRefusal: Error, Equatable, Sendable {
    /// Controller or active activity context is unavailable.
    case unavailable
    /// Card is inactive/stale, from an older activity, request was replaced/expired, or ownership mismatched.
    case expired
    /// Unverified/undecryptable payload, hidden details, long/truncated/flagged/payment command, or invalid route.
    case answerInApp
}

/// Authoritative, verified answer parameters produced only when every security and routing check passed.
public struct TurnActivityVerifiedAnswer: Equatable, Sendable {
    public var gatewayID: UUID
    public var activityID: String
    public var key: TurnActivityTaskKey
    public var requestID: String
    public var route: PushNotice.Answer
    public var allow: Bool

    public init(
        gatewayID: UUID,
        activityID: String,
        key: TurnActivityTaskKey,
        requestID: String,
        route: PushNotice.Answer,
        allow: Bool
    ) {
        self.gatewayID = gatewayID
        self.activityID = activityID
        self.key = key
        self.requestID = requestID
        self.route = route
        self.allow = allow
    }
}

public enum TurnActivityAnswerError: Error, Equatable, Sendable {
    case verification(TurnActivityAnswerRefusal)
    case gatewayExpired
    case gatewayStoppedWaiting
    case gatewayAnswerInApp
    case gatewayRefused(String)
    case transportFailed
}

public enum TurnActivityAnswerOutcome: Equatable, Sendable {
    case answered(TurnActivityVerifiedAnswer)
    case refused(TurnActivityAnswerError)
}

/// Fail-closed verifier for Live Activity Allow / Deny intents (`docs/notifications.md` §4).
///
/// Both Allow AND Deny require complete, trustworthy evidence from the currently active Live Activity:
/// active card identity, authenticated decryption, freshness and display policy, exact
/// `(gateway, profile, session, request, approval)` ownership, complete command visibility, and an
/// explicit valid `run` or `socket` route. Any uncertainty refuses without mutating or resolving state.
public enum TurnActivityIntentVerifier {
    public static func verify(
        request: TurnActivityIntentRequest,
        activeActivity: TurnActivityActiveSnapshot?,
        coordinator: TurnActivityGatewayState?,
        showDetails: PushPreferences.ShowDetails,
        now: Date = .now
    ) -> Result<TurnActivityVerifiedAnswer, TurnActivityAnswerRefusal> {
        let sessionID = request.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestID = request.requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        let intentActivityID = request.activityID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sessionID.isEmpty, !requestID.isEmpty, !intentActivityID.isEmpty else {
            return .failure(.unavailable)
        }

        // 1. Must have a currently active Live Activity for this exact gateway and activity id.
        guard let active = activeActivity,
              active.isActive,
              active.gatewayID == request.gatewayID,
              active.id == intentActivityID else {
            return .failure(.expired)
        }

        // 2. Reject stale cards before trusting any displayed approval.
        guard !active.isStale else {
            return .failure(.expired)
        }

        // 3. Require authenticated decryption / local-token verification (never trust unverified fallback).
        guard let state = active.verifiedState else {
            return .failure(.answerInApp)
        }

        // 4. Display policy: if details are hidden, neither Allow nor Deny may proceed.
        guard showDetails != .never else {
            return .failure(.answerInApp)
        }

        // 5. Phase, approval kind, and exact request ownership (blocks replaced requests).
        guard state.phase == .needsYou else {
            return .failure(.expired)
        }
        guard state.effectiveRequestKind == .approval else {
            return .failure(.answerInApp)
        }
        guard state.requestID == requestID else {
            return .failure(.expired)
        }

        // 6. Session & profile ownership (v2 missing session_id fails closed via resolvedSessionID).
        guard let resolvedSession = state.resolvedSessionID(fallback: active.fallbackSessionID),
              resolvedSession == sessionID else {
            return .failure(.expired)
        }
        let requestedProfile = TurnActivityState.normalizeProfile(request.profile)
        guard state.normalizedProfile == requestedProfile else {
            return .failure(.expired)
        }

        // 7. Expiry check.
        guard !state.isApprovalExpired(at: now) else {
            return .failure(.expired)
        }

        // 8. Command completeness, length/truncation, risk & payment rules (for BOTH Allow and Deny).
        guard state.canQuickApprove(
            fallbackSessionID: active.fallbackSessionID,
            hidesDetails: false,
            isStale: false,
            at: now
        ) else {
            return .failure(.answerInApp)
        }

        // 9. Explicit validated route (distinguish valid `run` vs `socket`; never guess socket).
        let key = TurnActivityTaskKey(profile: requestedProfile, sessionID: sessionID)
        let pending = coordinator?.pendingRequest(id: requestID, for: key, at: now)
        if let coordinator, coordinator.isRequestResolved(id: requestID, for: key, at: now) {
            return .failure(.expired)
        }
        if let pending {
            guard pending.kind == .approval,
                  !pending.openOnly,
                  !pending.smartDenied,
                  pending.surface != PaymentFill.surface,
                  pending.answerable,
                  !PaymentFill.isPaymentFill(pending.command) else {
                return .failure(.answerInApp)
            }
            if let cmd = pending.command?.trimmingCharacters(in: .whitespacesAndNewlines),
               cmd.isEmpty || cmd.hasSuffix("…") || !VisibleText.fitsAtAGlance(cmd, limit: 50) {
                return .failure(.answerInApp)
            }
            if let stateRoute = state.answer, let pendingRoute = pending.answer, stateRoute != pendingRoute {
                return .failure(.answerInApp)
            }
        }

        guard let route = state.answer, route.isValidActivityRoute(expectedSessionID: sessionID) else {
            return .failure(.answerInApp)
        }

        return .success(TurnActivityVerifiedAnswer(
            gatewayID: request.gatewayID,
            activityID: active.id,
            key: key,
            requestID: requestID,
            route: route,
            allow: request.allow
        ))
    }
}

/// Runs the end-to-end Live Activity intent answer lifecycle:
/// verify -> optional gateway pre-check (Allow) -> gateway approve -> scoped resolution.
///
/// Crucially, verification refusals NEVER trigger network calls and NEVER resolve or clear any
/// request; only a gateway-confirmed success or gateway-confirmed `.gatewayExpired`/`.gatewayStoppedWaiting`
/// clears the verified `(gatewayID, key, requestID)`.
public enum TurnActivityAnswerExecutor {
    public static func execute(
        isolation: isolated (any Actor)? = #isolation,
        request: TurnActivityIntentRequest,
        verify: (TurnActivityIntentRequest) -> Result<TurnActivityVerifiedAnswer, TurnActivityAnswerRefusal>,
        checkApproval: (TurnActivityVerifiedAnswer) async throws -> Void,
        approve: (TurnActivityVerifiedAnswer) async throws -> Void,
        onResolved: (TurnActivityVerifiedAnswer) async -> Void,
        onFailure: (TurnActivityAnswerError) async -> Void
    ) async -> TurnActivityAnswerOutcome {
        let verified: TurnActivityVerifiedAnswer
        switch verify(request) {
        case .success(let ok):
            verified = ok
        case .failure(let refusal):
            let error = TurnActivityAnswerError.verification(refusal)
            await onFailure(error)
            return .refused(error)
        }

        do {
            if verified.allow {
                try await checkApproval(verified)
            }
            try await approve(verified)
            await onResolved(verified)
            return .answered(verified)
        } catch let error as TurnActivityAnswerError {
            if error == .gatewayExpired || error == .gatewayStoppedWaiting {
                await onResolved(verified)
            }
            await onFailure(error)
            return .refused(error)
        } catch {
            await onFailure(.transportFailed)
            return .refused(.transportFailed)
        }
    }
}

public extension TurnActivityState {
    /// Produces the clean working state after a cold-start background resolution settles one of
    /// `requestIDs` (before the app's in-memory gateway coordinator has been populated).
    ///
    /// Never leaves behind stale `answer`, `title`, `bot`, `face`, `progress`, `lastStep`, or
    /// duplicate `others` entries from an overriding task when restoring focus, never switches to
    /// an already-ended focus (`effectiveOtherCount == 0`), and never touches a different
    /// `(profile, sessionID)` when `key` is specified.
    func reconcilingColdStartResolution(
        requestIDs: Set<String>,
        for key: TurnActivityTaskKey? = nil,
        fallbackSessionID: String,
        now: Date = .now
    ) -> TurnActivityState? {
        guard phase == .needsYou,
              let reqID = requestID,
              requestIDs.contains(reqID) else {
            return nil
        }
        guard let currentSession = resolvedSessionID(fallback: fallbackSessionID) else {
            return nil
        }
        let currentProfile = normalizedProfile
        let currentKey = TurnActivityTaskKey(profile: currentProfile, sessionID: currentSession)
        if let key, currentKey != key {
            return nil
        }

        let remainingPending = max(0, (pendingCount ?? 1) - 1)
        let targetFocusSession = focusSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetFocusProfile = Self.normalizeProfile(focusProfile)
        let hasDifferentFocus = isOverride == true
            && targetFocusSession != nil
            && !targetFocusSession!.isEmpty
            && (targetFocusSession != currentSession || targetFocusProfile != currentProfile)

        if hasDifferentFocus, let focusSession = targetFocusSession, effectiveOtherCount > 0 {
            let existingOthers = others ?? []
            let matchedFocus = existingOthers.first {
                $0.sessionID == focusSession && Self.normalizeProfile($0.profile) == targetFocusProfile
            }
            var rebuiltOthers = existingOthers.filter {
                !($0.sessionID == focusSession && Self.normalizeProfile($0.profile) == targetFocusProfile)
            }
            if !rebuiltOthers.contains(where: { $0.sessionID == currentSession && Self.normalizeProfile($0.profile) == currentProfile }) {
                rebuiltOthers.insert(
                    OtherTask(
                        sessionID: currentSession,
                        profile: currentProfile,
                        bot: bot,
                        title: Self.clipUTF8(title ?? "Chat", maxBytes: 32),
                        shortAction: "Continuing",
                        needsYou: nil
                    ),
                    at: 0
                )
            }
            let cappedOthers = Array(rebuiltOthers.prefix(TurnActivityGatewayState.maxOtherSummaries))
            let nextOtherCount = max(effectiveOtherCount, cappedOthers.count)
            return TurnActivityState(
                phase: .working,
                step: "Continuing",
                startedAt: nil,
                title: matchedFocus?.title,
                progress: nil,
                command: nil,
                question: nil,
                requestID: nil,
                expiresAt: nil,
                result: nil,
                ok: nil,
                endedAt: nil,
                gateway: gateway,
                answer: nil,
                version: version ?? 2,
                sessionID: focusSession,
                profile: targetFocusProfile,
                bot: matchedFocus?.bot,
                face: nil,
                focusSessionID: focusSession,
                focusProfile: targetFocusProfile,
                isOverride: false,
                requestKind: nil,
                openOnly: nil,
                smartDenied: nil,
                surface: nil,
                answerable: nil,
                routeUncertain: false,
                shortAction: matchedFocus?.shortAction ?? "Working",
                lastStep: nil,
                lastStepAt: nil,
                otherCount: nextOtherCount,
                others: cappedOthers.isEmpty ? nil : cappedOthers,
                pendingCount: remainingPending,
                revision: revision.map { $0 + 1 },
                updatedAt: now
            )
        }

        // Either this task was already the focus, or the previous focus already ended
        // (`effectiveOtherCount == 0` -> promote this running task cleanly).
        var next = self
        next.phase = .working
        next.command = nil
        next.question = nil
        next.requestID = nil
        next.requestKind = nil
        next.expiresAt = nil
        next.openOnly = nil
        next.smartDenied = nil
        next.surface = nil
        next.answerable = nil
        next.answer = nil
        next.isOverride = false
        next.routeUncertain = false
        next.sessionID = currentSession
        next.profile = currentProfile
        next.focusSessionID = currentSession
        next.focusProfile = currentProfile
        next.step = "Continuing"
        next.shortAction = "Continuing"
        next.lastStep = "Approval handled"
        next.lastStepAt = now
        if hasDifferentFocus {
            next.otherCount = 0
            next.others = nil
        }
        next.pendingCount = remainingPending
        next.revision = revision.map { $0 + 1 }
        next.updatedAt = now
        return next
    }
}
