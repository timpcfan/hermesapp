/// How VoiceOver groups the person's message bubble (`docs/inbox.md` §4).
public enum UserMessageAccessibility {
    public enum Grouping: Equatable, Sendable {
        case combine
        case contain
    }

    public struct Plan: Equatable, Sendable {
        public var grouping: Grouping
        /// The bubble reads its own label and hint. A voice message speaks through its controls and
        /// transcript instead.
        public var appliesOwnLabelAndHint: Bool
    }

    /// Quoted messages keep their quote blocks as separate elements so links stay reachable, but
    /// still carry the bubble's label and hint.
    public static func plan(isVoice: Bool, hasQuotes: Bool) -> Plan {
        if isVoice { return Plan(grouping: .contain, appliesOwnLabelAndHint: false) }
        return Plan(grouping: hasQuotes ? .contain : .combine, appliesOwnLabelAndHint: true)
    }
}
