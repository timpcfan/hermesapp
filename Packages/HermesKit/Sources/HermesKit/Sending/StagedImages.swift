import Foundation

/// Photos, PDF pages and videos staged for the next prompt (`image.attach_bytes`, `pdf.attach`,
/// `media.attach_bytes`). The legacy dispatcher keeps them for whichever prompt comes next, so media staged
/// for a prompt it refused, or one that never went, ride on the next message: the app sends them
/// again with this one later, so they went twice, or with a message they weren't for. They're
/// taken back (`image.detach`, by path) unless the prompt may have them (`docs/chat.md` §4c).
/// The session authority only stages a photo; it goes with the prompt that names it in
/// `attachments` (`references`), and with no other.
public struct StagedImages: Sendable, Equatable {
    public private(set) var paths: [String] = []
    /// Each staged photo as `{path, mime}`, the shape a prompt's `attachments` takes.
    public private(set) var references: [JSONValue] = []

    public init() {}

    public var isEmpty: Bool { paths.isEmpty }

    /// Only the authority takes explicit references. A legacy session holds clips for its next
    /// turn, so a new runtime needs the bytes again and a refused turn needs `image.detach`.
    public private(set) var videoAuthority: Bool?
    private var videoName: String?

    public func checkVideoRoute(sessionAuthority: Bool) throws {
        if let videoAuthority, let videoName, videoAuthority != sessionAuthority {
            throw FileRefusal(name: videoName, reason: .videoUnconfirmed, message: "")
        }
    }

    /// One native video upload (`gateway/session_images.py`, `tui_gateway/methods_prompt.py`).
    /// It contributes no text or `@file:` reference to the prompt.
    public mutating func attachVideo(
        name: String, data: Data, scope: [String: JSONValue], sessionAuthority: Bool,
        isolation: isolated (any Actor)? = #isolation,
        request: (SessionCall) async throws -> JSONValue
    ) async throws {
        try checkVideoRoute(sessionAuthority: sessionAuthority)
        guard let ext = FileUpload.videoExtension(for: name), !data.isEmpty else {
            throw FileRefusal(name: name, reason: .videoRejected, message: "")
        }
        guard data.count <= FileUpload.appLimit else {
            throw FileRefusal(name: name, reason: .tooLarge(cap: "20 MB"), message: "")
        }
        var params = scope
        params["content_base64"] = .string(data.base64EncodedString())
        params["filename"] = .string(name)
        params["ext"] = .string(ext)
        let result: JSONValue
        do {
            result = try await request(SessionCall(method: "media.attach_bytes", params: params))
        } catch {
            guard let refusal = FileRefusal(name: name, refusing: error) else { throw error }
            switch refusal.reason {
            case .notSupported: throw FileRefusal(name: name, reason: .videoUnsupported, message: "")
            case .other: throw FileRefusal(name: name, reason: .videoRejected, message: "")
            default: throw refusal
            }
        }
        guard result["attached"] == .bool(true), let path = result["path"]?.stringValue,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FileRefusal(name: name, reason: .videoUnconfirmed, message: "")
        }
        // Even a misidentified clip can already be queued on the legacy dispatcher.
        paths.append(path)
        let mime = result["mime"]?.stringValue
        guard result["kind"] == .string("video"), result["bytes"] == .number(Double(data.count)),
              !sessionAuthority || mime?.hasPrefix("video/") == true else {
            throw FileRefusal(name: name, reason: .videoUnconfirmed, message: "")
        }
        if sessionAuthority, let mime {
            references.append(.object(["path": .string(path), "mime": .string(mime)]))
        }
        videoAuthority = sessionAuthority
        videoName = name
    }

    /// Notes what an attach staged: `{path}` for a photo, `{pages: [{path}]}` for a PDF's pages.
    public mutating func staged(_ result: JSONValue) {
        record(result)
        if case .array(let pages)? = result["pages"] {
            for page in pages { record(page) }
        }
    }

    private mutating func record(_ result: JSONValue) {
        guard let path = result["path"]?.stringValue, !path.isEmpty else { return }
        paths.append(path)
        if let mime = result["mime"]?.stringValue {
            references.append(.object(["path": .string(path), "mime": .string(mime)]))
        }
    }

    /// Whether a send that failed with `error` leaves them staged for nothing: the prompt never
    /// went, or Hermes answered it with a refusal (which leaves them staged; the gateway's busy
    /// refusal removes them itself, and taking back what's gone does nothing). Not when the
    /// answer was lost: the prompt may have them.
    public static func takeBack(after error: any Error, promptSent: Bool) -> Bool {
        guard promptSent else { return true }
        return error is GatewayRPCError
    }
}
