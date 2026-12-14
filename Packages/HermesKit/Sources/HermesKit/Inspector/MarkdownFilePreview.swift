import Foundation

/// Pure decisions for rendering Markdown files in the Inspector's File tab
/// (`docs/inspector.md` §2).
///
/// Kept in HermesKit so file-extension matching, size/line fallback thresholds, and safe
/// relative-image path resolution are unit-tested without launching SwiftUI.
public enum MarkdownFilePreview {
    /// How a Markdown file is shown in the File tab.
    public enum Mode: String, CaseIterable, Sendable, Hashable {
        /// Read-only rendered Markdown (`MarkdownView`).
        case preview
        /// Editable raw Markdown source (`CodeTextView`).
        case source
    }

    /// Why a Markdown file falls back to source mode instead of rendering.
    public enum FallbackReason: Sendable, Hashable {
        /// The gateway truncated the file at its 512 KB read cap, so fences or tables may be cut.
        case truncated
        /// The file's UTF-8 byte length exceeds `maxRenderBytes`.
        case tooLargeBytes(actual: Int, limit: Int)
        /// The file's line count exceeds `maxRenderLines`.
        case tooManyLines(actual: Int, limit: Int)
    }

    /// Extensions recognised as Markdown files (lowercased, without leading dot).
    /// `.mdx` is intentionally excluded because JSX imports and components do not render cleanly
    /// as CommonMark/GFM prose.
    public static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]

    /// Maximum UTF-8 size rendered in Preview mode (512 KB, matching `/api/fs/read-text`'s cap).
    public static let maxRenderBytes = 512 * 1024

    /// Maximum logical line count rendered in Preview mode, guarding eager SwiftUI block layout
    /// against stalling on multi-thousand-line lists or logs.
    public static let maxRenderLines = 5_000

    /// Picture extensions allowed when resolving relative image paths inside a Markdown file.
    private static let pictureExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp",
    ]

    /// Whether `path` names a Markdown file by its extension (case-insensitive).
    /// Hidden dotfiles like `.md` and folder names like `notes.md/readme` return `false`.
    public static func isMarkdownFile(path: String) -> Bool {
        var name = Substring(path)
        if let slash = name.lastIndex(of: "/") { name = name[name.index(after: slash)...] }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return extensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// Counts logical lines in `text` (at least 1 for non-empty text, 0 for empty).
    public static func lineCount(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var lines = 1
        for byte in text.utf8 where byte == 10 {
            lines += 1
        }
        return lines
    }

    /// Returns a fallback reason when `text` should stay in source mode instead of rendering,
    /// or `nil` when it is safe to render.
    public static func fallbackReason(
        text: String,
        isTruncated: Bool,
        maxBytes: Int = maxRenderBytes,
        maxLines: Int = maxRenderLines
    ) -> FallbackReason? {
        if isTruncated { return .truncated }
        let bytes = text.utf8.count
        if bytes > maxBytes { return .tooLargeBytes(actual: bytes, limit: maxBytes) }
        let lines = lineCount(in: text)
        if lines > maxLines { return .tooManyLines(actual: lines, limit: maxLines) }
        return nil
    }

    /// Resolves the actual display mode for a loaded file in the File tab.
    public static func effectiveMode(
        path: String,
        requested: Mode,
        text: String,
        isTruncated: Bool,
        isBinary: Bool,
        maxBytes: Int = maxRenderBytes,
        maxLines: Int = maxRenderLines
    ) -> Mode {
        guard requested == .preview, !isBinary, isMarkdownFile(path: path) else { return .source }
        guard fallbackReason(text: text, isTruncated: isTruncated, maxBytes: maxBytes, maxLines: maxLines) == nil else {
            return .source
        }
        return .preview
    }

    /// Resolves a relative image `source` (such as `diagrams/flow.png` or `./hero.png`) against
    /// `documentPath`'s parent folder on the gateway, enforcing the same boundary as
    /// `PreviewFileAccess`: stays inside the document's folder, rejects `..` traversal, rejects
    /// hidden path components (`.ssh`, `.env`), rejects documents at the disk root (`/README.md`),
    /// and accepts only picture extensions.
    ///
    /// Returns `nil` for URLs with schemes, absolute/home paths (handled by `GatewayFileLink`),
    /// non-image files, or any unsafe path.
    public static func resolveRelativeImagePath(_ source: String, relativeToDocumentPath documentPath: String) -> String? {
        var raw = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        // Strip optional query/fragment before checking scheme and extension.
        if let cut = raw.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            raw = String(raw[..<cut])
        }
        guard !raw.isEmpty else { return nil }
        // Absolute, home, or protocol-relative paths are not relative to the document.
        guard !raw.hasPrefix("/"), !raw.hasPrefix("~") else { return nil }
        // Any scheme (`http:`, `https:`, `data:`, `file:`, `hermesapp:`) is not a relative path.
        let firstSlash = raw.firstIndex(of: "/") ?? raw.endIndex
        if let colon = raw.firstIndex(of: ":"), colon < firstSlash { return nil }

        let decoded = raw.removingPercentEncoding ?? raw
        guard !decoded.hasPrefix("/"), !decoded.hasPrefix("~") else { return nil }

        var cleaned: [Substring] = []
        for part in decoded.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." { continue }
            // Never step up (`..`) or enter hidden files/folders (`.git`, `.ssh`).
            if part == ".." || part.hasPrefix(".") { return nil }
            cleaned.append(part)
        }
        guard let fileName = cleaned.last,
              let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex,
              pictureExtensions.contains(fileName[fileName.index(after: dot)...].lowercased())
        else { return nil }

        guard let parent = safeParentDirectory(of: documentPath) else { return nil }
        return parent + "/" + cleaned.joined(separator: "/")
    }

    /// Parent directory of `documentPath`, or `nil` if the file has no folder or sits at `/`.
    private static func safeParentDirectory(of documentPath: String) -> String? {
        let trimmed = documentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.lastIndex(of: "/") else { return nil }
        let parent = String(trimmed[..<slash])
        // Refuse disk root (`/README.md` -> parent "") so relative paths never open the whole disk.
        guard !parent.isEmpty else { return nil }
        return parent
    }
}
