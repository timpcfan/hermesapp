import Foundation

/// What a spoken utterance during a call routes to (`docs/voice.md` §4.3). Hermes Voice's
/// transcribed turns and Realtime's delegated prompts share it, so a pending approval or clarify
/// question is answered by voice with either engine, and secrets are never spoken to Hermes.
public enum TalkInputRoute: Equatable, Sendable {
    case approval
    case clarify
    case typeOnCard
    case stop
    case turn
}

public enum TalkInputRouter {
    public static func route(
        _ words: String,
        pendingApproval: Bool,
        clarifying: Bool,
        hasTypedRequest: Bool,
        stopWords: Int
    ) -> TalkInputRoute {
        if pendingApproval { return .approval }
        if clarifying { return .clarify }
        if hasTypedRequest { return .typeOnCard }
        if TalkEars.isStopPhrase(words), words.split(separator: " ").count <= stopWords { return .stop }
        return .turn
    }
}
