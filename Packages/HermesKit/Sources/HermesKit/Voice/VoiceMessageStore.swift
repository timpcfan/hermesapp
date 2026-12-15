import Foundation

/// Where voice messages live on this device: recordings, and messages fetched from the gateway to
/// play. A message's file is named `voice-<uuid>.m4a` everywhere, so one name finds it. Cached
/// files sit under their gateway, so removing one gateway never takes another's with it.
public enum VoiceMessageStore {
    /// Cached audio older than this is dropped.
    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    /// Cached files kept per gateway.
    static let maximumCount = 50

    /// Caches/VoiceMessages/<gateway>: everything here can be fetched again from the gateway, so
    /// it's a wait saved, never the only copy.
    public static func directory(for gateway: UUID) -> URL {
        let url = HermesStorage.cachesRoot
            .appending(path: "VoiceMessages", directoryHint: .isDirectory)
            .appending(path: gateway.uuidString, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A stretch of recording, until it's sent.
    public static func segmentURL() -> URL {
        URL.temporaryDirectory.appending(path: "recording-\(UUID().uuidString).m4a")
    }

    /// Where a message's audio is kept on this device, under its gateway.
    public static func localURL(for path: String, gateway: UUID) -> URL {
        directory(for: gateway).appending(path: (path as NSString).lastPathComponent)
    }

    /// The audio for `path`, if this device has it.
    public static func existing(_ path: String, gateway: UUID?) -> URL? {
        if path.hasPrefix("file://"), let url = URL(string: path) {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        guard let gateway else { return nil }
        let url = localURL(for: path, gateway: gateway)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Keeps a recording under its message name. A recording that can't be moved doesn't stay
    /// behind in the temporary folder.
    public static func keep(_ recording: URL, as name: String, gateway: UUID) throws -> URL {
        try keep(recording, as: name, in: directory(for: gateway))
    }

    /// Keeps audio fetched from the gateway under its message name.
    public static func store(_ data: Data, for path: String, gateway: UUID) throws -> URL {
        let url = localURL(for: path, gateway: gateway)
        try data.write(to: url, options: .atomic)
        prune(in: url.deletingLastPathComponent())
        return url
    }

    /// One gateway's cached recordings go (it was removed). What's still playable is fetched again
    /// from the gateway when its bubble opens; other gateways' caches stay.
    public static func removeAll(gateway: UUID) {
        removeAll(in: HermesStorage.cachesRoot, gateway: gateway)
    }

    // MARK: Tests and the one directory above

    static func keep(_ recording: URL, as name: String, in directory: URL) throws -> URL {
        let target = directory.appending(path: (name as NSString).lastPathComponent)
        try? FileManager.default.removeItem(at: target)
        do {
            try FileManager.default.moveItem(at: recording, to: target)
            prune(in: directory)
            return target
        } catch {
            try? FileManager.default.removeItem(at: recording)
            throw error
        }
    }

    /// Drops cached audio past its age or the newest `limit` files.
    static func prune(in directory: URL, now: Date = .now, olderThan age: TimeInterval = VoiceMessageStore.maximumAge, keeping limit: Int = VoiceMessageStore.maximumCount) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let contents = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var files: [(url: URL, modified: Date)] = []
        for url in contents {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let modified = values.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > age {
                try? manager.removeItem(at: url)
            } else {
                files.append((url, modified))
            }
        }
        guard files.count > limit else { return }
        files.sort { $0.modified < $1.modified }
        for file in files.prefix(files.count - limit) {
            try? manager.removeItem(at: file.url)
        }
    }

    static func removeAll(in cachesRoot: URL, gateway: UUID) {
        let folder = cachesRoot
            .appending(path: "VoiceMessages", directoryHint: .isDirectory)
            .appending(path: gateway.uuidString, directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
    }
}
