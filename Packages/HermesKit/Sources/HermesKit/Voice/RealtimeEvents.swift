import Foundation

/// The `oai-events` messages sent back to GPT-Live (`docs/voice.md` §4.1): tool progress as
/// `session.thinking.append`, and what the voice should say as `session.commentary.append`.
/// Both name their delegation, or `null` when an ask outlived it (an approval still waiting from
/// before Realtime connected), so spoken approvals and questions reach Realtime too (§4.3).
public enum RealtimeEvents {
    /// GPT-Live keeps appended text to this many characters a message.
    public static let appendLimit = 1400

    /// Quiet progress for the voice ("Hermes is working: running a command. Not done yet.").
    public static func thinking(delegation: String?, eventID: String, text: String, limit: Int = appendLimit) -> JSONValue? {
        let content = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !content.isEmpty else { return nil }
        return .object([
            "type": .string("session.thinking.append"),
            "delegation_id": delegation.map(JSONValue.string) ?? .null,
            "event_id": .string(eventID),
            "content": .string(String(content.prefix(limit))),
        ])
    }

    /// A result for the voice to say (it paraphrases).
    public static func commentary(delegation: String?, eventID: String, content: String) -> JSONValue {
        .object([
            "type": .string("session.commentary.append"),
            "delegation_id": delegation.map(JSONValue.string) ?? .null,
            "event_id": .string(eventID),
            "content": .string(content),
        ])
    }

    /// Sentences, cut to the append limit.
    public static func chunks(_ text: String, limit: Int = appendLimit) -> [String] {
        var chunks: [String] = []
        var current = ""
        for sentence in text.components(separatedBy: ". ") {
            let piece = current.isEmpty ? sentence : current + ". " + sentence
            if piece.count > limit, !current.isEmpty {
                chunks.append(current + ".")
                current = sentence
            } else {
                current = piece
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { chunks.append(String(current.prefix(limit))) }
        return chunks
    }
}
