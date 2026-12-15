import Foundation
import Synchronization

/// The App Group folder the share extension leaves a share in and the app takes it from
/// (`docs/share.md` §2): `ShareInbox/<inbox id>/` holding `manifest.json` and the copied files.
///
/// The extension only writes here; the app reads. Nothing is taken out until the share has landed
/// in the composer (`consume`), so a share that couldn't be placed — the app was still connecting,
/// the gateway went away — is still there the next time the app opens.
public struct ShareInbox: Sendable {
    /// The folder's name inside the App Group container.
    public static let folderName = "ShareInbox"
    /// The manifest's name inside an inbox folder.
    public static let manifestName = "manifest.json"
    /// The largest file the app takes (`FileUpload.appLimit`): 20 MB.
    public static let sizeLimit = FileUpload.appLimit
    /// How long a folder without a readable manifest is left alone before the app clears it: long
    /// enough for an extension that is still copying files to finish, short enough that one that
    /// was killed doesn't keep its bytes for ever.
    public static let unfinishedLifetime: TimeInterval = 10 * 60

    public enum Failure: Error, Equatable, Sendable {
        /// The folder holds no manifest, or one this build can't read.
        case badManifest
        /// The manifest names a file the folder doesn't hold.
        case missingFile(String)
        /// The file the manifest names is larger than the app takes.
        case tooLarge(String)
        /// Another `consume` of this share is already running.
        case busy
    }

    /// Shares being placed right now, by inbox folder, so two concurrent takes of one share can't
    /// put it in a composer twice.
    private static let consuming = Mutex<Set<String>>([])

    /// One of a share's files and where the inbox holds it. The app reads it the way it reads a
    /// picked file, so a folder or package goes as a zip of it and the app's own limit applies.
    public struct Stored: Equatable, Sendable {
        public let file: ShareManifest.Item.StoredFile
        public let url: URL

        public init(file: ShareManifest.Item.StoredFile, url: URL) {
            self.file = file
            self.url = url
        }
    }

    /// The App Group container both processes share.
    public let container: URL

    public init(container: URL) {
        self.container = container
    }

    /// The App Group container this target's Info.plist names (`HermesAppGroup`), when it has one.
    /// The Mac build has none, so it has no inbox either.
    public init?(bundle: Bundle = .main) {
        let group = (bundle.object(forInfoDictionaryKey: "HermesAppGroup") as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let group, let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        self.init(container: url)
    }

    public var root: URL { container.appending(path: Self.folderName, directoryHint: .isDirectory) }

    /// The folder of one share.
    public func folder(_ inbox: String) -> URL? {
        ShareLink.isInboxID(inbox) ? root.appending(path: inbox, directoryHint: .isDirectory) : nil
    }

    /// Every share left in the inbox, oldest first by the time its manifest was written. Ids that
    /// aren't inbox ids are skipped, so nothing outside the folder is ever looked at.
    ///
    /// A folder whose manifest can't be read isn't a share yet (the extension writes the manifest
    /// last) or is one that never finished (`abandoned`).
    public func pending() -> [String] {
        pendingManifests().map(\.id)
    }

    /// Every share left in the inbox whose gateway is in `gateways`, oldest first. A share for a
    /// gateway that was removed from the app stays in the inbox, and doesn't hold up the others.
    public func pending(forGateways gateways: Set<UUID>) -> [String] {
        pendingManifests().filter { gateways.contains($0.manifest.gateway) }.map(\.id)
    }

    private func pendingManifests() -> [(id: String, manifest: ShareManifest)] {
        var shares: [(id: String, manifest: ShareManifest)] = []
        for id in folderIDs() {
            guard let manifest = try? read(id) else { continue }
            shares.append((id, manifest))
        }
        shares.sort { $0.manifest.writtenAt == $1.manifest.writtenAt ? $0.id < $1.id : $0.manifest.writtenAt < $1.manifest.writtenAt }
        return shares
    }

    /// Folders that hold no manifest and haven't been touched for `unfinishedLifetime`: a share
    /// whose extension was dismissed or killed before it finished. A folder an extension may still
    /// be writing into is left alone, and so is a manifest this build can't read (a newer
    /// extension's share, which stays for the build that can).
    public func abandoned(at now: Date = Date()) -> [String] {
        folderIDs().filter { id in
            guard let folder = folder(id),
                  !FileManager.default.fileExists(atPath: folder.appending(path: Self.manifestName).path(percentEncoded: false)),
                  let touched = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return false }
            return now.timeIntervalSince(touched) > Self.unfinishedLifetime
        }
    }

