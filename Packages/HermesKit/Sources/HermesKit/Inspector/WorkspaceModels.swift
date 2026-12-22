import Foundation

// The Inspector's Files, File and Changes tabs (`docs/inspector.md` §2), over the backend's
// `/api/fs/*` and `/api/git/*` (`hermes_cli/web_routers/files.py`, `git.py`). File contents are
// the person's: never log them.

/// One entry of a folder (`GET /api/fs/list`). The gateway hides `node_modules`, `.git` and
/// sensitive files.
public struct WorkspaceEntry: Sendable, Hashable, Identifiable {
    public var name: String
    public var path: String
    public var isDirectory: Bool
    public var id: String { path }

    public init(name: String, path: String, isDirectory: Bool) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
    }
}

/// A folder's listing; `error` is the errno name (`ENOENT`, `EACCES`) when it couldn't be read.
public struct WorkspaceListing: Sendable, Hashable {
    public var entries: [WorkspaceEntry]
    public var error: String?

    init(json: JSONValue) {
        let entries: [WorkspaceEntry] = json["entries"].items.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            return WorkspaceEntry(name: row["name"]?.stringValue ?? ProjectPath.lastComponent(path), path: path,
                                  isDirectory: row["isDirectory"]?.boolValue ?? false)
        }
        self.init(entries: entries, error: json["error"]?.stringValue)
    }

    public init(entries: [WorkspaceEntry], error: String? = nil) {
        self.entries = entries
        self.error = error
    }
}

/// A text file (`GET /api/fs/read-text`): the first 512 KB when it's bigger (`truncated`).
public struct WorkspaceText: Sendable, Hashable {
    public var path: String
    public var text: String
    /// The gateway's language name for highlighting ("typescript", "python", "text").
    public var language: String
    public var mimeType: String
    public var byteSize: Int
    public var truncated: Bool
    public var binary: Bool

    public init(path: String, text: String, language: String = "text", mimeType: String = "text/plain", byteSize: Int = 0,
                truncated: Bool = false, binary: Bool = false) {
        self.path = path
        self.text = text
        self.language = language
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.truncated = truncated
        self.binary = binary
    }

    init(json: JSONValue, path: String) {
        self.init(
            path: json["path"]?.stringValue ?? path,
            text: json["text"]?.stringValue ?? "",
            language: json["language"]?.stringValue ?? "text",
            mimeType: json["mimeType"]?.stringValue ?? "text/plain",
            byteSize: json["byteSize"]?.truncatedIntValue ?? 0,
            truncated: json["truncated"]?.boolValue ?? false,
            binary: json["binary"]?.boolValue ?? false
        )
    }
}

/// A repository's working tree (`GET /api/git/status`): the branch and each changed file.
public struct GitWorkingTree: Sendable, Hashable {
    public struct File: Sendable, Hashable {
        public var path: String
        public var staged: Bool
        public var unstaged: Bool
        public var untracked: Bool
        public var conflicted: Bool

        /// The letter the tree shows: A for new, M for changed, U for conflicted.
        public var letter: String {
            if conflicted { return "U" }
            if untracked { return "A" }
            return "M"
        }
    }

    public var branch: String?
    public var defaultBranch: String?
    public var ahead: Int
    public var behind: Int
    public var changed: Int
    public var added: Int
    public var removed: Int
    /// Paths relative to the repository root.
    public var files: [File]

    init?(json: JSONValue) {
        guard case .object = json else { return nil }
        branch = json["branch"]?.stringValue
        defaultBranch = json["defaultBranch"]?.stringValue
        ahead = json["ahead"]?.truncatedIntValue ?? 0
        behind = json["behind"]?.truncatedIntValue ?? 0
        changed = json["changed"]?.truncatedIntValue ?? 0
        added = json["added"]?.truncatedIntValue ?? 0
        removed = json["removed"]?.truncatedIntValue ?? 0
        files = json["files"].items.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            return File(path: path, staged: row["staged"]?.boolValue ?? false, unstaged: row["unstaged"]?.boolValue ?? false,
                        untracked: row["untracked"]?.boolValue ?? false, conflicted: row["conflicted"]?.boolValue ?? false)
        }
    }

    /// A file's status by its path relative to the root.
    public func file(_ relativePath: String) -> File? {
        files.first { $0.path == relativePath }
    }
}

