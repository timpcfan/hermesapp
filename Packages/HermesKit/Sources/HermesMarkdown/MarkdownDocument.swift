import Foundation
import Markdown

/// A fenced code block's opening mark: its marker, run length and up to three leading spaces.
fileprivate struct FenceMark: Equatable {
    var marker: UInt8
    var length: Int
    var indent: Int
}

/// One line read as a potential fence opener or closer, following CommonMark: up to three spaces
/// of indentation, three or more backticks or tildes, then an info string (for a backtick fence,
/// it may not contain a backtick). A closing fence has nothing but whitespace after its run.
fileprivate struct FenceLine {
    var marker: UInt8
    var length: Int
    var indent: Int
    var trailingWhitespace: Bool
    var infoHasBacktick: Bool

    var isOpening: Bool { marker != UInt8(ascii: "`") || !infoHasBacktick }

    func closes(_ open: FenceMark) -> Bool {
        marker == open.marker && length >= open.length && trailingWhitespace
    }
}

fileprivate func fenceLine<Bytes: Collection>(_ bytes: Bytes) -> FenceLine? where Bytes.Element == UInt8 {
    var index = bytes.startIndex
    var indent = 0
    while index < bytes.endIndex, bytes[index] == UInt8(ascii: " "), indent < 4 {
        indent += 1
        index = bytes.index(after: index)
    }
    guard indent <= 3, index < bytes.endIndex else { return nil }
    let marker = bytes[index]
    guard marker == UInt8(ascii: "`") || marker == UInt8(ascii: "~") else { return nil }
    var length = 0
    var run = index
    while run < bytes.endIndex, bytes[run] == marker {
        length += 1
        run = bytes.index(after: run)
    }
    guard length >= 3 else { return nil }
    var trailingWhitespace = true
    var infoHasBacktick = false
    var rest = run
    while rest < bytes.endIndex {
        let byte = bytes[rest]
        if byte == UInt8(ascii: "`") { infoHasBacktick = true }
        if byte != UInt8(ascii: " "), byte != UInt8(ascii: "\t"), byte != UInt8(ascii: "\r") {
            trailingWhitespace = false
        }
        rest = bytes.index(after: rest)
    }
    return FenceLine(
        marker: marker, length: length, indent: indent,
        trailingWhitespace: trailingWhitespace, infoHasBacktick: infoHasBacktick)
}

/// A render-ready, value-typed Markdown tree.
///
/// Built with swift-markdown (cmark-gfm), then flattened into plain enums so
/// SwiftUI can diff it cheaply while a reply is still streaming in.
public struct MarkdownDocument: Hashable, Sendable {
    public var blocks: [MarkdownBlock]

