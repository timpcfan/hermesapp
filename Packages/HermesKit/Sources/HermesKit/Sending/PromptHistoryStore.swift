import Foundation

/// Identifies the connection and profile a prompt-history cache scope belongs to.
public struct PromptHistoryScope: Hashable, Sendable {
    /// Connection identity (workspace id + backend endpoint + sign-in + socket generation).
    public let connectionID: String
    /// Resolved profile name on that connection (never empty).
    public let profile: String

    public init(connectionID: String, profile: String) {
        self.connectionID = connectionID
        self.profile = profile
    }
}

/// JSON-RPC wire contract and error classification for `prompt.history.list` / `prompt.history.add`.
public enum PromptHistoryRPC {
    public struct AddResult: Equatable, Sendable {
        public let ok: Bool
        public let remembered: Bool

        public init(ok: Bool, remembered: Bool) {
            self.ok = ok
            self.remembered = remembered
        }
    }

    public enum FailureDisposition: Equatable, Sendable {
        /// Legacy gateway that does not implement `prompt.history.*` (`-32601`).
        case unsupportedByGateway
        /// Permission, owner, auth, or profile refusal: never borrow default connection or retry.
        case forbiddenOrUnavailable
        /// Transient transport error: silently fall back to current chat.
        case transient
    }

    public static func listParams(profile: String) -> [String: JSONValue] {
        ["profile": .string(profile)]
    }

    public static func addParams(profile: String, text: String) -> [String: JSONValue] {
        ["profile": .string(profile), "text": .string(text)]
    }

    public static func parseListResult(_ result: JSONValue) -> [String] {
        guard case .array(let raw)? = result["entries"] else { return [] }
        let strings = raw.compactMap(\.stringValue)
        return PromptHistoryFilter.sanitizeEntries(strings)
    }

    public static func parseAddResult(_ result: JSONValue) -> AddResult {
        let ok = result["ok"]?.boolValue == true
        let remembered = result["remembered"]?.boolValue == true
        return AddResult(ok: ok, remembered: remembered)
    }

    public static func classifyFailure(_ error: any Error) -> FailureDisposition {
        if let rpc = error as? GatewayRPCError {
            if rpc.isMethodNotFound { return .unsupportedByGateway }
            let reason = rpc.refusalReason?.lowercased() ?? ""
            if rpc.code == 4001,
               ["method_not_found", "unsupported_method", "unsupported_command", "not_implemented"].contains(reason) {
                return .unsupportedByGateway
            }
            if rpc.isProfileUnavailable || [401, 403, 4003, 4403].contains(rpc.code) {
                return .forbiddenOrUnavailable
            }
            if rpc.code == 4001 {
                if ["permission_denied", "forbidden", "not_owner", "owner_required", "unauthorized", "access_denied"].contains(reason) {
                    return .forbiddenOrUnavailable
                }
                let lower = rpc.message.lowercased()
                if lower.contains("permission") || lower.contains("owner") || lower.contains("forbidden") || lower.contains("unauthorized") {
                    return .forbiddenOrUnavailable
                }
            }
            return .transient
        }
        if let backend = error as? BackendClient.Failure {
            switch backend {
            case .signInRequired, .invalidCredentials:
                return .forbiddenOrUnavailable
            default:
                return .transient
            }
        }
        if let hermes = error as? HermesError {
            if case .server(let status, _, _) = hermes {
                if status == 401 || status == 403 { return .forbiddenOrUnavailable }
                if status == 404 || status == 405 || status == 501 { return .unsupportedByGateway }
            }
        }
        return .transient
    }
}