/// Which changes Changes shows (`GET /api/git/review/list?scope=`).
public enum ReviewScope: String, Sendable, Hashable, CaseIterable {
    /// Since the turn started: the gateway diffs from the commit recorded then.
    case lastTurn
    /// The branch since it left its base.
    case branch
    /// What isn't committed (staged and not).
    case uncommitted
}

/// One changed file in a review (`changeRow`).
public struct ReviewFile: Sendable, Hashable, Identifiable {
    public var path: String
    public var added: Int
    public var removed: Int
    /// `M`, `A`, `D`, `R`, `?` (new, untracked), `U` (conflicted).
    public var status: String
    public var staged: Bool
    public var id: String { path }

    public init(path: String, added: Int, removed: Int, status: String, staged: Bool) {
        self.path = path
        self.added = added
        self.removed = removed
        self.status = status
        self.staged = staged
    }

    /// The letter the row shows: new files read as A.
    public var letter: String { status == "?" ? "A" : status }
}

public struct ReviewList: Sendable, Hashable {
    public var files: [ReviewFile]
    /// The base commit the scope diffs against, when it has one.
    public var base: String?

    init(json: JSONValue) {
        files = json["files"].items.compactMap { row in
            guard let path = row["path"]?.stringValue else { return nil }
            return ReviewFile(path: path, added: row["added"]?.truncatedIntValue ?? 0,
                              removed: row["removed"]?.truncatedIntValue ?? 0,
                              status: row["status"]?.stringValue ?? "M", staged: row["staged"]?.boolValue ?? false)
        }
        base = json["base"]?.stringValue
    }

    public init(files: [ReviewFile], base: String? = nil) {
        self.files = files
        self.base = base
    }

    public var added: Int { files.reduce(0) { $0 + $1.added } }
    public var removed: Int { files.reduce(0) { $0 + $1.removed } }
}

/// Whether a pull request can be made, and the branch's open one (`GET /api/git/review/ship-info`).
public struct ShipInfo: Sendable, Hashable {
    public var ghReady: Bool
    public var pullRequestURL: URL?
    public var pullRequestNumber: Int?
    /// `OPEN`, `MERGED` or `CLOSED`.
    public var pullRequestState: String?

    /// The branch has a pull request still open (Create Pull Request opens it instead).
    public var openPullRequest: URL? {
        pullRequestState?.uppercased() == "OPEN" ? pullRequestURL : nil
    }

    init(json: JSONValue) {
        ghReady = json["ghReady"]?.boolValue ?? false
        pullRequestURL = json["pr"]?["url"]?.stringValue.flatMap(URL.init(string:))
        pullRequestNumber = json["pr"]?["number"]?.truncatedIntValue
        pullRequestState = json["pr"]?["state"]?.stringValue
    }
}

/// `gh` on the gateway (`GET /api/git/gh-auth`).
public struct GitHubAuth: Sendable, Hashable {
    public var available: Bool
    public var authenticated: Bool
}

/// Font size presets for macOS code views in the Inspector (`docs/inspector.md` §4).
/// Defaults to `.standard` (12.5 pt) so existing appearance does not change until chosen.
public enum InspectorCodeSize: String, CaseIterable, Identifiable, Sendable {
    case compact, standard, comfortable

    public static let defaultSize: InspectorCodeSize = .standard

    public var id: String { rawValue }

    public var pointSize: Double {
        switch self {
        case .compact: 12.0
        case .standard: 12.5
        case .comfortable: 14.0
        }
    }
}

/// Where the Mac Inspector opens (`docs/inspector.md` §1). The default panel floats over the chat.
public enum InspectorPresentationMode: String, CaseIterable, Identifiable, Sendable {
    case panel, window

    public static let defaultMode: InspectorPresentationMode = .panel

    public var id: String { rawValue }
}

/// Routing, sizing and visibility for the Inspector (`docs/inspector.md` §1).
public enum InspectorWindowRouting {
    public enum Command: Sendable, Equatable {
        case toggle
        case toolbarTap
        case openAddress
        case showTerminal
        case selectTab
        case hermesAutoOpen
    }

    public enum Route: Sendable, Equatable {
        /// Toggle the main window's panel.
        case togglePanel
        /// Show the main window's panel.
        case presentPanel
        /// Separate window mode (⌥⌘I): close the window if open, else open and front it.
        case openOrCloseWindow
        /// Separate window mode: open or front the window, optionally keeping focus in the chat.
        case openAndFrontWindow(stealFocus: Bool)
    }

    public static let defaultWindowWidth: Double = 860
    public static let defaultWindowHeight: Double = 700
    public static let minWindowWidth: Double = 480
    public static let minWindowHeight: Double = 360

