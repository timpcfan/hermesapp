import Foundation

/// A chat's model or reasoning pick on a gateway with the session authority.
///
/// The authority dropped the legacy config write: `config.set {key: "model"}` answers
/// `4001 use_session_mutation_model` and writes nothing (`gateway/session_busy_controls.py`), so a
/// pick sent that way never reaches the session and its message runs on the old model. A pick is the
/// revision-fenced `session.mutate` operation instead (`gateway/session_mutations.py`), the same
/// shape branch and rewind take (`SessionMutation`).
///
/// Three answers, all as a result rather than an error:
/// - the change: `{session_id, revision, execution_generation, operation, model, provider}`;
/// - a selection guard: `{status: "confirmation_required", confirm_required: true, confirm, …}` with
///   a token bound to the exact target — nothing changed, and only that token in `payload.confirm`
///   applies it (`gateway/session_mutation_model.py` `_selection_guard_refusal`);
/// - a running turn: `{status: "deferred", …}` — the pick lands for the next turn.
///
/// A pick whose session vanished before the change answers `.sessionNotFound` so
/// `RunSettingsApply` resumes the chat and sets the pick again on the new runtime. A pick that lost
/// a race with another change answers `revision_conflict`/`stale_generation` with the fresh fences,
/// and is sent once more with them and the same request id, so Hermes applies it at most once.
public struct ModelSwitchCall: Sendable {
    public typealias Send = @Sendable (_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue

    /// What one pick did, read as `RunSettingsApply` reads a config answer.
    public enum Answer: Equatable, Sendable {
        /// Hermes has it now, or takes it as the next turn starts (a running turn defers it).
        case applied(deferred: Bool)
        /// A selection guard held it: nothing changed, and `token` is what applies it.
        case confirmRequired(message: String, token: String)
        /// The runtime is gone: resume the chat and set the pick again on the new one.
        case sessionNotFound
        /// Hermes refused it, or the call failed: nothing changed.
        case failed(message: String)

        /// The shape `RunSettingsApply` takes from a `config.set` answer.
        public var configSetAnswer: ConfigSetAnswer {
            switch self {
            case .applied(let deferred): .applied(deferred: deferred)
            case .confirmRequired(let message, _): .confirmRequired(message: message)
            case .sessionNotFound: .sessionNotFound
            case .failed(let message): .failed(message: message)
            }
        }
    }

    private let profile: String?
    private let send: Send

    /// `profile` names the Bot whose chat this is; nil for the gateway's own chats.
    public init(profile: String?, send: @escaping Send) {
        self.profile = profile
        self.send = send
    }

    /// A model pick. The chat's level rides along (`payload.reasoning`), as Hermes applies the two
    /// in one commit; `confirm` is the token a previous refusal returned for this exact target.
    public func pickModel(sessionID: String, model: ModelSelection, effort: ReasoningEffort?,
                          confirm: String?) async throws -> Answer {
        var payload: [String: JSONValue] = [
            "model": .string(model.model), "provider": .string(model.provider),
        ]
        if let effort { payload["reasoning"] = .string(effort.rawValue) }
        if let confirm, !confirm.isEmpty { payload["confirm"] = .string(confirm) }
        return try await mutate(sessionID: sessionID, operation: "model", payload: payload)
    }

    /// A level on its own (`operation: reasoning`). A level picked with a model pick rides in that
    /// pick's payload instead (`pickModel`), so this is for a level changed on its own.
    public func pickEffort(sessionID: String, effort: ReasoningEffort?) async throws -> Answer {
        var payload: [String: JSONValue] = [:]
        payload["effort"] = effort.map { .string($0.rawValue) } ?? .null
        return try await mutate(sessionID: sessionID, operation: "reasoning", payload: payload)
    }

    // MARK: - The fenced call

    private func mutate(sessionID: String, operation: String, payload: [String: JSONValue],
                        requestID: String = UUID().uuidString.lowercased()) async throws -> Answer {
        var fences = try await fences(sessionID: sessionID)
        var retried = false
        while true {
            var params: [String: JSONValue] = [
                "session_id": .string(fences.sessionID),
                "request_id": .string(requestID),
                "expected_revision": .number(Double(fences.revision)),
                "expected_generation": .number(Double(fences.generation)),
                "operation": .string(operation),
                "payload": .object(payload),
            ]
            if let profile { params["profile"] = .string(profile) }
            do {
                return Self.answer(try await send("session.mutate", params))
            } catch let error as GatewayRPCError {
                if !retried, let fresh = Self.freshFences(error, sessionID: fences.sessionID) {
                    fences = fresh
                    retried = true
                    continue
                }
                if error.isSessionNotFound {
                    // The runtime went away between the fences and the change: let
                    // `RunSettingsApply` resume the chat and set the pick on the new runtime.
                    return .sessionNotFound
                }
                if error.isMethodNotFound {
                    // A gateway without the session authority: its picks are `config.set`
                    // (`RunSettingsApply`'s older path), not this call.
                    return .failed(message: "session.mutate isn't available")
                }
                if error.refusalReason == "session_busy" {
                    // A running turn takes the pick for the next one.
                    return .applied(deferred: true)
                }
                return .failed(message: error.message)
            }
        }
    }

    /// What the authority reports for the chat now: the revision a change is checked against and
    /// the execution generation of the turn (if any) it must not race.
    private func fences(sessionID: String) async throws -> SessionMutation.Fences {
        let call = SessionWire.readLiveTurn(sessionID: sessionID, profile: profile, sessionAuthority: true)
        let snapshot = try await send(call.method, call.params)
        guard let fences = SessionMutation.Fences(snapshot: snapshot, sessionID: sessionID) else {
            throw GatewayRPCError(code: 4001, message: "invalid_params",
                                  data: .object(["reason": .string("missing_fences")]))
        }
        return fences
    }

    /// The fences a lost race comes back with, for the one retry.
    static func freshFences(_ error: GatewayRPCError, sessionID: String) -> SessionMutation.Fences? {
        SessionMutation.freshFences(error, sessionID: sessionID)
    }

    /// One `session.mutate` result as an answer.
    static func answer(_ result: JSONValue) -> Answer {
        if result["confirm_required"]?.boolValue == true || result["status"]?.stringValue == "confirmation_required" {
            let message = result["confirm_message"]?.stringValue ?? result["warning"]?.stringValue ?? ""
            let token = result["confirm"]?.stringValue ?? ""
            return .confirmRequired(message: message, token: token)
        }
        switch result["status"]?.stringValue {
        case "deferred":
            return .applied(deferred: true)
        case "noop":
            // `/model reset` to what the chat already runs: nothing to change.
            return .applied(deferred: false)
        case "refused":
            return .failed(message: result["reason"]?.stringValue ?? "")
        default:
            break
        }
        if result["model"]?.stringValue != nil {
            return .applied(deferred: false)
        }
        return .failed(message: result["warning"]?.stringValue ?? result["message"]?.stringValue ?? "")
    }
}

/// The `confirm` token a selection guard bound to one target, kept between the refusal and the
/// person's answer: the confirmed pick sends it back in `payload.confirm`, and only that exact
/// token applies the switch (`gateway/session_mutation_model.py` `_selection_guard_refusal`).
/// One turn sets at most a model and a level, in order on one task, so a plain box is enough.
public final class ModelSwitchConfirmTokens: @unchecked Sendable {
    private var tokens: [String: String] = [:]
    private let lock = NSLock()

    public init() {}

    public func store(_ token: String, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        tokens[key] = token
    }

    public func token(for key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[key]
    }
}
