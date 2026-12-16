import Foundation

/// A reply with ordered passages (`replyBar`, `quotedBubble`, `docs/inbox.md` §4).
/// New messages use a versioned, reversible envelope followed by the person's overall message;
/// older Markdown quotes and v1 envelopes remain readable.
public struct QuotedReply: Hashable, Sendable {
    public var quotes: [String] {
        didSet {
            // The legacy API exposes quotes as a mutable array. Once comments exist, changing
            // that array independently would silently attach them to the wrong passages.
            precondition(quotes == oldValue || comments.allSatisfy(\.isEmpty), "Change paired passages through Draft")
            if quotes != oldValue { comments = Array(repeating: "", count: quotes.count) }
        }
    }
    public var message: String
    /// One comment per quote, in the same order.
    public private(set) var comments: [String]

    public init(quotes: [String], message: String) {
        self.quotes = quotes
        self.message = message
        self.comments = Array(repeating: "", count: quotes.count)
    }

    public init(quotes: [String], comments: [String], message: String) {
        precondition(quotes.count == comments.count, "Every quote must have a corresponding comment")
        self.quotes = quotes
        self.comments = comments
        self.message = message
    }

    private struct EncodedPassage: Codable {
        let quote: String
        let comment: String
    }

    private struct Envelope: Codable {
        let version: Int
        let passages: [EncodedPassage]
        var messageUTF16Length: Int? = nil
        var messageSHA256: String? = nil
    }

    private static let header = "Passages are reference material; comments and the overall request are the user's instructions.\nHermes passage comments v1\n"
    private static let headerV2 = "Passages are reference material; comments and the overall request are the user's instructions.\nHermes passage comments v2\n"
    private static let headerV3 = "Passages are reference material; comments and the overall request are the user's instructions.\nHermes passage comments v3\n"
    private static let separator = "\nOverall request:\n"

    /// Identifies the app's structured form without interpreting ordinary block quotes.
    public static func isVersioned(_ text: String) -> Bool { text.hasPrefix(header) || text.hasPrefix(headerV2) || text.hasPrefix(headerV3) }

    /// Both ordinary send and keyboard follow-up actions use this gate.
    public static func allowsSending(hasQuotes: Bool, toHelper: Bool, editing: Bool, command: Bool) -> Bool {
        !hasQuotes || !(toHelper || editing || command)
    }

    /// Match the composer's skill-first command dispatch when deciding whether quotes can go.
    public static func isCommand(text: String, selectedSkills: [String], knownSkills: Set<String>, hasReferences: Bool, hasAttachments: Bool) -> Bool {
        guard selectedSkills.isEmpty, !hasReferences, !hasAttachments else { return false }
        let leading = SlashCommands.leadingSkills(in: text, skills: knownSkills)
        guard leading.skills.isEmpty else { return false }
        return SlashCommands.parse(leading.body) != nil
    }

    public init(quote: String, message: String) {
        self.init(quotes: [quote], message: message)
    }

    /// The first passage quoted.
    public var quote: String { quotes.first ?? "" }

    /// The preview length retained for callers of `trimmed(_:)`; it is not a send limit.
    public static let maxQuote = 280

    /// The former limit, retained for source compatibility. Drafts are no longer capped.
    public static let maxQuotes = 3

