import Foundation

/// One new chat's `session.create` on the gateway socket (`docs/sessions-and-models.md` §2), built
/// for the dispatcher that serves it. The two take different keys for the same three decisions:
///
/// - **Where it came from:** the legacy dispatcher stores the label it's given, so this app says
///   `desktop` — the platform whose Inspector tools Hermes opens (`docs/inspector.md` §2). The
///   session authority's contract accepts only `cli`/`tui`/`gui`/`acp`/`tool`/`oneshot`
///   (`tui_gateway/contracts/canonical_sessions.py` `CanonicalCreateParams.source`) and refuses
///   `desktop` as `invalid_params`; `gui` is the same surface there — `gateway/session_policy.py`
///   `SURFACES` maps `gui` to `desktop`, so the row is stamped identically either way.
/// - **What makes a retry the same chat:** `idempotency_key` on the legacy dispatcher,
///   `request_id` on the session authority (its session id is derived from it —
///   `gateway/session_controls.py` `local_session_id`). Both make a resend after a lost answer
///   return the chat that already exists instead of a second one.
/// - **The reasoning effort:** `reasoning_effort` on the legacy dispatcher's open key set;
///   `reasoning` on the session authority, which validates it against the same ladder
///   (`gateway/session_policy.py` `parse_reasoning_effort`).
///
/// Everything else (`profile`, `model`, `provider`, `title`, `hidden`, `follow_profile_config`) is
/// spelled the same by both, so it rides as it is.
public struct SessionCreateContract: Sendable, Equatable {
    /// The Bot whose chat this is; absent means the gateway's own profile.
    public var profile: String?
    public var model: String?
    public var provider: String?
    public var reasoningEffort: ReasoningEffort?
    /// The same on every try of one create, so a lost answer doesn't make a second chat.
    public var idempotencyKey: String
    public var title: String?
    public var hidden: Bool
    public var followProfileConfig: Bool?

    public init(
        profile: String? = nil,
        model: String? = nil,
        provider: String? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        idempotencyKey: String,
        title: String? = nil,
        hidden: Bool = false,
        followProfileConfig: Bool? = nil
    ) {
        self.profile = profile
        self.model = model
        self.provider = provider
        self.reasoningEffort = reasoningEffort
        self.idempotencyKey = idempotencyKey
        self.title = title
        self.hidden = hidden
        self.followProfileConfig = followProfileConfig
    }

    public func params(sessionAuthority: Bool) -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let profile { params["profile"] = .string(profile) }
        if let model { params["model"] = .string(model) }
        if let provider { params["provider"] = .string(provider) }
        if let title { params["title"] = .string(title) }
        if hidden { params["hidden"] = .bool(true) }
        if let followProfileConfig { params["follow_profile_config"] = .bool(followProfileConfig) }
        if sessionAuthority {
            params["client"] = ClientApp.sessionLabel
            params["source"] = .string("gui")
            params["request_id"] = .string(idempotencyKey)
            if let reasoningEffort { params["reasoning"] = .string(reasoningEffort.rawValue) }
        } else {
            params["source"] = .string(PreviewBridge.sessionSource)
            params["idempotency_key"] = .string(idempotencyKey)
            if let reasoningEffort { params["reasoning_effort"] = .string(reasoningEffort.rawValue) }
        }
        return params
    }
}