/// In-memory prompt history store isolated by connection identity and profile.
///
/// - Memory only (never persisted to disk or UserDefaults).
/// - On-demand `prompt.history.list` with 60s coalesced refresh, never per-keystroke.
/// - Clears cached entries on profile switch, connection switch, or disconnect, and rejects
///   stale/late responses.
/// - Silently suppresses legacy gateways and permission/owner refusals without borrowing a
///   default connection or profile.
/// - Records each accepted hand-typed prompt at most once (`submissionID` deduplication), bound
///   to the send-time route, and never echoes entries when `remembered == false`.
public actor PromptHistoryStore {
    public typealias Transport = @Sendable (_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue

    /// Outcome of recording a confirmed hand-typed prompt via `prompt.history.add`.
    public enum RecordOutcome: Equatable, Sendable {
        /// Server returned `ok == true && remembered == true`.
        case remembered
        /// Server explicitly returned `ok == false` or `remembered == false` (must not echo).
        case declined
        /// Skipped locally (unsafe/duplicate/suppressed) or failed transport/legacy/permission;
        /// caller falls back silently to current-chat history.
        case fallback
    }

    /// Coalesced refresh window for `prompt.history.list` on the same active scope.
    public static let refreshInterval: TimeInterval = 60

    private static let maxRecordedSubmissionIDs = 500

    private let clock: @Sendable () -> Date
    private var activeScope: PromptHistoryScope?
    private var epoch: UInt64 = 0
    private var activeEntries: [String] = []
    private var lastLoadedAt: Date?
    private var lastAttemptAt: Date?
    private var isLoading = false
    private var unsupportedConnections: Set<String> = []
    private var forbiddenScopes: Set<PromptHistoryScope> = []
    private var recordedSubmissionOrder: [String] = []
    private var recordedSubmissionSet: Set<String> = []

    public init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    /// Returns cached remote history entries only when `scope` matches the currently active scope.
    public func entries(for scope: PromptHistoryScope?) -> [String] {
        guard let scope, scope == activeScope else { return [] }
        return activeEntries
    }

    /// Switches the active `(connectionID, profile)` scope. Any change clears cached entries and
    /// increments the epoch so in-flight responses from the previous scope are rejected.
    public func activate(scope: PromptHistoryScope?) {
        guard scope != activeScope else { return }
        let oldConnection = activeScope?.connectionID
        activeScope = scope
        epoch &+= 1
        activeEntries = []
        lastLoadedAt = nil
        lastAttemptAt = nil
        isLoading = false
        if let oldConnection, oldConnection != scope?.connectionID {
            unsupportedConnections.remove(oldConnection)
            forbiddenScopes = forbiddenScopes.filter { $0.connectionID != oldConnection }
        }
    }

    /// Clears all in-memory history state (called on disconnect, workspace switch, or tearDown).
    public func clear() {
        activeScope = nil
        epoch &+= 1
        activeEntries = []
        lastLoadedAt = nil
        lastAttemptAt = nil
        isLoading = false
        unsupportedConnections.removeAll()
        forbiddenScopes.removeAll()
    }

    /// On-demand load with 60s coalesced refresh. Returns updated entries if applied to the active
    /// scope, or `nil` if skipped, suppressed, failed, or rejected as stale.
    @discardableResult
    public func loadIfNeeded(scope: PromptHistoryScope, transport: Transport) async -> [String]? {
        activate(scope: scope)
        guard !unsupportedConnections.contains(scope.connectionID),
              !forbiddenScopes.contains(scope),
              !isLoading else {
            return nil
        }
        let now = clock()
        if let lastLoadedAt, now.timeIntervalSince(lastLoadedAt) < Self.refreshInterval {
            return nil
        }
        if let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < Self.refreshInterval {
            return nil
        }

        let requestEpoch = epoch
        isLoading = true
        lastAttemptAt = now

        let outcome: Result<JSONValue, any Error>
        do {
            let value = try await transport("prompt.history.list", PromptHistoryRPC.listParams(profile: scope.profile))
            outcome = .success(value)
        } catch {
            outcome = .failure(error)
        }

        // Reject stale/late responses after a profile switch, connection change, or disconnect.
        guard activeScope == scope, epoch == requestEpoch else {
            return nil
        }
        isLoading = false

        switch outcome {
        case .success(let value):
            let sanitized = PromptHistoryRPC.parseListResult(value)
            activeEntries = sanitized
            lastLoadedAt = clock()
            return sanitized
        case .failure(let error):
            switch PromptHistoryRPC.classifyFailure(error) {
            case .unsupportedByGateway:
                unsupportedConnections.insert(scope.connectionID)
            case .forbiddenOrUnavailable:
                forbiddenScopes.insert(scope)
            case .transient:
                break
            }
            return nil
        }
    }

    /// Asynchronously records a confirmed hand-typed plain-text prompt once (`submissionID`
    /// deduplicated), bound to its send-time `route`. Never echoes into local memory when
    /// `remembered == false`.
    @discardableResult
    public func recordAcceptedSend(
        text: String,
        route: PromptHistoryScope,
        submissionID: String,
        transport: Transport
    ) async -> RecordOutcome {
        guard PromptHistoryFilter.isSafePlainUserPrompt(text) else { return .fallback }
        guard !unsupportedConnections.contains(route.connectionID),
              !forbiddenScopes.contains(route) else {
            return .fallback
        }
        guard reserveSubmission(submissionID) else { return .fallback }

        let sendEpoch = epoch
        do {
            let result = try await transport("prompt.history.add", PromptHistoryRPC.addParams(profile: route.profile, text: text))
            let parsed = PromptHistoryRPC.parseAddResult(result)
            guard parsed.ok, parsed.remembered else {
                // `remembered == false` must not echo into the in-memory cache.
                return .declined
            }
            // Only echo into the active in-memory cache if we are still on the exact same scope
            // and epoch; never leak into another profile or post-disconnect state.
            if activeScope == route, epoch == sendEpoch {
                activeEntries.removeAll { $0 == text }
                activeEntries.insert(text, at: 0)
                if activeEntries.count > PromptHistoryFilter.maxEntries {
                    activeEntries.removeLast(activeEntries.count - PromptHistoryFilter.maxEntries)
                }
            }
            return .remembered
        } catch {
            if activeScope?.connectionID == route.connectionID {
                switch PromptHistoryRPC.classifyFailure(error) {
                case .unsupportedByGateway:
                    unsupportedConnections.insert(route.connectionID)
                case .forbiddenOrUnavailable:
                    forbiddenScopes.insert(route)
                case .transient:
                    break
                }
            }
            return .fallback
        }
    }

    private func reserveSubmission(_ id: String) -> Bool {
        guard !id.isEmpty, recordedSubmissionSet.insert(id).inserted else { return false }
        recordedSubmissionOrder.append(id)
        if recordedSubmissionOrder.count > Self.maxRecordedSubmissionIDs {
            let removed = recordedSubmissionOrder.removeFirst()
            recordedSubmissionSet.remove(removed)
        }
        return true
    }
}