    public init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }

    public init(parsing source: String) {
        // Display math becomes a `math` fence first, so its TeX is never read as Markdown.
        let document = Document(parsing: Self.boundedNesting(DisplayMath.fenced(source)))
        self.blocks = Array(document.children).compactMap(MarkdownBlock.init(markup:))
    }

    /// Deepest block-quote nesting and longest run of emphasis or link marks kept as Markdown.
    static let maxQuoteDepth = 32
    static let maxMarkRun = 128

    /// The source with nesting no reply needs taken out, outside code fences: quote markers past
    /// `maxQuoteDepth` dropped, emphasis and bracket marks past `maxMarkRun` in a row escaped.
    /// Parsing and converting recurse once per level, so thousands of `>` or `*_` from an
    /// injected reply would otherwise run out of stack and stop the app (security scan F31).
    static func boundedNesting(_ source: String) -> String {
        guard source.utf8.count > maxQuoteDepth else { return source }
        var lines: [Substring] = []
        var changed = false
        var fence: FenceMark?
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            if let parsed = fenceLine(line.utf8) {
                if let open = fence {
                    if parsed.marker == open.marker, parsed.length >= open.length, parsed.trailingWhitespace {
                        fence = nil
                    }
                    lines.append(line)
                    continue
                }
                if parsed.marker != UInt8(ascii: "`") || !parsed.infoHasBacktick {
                    fence = FenceMark(marker: parsed.marker, length: parsed.length, indent: parsed.indent)
                    lines.append(line)
                    continue
                }
            }
            guard fence == nil else {
                lines.append(line)
                continue
            }
            var bounded = line
            let prefix = line.prefix { $0 == ">" || $0 == " " || $0 == "\t" }
            if prefix.count(where: { $0 == ">" }) > maxQuoteDepth {
                var markers = ""
                var depth = 0
                for character in prefix {
                    if character == ">" { depth += 1 }
                    if character != ">" || depth <= maxQuoteDepth { markers.append(character) }
                }
                bounded = Substring(markers) + line[prefix.endIndex...]
                changed = true
            }
            if let escaped = escapingLongMarkRuns(bounded) {
                bounded = escaped
                changed = true
            }
            lines.append(bounded)
        }
        return changed ? lines.joined(separator: "\n") : source
    }

    private static func escapingLongMarkRuns(_ line: Substring) -> Substring? {
        guard line.count > maxMarkRun else { return nil }
        var result = ""
        var run = 0
        var changed = false
        for character in line {
            if "*_~[".contains(character) {
                run += 1
                if run > maxMarkRun {
                    result.append("\\")
                    changed = true
                }
            } else {
                run = 0
            }
            result.append(character)
        }
        return changed ? Substring(result) : nil
    }

    public var isEmpty: Bool { blocks.isEmpty }

    /// Where text still arriving can be cut so that its two halves parse to the same blocks as
    /// the whole: after a blank line outside a code fence, before a paragraph that can't belong
    /// to what came before (a list item, a quote, a table row, an indented line or HTML could).
    /// The latest such place; `nil` when there is none.
    public static func streamingCut(in text: String) -> String.Index? {
        var stream = Stream()
        _ = stream.blocks(for: text, parsingTail: false)
        guard stream.cut > 0 else { return nil }
        return text.utf8.index(text.utf8.startIndex, offsetBy: stream.cut)
    }

    fileprivate static func startsFreshBlock(_ first: Character) -> Bool {
        first.isLetter || "#`~\"“‘(".contains(first)
    }

    /// Where text after the last closed fenced code block starts, in UTF-8 bytes, following
    /// CommonMark's fence rules (marker, run length and info string), including a closing fence on
    /// the last line without a newline. `nil` when `text` ends inside an open fenced code block.
    static func startAfterClosedFence(_ text: String) -> Int? {
        var text = text
        text.makeContiguousUTF8()
        return text.utf8.withContiguousStorageIfAvailable { bytes -> Int? in
            var open: FenceMark?
            var start = 0
            var afterClosed = 0
            while start <= bytes.count {
                var end = start
                while end < bytes.count, bytes[end] != UInt8(ascii: "\n") { end += 1 }
                if let parsed = fenceLine(bytes[start..<end]) {
                    if let current = open {
                        if parsed.closes(current) {
                            open = nil
                            afterClosed = end == bytes.count ? bytes.count : end + 1
                        }
                    } else if parsed.isOpening {
                        open = FenceMark(marker: parsed.marker, length: parsed.length, indent: parsed.indent)
                    }
                }
                if end == bytes.count { break }
                start = end + 1
            }
            return open == nil ? afterClosed : nil
        } ?? nil
    }

    /// A reply still arriving, parsed as it grows. While it streams only what follows its last
    /// safe cut (`streamingCut`) changes, so what precedes it is parsed once and kept, and the
    /// search for the next cut picks up where the last one stopped: each redraw costs about
    /// the paragraph still arriving, not the whole reply. The blocks are the same as a parse of
    /// the whole text.
    public struct Stream: Sendable {
        private struct OpenFence: Sendable {
            var mark: FenceMark
            var lineStart: Int
            /// First content byte, once the opener line has its newline.
            var contentStart: Int?
        }

        private struct FenceKey: Equatable, Sendable {
            var cut: Int
            var lineStart: Int
        }

        /// A fenced code block still arriving at the end of the tail: its finished lines are kept
        /// as code, so a long block isn't parsed again from its opener on every redraw.
        private struct TailFence: Sendable {
            var cut: Int
            var mark: FenceMark
            var lineStart: Int
            var contentStart: Int
            var language: String?
            var prefixBlocks: [MarkdownBlock]
            /// Up to this raw byte offset the content has been processed into `code`.
            var processed: Int
            /// Where the current raw content line starts.
            var rawLineStart: Int
            /// The code so far, as `MarkdownBlock.codeBlock` wants it (no final newline).
            var code: String
            /// Content lines ended by a newline.
            var lineIndex: Int
            var lineHasOutput: Bool
            /// Whether the newline before this content line is already in `code`.
            var lineSeparatorAdded: Bool
            var indentSkipped: Int
            /// Characters appended to `code` for the current raw line, separator included.
            var lineContribution: Int
            var closed: Bool
            var suffixStart: Int

            /// Processes raw content bytes of an open fence, following cmark's indentation
            /// stripping and line joining. Returns false for tabs or carriage returns, where
            /// cmark's own parse is kept.
            mutating func process(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Bool {
                guard start >= rawLineStart, start <= end, end <= bytes.count else { return false }
                var position = start
                while position < end {
                    if !lineHasOutput {
                        while position < end, indentSkipped < mark.indent, bytes[position] == 32 {
                            indentSkipped += 1
                            position += 1
                        }
                        if position == end { break }
                        if bytes[position] == 0x0A {
                            // An empty content line: only a separator if a line preceded it.
                            if lineIndex > 0, !lineSeparatorAdded {
                                code.append("\n")
                                lineContribution += 1
                            }
                            lineIndex += 1
                            rawLineStart = position + 1
                            lineHasOutput = false
                            lineSeparatorAdded = false
                            indentSkipped = 0
                            lineContribution = 0
                            position += 1
                            continue
                        }
                        if bytes[position] == 0x09 || bytes[position] == 0x0D { return false }
                        if lineIndex > 0, !lineSeparatorAdded {
                            code.append("\n")
                            lineContribution += 1
                        }
                        lineSeparatorAdded = lineIndex > 0
                        lineHasOutput = true
                    }
                    var runEnd = position
                    while runEnd < end {
                        let byte = bytes[runEnd]
                        if byte == 0x0A || byte == 0x09 || byte == 0x0D { break }
                        runEnd += 1
                    }
                    if runEnd > position {
                        let chunk = String(decoding: bytes[position..<runEnd], as: UTF8.self)
                        code.append(chunk)
                        lineContribution += chunk.utf8.count
                    }
                    guard runEnd < end else {
                        position = runEnd
                        break
                    }
                    let special = bytes[runEnd]
                    if special == 0x0A {
                        if fenceLine(bytes[rawLineStart..<runEnd]).map({ $0.closes(mark) }) == true {
                            rollbackCurrentLine()
                            closed = true
                            suffixStart = runEnd + 1
                            processed = suffixStart
                            return true
                        }
                        lineIndex += 1
                        rawLineStart = runEnd + 1
                        lineHasOutput = false
                        lineSeparatorAdded = false
                        indentSkipped = 0
                        lineContribution = 0
                        position = runEnd + 1
                        continue
                    }
                    return false
                }
                // A line of stripped indentation at the end is still an empty content line:
                // cmark gives the line its newline, which the block keeps unless it is the last.
                if !lineHasOutput, lineIndex > 0, rawLineStart < end, !lineSeparatorAdded {
                    code.append("\n")
                    lineContribution += 1
                    lineSeparatorAdded = true
                }
                processed = end
                return true
            }

            /// Removes what the current, unfinished line added to `code`.
            mutating func rollbackCurrentLine() {
                if lineContribution > 0 {
                    let keep = code.utf8.count - lineContribution
                    code = String(decoding: code.utf8.prefix(keep), as: UTF8.self)
                }
                lineHasOutput = false
                lineSeparatorAdded = false
                indentSkipped = 0
                lineContribution = 0
            }
        }

        /// The text last read. Everything this stream knows is about its first `scanned` bytes.
        private var text = ""
        /// The blocks of `text`'s first `cut` bytes, which end at a safe cut.
        private var head: [MarkdownBlock] = []
        fileprivate private(set) var cut = 0
        /// The end of the character after the cut, which decided that the cut is safe: a text that
        /// has another character there (a list item where a paragraph began) can't keep the cut.
        private var decided = 0
        /// Start of the first line not yet scanned; a line boundary.
        private var scanned = 0
        /// The fenced code block open after the complete lines before `scanned`.
        private var fence: OpenFence?
        /// The line at `scanned` follows one or more empty lines, so its first character can make
        /// a safe cut once it has arrived.
        private var afterBlank = false
        private var tailFence: TailFence?
        private var tailFenceUnsupported: FenceKey?

        public init() {}

        /// Whether `text` keeps the part of the last text this stream has already parsed.
        public func continues(_ text: String) -> Bool {
            Self.sharePrefix(text, self.text, bytes: decided)
        }

        /// Whether this stream's last parsed text ends the reply `text` (it may be the whole text
        /// or the text before the last delta, when the reply finished without another redraw).
        public func isFor(_ text: String) -> Bool {
            let count = self.text.utf8.count
            return count == 0 || text.sharesPrefix(with: self.text, bytes: count)
        }

        /// How much of the text this stream has parsed for good, in UTF-8 bytes.
        public var parsedLength: Int { cut }

        /// The blocks of `text`. A text that doesn't keep the part already parsed starts over.
        public mutating func blocks(for text: String) -> [MarkdownBlock] {
            blocks(for: text, parsingTail: true)
        }

        fileprivate mutating func blocks(for text: String, parsingTail: Bool) -> [MarkdownBlock] {
            var text = text
            text.makeContiguousUTF8()
            let previous = self.text
            if !Self.sharePrefix(text, self.text, bytes: decided) {
                self = Stream()
            } else if !Self.sharePrefix(text, self.text, bytes: scanned) {
                // The end changed (a marker held back): the search starts again at the cut,
                // where every fence is closed.
                scanned = cut
                fence = nil
                afterBlank = false
                tailFence = nil
                tailFenceUnsupported = nil
            }
            self.text = text
            let next = text.utf8.withContiguousStorageIfAvailable { advance(over: $0) } ?? nil
            if let next, next.cut > cut {
                head += MarkdownDocument(parsing: Self.slice(text, cut, next.cut)).blocks
                cut = next.cut
                decided = next.decided
                tailFence = nil
                tailFenceUnsupported = nil
            }
            guard parsingTail else { return head }
            let count = text.utf8.count
            guard cut < count else {
                tailFence = nil
                return head
            }
            let blocks = text.utf8.withContiguousStorageIfAvailable { bytes -> [MarkdownBlock]? in
                tailBlocks(over: bytes, count: bytes.count, previous: previous, text: text)
            } ?? nil
            if let blocks { return head + blocks }
            let tail = Self.slice(text, cut, count)
            return head + MarkdownDocument(parsing: tail).blocks
        }

        /// Scans the new complete lines from `scanned` for safe cuts and fence state, and looks at
        /// the pending line as far as its first character is settled.
        private mutating func advance(over bytes: UnsafeBufferPointer<UInt8>) -> (cut: Int, decided: Int)? {
            let newline = UInt8(ascii: "\n")
            var latest: (cut: Int, decided: Int)?
            var index = scanned
            while index < bytes.count {
                var lineEnd = index
                while lineEnd < bytes.count, bytes[lineEnd] != newline { lineEnd += 1 }
                guard lineEnd < bytes.count else { break }
                let lineStart = index
                let line = bytes[lineStart..<lineEnd]
                if line.isEmpty {
                    afterBlank = true
                    scanned = lineEnd + 1
                    index = scanned
                    continue
                }
                if afterBlank {
                    if fence == nil,
                       let (character, length) = Self.firstCharacter(in: bytes, at: lineStart, end: lineEnd),
                       MarkdownDocument.startsFreshBlock(character) {
                        latest = (lineStart, lineStart + length)
                    }
                    afterBlank = false
                }
                if let parsed = fenceLine(line) {
                    if let open = fence {
                        if parsed.closes(open.mark) { fence = nil }
                    } else if parsed.isOpening {
                        fence = OpenFence(
                            mark: FenceMark(marker: parsed.marker, length: parsed.length, indent: parsed.indent),
                            lineStart: lineStart, contentStart: lineEnd + 1)
                    }
                }
                scanned = lineEnd + 1
                index = scanned
            }
            if afterBlank, scanned < bytes.count {
                if let (character, length) = Self.firstCharacter(in: bytes, at: scanned, end: bytes.count) {
                    if fence == nil, MarkdownDocument.startsFreshBlock(character) {
                        latest = (scanned, scanned + length)
                    }
                    afterBlank = false
                }
            }
            return latest
        }

        private static func firstCharacter(
            in bytes: UnsafeBufferPointer<UInt8>, at offset: Int, end: Int
        ) -> (Character, Int)? {
            guard offset < end else { return nil }
            let width: Int
            switch bytes[offset] {
            case 0x00...0x7F: width = 1
            case 0xC2...0xDF: width = 2
            case 0xE0...0xEF: width = 3
            case 0xF0...0xF4: width = 4
            default: width = 1
            }
            guard offset + width <= end else { return nil }
            let limit = min(end, offset + max(width, 16))
            let decoded = String(decoding: bytes[offset..<limit], as: UTF8.self)
            guard let character = decoded.first else { return nil }
            return (character, character.utf8.count)
        }

        /// The tail's blocks, keeping an open fenced code block at its end incremental.
        private mutating func tailBlocks(
            over bytes: UnsafeBufferPointer<UInt8>, count: Int, previous: String, text: String
        ) -> [MarkdownBlock]? {
            // Continue an open or just-closed fence before looking at the scanner's fence state:
            // the line that closes it was already consumed by the scanner in this call.
            if let existing = tailFence {
                tailFence = nil
                var fast = existing
                if fast.cut == cut, count >= fast.processed,
                   text.sharesPrefix(with: previous, bytes: fast.processed) {
                    if fast.closed {
                        let suffix = Self.slice(text, fast.suffixStart, count)
                        tailFence = fast
                        return fast.prefixBlocks + [.codeBlock(language: fast.language, code: fast.code)]
                            + (suffix.isEmpty ? [] : MarkdownDocument(parsing: suffix).blocks)
                    }
                    guard fast.process(bytes, from: fast.processed, to: count) else {
                        tailFenceUnsupported = FenceKey(cut: cut, lineStart: fast.lineStart)
                        return nil
                    }
                    if fast.closed {
                        let suffix = Self.slice(text, fast.suffixStart, count)
                        tailFence = fast
                        return fast.prefixBlocks + [.codeBlock(language: fast.language, code: fast.code)]
                            + (suffix.isEmpty ? [] : MarkdownDocument(parsing: suffix).blocks)
                    }
                    if count > fast.rawLineStart,
                       let parsed = fenceLine(bytes[fast.rawLineStart..<count]),
                       parsed.closes(fast.mark) {
                        fast.rollbackCurrentLine()
                        fast.processed = fast.rawLineStart
                        let blocks = fast.prefixBlocks + [.codeBlock(language: fast.language, code: fast.code)]
                        tailFence = fast
                        return blocks
                    }
                    let blocks = fast.prefixBlocks + [.codeBlock(language: fast.language, code: fast.code)]
                    tailFence = fast
                    return blocks
                }
            }
            guard let active = activeOpenFence(over: bytes, count: count) else {
                tailFence = nil
                tailFenceUnsupported = nil
                return nil
            }
            guard let contentStart = active.contentStart else {
                tailFence = nil
                return nil
            }
            let key = FenceKey(cut: cut, lineStart: active.lineStart)
            if tailFenceUnsupported == key { return nil }
            // Seed from a whole parse of the tail once; keep the fast path only when it agrees
            // with that parse exactly (indented or otherwise unusual fences fall back to it).
            let tail = Self.slice(text, cut, count)
            let parsed = MarkdownDocument(parsing: tail).blocks
            guard let last = parsed.last, case .codeBlock(let language, let parsedCode) = last else {
                tailFenceUnsupported = key
                return parsed
            }
            let pendingLine = bytes[scanned..<count]
            let pendingCloser = !pendingLine.isEmpty
                && fenceLine(pendingLine).map { $0.closes(active.mark) } == true
            let contentEnd = pendingCloser ? scanned : count
            var fast = TailFence(
                cut: cut, mark: active.mark, lineStart: active.lineStart, contentStart: contentStart,
                language: language, prefixBlocks: Array(parsed.dropLast()),
                processed: contentStart, rawLineStart: contentStart, code: "",
                lineIndex: 0, lineHasOutput: false, lineSeparatorAdded: false, indentSkipped: 0, lineContribution: 0,
                closed: false, suffixStart: contentEnd)
            guard contentEnd >= contentStart, fast.process(bytes, from: contentStart, to: contentEnd) else {
                tailFenceUnsupported = key
                return parsed
            }
            guard fast.code == parsedCode,
                  Self.fenceMatches(bytes, text: text, cut: cut, active: active, parsed: parsed, fast: fast, count: count)
            else {
                tailFenceUnsupported = key
                return parsed
            }
            let blocks = fast.prefixBlocks + [.codeBlock(language: fast.language, code: fast.code)]
            tailFence = fast
            return blocks
        }

        private func activeOpenFence(over bytes: UnsafeBufferPointer<UInt8>, count: Int) -> OpenFence? {
            if let fence { return fence }
            guard scanned < count, let parsed = fenceLine(bytes[scanned..<count]), parsed.isOpening else { return nil }
            return OpenFence(
                mark: FenceMark(marker: parsed.marker, length: parsed.length, indent: parsed.indent),
                lineStart: scanned, contentStart: nil)
        }

        /// Whether splitting the tail before `active` gives exactly the parse of the whole tail.
        private static func fenceMatches(
            _ bytes: UnsafeBufferPointer<UInt8>, text: String, cut: Int, active: OpenFence,
            parsed: [MarkdownBlock], fast: TailFence, count: Int
        ) -> Bool {
            let prefix = slice(text, cut, active.lineStart)
            let prefixBlocks = prefix.isEmpty ? [] : MarkdownDocument(parsing: prefix).blocks
            guard prefixBlocks == fast.prefixBlocks else { return false }
            let fenceText = slice(text, active.lineStart, count)
            let fenceBlocks = MarkdownDocument(parsing: fenceText).blocks
            guard fenceBlocks.count == 1, case .codeBlock(let language, let code) = fenceBlocks[0],
                  language == fast.language, code == fast.code else { return false }
            return parsed.count == fast.prefixBlocks.count + 1
        }

        private static func slice(_ text: String, _ from: Int, _ to: Int) -> String {
            text.utf8Slice(from, to)
        }

        private static func sharePrefix(_ a: String, _ b: String, bytes count: Int) -> Bool {
            a.sharesPrefix(with: b, bytes: count)
        }
    }
}

