import Foundation

/// Whether a message reached Hermes when the answer to sending it never came (the socket closed or
/// the answer was too late). Sending it again could run it twice, so the stored chat is asked.
public enum SubmitCheck {
    /// The stored chat has the message: a user message stored after the newest one the chat knew
    /// before sending (`knownNewestID`), from around the time it was sent (the gateway's clock may
    /// differ a little), with the same words. An identical earlier message ("ok", then "ok") is
    /// told apart by its id.
    public static func arrived(
        _ text: String, sentAt: Date, knownNewestID: Int?, in messages: [SessionMessage], clockSkew: TimeInterval = 120
    ) -> Bool {
        let wanted = normalized(text)
        guard !wanted.isEmpty else { return false }
        return sentSince(sentAt, knownNewestID: knownNewestID, in: messages, clockSkew: clockSkew)
            .contains { normalized($0.content.text) == wanted }
    }

    /// The stored chat has some message from the person sent since, in other words: it may be this
    /// one stored differently (with its attachments, say), so its absence isn't proven.
    public static func anySent(
        since sentAt: Date, knownNewestID: Int?, in messages: [SessionMessage], clockSkew: TimeInterval = 120
    ) -> Bool {
        !sentSince(sentAt, knownNewestID: knownNewestID, in: messages, clockSkew: clockSkew).isEmpty
    }

    /// Whether `messages` covers the history range where a message sent at `sentAt` (after
    /// `knownNewestID`) could have been stored, so its absence proves it did not arrive. When
    /// `hasEarlier` is true and an unread gap remains above `messages`, absence is NOT proven
    /// (preventing a second reload after an ultra-long gap from falsely re-queuing arrived sends).
    public static func covers(
        sentAt: Date,
        knownNewestID: Int?,
        in messages: [SessionMessage],
        hasEarlier: Bool,
        clockSkew: TimeInterval = 120
    ) -> Bool {
        guard hasEarlier else { return true }
        guard !messages.isEmpty else { return false }
        if let knownNewestID {
            guard let oldestID = messages.compactMap(\.id).min() else { return false }
            return oldestID <= knownNewestID + 1
        }
        guard let oldestTime = messages.compactMap(\.timestamp).min() else { return false }
        return oldestTime <= sentAt.addingTimeInterval(-clockSkew)
    }

    private static func sentSince(
        _ sentAt: Date, knownNewestID: Int?, in messages: [SessionMessage], clockSkew: TimeInterval
    ) -> [SessionMessage] {
        messages.filter { message in
            guard message.role == "user" else { return false }
            if let knownNewestID, let id = message.id, id <= knownNewestID { return false }
            if let timestamp = message.timestamp, timestamp < sentAt.addingTimeInterval(-clockSkew) { return false }
            return true
        }
    }

    /// Words only: whitespace and line breaks as Hermes may store them don't matter.
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