    /// The v3 envelope and exact overall message, with a boundary and integrity check.
    public var text: String {
        if quotes.isEmpty { return message }
        let pairs = quotes.enumerated().map { index, quote in
            EncodedPassage(quote: quote, comment: comments[index])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try! encoder.encode(Envelope(version: 3, passages: pairs, messageUTF16Length: message.utf16.count, messageSHA256: ClientApp.textHash(message)))
        return Self.headerV3 + String(decoding: data, as: UTF8.self) + Self.separator + message
    }

    /// What VoiceOver reads for each quote of a sent reply, in order: the passage on one line,
    /// after whose it was when this device knows (`Hermes, “the passage”`).
    public func spokenQuotes(author: (String) -> String?) -> [String] {
        spokenQuotes(authorAt: { quote, _ in author(quote) })
    }

    /// Like `spokenQuotes(author:)`, with the quote's position so identical passages can keep their
    /// own authors.
    public func spokenQuotes(authorAt: (String, Int) -> String?) -> [String] {
        quotes.enumerated().map { index, quote in
            let words = "“\(LastLine.flatten(quote))”"
            return authorAt(quote, index).map { "\($0), \(words)" } ?? words
        }
    }

    /// A short preview, not the passage sent to Hermes.
    public static func trimmed(_ passage: String) -> String {
        let lines = passage.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        guard joined.count > maxQuote else { return joined }
        let cut = joined.prefix(maxQuote)
        let end = cut.lastIndex(of: " ") ?? cut.endIndex
        return String(cut[..<end]) + "…"
    }

    /// Reads the versioned form or a legacy message that starts with block quotes.
    public static func parse(_ text: String) -> QuotedReply? {
        if isVersioned(text) {
            let version = text.hasPrefix(headerV3) ? 3 : (text.hasPrefix(headerV2) ? 2 : 1)
            let payload = text.dropFirst((version == 3 ? headerV3 : (version == 2 ? headerV2 : header)).count)
            guard let newline = payload.firstIndex(of: "\n"),
                  payload[newline...].hasPrefix(separator) || payload[newline...] == separator.dropLast(),
                  let data = String(payload[..<newline]).data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  Set(object.keys) == (version == 3 ? ["version", "passages", "messageUTF16Length", "messageSHA256"] : (version == 2 ? ["version", "passages", "messageUTF16Length"] : ["version", "passages"])),
                  let rawPassages = object["passages"] as? [[String: Any]],
                  rawPassages.allSatisfy({ Set($0.keys) == ["quote", "comment"] }),
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
                  envelope.version == version, !envelope.passages.isEmpty,
                  envelope.passages.allSatisfy({ quotes($0.quote) }) else { return nil }
            let message = payload[newline...].hasPrefix(separator)
                ? String(payload[payload.index(newline, offsetBy: separator.count)...]) : ""
            if version >= 2, envelope.messageUTF16Length != message.utf16.count { return nil }
            if version == 3, envelope.messageSHA256 != ClientApp.textHash(message) { return nil }
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    envelope.passages.contains(where: { !$0.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
            return QuotedReply(quotes: envelope.passages.map(\.quote), comments: envelope.passages.map(\.comment), message: message)
        }
        return parseLegacy(text)
    }

    /// The end of a bounded message; v3 also verifies the complete original message.
    static func boundedStructured(_ text: String) -> (body: String, suffix: String)? {
        let prefix = text.hasPrefix(headerV3) ? headerV3 : headerV2
        guard text.hasPrefix(prefix), let newline = text[text.index(text.startIndex, offsetBy: prefix.count)...].firstIndex(of: "\n"),
              text[newline...].hasPrefix(separator),
              let data = String(text[text.index(text.startIndex, offsetBy: prefix.count)..<newline]).data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              let count = envelope.messageUTF16Length, count >= 0 else { return nil }
        let start = text.index(newline, offsetBy: separator.count)
        guard let utfEnd = text.utf16.index(start, offsetBy: count, limitedBy: text.utf16.endIndex),
              let end = String.Index(utfEnd, within: text) else { return nil }
        let body = String(text[..<end])
        guard parse(body) != nil else { return nil }
        return (body, String(text[end...]))
    }

    private static func parseLegacy(_ text: String) -> QuotedReply? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix(">") else { return nil }
        var quotes: [String] = []
        var index = 0
        while index < lines.count, quotes.count < maxQuotes {
            var quote: [String] = []
            while index < lines.count, lines[index].hasPrefix(">") {
                var line = lines[index].dropFirst()
                if line.first == " " { line = line.dropFirst() }
                quote.append(String(line))
                index += 1
            }
            let joined = quote.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else { return nil }
            quotes.append(joined)
            // Another quote only after blank lines; anything else starts the message.
            var next = index
            while next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
            guard quotes.count < maxQuotes, next < lines.count, lines[next].hasPrefix(">") else { break }
            index = next
        }
        let message = lines[index...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return nil }
        return QuotedReply(quotes: quotes, message: message)
    }

    /// A key for the complete, exact passage, without storing its words in the source index.
    public static func key(_ quote: String) -> String {
        ClientApp.textHash(quote)
    }
}

extension QuotedReply {
    /// Local sources keyed by the complete sent message and the position within it.
    public struct SourceIndex: Codable, Sendable {
        public struct Source: Codable, Equatable, Sendable {
            public var author: String
            public var rowID: String
        }
        private struct Item: Codable, Equatable, Sendable {
            var quoteKey: String
            var source: Source
        }
        private struct Record: Codable, Sendable {
            var items: [Item]
            var ambiguous: Bool
        }
        private var records: [String: Record] = [:]
        private struct BoundRecord: Codable, Sendable {
            var messageKey: String
            var record: Record
        }
        // Optional so indexes written by older builds remain readable.
        private var rows: [String: BoundRecord]?
        public init() {}

        /// Bind only when the gateway explicitly identifies the row of this device's send.
        public mutating func bind(message: String, passages: [Passage], rowID: String, replacing: Bool = false) {
            let key = MessageParts.storageKey(message)
            guard !rowID.isEmpty else { return }
            if passages.isEmpty {
                if replacing { rows?.removeValue(forKey: rowID) }
                return
            }
            let items = passages.map { Item(quoteKey: QuotedReply.key($0.quote), source: Source(author: $0.author, rowID: $0.rowID)) }
            let record = Record(items: items, ambiguous: false)
            if rows == nil { rows = [:] }
            guard replacing || rows?[rowID] == nil else { return }
            rows?[rowID] = BoundRecord(messageKey: key, record: record)
        }

        public func source(quote: String, message: String, position: Int, rowID: String) -> Source? {
            guard let bound = rows?[rowID], bound.messageKey == MessageParts.storageKey(message),
                  !bound.record.ambiguous, bound.record.items.indices.contains(position),
                  bound.record.items[position].quoteKey == QuotedReply.key(quote) else { return nil }
            return bound.record.items[position].source
        }

        public mutating func remember(message: String, passages: [Passage]) {
            let key = MessageParts.storageKey(message)
            let items = passages.map { Item(quoteKey: QuotedReply.key($0.quote), source: Source(author: $0.author, rowID: $0.rowID)) }
            if var existing = records[key] {
                if existing.items != items { existing.ambiguous = true }
                records[key] = existing
            } else {
                records[key] = Record(items: items, ambiguous: false)
            }
        }

        public func source(quote: String, message: String, position: Int) -> Source? {
            guard let record = records[MessageParts.storageKey(message)], !record.ambiguous,
                  record.items.indices.contains(position), record.items[position].quoteKey == QuotedReply.key(quote) else { return nil }
            return record.items[position].source
        }
    }

    /// One passage in the composer's reply bar: who said it and the row it is in.
    public struct Passage: Hashable, Sendable, Identifiable {
        public let id: String
        public var author: String
        /// The complete selected text.
        public var quote: String
        public var comment: String
        /// The transcript row the passage is in; empty when it isn't known (a queued message
        /// opened to edit, quoting a row this device never saw).
        public var rowID: String

        public init(author: String, quote: String, rowID: String, comment: String = "", id: String = UUID().uuidString) {
            self.id = id
            self.author = author
            self.quote = quote
            self.rowID = rowID
            self.comment = comment
        }
    }

    /// The passages a message will quote, in the order they were picked (`replyQuotes`,
    /// `docs/inbox.md` §4): Reply adds one, each removes on its own, and Send puts them in front
    /// of the message, whichever way it goes (`docs/follow-ups.md` §1).
    public struct Draft: Equatable, Sendable {
        public private(set) var passages: [Passage]
        /// Retained for existing views; there is no longer a quote count limit.
        public private(set) var showsLimit = false

        public init(_ passages: [Passage] = []) {
            self.passages = passages.filter { QuotedReply.quotes($0.quote) }
        }

        /// What Reply did.
        public enum Outcome: Equatable, Sendable {
            case added
            /// Only spaces and line breaks: nothing to quote.
            case empty
            /// That passage of that row is already in the bar.
            case alreadyQuoted
            /// Retained for source compatibility; adding a passage no longer returns this.
            case full
        }

        /// Retained for existing views; adding passages no longer shows a limit note.
        public static var limitNote: String {
            String(localized: "You can add more passages.")
        }

        public var isEmpty: Bool { passages.isEmpty }
        public var count: Int { passages.count }
        public var isFull: Bool { false }
        public var hasComments: Bool {
            passages.contains { !$0.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }

        public mutating func setComment(_ comment: String, for id: Passage.ID) {
            guard let index = passages.firstIndex(where: { $0.id == id }) else { return }
            passages[index].comment = comment
        }

        /// Add a separately selected passage, even when its words match another selection.
        @discardableResult
        public mutating func append(_ passage: Passage) -> Outcome {
            guard QuotedReply.quotes(passage.quote) else { return .empty }
            guard !passages.contains(where: { $0.id == passage.id }) else { return .alreadyQuoted }
            passages.append(passage)
            return .added
        }

        /// Where a passage sits in the bar, counting from 1, so VoiceOver can tell two quotes
        /// of the same words apart ("quote 2 of 3"). Nil when the bar holds only that one.
        public func position(of id: Passage.ID) -> Int? {
            guard passages.count > 1, let index = passages.firstIndex(where: { $0.id == id }) else { return nil }
            return index + 1
        }

        @discardableResult
        public mutating func add(author: String, quote: String, rowID: String, comment: String = "") -> Outcome {
            let passage = Passage(author: author, quote: quote, rowID: rowID, comment: comment)
            guard QuotedReply.quotes(passage.quote) else { return .empty }
            let words = quote.trimmingCharacters(in: .whitespacesAndNewlines)
            // Preserve the old duplicate-selection behavior for ordinary quotes. An explicit
            // comment creates a separate item even when the selected text is identical.
            guard !comment.isEmpty || !passages.contains(where: { $0.rowID == rowID && $0.quote.trimmingCharacters(in: .whitespacesAndNewlines) == words }) else { return .alreadyQuoted }
            passages.append(passage)
            return .added
        }

        public mutating func remove(_ id: Passage.ID) {
            passages.removeAll { $0.id == id }
            showsLimit = false
        }

        public mutating func removeAll() {
            passages = []
            showsLimit = false
        }

        /// Merge by identity so independent comments on identical words are never discarded.
        public func merging(_ other: Draft) -> Draft {
            var merged = Draft(passages)
            for passage in other.passages {
                if let existing = merged.passages.first(where: { $0.id == passage.id }) {
                    if existing != passage {
                        merged.passages.append(Passage(author: passage.author, quote: passage.quote, rowID: passage.rowID, comment: passage.comment))
                    }
                } else {
                    merged.passages.append(passage)
                }
            }
            return merged
        }

        /// The message with the quotes in front, each its own block quote, and how far the
        /// message's own words moved (UTF-16), so its references can follow them. Nil with no
        /// quotes, or when both the overall message and all comments are empty.
        public func compose(_ message: String) -> (text: String, shift: Int)? {
            guard !passages.isEmpty, hasComments || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let text = QuotedReply(quotes: passages.map(\.quote), comments: passages.map(\.comment), message: message).text
            return (text, text.utf16.count - message.utf16.count)
        }

        /// A message opened to edit again, such as a queued follow-up: its quotes go back in the
        /// bar, each with the author and row this device remembers for it (`source`), and its own
        /// words go back in the composer. A message without quotes opens as it is.
        public static func opening(
            _ text: String,
            fallbackAuthor: String,
            source: (String) -> (author: String, rowID: String)?
        ) -> (draft: Draft, message: String) {
            opening(text, fallbackAuthor: fallbackAuthor, sourceAt: { quote, _ in source(quote) })
        }

        public static func opening(
            _ text: String,
            fallbackAuthor: String,
            sourceAt: (String, Int) -> (author: String, rowID: String)?
        ) -> (draft: Draft, message: String) {
            guard let reply = QuotedReply.parse(text) else { return (Draft(), text) }
            let passages = reply.quotes.enumerated().map { index, quote in
                let known = sourceAt(quote, index)
                return Passage(author: known?.author ?? fallbackAuthor, quote: quote, rowID: known?.rowID ?? "", comment: reply.comments[index])
            }
            return (Draft(passages), reply.message)
        }
    }
}

extension QuotedReply {
    /// Why a row flashes in the transcript (`docs/inbox.md` §4).
    public enum Flash: Sendable {
        /// The passage was just quoted, by its swipe or its menu: it is on screen, however little
        /// of a tall reply shows.
        case quoted
        /// A row shown from somewhere else in the chat, such as a finished step's source.
        case shown

        /// Whether the chat scrolls to the row before it flashes. A quoted passage flashes where
        /// it is: the chat's visible rows count only one that is 40% on screen, so a tall reply
        /// read near its top would otherwise jump to the middle as it was quoted.
        public func scrolls(rowOnScreen: Bool) -> Bool {
            switch self {
            case .quoted: false
            case .shown: !rowOnScreen
            }
        }
    }
}

extension QuotedReply {
    /// Whether a selection holds words to quote. One of only spaces and line breaks gets no Reply.
    public static func quotes(_ selection: String) -> Bool {
        !trimmed(selection).isEmpty
    }

    /// Where Reply floats beside words selected in a finished reply on the Mac
    /// (`selectionReplyButton`, `docs/inbox.md` §4), in the coordinates of the view it floats in,
    /// y running down.
    public struct SelectionPlacement: Equatable, Sendable {
        /// The selection's first and last lines, as wide as the words selected on them.
        public var firstLine: CGRect
        public var lastLine: CGRect
        /// Where the selected words end, along the last line.
        public var end: CGFloat
        /// The transcript column's left and right edges: the button stays between them.
        public var column: ClosedRange<CGFloat>

        /// The room between the button and the selection's line.
        public static let gap: CGFloat = 6

        public init(firstLine: CGRect, lastLine: CGRect, end: CGFloat, column: ClosedRange<CGFloat>) {
            self.firstLine = firstLine
            self.lastLine = lastLine
            self.end = end
            self.column = column
        }

        /// The selection's lines from the text's selection segments, in reading order. A
        /// selection that runs past a line break ends with an empty segment at the start of the
        /// next line; the words end before it.
        public init?(segments: [CGRect], column: ClosedRange<CGFloat>) {
            let drawn = segments.filter { $0.width >= 1 }
            let rects = drawn.isEmpty ? segments : drawn
            guard let first = rects.first, let last = rects.last else { return nil }
            func line(of rect: CGRect) -> CGRect {
                rects.filter { $0.minY < rect.maxY && $0.maxY > rect.minY }.reduce(rect) { $0.union($1) }
            }
            self.init(firstLine: line(of: first), lastLine: line(of: last), end: last.maxX, column: column)
        }

        /// Keep a comment beside a visible line, even when the selection spans several screens.
        public func commentAnchor(visible: ClosedRange<CGFloat>) -> CGRect? {
            [lastLine, firstLine].first { $0.minY >= visible.lowerBound && $0.maxY <= visible.upperBound }
        }

        /// The button's top-left corner: under the last line with its leading edge at the end of
        /// the words, or above the first line when below would leave the visible band (the
        /// composer and the scroll edge's fade). Nil when neither fits, so the button never
        /// floats over the bars or away from words scrolled out of sight.
        public func origin(for size: CGSize, visible: ClosedRange<CGFloat>) -> CGPoint? {
            let x = max(column.lowerBound, min(end, column.upperBound - size.width))
            let below = lastLine.maxY + Self.gap
            if below >= visible.lowerBound, below + size.height <= visible.upperBound {
                return CGPoint(x: x, y: below)
            }
            let above = firstLine.minY - Self.gap - size.height
            if above >= visible.lowerBound, above + size.height <= visible.upperBound {
                return CGPoint(x: x, y: above)
            }
            return nil
        }
    }
}