public indirect enum MarkdownBlock: Hashable, Sendable {
    case paragraph([MarkdownInline])
    case heading(level: Int, content: [MarkdownInline])
    case codeBlock(language: String?, code: String)
    case blockQuote([MarkdownBlock])
    case list(MarkdownList)
    case table(MarkdownTable)
    case thematicBreak
    case html(String)
}

public struct MarkdownList: Hashable, Sendable {
    public var isOrdered: Bool
    public var startIndex: Int
    public var items: [MarkdownListItem]

    public init(isOrdered: Bool, startIndex: Int, items: [MarkdownListItem]) {
        self.isOrdered = isOrdered
        self.startIndex = startIndex
        self.items = items
    }
}

public struct MarkdownListItem: Hashable, Sendable {
    /// `nil` for a plain item, `true`/`false` for a GFM task item.
    public var isChecked: Bool?
    public var blocks: [MarkdownBlock]

    public init(isChecked: Bool?, blocks: [MarkdownBlock]) {
        self.isChecked = isChecked
        self.blocks = blocks
    }
}

public struct MarkdownTable: Hashable, Sendable {
    public enum Alignment: Hashable, Sendable { case leading, center, trailing }

    public var alignments: [Alignment]
    public var header: [[MarkdownInline]]
    public var rows: [[[MarkdownInline]]]

