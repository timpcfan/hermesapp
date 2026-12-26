import Foundation
import HermesKit

/// The last transcript seen for each chat, kept on the device (Caches) so opening a chat shows it
/// at once, before the gateway has answered; the fresh copy replaces it when it arrives.
///
/// Reading and writing happen off the main thread. The cache can be purged by the system at any
/// time: it only ever saves a wait, never holds anything that isn't on the gateway.
nonisolated enum TranscriptCache {
    struct Entry: Codable, Sendable {
        var sessionID: String
        var messages: [SessionMessage]
        var hasEarlier: Bool
    }

    /// The newest rows kept per chat: a few screens, not the whole history.
    private static let maxRows = 400
    /// Rows with inline images can be huge; past this a chat isn't cached.
    private static let maxBytes = 8 * 1024 * 1024

    private static var root: URL? {
        HermesStorage.cachesRoot
            .appending(path: "Transcripts", directoryHint: .isDirectory)
    }

    private static func file(_ key: String) -> URL? {
        let safe = key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined()
        return root?.appending(path: "\(safe).json")
    }

    static func load(_ key: String) async -> Entry? {
        guard let url = file(key) else { return nil }
        // A chat can reopen before its last save or removal has reached disk.
        let snapshot: Data? = await withCheckedContinuation { continuation in
            writes.async(qos: .userInitiated) {
                continuation.resume(returning: try? Data(contentsOf: url))
            }
        }
        guard let snapshot else { return nil }
        return await Task.detached(priority: .userInitiated) {
            try? JSONDecoder().decode(Entry.self, from: snapshot)
        }.value
    }

    /// Writes and removals, in the order they were asked for: an older save never lands over a
    /// newer one, nor brings back a chat that was just removed.
    private static let writes = DispatchQueue(label: "co.caffeinatedcode.hermes.transcript-cache", qos: .utility)

    // The queue orders submissions, but a prefetch can answer after a later edit or
    // removal. Track only outstanding requests, on the actor that submits the writes.
    @MainActor private static var prefetches: [String: (id: UUID, sessionID: String)] = [:]

    @MainActor final class Prefetch {
        private let key: String
        private let id = UUID()

        init(_ key: String, sessionID: String) {
            self.key = key
            prefetches[key] = (id, sessionID)
        }

        var isCurrent: Bool { prefetches[key]?.id == id }

        func save(_ transcript: SessionTranscript, gateway: UUID) {
            guard let pending = prefetches[key], pending.id == id,
                  pending.sessionID == transcript.sessionID else { return }
            TranscriptCache.save(key, gateway: gateway, sessionID: transcript.sessionID,
                                 messages: transcript.messages, hasEarlier: transcript.hasEarlier)
        }

        isolated deinit {
            if isCurrent { prefetches[key] = nil }
        }
    }

    /// Saves a chat's newest rows. A private widget's payload is never written here: it goes to
    /// the sealed widget cache of `gateway`, and the rows keep only a pointer to it
    /// (`docs/widgets.md` §8).
    @MainActor static func save(_ key: String, gateway: UUID, sessionID: String, messages: [SessionMessage], hasEarlier: Bool) {
        guard !messages.isEmpty else {
            // Only a complete empty transcript invalidates the matching offline copy and
            // outstanding prefetch. A Bot's key may already belong to its next session.
            if !hasEarlier, !sessionID.isEmpty { remove(key, sessionID: sessionID) }
            return
        }
        guard let url = file(key) else { return }
        prefetches[key] = nil
        let kept = messages.suffix(maxRows)
        writes.async {
            let (rows, payloads) = WidgetPrivacy.atRest(Array(kept))
            var newest: [String: JSONValue] = [:]
            for json in payloads { if let id = json["id"]?.stringValue { newest[id] = json } }
            for json in newest.values { WidgetCache.save(json, result: WidgetReader.read(json), gateway: gateway) }
            let entry = Entry(sessionID: sessionID, messages: rows, hasEarlier: hasEarlier || kept.count < messages.count)
            guard let data = try? JSONEncoder().encode(entry), data.count <= maxBytes else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// A Bot's key can already hold a different session when an empty transcript arrives.
    @MainActor static func remove(_ key: String, sessionID: String? = nil) {
        if sessionID == nil || prefetches[key]?.sessionID == sessionID { prefetches[key] = nil }
        guard let url = file(key) else { return }
        writes.async {
            if let sessionID {
                guard let data = try? Data(contentsOf: url),
                      let entry = try? JSONDecoder().decode(Entry.self, from: data),
                      entry.sessionID == sessionID else { return }
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Every chat of one gateway (its keys start with the gateway's id, Bot Chats with `bot-` and it).
    @MainActor static func removeAll(gateway id: UUID) {
        prefetches = prefetches.filter { !$0.key.hasPrefix(id.uuidString) && !$0.key.hasPrefix("bot-\(id.uuidString)") }
        guard let root else { return }
        writes.async {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            for name in names where name.hasPrefix(id.uuidString) || name.hasPrefix("bot-\(id.uuidString)") {
                try? FileManager.default.removeItem(at: root.appending(path: name))
            }
        }
    }
}

/// The last Bot roster seen for each gateway (`profiles.list` rows, as they came), kept the same
/// way: an app that iOS ended in the background opens on its Bots, not on "Connecting to your
/// Bots…" for as long as a busy Mac takes to answer.
nonisolated enum RosterCache {
    private static var root: URL? {
        HermesStorage.cachesRoot
            .appending(path: "Rosters", directoryHint: .isDirectory)
    }

    private static func file(_ gateway: UUID) -> URL? {
        root?.appending(path: "\(gateway.uuidString).json")
    }

    private static let writes = DispatchQueue(label: "co.caffeinatedcode.hermes.roster-cache", qos: .utility)

    static func load(_ gateway: UUID) async -> [JSONValue]? {
        guard let url = file(gateway) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode([JSONValue].self, from: data)
        }.value
    }

    static func save(_ gateway: UUID, rows: [JSONValue]) {
        guard let url = file(gateway), !rows.isEmpty else { return }
        writes.async {
            guard let data = try? JSONEncoder().encode(rows) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ gateway: UUID) {
        guard let url = file(gateway) else { return }
        writes.async { try? FileManager.default.removeItem(at: url) }
    }
}

/// The last chat list seen for each gateway (`GET /api/sessions` rows), kept the same way: a cold
/// launch while the gateway's Mac is too busy to answer opens on its chats, not an empty sidebar.
nonisolated enum SessionsCache {
    private static var root: URL? {
        HermesStorage.cachesRoot
            .appending(path: "Sessions", directoryHint: .isDirectory)
    }

    private static func file(_ gateway: UUID) -> URL? {
        root?.appending(path: "\(gateway.uuidString).json")
    }

    private static let writes = DispatchQueue(label: "co.caffeinatedcode.hermes.sessions-cache", qos: .utility)

    /// Read on the spot, before the first frame: a read that came later landed after it and
    /// slid all the rows in as one animated insert (`ChatListSnapshot`).
    static func load(_ gateway: UUID) -> [HermesSession]? {
        file(gateway).flatMap(ChatListSnapshot.read)
    }

    static func save(_ gateway: UUID, sessions: [HermesSession]) {
        guard let url = file(gateway), !sessions.isEmpty else { return }
        let kept = Array(sessions.prefix(ChatListSnapshot.maxRows))
        writes.async {
            guard let data = ChatListSnapshot.encode(kept) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ gateway: UUID) {
        guard let url = file(gateway) else { return }
        writes.async { try? FileManager.default.removeItem(at: url) }
    }
}

/// The last model list seen for each gateway (`GET /api/model/options`, as it came), kept the same
/// way: the model picker opens on it while a busy Mac takes its time over the providers.
nonisolated enum ModelOptionsCache {
    private static func file(_ gateway: UUID) -> URL? {
        HermesStorage.cachesRoot
            .appending(path: "Models", directoryHint: .isDirectory)
            .appending(path: "\(gateway.uuidString).json")
    }

    private static let writes = DispatchQueue(label: "co.caffeinatedcode.hermes.models-cache", qos: .utility)

    static func load(_ gateway: UUID) async -> Data? {
        guard let url = file(gateway) else { return nil }
        return await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
    }

    static func save(_ gateway: UUID, data: Data) {
        guard let url = file(gateway), !data.isEmpty else { return }
        writes.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ gateway: UUID) {
        guard let url = file(gateway) else { return }
        writes.async { try? FileManager.default.removeItem(at: url) }
    }
}

/// Each row's last message for each gateway (`LastLineBook`), kept the same way: a launch shows
/// the chats' and Bots' last messages at once, not their first one (Hermes' list rows carry the
/// first) until the newest rows of each are read again.
nonisolated enum LastLinesCache {
    private static func file(_ gateway: UUID) -> URL? {
        HermesStorage.cachesRoot
            .appending(path: "LastLines", directoryHint: .isDirectory)
            .appending(path: "\(gateway.uuidString).json")
    }

    private static let writes = DispatchQueue(label: "co.caffeinatedcode.hermes.last-lines-cache", qos: .utility)

    static func load(_ gateway: UUID) async -> LastLineBook? {
        guard let url = file(gateway) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(LastLineBook.self, from: data)
        }.value
    }

    static func save(_ gateway: UUID, book: LastLineBook) {
        guard let url = file(gateway) else { return }
        writes.async {
            guard let data = try? JSONEncoder().encode(book) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ gateway: UUID) {
        guard let url = file(gateway) else { return }
        writes.async { try? FileManager.default.removeItem(at: url) }
    }
}