    /// Reads one share without taking it out, so the app can show what it is and place it.
    public func read(_ inbox: String) throws -> ShareManifest {
        guard let folder = folder(inbox) else { throw Failure.badManifest }
        let url = folder.appending(path: Self.manifestName)
        guard let data = try? Data(contentsOf: url) else { throw Failure.badManifest }
        return try ShareManifest.decode(data, inbox: inbox)
    }

    /// Reads a share whole — its manifest and where each of its files is — and takes it out of the
    /// inbox only once `place` has put it in the composer. A share `place` refuses stays where it
    /// is, so it comes back the next time the app opens.
    ///
    /// `place` runs on the main actor, where the composer lives. A file the folder doesn't hold, or
    /// a plain file over the limit, is refused before `place` is called. A folder's size isn't
    /// known until the app has zipped it, so that one is left to the app's own limit.
    @discardableResult
    public func consume(_ inbox: String, place: @MainActor (ShareManifest, [Stored]) async throws -> Void) async throws -> ShareManifest {
        guard let folder = folder(inbox) else { throw Failure.badManifest }
        let key = folder.standardizedFileURL.path(percentEncoded: false)
        let claimed = Self.consuming.withLock { $0.insert(key).inserted }
        guard claimed else { throw Failure.busy }
        defer { Self.consuming.withLock { _ = $0.remove(key) } }
        let manifest = try read(inbox)
        var stored: [Stored] = []
        for item in manifest.items {
            guard case .file(let file) = item else { continue }
            let url = folder.appending(path: file.storedName)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { throw Failure.missingFile(file.name) }
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard !Self.isOverLimit(size) else { throw Failure.tooLarge(file.name) }
            stored.append(Stored(file: file, url: url))
        }
        try await place(manifest, stored)
        remove(inbox)
        return manifest
    }

    /// Takes a share out of the inbox, with its files.
    public func remove(_ inbox: String) {
        guard let folder = folder(inbox) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Takes out the folders `abandoned` names, and returns them. The app calls this each time it
    /// looks in the inbox, so a share that was never finished doesn't keep its bytes for ever.
    @discardableResult
    public func removeAbandoned(at now: Date = Date()) -> [String] {
        let ids = abandoned(at: now)
        for id in ids { remove(id) }
        return ids
    }

    // MARK: Writing (the share extension)

    /// Starts a share: its folder, empty. `inbox` is the id the link names it by.
    @discardableResult
    public func begin(_ inbox: String) throws -> URL {
        guard let folder = folder(inbox) else { throw Failure.badManifest }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes the manifest last, so a folder with no manifest is an unfinished share and is left
    /// alone rather than half-read. The extension writes it again once it knows whether opening
    /// the app worked (`ShareManifest.openedApp`): that write goes into the share's own folder and
    /// does nothing when the app has already taken the share out.
    public func finish(_ manifest: ShareManifest) throws {
        guard let folder = folder(manifest.inbox), FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { throw Failure.badManifest }
        try manifest.encoded().write(to: folder.appending(path: Self.manifestName), options: .atomic)
    }

    /// A name nothing in `taken` uses, so two files shared under one name both stay in the folder.
    public static func storedName(for name: String, taken: Set<String>) -> String {
        let safe = ShareManifest.isSafeFileName(name) ? name : "file"
        guard taken.contains(safe) else { return safe }
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    /// Whether a file of `size` bytes is one the app takes. A size the system didn't give — a
    /// folder, or a provider that didn't say — is never over: the read checks again.
    public static func isOverLimit(_ size: Int?) -> Bool {
        FileUpload.isOver(size, limit: sizeLimit)
    }

    /// The name a shared file goes under: a package or folder goes as a zip of it, named for it,
    /// as a picked one does (`FileUpload.uploadName`).
    public static func uploadName(_ name: String, isFolder: Bool) -> String {
        FileUpload.uploadName(name, isFolder: isFolder)
    }

    /// The names of the folders in the inbox that are inbox ids.
    private func folderIDs() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)) else { return [] }
        return names.filter(ShareLink.isInboxID)
    }
}
