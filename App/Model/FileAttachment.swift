import Foundation
import HermesKit
import OSLog
import PDFKit
import UniformTypeIdentifiers

/// A document going with the next message (`composerFiles`): a PDF, a log, source, anything.
/// Over the gateway protocol it's uploaded (`file.attach` / `pdf.attach` / `media.attach_bytes`); the API server has
/// no upload, so its text goes inline.
nonisolated struct FileAttachment: Identifiable, Equatable, Sendable {
    let id = UUID()
    var name: String
    var data: Data

    /// The app takes files up to this size (`FileUpload.appLimit`).
    static let maximumSize = FileUpload.appLimit

    var isPDF: Bool {
        UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .pdf) ?? false
    }

    var isVideo: Bool {
        if FileUpload.videoExtension(for: name) != nil { return true }
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    var symbol: String {
        if isVideo { return "video.fill" }
        return isPDF ? "doc.richtext.fill" : "doc.text"
    }

    var mimeType: String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    var dataURL: String {
        "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    /// The file as text for the API server, or `nil` when it isn't text (or a PDF with a text layer).
    var inlineText: String? {
        guard !isVideo else { return nil }
        if isPDF {
            guard let text = PDFDocument(data: data)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\u{0}") else { return nil }
        return text
    }

    /// A video must never be downgraded to a document or inlined as text.
    func validate(usesGateway: Bool, fromPhotos: Bool = false) throws {
        if fromPhotos || isVideo {
            guard usesGateway else { throw LoadError.videoNeedsGateway }
            guard FileUpload.videoExtension(for: name) != nil else { throw LoadError.unsupportedVideo(name) }
            guard !data.isEmpty else { throw LoadError.unreadable(name) }
        } else if !usesGateway, inlineText == nil {
            throw LoadError.needsGateway(name)
        }
    }

    enum LoadError: LocalizedError {
        case tooLarge(String)
        case unreadable(String)
        case notDownloaded(String)
        case videoNeedsGateway
        case unsupportedVideo(String)
        case needsGateway(String)

        var errorDescription: String? {
            switch self {
            case .videoNeedsGateway: String(localized: "Connect to a Hermes server to send videos.")
            case .unsupportedVideo(let name):
                String(localized: "“\(name)” isn't a supported video format. Try an MP4 or MOV file.")
            case .needsGateway(let name):
                String(localized: "“\(name)” isn't text. Connect to a Hermes server to send other files.")
            case .tooLarge(let name): String(localized: "“\(name)” is too large to send. Files can be up to 20 MB.")
            case .unreadable(let name): String(localized: "“\(name)” couldn't be read.")
            case .notDownloaded(let name): String(localized: "“\(name)” couldn't be downloaded. Check your connection and attach it again.")
            }
        }
    }

    private static let logger = Logger(subsystem: "co.caffeinatedcode.hermes", category: "composer")

    /// Whether a file URL looks like a video attachment by suffix or uniform type.
    static func isVideoURL(_ url: URL) -> Bool {
        if FileUpload.videoExtension(for: url.lastPathComponent) != nil { return true }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    /// Dedicated temporary folder for local pre-send video staging copies.
    static func videoStagingDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HermesVideoTrim", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Deletes a temporary video staging file if present.
    static func removeTemporaryFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Copies a picked video from Photos or Files into a temporary staging file via coordinated
    /// read without reading large originals into memory, allowing sources over 20 MB to be trimmed.
    static func copyVideoToTemporaryFile(
        _ url: URL,
        preferredExtension: String? = nil
    ) throws -> (tempURL: URL, name: String, fileSize: Int64) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey])
        let isFolder = values?.isDirectory == true
        let originalName = FileUpload.uploadName(url.lastPathComponent, isFolder: isFolder)
        guard !isFolder else { throw LoadError.unreadable(originalName) }

        let chosenExt: String = {
            if let valid = FileUpload.videoExtension(for: originalName) { return valid }
            if let preferred = preferredExtension?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !preferred.isEmpty {
                return preferred
            }
            let raw = url.pathExtension.lowercased()
            return raw.isEmpty ? "mov" : raw
        }()

        let displayName: String = {
            if FileUpload.videoExtension(for: originalName) != nil {
                return originalName
            }
            let stem = (originalName as NSString).deletingPathExtension
            let cleanStem = stem.isEmpty ? "video" : stem
            return "\(cleanStem).\(chosenExt)"
        }()

        let stagingDir: URL
        do {
            stagingDir = try videoStagingDirectory()
        } catch {
            throw LoadError.unreadable(displayName)
        }
        let destination = stagingDir.appendingPathComponent("source-\(UUID().uuidString).\(chosenExt)")

        var outcome: Result<Int64, LoadError> = .failure(.unreadable(displayName))
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: readable, to: destination)
                let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                if size > 0 {
                    outcome = .success(size)
                } else {
                    try? FileManager.default.removeItem(at: destination)
                    outcome = .failure(.unreadable(displayName))
                }
            } catch {
                try? FileManager.default.removeItem(at: destination)
                outcome = .failure(.unreadable(displayName))
            }
        }
        if let coordinationError {
            try? FileManager.default.removeItem(at: destination)
            logger.error("attach: a picked video couldn't be read (\(coordinationError.domain, privacy: .public) \(coordinationError.code, privacy: .public))")
            throw values?.isUbiquitousItem == true ? LoadError.notDownloaded(displayName) : LoadError.unreadable(displayName)
        }
        let fileSize = try outcome.get()
        return (destination, displayName, fileSize)
    }

    /// Reads a file the person picked, inside its security scope.
    static func load(_ url: URL) throws -> FileAttachment {
        let read = try read(url, limit: maximumSize)
        return FileAttachment(name: read.name, data: read.data)
    }

    /// A picked file's name and contents, up to `limit` bytes when there is one.
    ///
    /// The read is coordinated: a file in iCloud Drive or another provider's folder may not be on
    /// the device yet, and only a coordinated read downloads it first (`Data(contentsOf:)` on it
    /// fails). A package or folder (a Pages document) is read as a zip of it.
    static func read(_ url: URL, limit: Int? = nil) throws -> (name: String, data: Data) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .fileSizeKey])
        let isFolder = values?.isDirectory == true
        let name = FileUpload.uploadName(url.lastPathComponent, isFolder: isFolder)
        if FileUpload.isOver(values?.fileSize, limit: limit) { throw LoadError.tooLarge(name) }

        var outcome: Result<Data, LoadError> = .failure(.unreadable(name))
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: isFolder ? .forUploading : [], error: &coordinationError) { readable in
            if FileUpload.isOver(try? readable.resourceValues(forKeys: [.fileSizeKey]).fileSize, limit: limit) {
                outcome = .failure(.tooLarge(name))
                return
            }
            guard let data = try? Data(contentsOf: readable) else { return }
            if FileUpload.isOver(data.count, limit: limit) {
                outcome = .failure(.tooLarge(name))
            } else {
                outcome = .success(data)
            }
        }
        if let coordinationError {
            // Logged as domain and code: the description carries the file's path.
            logger.error("attach: a picked file couldn't be read (\(coordinationError.domain, privacy: .public) \(coordinationError.code, privacy: .public))")
            throw values?.isUbiquitousItem == true ? LoadError.notDownloaded(name) : LoadError.unreadable(name)
        }
        return (name, try outcome.get())
    }
}
