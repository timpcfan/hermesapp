import Foundation

/// The keys under which a gateway's chats keep data on this device: what their messages were made
/// of (`parts.`), their goals (`goal.`), and their Up Next queues and outboxes. Removing a gateway
/// clears every key its chats could have used, not only the chats held in memory
/// (`docs/connecting-and-voice.md` §7).
public enum ChatLocalData {
    /// Every key a gateway's chats can keep data under.
    ///
    /// - `sessions`: their stable ids (`HermesSession.stableID`), loaded or not.
    /// - `waiting`: new chats whose first message waits, under their own, outbox and row keys.
    /// - `bots`: the gateway's Bot names: the Bot Chat's own key (`bot:<name>`) and its queue key
    ///   (`bot-<gateway>-<name>`).
    /// - `extras`: keys only the app knows (a chat let go this launch, a chat being sent in the
    ///   background).
    public static func keys(
        gateway: UUID,
        sessions: [String],
        waiting: [WaitingChat],
        bots: [String],
        extras: [String] = []
    ) -> Set<String> {
        var keys = Set(sessions)
        keys.formUnion(extras)
        for chat in waiting {
            keys.insert(chat.key)
            keys.insert(chat.outboxKey)
            keys.insert(chat.rowKey)
        }
        for name in bots {
            keys.insert("bot:\(name)")
            keys.insert("bot-\(gateway.uuidString)-\(name)")
        }
        return keys
    }

    /// Forgets those keys: the message parts and goal in `defaults`, and each chat's queue and
    /// outbox through `forgetQueue` (kept in Application Support, not in defaults).
    public static func forget(
        _ keys: Set<String>,
        defaults: UserDefaults = .standard,
        forgetQueue: (String) -> Void
    ) {
        for key in keys {
            defaults.removeObject(forKey: "parts.\(key)")
            defaults.removeObject(forKey: "goal.\(key)")
            forgetQueue(key)
        }
    }
}