    public init(alignments: [Alignment], header: [[MarkdownInline]], rows: [[[MarkdownInline]]]) {
        self.alignments = alignments
        self.header = header
        self.rows = rows
    }

    public var columnCount: Int {
        max(header.count, rows.map(\.count).max() ?? 0)
    }
}

public indirect enum MarkdownInline: Hashable, Sendable {
    case text(String)
    case emphasis([MarkdownInline])
    case strong([MarkdownInline])
    case strikethrough([MarkdownInline])
    case code(String)
    case link(destination: String?, content: [MarkdownInline])
    case image(source: String?, alt: String)
    case softBreak
    case lineBreak

    /// The text a reader would copy, without any formatting.
    public var plainText: String {
        switch self {
        case .text(let text), .code(let text): text
        case .emphasis(let content), .strong(let content), .strikethrough(let content), .link(_, let content):
            content.map(\.plainText).joined()
        case .image(_, let alt): alt
        case .softBreak: " "
        case .lineBreak: "\n"
        }
    }
}

// MARK: - Conversion from swift-markdown

extension MarkdownBlock {
    init?(markup: any Markup) {
        switch markup {
        case let paragraph as Paragraph:
            self = .paragraph(MarkdownInline.convert(paragraph.children))
        case let heading as Heading:
            self = .heading(level: heading.level, content: MarkdownInline.convert(heading.children))
        case let code as CodeBlock:
            let language = code.language?.trimmingCharacters(in: .whitespaces)
            var source = code.code
            if source.hasSuffix("\n") { source.removeLast() }
            self = .codeBlock(language: (language?.isEmpty ?? true) ? nil : language, code: source)
        case let quote as BlockQuote:
            self = .blockQuote(Array(quote.children).compactMap(MarkdownBlock.init(markup:)))
        case let list as OrderedList:
            self = .list(MarkdownList(
                isOrdered: true,
                startIndex: Int(list.startIndex),
                items: Array(list.listItems).map(MarkdownListItem.init(item:))
            ))
        case let list as UnorderedList:
            self = .list(MarkdownList(
                isOrdered: false,
                startIndex: 1,
                items: Array(list.listItems).map(MarkdownListItem.init(item:))
            ))
        case let table as Markdown.Table:
            self = .table(MarkdownTable(table: table))
        case is ThematicBreak:
            self = .thematicBreak
        case let html as HTMLBlock:
            let raw = html.rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            self = .html(raw)
        default:
            return nil
        }
    }
}

