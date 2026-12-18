import Foundation

/// A chat's model and reasoning effort: what this device last set on its gateway session, so a
/// turn sends them only when they changed (`config.set`, `docs/sessions-and-models.md` §4).
public struct RunSettings: Equatable, Sendable {
    public var model: ModelSelection?
    public var effort: ReasoningEffort?
    /// Whether `effort` is known: Hermes reports a level (or an explicit Auto) in its session info.
    /// A report that leaves `reasoning_effort` out is unknown, never Auto, so it must not send an
    /// implicit reset (or make an inherited default look like a pick to write).
    public var effortKnown: Bool

    /// Resolve a reset to a concrete route so a resumed chat cannot shadow it with its old model.
    public static func restoring(_ options: ModelOptions, configured: ReasoningEffort?, current: ReasoningEffort?) -> Self? {
        guard let id = options.model, !id.isEmpty else { return nil }
        let owners = options.usableProviders.filter { $0.models.contains(id) && !$0.isUnavailable(id) }
        let owner: ModelProvider?
        if let name = options.provider, !name.isEmpty {
            owner = owners.first { $0.matches(provider: name) }
        } else {
            owner = owners.count == 1 ? owners.first : owners.first { $0.isCurrent }
        }
        guard let owner else { return nil }
        let route = ModelSelection(provider: owner.slug, model: id)
        let support = options.reasoningSupport(for: id, provider: owner.slug)
        guard support.isSupported else { return Self(model: route) }
        let declared = options.declaredEfforts(for: route)
        var level = (configured ?? current)?.clamped(to: declared)
        if level == .off && !support.canDisable {
            level = ReasoningEffort.offered(declared: declared).first { $0 != .off }
        }
        return Self(model: route, effort: level)
    }

    public init(model: ModelSelection? = nil, effort: ReasoningEffort? = nil, effortKnown: Bool = true) {
        self.model = model
        self.effort = effort
        self.effortKnown = effortKnown
    }
}

/// What one `config.set` answer says happened (`docs/sessions-and-models.md` §4).
///
/// hermes-agent `tui_gateway/model_switch.py`: a switch that took answers `applied: true`; one a
/// running turn holds back answers `applied: false, deferred: true` and takes effect as the next
/// turn starts; a selection guard answers `applied: false, confirm_required: true` with its
/// `confirm_message` and switches nothing. A gateway older than that contract answers its key and
/// value only, so a set that came back with an answer took; its fields still say otherwise when
/// they can (`deferred`, `confirm_required`).
public enum ConfigSetAnswer: Equatable, Sendable {
    /// Hermes has it now, or (deferred) takes it as the turn this message starts begins.
    case applied(deferred: Bool)
    /// Hermes wants the person to confirm first: nothing changed.
    case confirmRequired(message: String)
    /// The runtime id is stale: resume, then set it again on the new one.
    case sessionNotFound
    /// Hermes refused it, or the call failed: nothing changed.
    case failed(message: String)

    public init(result: JSONValue?, error: (any Error)?) {
        if let error {
            if let rpc = error as? GatewayRPCError, rpc.isSessionNotFound {
                self = .sessionNotFound
            } else if let rpc = error as? GatewayRPCError {
                self = .failed(message: rpc.message)
            } else {
                self = .failed(message: error.localizedDescription)
            }
            return
        }
        guard let result else {
            self = .failed(message: "")
            return
        }
        if result["confirm_required"]?.boolValue == true {
            self = .confirmRequired(
                message: result["confirm_message"]?.stringValue ?? result["warning"]?.stringValue ?? ""
            )
            return
        }
        let deferred = result["deferred"]?.boolValue == true
        if let applied = result["applied"]?.boolValue {
            if applied {
                self = .applied(deferred: deferred)
            } else if deferred {
                self = .applied(deferred: true)
            } else {
                self = .failed(message: result["warning"]?.stringValue ?? result["message"]?.stringValue ?? "")
            }
        } else {
            self = .applied(deferred: deferred)
        }
    }
}