    /// Routes an Inspector command according to the active presentation mode.
    public static func route(_ command: Command, mode: InspectorPresentationMode) -> Route {
        switch mode {
        case .panel:
            switch command {
            case .toggle, .toolbarTap:
                return .togglePanel
            case .openAddress, .showTerminal, .selectTab, .hermesAutoOpen:
                return .presentPanel
            }
        case .window:
            switch command {
            case .toggle:
                return .openOrCloseWindow
            case .toolbarTap, .openAddress, .showTerminal, .selectTab:
                return .openAndFrontWindow(stealFocus: true)
            case .hermesAutoOpen:
                return .openAndFrontWindow(stealFocus: false)
            }
        }
    }

    /// Whether the main window hosts the panel.
    public static func docksInspectorInMainWindow(usesPanel: Bool, mode: InspectorPresentationMode) -> Bool {
        usesPanel && mode == .panel
    }

    /// Only an open overlay takes the chat's Escape shortcut. Sheets and separate windows don't.
    public static func mainWindowReportsInspectorOpen(usesPanel: Bool, isPresented: Bool, mode: InspectorPresentationMode) -> Bool {
        isPresented && docksInspectorInMainWindow(usesPanel: usesPanel, mode: mode)
    }

    /// Narrow Mac panels fill the chat. Elsewhere the overlay keeps the panel's ideal width
    /// and window-relative limit, shrinking further when the chat has less room.
    public static func overlayMaxWidth(windowWidth: Double, isMac: Bool) -> Double {
        guard windowWidth > 0 else { return 600 }
        if isMac, windowWidth < WindowLayout.inspectorCutoff { return .infinity }
        return min(600, max(380, windowWidth * 0.6))
    }

    /// Whether a separate Inspector window counts as on screen for `InspectorModel.placement`
    /// (answering Hermes `preview.read` / `preview.act` / `terminal.read` instead of returning 4404).
    public static func popupWindowIsVisible(isOpen: Bool, isMinimized: Bool) -> Bool {
        isOpen && !isMinimized
    }

    /// One reading of a chat's Inspector requests: the chat they belong to, plus the requests.
    public struct RequestSignal: Sendable, Equatable {
        public var chat: UUID
        public var presentID: UUID?
        public var hideCount: Int

        public init(chat: UUID, presentID: UUID?, hideCount: Int) {
            self.chat = chat
            self.presentID = presentID
            self.hideCount = hideCount
        }
    }

    /// Whether a change between two readings is a request to act on. Switching chats swaps the whole
    /// `InspectorModel`, so the next chat's pending request differs from the previous one's without
    /// anyone asking: that is not a new request, and must not open or close the separate window.
    public static func isNewRequest(from old: RequestSignal, to new: RequestSignal) -> Bool {
        old.chat == new.chat && (old.presentID != new.presentID || old.hideCount != new.hideCount)
    }
}

/// Pure layout and sizing helpers for the Inspector's code editor and file panel
/// (`docs/inspector.md` §1, §4).
public enum InspectorCodeLayout {
    /// Minimum panel width (pt) at which a File tab automatically shows the project tree beside
    /// the editor. Below this width the tree starts collapsed and can be toggled manually.
    public static let autoFileTreeWidth: Double = 760
    public static let minFileTreeWidth: Double = 176
    public static let maxFileTreeWidth: Double = 240
    public static let fileTreeWidthFraction: Double = 0.28
    /// Line-height multiplier for code in the Inspector, relaxed from 1.25× to 1.40× for denser
    /// CJK and Markdown readability.
    public static let lineHeightMultiplier: Double = 1.40
    /// Horizontal text container inset on macOS (pt, each side).
    public static let macTextContainerInsetWidth: Double = 4
    /// Line fragment padding on macOS (pt, each side).
    public static let macLineFragmentPadding: Double = 2

    /// Whether the side-by-side file tree should show for `panelWidth`, letting a manual toggle
    /// override the automatic threshold.
    public static func showsFileTree(panelWidth: Double, manualOverride: Bool?) -> Bool {
        manualOverride ?? (panelWidth >= autoFileTreeWidth)
    }

    /// Side-by-side file tree width clamped to `[176, 240]` pt at 28% of the panel width.
    public static func fileTreeWidth(forPanelWidth panelWidth: Double) -> Double {
        min(maxFileTreeWidth, max(minFileTreeWidth, panelWidth * fileTreeWidthFraction))
    }