extension MarkdownListItem {
    init(item: ListItem) {
        let checked: Bool? = switch item.checkbox {
        case .checked: true
        case .unchecked: false
        case nil: nil
        }
        self.init(isChecked: checked, blocks: Array(item.children).compactMap(MarkdownBlock.init(markup:)))
    }
}

extension MarkdownTable {
    init(table: Markdown.Table) {
        let alignments: [Alignment] = table.columnAlignments.map {
            switch $0 {
            case .center: .center
            case .right: .trailing
            case .left, nil: .leading
            }
        }
        let header: [[MarkdownInline]] = Array(table.head.cells).map { MarkdownInline.convert($0.children) }
        let rows: [[[MarkdownInline]]] = Array(table.body.rows).map { row in
            Array(row.cells).map { MarkdownInline.convert($0.children) }
        }
        let width = max(header.count, rows.map(\.count).max() ?? 0)
        self.init(
            alignments: alignments + Array(repeating: .leading, count: max(0, width - alignments.count)),
            header: header,
            rows: rows
        )
    }
}

extension MarkdownInline {
    /// - Parameter linking: web addresses in the plain text become links (`AutoLink`); off for
    ///   a link's own words.
    static func convert(_ children: some Sequence<any Markup>, linking: Bool = true) -> [MarkdownInline] {
        var result: [MarkdownInline] = []
        for child in children {
            guard let inline = MarkdownInline(markup: child, linking: linking) else { continue }
            // Merge adjacent text runs so the renderer builds fewer attributed runs.
            if case .text(let next) = inline, case .text(let previous)? = result.last {
                result[result.count - 1] = .text(previous + next)
            } else {
                result.append(inline)
            }
        }
        return linking ? autolinked(result) : result
    }

    init?(markup: any Markup, linking: Bool = true) {
        switch markup {
        case let text as Markdown.Text:
            self = .text(text.string)
        case let emphasis as Emphasis:
            self = .emphasis(Self.convert(emphasis.children, linking: linking))
        case let strong as Strong:
            self = .strong(Self.convert(strong.children, linking: linking))
        case let strike as Strikethrough:
            self = .strikethrough(Self.convert(strike.children, linking: linking))
        case let code as InlineCode:
            self = .code(code.code)
        case let link as Markdown.Link:
            self = .link(destination: link.destination, content: Self.convert(link.children, linking: false))
        case let image as Markdown.Image:
            self = .image(source: image.source, alt: image.plainText)
        case is SoftBreak:
            self = .softBreak
        case is LineBreak:
            self = .lineBreak
        case let html as InlineHTML:
            // Hermes replies are text; show stray tags literally rather than dropping words.
            self = .text(html.rawHTML)
        case let symbol as SymbolLink:
            self = .code(symbol.destination ?? "")
        default:
            let text = markup.format()
            guard !text.isEmpty else { return nil }
            self = .text(text)
        }
    }
}
