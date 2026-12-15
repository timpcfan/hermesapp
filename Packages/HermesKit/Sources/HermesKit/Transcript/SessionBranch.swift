import Foundation

/// Branching a stored chat at one of its rows (`docs/chat.md` §4): the old gateway's
/// `session.branch` count, the session authority's `through_message_id`, and what to do when the
/// row can't be found or the history isn't all loaded.
///
/// A hidden row (`display_kind: "hidden"`) is scaffolding, never a message the person saw: it
/// neither counts toward the old gateway's `count` nor becomes the authority's endpoint. The
/// authority filters hidden rows before checking `through_message_id`, so sending one is refused.
public enum SessionBranch {
    /// A row the person branched at, as the app's row ids (`m123`, or `tm123` for a reply).
    public enum Point: Equatable, Sendable {
        /// Everything before this message (Edit and Resend).
        case before(String)
        /// Up to the end of this message's exchange (Branch from Here).
        case through(String)
    }

    /// What a point keeps: the old gateway's visible-row count and the authority's last kept row.
    public struct Plan: Equatable, Sendable {
        public var count: Int
        public var throughMessageID: Int?

        public init(count: Int, throughMessageID: Int?) {
            self.count = count
            self.throughMessageID = throughMessageID
        }
    }

    /// Why a branch can't be made from the rows held.
    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        /// The point's row isn't in the history: a branch at it would be a different chat.
        case messageNotFound
        /// Earlier pages didn't all load, so a count or a missing-row answer would be a guess.
        case incompleteHistory

        public var errorDescription: String? {
            switch self {
            case .messageNotFound:
                "This message is no longer in the chat's history."
            case .incompleteHistory:
                "The chat's history didn't finish loading. Try again."
            }
        }
    }

    /// What `branch(at:)` does with a point and the rows held.
    public enum Decision: Equatable, Sendable {
        /// Nothing is kept: a new chat, with the edited words in its draft.
        case newChat
        /// The session authority branches through this stored row.
        case authority(throughMessageID: Int)
        /// An older gateway branches after this many visible rows.
        case legacy(count: Int)
        case failure(Failure)
    }

    /// `session.branch`'s params: exactly the fields its contract takes. `omit_messages` belongs
    /// to `session.resume`, and the gateway refuses it here as invalid params.
    public static func legacyParams(sessionID: String, count: Int, idempotencyKey: String) -> [String: JSONValue] {
        [
            "session_id": .string(sessionID),
            "count": .number(Double(count)),
            "idempotency_key": .string(idempotencyKey),
        ]
    }

    /// What `point` keeps of `messages`, or nil when the point's row isn't there.
    public static func plan(at point: Point, in messages: [SessionMessage]) -> Plan? {
        guard let end = endIndex(at: point, in: messages) else { return nil }
        let kept = messages[..<end]
        let count = kept.filter(isVisible).count
        let through = kept.last { $0.id != nil && $0.displayKind != "hidden" }?.id
        return Plan(count: count, throughMessageID: through)
    }

    /// The branch to make, given which protocol the gateway speaks and whether every earlier
    /// page loaded. An authority branch whose endpoint is already held needs no earlier pages;
    /// an old gateway count, or a point that might be in an earlier page, does.
    public static func decide(at point: Point, in messages: [SessionMessage], authority: Bool,
                              loadedAll: Bool) -> Decision {
        let plan = plan(at: point, in: messages)
        if !loadedAll {
            if authority, let through = plan?.throughMessageID {
                return .authority(throughMessageID: through)
            }
            return .failure(.incompleteHistory)
        }
        guard let plan else { return .failure(.messageNotFound) }
        if authority {
            guard let through = plan.throughMessageID else { return .newChat }
            return .authority(throughMessageID: through)
        }
        guard plan.count > 0 else { return .newChat }
        return .legacy(count: plan.count)
    }

    /// The row a point names: the stored id, or its position for a row Hermes gave no id.
    private static func endIndex(at point: Point, in messages: [SessionMessage]) -> Int? {
        func rowID(_ index: Int) -> String {
            messages[index].id.map { "m\($0)" } ?? "i\(index)"
        }
        let target: String
        switch point {
        case .before(let id), .through(let id):
            target = id.hasPrefix("t") ? String(id.dropFirst()) : id
        }
        guard let start = messages.indices.first(where: { rowID($0) == target }) else { return nil }
        guard case .through = point else { return start }
        // The whole exchange: up to the next message from the person.
        var end = start + 1
        while end < messages.count, messages[end].role != "user" || messages[end].displayKind == "hidden" {
            end += 1
        }
        return end
    }

    /// A row the old gateway's count includes: the person's or the reply's own words, not a
    /// hidden nudge Hermes stores for the model.
    private static func isVisible(_ message: SessionMessage) -> Bool {
        guard message.role == "user" || message.role == "assistant",
              message.displayKind != "hidden" else { return false }
        return !message.content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
