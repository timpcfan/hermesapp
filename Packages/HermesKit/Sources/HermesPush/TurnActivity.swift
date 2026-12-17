import Foundation

/// A long turn on the Lock Screen and in the Dynamic Island (`docs/notifications.md` §4).
///
/// Protocol v2 adds optional routing, progress-summary and multi-task fields inside the sealed
/// payload while keeping every v1 key. Signed basic progress is presentation only.
public struct TurnActivityState: Codable, Sendable, Hashable {
    public enum Phase: String, Codable, Sendable {
        case working, needsYou, done
    }

    public enum RequestKind: String, Codable, Sendable, Hashable {
        case approval, question, password
    }

    public struct Progress: Codable, Sendable, Hashable {
        public var done: Int
        public var total: Int

        public init(done: Int, total: Int) {
            self.done = done
            self.total = total
        }
    }

    /// Compact summary of another active task running on the same gateway (at most 2 carried).
    public struct OtherTask: Codable, Sendable, Hashable {
        public var sessionID: String
        public var profile: String?
        public var bot: String?
        public var title: String
        public var shortAction: String
        public var needsYou: Bool?

        public init(
            sessionID: String, profile: String? = nil, bot: String? = nil,
            title: String, shortAction: String, needsYou: Bool? = nil
        ) {
            self.sessionID = sessionID
            self.profile = profile
            self.bot = bot
            self.title = title
            self.shortAction = shortAction
            self.needsYou = needsYou
        }

        enum CodingKeys: String, CodingKey {
            case profile, bot, title
            case sessionID = "session_id"
            case shortAction = "short_action"
            case needsYou = "needs_you"
        }
    }

    public var phase: Phase
    /// Presentation only. Never decoded from a push or serialized into a local update.
    public var canRefreshProgress = false
    public internal(set) var basicKind: ActivityProgressKind?
    /// The latest step ("Searching the web", "Running a command").
    public var step: String?
    public var startedAt: Date?
    public var title: String?
    public var progress: Progress?
    /// Needs you: the command waiting for an OK, or the question.
    public var command: String?
    public var question: String?
    public var requestID: String?
    public var expiresAt: Date?
    /// Done: the result line, and whether it succeeded.
    public var result: String?
    public var ok: Bool?
    public var endedAt: Date?
    public var gateway: String?
    /// How the app answers the approval it's waiting on.
    public var answer: PushNotice.Answer?

    // MARK: Protocol v2 optional fields (inside sealed only)

    /// State schema version (`2` for multi-task aware states; `nil` for legacy v1).
    public var version: Int?
    /// The session currently displayed on the card (prevents fixed-attributes mismatch).
    public var sessionID: String?
    /// The profile of the currently displayed session (`nil` or empty for home/default).
    public var profile: String?
    /// The displayed Bot's name, if any.
    public var bot: String?
    /// The displayed Bot's face (populated in local updates; remote pushes resolve via PushShared).
    public var face: FaceLook?
    /// The user's underlying focused session on this gateway.
    public var focusSessionID: String?
    /// The user's underlying focused profile on this gateway.
    public var focusProfile: String?
    /// True when an urgent request from another session temporarily took over the card.
    public var isOverride: Bool?
    /// Distinguishes approval vs question vs password even when details are hidden.
    public var requestKind: RequestKind?
    /// True when flagged (`smart_denied`), payment fill, or otherwise open-in-app only.
    public var openOnly: Bool?
    /// True when Hermes's safety check flagged the command.
    public var smartDenied: Bool?
    /// Approval surface (e.g. `vault-payment`).
    public var surface: String?
    /// False when the gateway cannot accept a background answer for this request.
    public var answerable: Bool?
    /// True when session/profile routing could not be confirmed; suppresses quick approval.
    public var routeUncertain: Bool?
    /// Compact 1-word action label for the compact Dynamic Island trailing side.
    public var shortAction: String?
    /// Sanitized summary of the most recent verified completed step; nil when none exists.
    public var lastStep: String?
    /// Timestamp when `lastStep` completed (drives system relative time display).
    public var lastStepAt: Date?
    /// Count of other active tasks running on the same gateway besides the displayed one.
    public var otherCount: Int?
    /// Up to 2 compact summaries of other active tasks on the same gateway.
    public var others: [OtherTask]?
    /// Total count of open waiting requests across this gateway.
    public var pendingCount: Int?
    /// Monotonic revision per gateway/device to reject stale out-of-order states.
    public var revision: Int?
    /// Timestamp when this state snapshot was generated.
    public var updatedAt: Date?