    /// Line height in points for a font whose natural glyph height is `glyphHeight`.
    public static func lineHeight(glyphHeight: Double) -> Double {
        glyphHeight * lineHeightMultiplier
    }

    /// Content width for an unwrapped code view: the viewport, or the widest laid-out line plus its
    /// container insets, rounded up so the last glyph isn't clipped.
    ///
    /// `UITextView` clamps `contentSize.width` to its bounds when long lines extend past the
    /// viewport, so the iOS editor assigns this width itself to keep long lines horizontally
    /// scrollable while short lines stay put.
    public static func codeContentWidth(lineWidth: Double, viewportWidth: Double, leadingInset: Double, trailingInset: Double) -> Double {
        max(viewportWidth, ceil(lineWidth + leadingInset + trailingInset))
    }

    /// UIKit reports a sorted UTF-16 range, even when Shift or a selection handle moves backwards.
    public struct Selection {
        private var range = NSRange(location: 0, length: 0)
        public private(set) var activeOffset = 0

        public init() {}

        public mutating func update(to next: NSRange) {
            guard next != range else { return }
            // The fixed endpoint can switch sides when the selection crosses its anchor.
            let anchoredAtEnd = next.upperBound == range.upperBound || next.upperBound == range.location
            activeOffset = anchoredAtEnd ? next.location : next.upperBound
            range = next
        }

        /// Show both ends of a short match. For a larger selection, follow the moving end.
        public func revealRect(start: CGRect, end: CGRect, viewport: CGSize, gutter: CGFloat) -> CGRect {
            let both = start.union(end)
            let fits = both.width + gutter <= viewport.width && both.height <= viewport.height
            let target = fits ? both : (activeOffset == range.location ? start : end)
            let dx = min(24, max(0, (viewport.width - gutter - target.width) / 2))
            let dy = min(24, max(0, (viewport.height - target.height) / 2))
            var rect = target.insetBy(dx: -dx, dy: -dy)
            rect.origin.x -= gutter
            rect.size.width += gutter
            return rect
        }
    }

    /// macOS line-number ruler width for `lineCount` lines (`digits * 7 + 12`, minimum 2 digits).
    public static func macGutterThickness(lineCount: Int) -> Double {
        let digits = max(2, String(max(1, lineCount)).count)
        return Double(digits) * 7 + 12
    }

    /// Maximum title width (pt) for an `InspectorTabChip` so long filenames don't crowd sibling tabs.
    public static func tabChipMaxTitleWidth(tabCount: Int) -> Double {
        tabCount > 1 ? 160 : 260
    }

    /// Splits a relative file path into its optional leading directory (including the trailing `/`)
    /// and file name so the header can keep the file name intact while middle-truncating folders.
    public static func splitRelativePath(_ relativePath: String) -> (directory: String?, fileName: String) {
        let trimmed = relativePath.hasSuffix("/") && relativePath.count > 1
            ? String(relativePath.dropLast())
            : relativePath
        guard let slash = trimmed.lastIndex(of: "/") else {
            return (nil, trimmed)
        }
        let directory = String(trimmed[...slash])
        let fileName = String(trimmed[trimmed.index(after: slash)...])
        if fileName.isEmpty {
            return (nil, trimmed)
        }
        return (directory, fileName)
    }

    /// UTF-16 start offset of each 1-based line in `string`.
    public static func lineStarts(in string: String) -> [Int] {
        var starts = [0]
        for (index, unit) in string.utf16.enumerated() where unit == 10 {
            starts.append(index + 1)
        }
        return starts
    }

    /// The UTF-16 range of a 1-based logical line for background highlighting.
    ///
    /// Excludes a trailing newline when the line has content so wrapped multi-fragment lines tint
    /// every visual fragment without spilling onto the next line. Returns `nil` when `line` is out
    /// of bounds or sits at the empty extra line after a trailing newline (`start == textLength`).
    public static func highlightRange(forLine line: Int, in string: String, lineStarts: [Int]) -> NSRange? {
        guard line >= 1, line - 1 < lineStarts.count else { return nil }
        let nsString = string as NSString
        let textLength = nsString.length
        let start = lineStarts[line - 1]
        guard start < textLength else { return nil }
        let end = line < lineStarts.count ? lineStarts[line] : textLength
        guard end > start else { return nil }
        let trimmedEnd = (end > start + 1 && nsString.character(at: end - 1) == 10) ? end - 1 : end
        return NSRange(location: start, length: trimmedEnd - start)
    }
}