    public init(
        phase: Phase, step: String? = nil, startedAt: Date? = nil, title: String? = nil, progress: Progress? = nil,
        command: String? = nil, question: String? = nil, requestID: String? = nil, expiresAt: Date? = nil,
        result: String? = nil, ok: Bool? = nil, endedAt: Date? = nil, gateway: String? = nil,
        answer: PushNotice.Answer? = nil,
        version: Int? = nil, sessionID: String? = nil, profile: String? = nil, bot: String? = nil,
        face: FaceLook? = nil, focusSessionID: String? = nil, focusProfile: String? = nil,
        isOverride: Bool? = nil, requestKind: RequestKind? = nil, openOnly: Bool? = nil,
        smartDenied: Bool? = nil, surface: String? = nil, answerable: Bool? = nil, routeUncertain: Bool? = nil,
        shortAction: String? = nil, lastStep: String? = nil, lastStepAt: Date? = nil,
        otherCount: Int? = nil, others: [OtherTask]? = nil, pendingCount: Int? = nil,
        revision: Int? = nil, updatedAt: Date? = nil
    ) {
        self.phase = phase
        self.step = step
        self.startedAt = startedAt
        self.title = title
        self.progress = progress
        self.command = VisibleText.of(command)
        self.question = VisibleText.of(question)
        self.requestID = requestID
        self.expiresAt = expiresAt
        self.result = result
        self.ok = ok
        self.endedAt = endedAt
        self.gateway = gateway
        self.answer = answer
        self.version = version
        self.sessionID = sessionID
        self.profile = profile
        self.bot = bot
        self.face = face
        self.focusSessionID = focusSessionID
        self.focusProfile = focusProfile
        self.isOverride = isOverride
        self.requestKind = requestKind
        self.openOnly = openOnly
        self.smartDenied = smartDenied
        self.surface = surface
        self.answerable = answerable
        self.routeUncertain = routeUncertain
        self.shortAction = shortAction
        self.lastStep = lastStep
        self.lastStepAt = lastStepAt
        self.otherCount = otherCount
        self.others = others
        self.pendingCount = pendingCount
        self.revision = revision
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case phase, step, title, progress, command, question, result, ok, gateway, answer
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case requestID = "request_id"
        case expiresAt = "expires_at"
        case version = "v"
        case sessionID = "session_id"
        case profile, bot, face
        case focusSessionID = "focus_session_id"
        case focusProfile = "focus_profile"
        case isOverride = "is_override"
        case requestKind = "request_kind"
        case openOnly = "open_only"
        case smartDenied = "smart_denied"
        case surface, answerable
        case routeUncertain = "route_uncertain"
        case shortAction = "short_action"
        case lastStep = "last_step"
        case lastStepAt = "last_step_at"
        case otherCount = "other_count"
        case others
        case pendingCount = "pending_count"
        case revision
        case updatedAt = "updated_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func date(_ key: CodingKeys) throws -> Date? {
            try c.decodeIfPresent(Double.self, forKey: key).map { Date(timeIntervalSince1970: $0) }
        }
        phase = (try? c.decodeIfPresent(Phase.self, forKey: .phase)) ?? .working
        step = try c.decodeIfPresent(String.self, forKey: .step)
        startedAt = try date(.startedAt)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        progress = try? c.decodeIfPresent(Progress.self, forKey: .progress)
        command = VisibleText.of(try c.decodeIfPresent(String.self, forKey: .command))
        question = VisibleText.of(try c.decodeIfPresent(String.self, forKey: .question))
        requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        expiresAt = try date(.expiresAt)
        result = try c.decodeIfPresent(String.self, forKey: .result)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok)
        endedAt = try date(.endedAt)
        gateway = try c.decodeIfPresent(String.self, forKey: .gateway)
        answer = try? c.decodeIfPresent(PushNotice.Answer.self, forKey: .answer)
        version = try? c.decodeIfPresent(Int.self, forKey: .version)
        sessionID = try? c.decodeIfPresent(String.self, forKey: .sessionID)
        profile = try? c.decodeIfPresent(String.self, forKey: .profile)
        bot = try? c.decodeIfPresent(String.self, forKey: .bot)
        face = try? c.decodeIfPresent(FaceLook.self, forKey: .face)
        focusSessionID = try? c.decodeIfPresent(String.self, forKey: .focusSessionID)
        focusProfile = try? c.decodeIfPresent(String.self, forKey: .focusProfile)
        isOverride = try? c.decodeIfPresent(Bool.self, forKey: .isOverride)
        requestKind = try? c.decodeIfPresent(RequestKind.self, forKey: .requestKind)
        openOnly = try? c.decodeIfPresent(Bool.self, forKey: .openOnly)
        smartDenied = try? c.decodeIfPresent(Bool.self, forKey: .smartDenied)
        surface = try? c.decodeIfPresent(String.self, forKey: .surface)
        answerable = try? c.decodeIfPresent(Bool.self, forKey: .answerable)
        routeUncertain = try? c.decodeIfPresent(Bool.self, forKey: .routeUncertain)
        shortAction = try? c.decodeIfPresent(String.self, forKey: .shortAction)
        lastStep = try? c.decodeIfPresent(String.self, forKey: .lastStep)
        lastStepAt = try? date(.lastStepAt)
        otherCount = try? c.decodeIfPresent(Int.self, forKey: .otherCount)
        others = try? c.decodeIfPresent([OtherTask].self, forKey: .others)
        pendingCount = try? c.decodeIfPresent(Int.self, forKey: .pendingCount)
        revision = try? c.decodeIfPresent(Int.self, forKey: .revision)
        updatedAt = try? date(.updatedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(phase, forKey: .phase)
        try c.encodeIfPresent(step, forKey: .step)
        try c.encodeIfPresent(startedAt?.timeIntervalSince1970, forKey: .startedAt)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(command, forKey: .command)
        try c.encodeIfPresent(question, forKey: .question)
        try c.encodeIfPresent(requestID, forKey: .requestID)
        try c.encodeIfPresent(expiresAt?.timeIntervalSince1970, forKey: .expiresAt)
        try c.encodeIfPresent(result, forKey: .result)
        try c.encodeIfPresent(ok, forKey: .ok)
        try c.encodeIfPresent(endedAt?.timeIntervalSince1970, forKey: .endedAt)
        try c.encodeIfPresent(gateway, forKey: .gateway)
        try c.encodeIfPresent(answer, forKey: .answer)
        try c.encodeIfPresent(version, forKey: .version)
        try c.encodeIfPresent(sessionID, forKey: .sessionID)
        try c.encodeIfPresent(profile, forKey: .profile)
        try c.encodeIfPresent(bot, forKey: .bot)
        try c.encodeIfPresent(face, forKey: .face)
        try c.encodeIfPresent(focusSessionID, forKey: .focusSessionID)
        try c.encodeIfPresent(focusProfile, forKey: .focusProfile)
        try c.encodeIfPresent(isOverride, forKey: .isOverride)
        try c.encodeIfPresent(requestKind, forKey: .requestKind)
        try c.encodeIfPresent(openOnly, forKey: .openOnly)
        try c.encodeIfPresent(smartDenied, forKey: .smartDenied)
        try c.encodeIfPresent(surface, forKey: .surface)
        try c.encodeIfPresent(answerable, forKey: .answerable)
        try c.encodeIfPresent(routeUncertain, forKey: .routeUncertain)
        try c.encodeIfPresent(shortAction, forKey: .shortAction)
        try c.encodeIfPresent(lastStep, forKey: .lastStep)
        try c.encodeIfPresent(lastStepAt?.timeIntervalSince1970, forKey: .lastStepAt)
        try c.encodeIfPresent(otherCount, forKey: .otherCount)
        try c.encodeIfPresent(others, forKey: .others)
        try c.encodeIfPresent(pendingCount, forKey: .pendingCount)
        try c.encodeIfPresent(revision, forKey: .revision)
        try c.encodeIfPresent(updatedAt?.timeIntervalSince1970, forKey: .updatedAt)
    }

    // MARK: Routing & Approval Policy

    /// The session this state actually represents. Protocol v2 states carry their own explicit
    /// `session_id` and never borrow `attributes.sessionID` when missing; legacy v1 states
    /// (`version == nil` or `< 2`) legitimately fall back to the activity's pinned session.
    public func resolvedSessionID(fallback: String) -> String? {
        if routeUncertain == true { return nil }
        if let sessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sessionID.isEmpty {
            return sessionID
        }
        if (version ?? 1) >= 2 || isOverride == true { return nil }
        let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The profile for the displayed session, normalized (nil for empty / "default").
    public var normalizedProfile: String? {
        Self.normalizeProfile(profile)
    }

    public static func normalizeProfile(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.lowercased() != "default" else { return nil }
        return trimmed
    }

    /// Effective waiting request kind, falling back cleanly for v1 plugin states.
    public var effectiveRequestKind: RequestKind? {
        if let requestKind { return requestKind }
        guard phase == .needsYou else { return nil }
        if command != nil { return .approval }
        if question != nil { return .question }
        return nil
    }

    /// Number of other active tasks running on the same gateway.
    public var effectiveOtherCount: Int {
        max(otherCount ?? 0, others?.count ?? 0)
    }

    /// Whether a real plan exists (never show a progress ring without one).
    public static func usefulTitle(_ raw: String?) -> String? {
        guard let text = sanitizedSummary(raw, maxBytes: 120),
              !["new chat", "chat", "untitled", "new conversation", "新聊天", "新对话", "新会话", "未命名"].contains(text.lowercased()) else { return nil }
        return text
    }

    public var hasPlan: Bool {
        guard let progress else { return false }
        return progress.total > 0 && progress.done >= 0
    }

    /// Whether the waiting request's deadline has passed.
    public func isApprovalExpired(at now: Date = .now) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }

    /// Whether quick Deny / Allow Once buttons may be shown on the Lock Screen or Dynamic Island.
    /// Fails closed whenever details are hidden, the state is stale/expired, routing is uncertain
    /// or lacks an explicit valid answer route, the command is truncated/multiline/over-limit, or
    /// risk/payment rules forbid quick approval.
    public func canQuickApprove(
        fallbackSessionID: String,
        hidesDetails: Bool,
        isStale: Bool,
        at now: Date = .now
    ) -> Bool {
        guard phase == .needsYou, !hidesDetails, !isStale else { return false }
        guard effectiveRequestKind == .approval else { return false }
        guard let reqID = requestID?.trimmingCharacters(in: .whitespacesAndNewlines), !reqID.isEmpty else { return false }
        guard let resolvedSession = resolvedSessionID(fallback: fallbackSessionID) else { return false }
        guard let route = answer, route.isValidActivityRoute(expectedSessionID: resolvedSession) else { return false }
        guard openOnly != true, smartDenied != true, surface != PaymentFill.surface, answerable != false else { return false }
        guard !isApprovalExpired(at: now) else { return false }
        guard let cmd = command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty else { return false }
        guard !cmd.hasSuffix("…") else { return false }
        guard VisibleText.fitsAtAGlance(cmd, limit: 50) else { return false }
        guard !PaymentFill.isPaymentFill(cmd) else { return false }
        return true
    }

    /// Produces a short, sanitized single-line summary for `step` / `lastStep` / `shortAction`
    /// that strips common secrets, tokens, URLs with credentials, and filesystem paths.
    public static func sanitizedSummary(_ raw: String?, maxBytes: Int = 64) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let patterns: [(String, String)] = [
            (#"(?i)\b(bearer\s+|token=|api[_-]?key=|password=|secret=)\S+"#, "$1[redacted]"),
            (#"\b(sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{10,}|xox[baprs]-[A-Za-z0-9-]{8,}|AKIA[0-9A-Z]{12,})\b"#, "[redacted]"),
            (#"https?://[^\s/@]+:[^\s/@]+@[^\s]+"#, "[redacted]"),
            (#"(?:^|(?<=\s))(?:~?/(?:[^\s/]+/)+[^\s]*|[A-Za-z]:\\(?:[^\s\\]+\\)+[^\s]*)"#, "[path]"),
        ]
        for (pattern, replacement) in patterns {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return clipUTF8(text, maxBytes: maxBytes)
    }

    /// Clips `text` to at most `maxBytes` UTF-8 bytes without splitting a scalar, adding "…" if cut.
    public static func clipUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        let ellipsis = "…"
        let budget = max(0, maxBytes - ellipsis.utf8.count)
        var out = ""
        var used = 0
        for ch in text {
            let size = String(ch).utf8.count
            if used + size > budget { break }
            out.append(ch)
            used += size
        }
        return out.trimmingCharacters(in: .whitespaces) + ellipsis
    }
}

/// A failure describes the validation stage only. Never attach payload text, IDs or key data.
public enum TurnActivityVerification {
    public enum Failure: Error, Equatable, Sendable {
        case missingToken, tokenUnavailable, tokenMismatch, empty, keyUnavailable, decryption, decoding
    }

    public static func open(local: TurnActivityState?, token: String?, expected: String?,
                            sealed: PushEnvelope?, keys: [PushDeviceKey]) -> Result<TurnActivityState, Failure> {
        if let local, let token, !token.isEmpty, token == expected { return .success(local) }
        if let sealed {
            guard !keys.isEmpty else { return .failure(.keyUnavailable) }
            for key in keys {
                guard let data = try? key.open(sealed) else { continue }
                do { return .success(try JSONDecoder().decode(TurnActivityState.self, from: data)) }
                catch { return .failure(.decoding) }
            }
            return .failure(.decryption)
        }
        guard local != nil else { return .failure(.empty) }
        guard let token, !token.isEmpty else { return .failure(.missingToken) }
        guard let expected, !expected.isEmpty else { return .failure(.tokenUnavailable) }
        return .failure(.tokenMismatch)
    }
}

/// One activity per gateway. The wire format is also testable without ActivityKit.
public struct TurnActivityAttributes: Codable, Sendable {
    /// Remote updates are sealed, with optional signed display hints. App updates carry
    /// `local` and this installation's token, so a push through the relay can't pass for one.
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: TurnActivityState.Phase
        public var sealed: PushEnvelope?
        public var local: TurnActivityState?
        /// With `local`: `PushShared.activityToken`, which never leaves this device.
        public var token: String?
        let basic: ActivityBasicProgress?

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            phase = try c.decode(TurnActivityState.Phase.self, forKey: .phase)
            sealed = try c.decodeIfPresent(PushEnvelope.self, forKey: .sealed)
            local = try c.decodeIfPresent(TurnActivityState.self, forKey: .local)
            token = try c.decodeIfPresent(String.self, forKey: .token)
            // Even null local/token keys make a mixed update ineligible. A malformed
            // optional hint must never prevent opening a valid sealed state.
            if sealed != nil, c.contains(.basic), decoder.hasActivityFields(["phase", "sealed", "basic"]) {
                basic = try? c.decode(ActivityBasicProgress.self, forKey: .basic)
            } else {
                basic = nil
            }
        }

        public init(phase: TurnActivityState.Phase, sealed: PushEnvelope? = nil, local: TurnActivityState? = nil, token: String? = nil) {
            self.phase = phase
            self.sealed = sealed
            self.local = local
            self.token = token
            basic = nil
        }

        public init(_ state: TurnActivityState, token: String?) {
            self.init(phase: state.phase, local: state, token: token)
        }

        /// The readable state when verified: either the app's own (`local` with this installation's
        /// token) or decrypted with one of the gateway's device keys. Returns `nil` if unverified.
        public func verifiedState(keys: [PushDeviceKey], token expected: String?) -> TurnActivityState? {
            try? TurnActivityVerification.open(local: local, token: token, expected: expected,
                                               sealed: sealed, keys: keys).get()
        }

        /// The readable state: the app's own (`local` with this installation's token), or opened
        /// with the first of the gateway's keys that opens it (`PushShared.keys(for:)`).
        public func state(keys: [PushDeviceKey], token expected: String?) -> TurnActivityState {
            verifiedState(keys: keys, token: expected) ?? TurnActivityState(phase: phase)
        }
    }

    /// The app's id for the gateway.
    public var gatewayID: UUID
    public var gatewayName: String
    /// The chat's stored session id.
    public var sessionID: String
    public var chatTitle: String
    /// Absent on cards created before display verification was added.
    public var displayNonce: UUID?
    /// The Bot, in a Bot Chat.
    public var bot: String?
    /// The Bot's face, for the Island and the Lock Screen (`docs/bot-faces.md` §5.6).
    public var face: FaceLook?

    public init(gatewayID: UUID, gatewayName: String, sessionID: String, chatTitle: String, bot: String? = nil, face: FaceLook? = nil) {
        self.gatewayID = gatewayID
        self.gatewayName = gatewayName
        self.sessionID = sessionID
        self.chatTitle = chatTitle
        self.bot = bot
        self.face = face
    }
}

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

extension TurnActivityAttributes: ActivityAttributes {}
#endif
