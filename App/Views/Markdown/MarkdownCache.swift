import CryptoKit
import Dispatch
import Foundation
import HermesKit
import HermesMarkdown
import os
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Parsed Markdown and tokenized code, kept by their text, so a reply is parsed once: not on every
/// redraw, not again when the chat is opened again, and ahead of time off the main thread
/// (`prewarm`) when a transcript arrives, so opening a chat doesn't parse on the main thread.
nonisolated enum MarkdownCache {
    private final class DocumentBox {
        let document: MarkdownDocument
        init(_ document: MarkdownDocument) { self.document = document }
    }

    private final class TokensBox {
        let tokens: [CodeHighlighter.Token]
        init(_ tokens: [CodeHighlighter.Token]) { self.tokens = tokens }
    }

    private final class HighlightBox {
        let text: AttributedString
        init(_ text: AttributedString) { self.text = text }
    }

    /// What a cached value is found by: a fixed-size digest of everything it was built from, and
    /// how many bytes went into it. A key made of the text itself kept a second copy of every
    /// reply in the cache, and hashed tens of kilobytes on each lookup.
    private final class DigestKey: NSObject {
        private let digest: Data
        private let bytes: Int

        init(digest: Data, bytes: Int) {
            self.digest = digest
            self.bytes = bytes
        }

        override var hash: Int { digest.hashValue ^ bytes }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? DigestKey else { return false }
            return bytes == other.bytes && digest == other.digest
        }
    }

    /// The key for what a value was built from. Each part is hashed with its length, so no two
    /// different inputs read the same.
    private static func digest(_ parts: String...) -> DigestKey {
        var hasher = SHA256()
        var bytes = 0
        for part in parts {
            let data = Data(part.utf8)
            var count = UInt64(data.count).littleEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            hasher.update(data: data)
            bytes += data.count
        }
        return DigestKey(digest: Data(hasher.finalize()), bytes: bytes)
    }

    // Every cache is bounded by bytes as well as by a count of entries: an entry is as large as
    // the reply it was built from, so a count alone let a few long replies (a pasted file, a
    // tutorial) take as much memory as hundreds of ordinary ones. Each value is charged in UTF-8
    // bytes (or the bytes of its storage), never characters or UTF-16 units. NSCache is
    // thread-safe, evicts to stay within the budget, and gives memory back under pressure.

    /// Parsed replies: 64 MB, at most 400.
    nonisolated(unsafe) private static let documents: NSCache<DigestKey, DocumentBox> = {
        let cache = NSCache<DigestKey, DocumentBox>()
        cache.countLimit = 400
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    /// Code blocks' tokens: 32 MB, at most 200.
    nonisolated(unsafe) private static let tokens: NSCache<DigestKey, TokensBox> = {
        let cache = NSCache<DigestKey, TokensBox>()
        cache.countLimit = 200
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// Finished code blocks, highlighted: the attributed text is built once rather than run by
    /// run on every redraw. (Its colours are the theme's, which adapt to light and dark.)
    /// 32 MB, at most 120.
    nonisolated(unsafe) private static let highlighted: NSCache<DigestKey, HighlightBox> = {
        let cache = NSCache<DigestKey, HighlightBox>()
        cache.countLimit = 120
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func highlighted(_ code: String, language: String?, build: ([CodeHighlighter.Token]) -> AttributedString) -> AttributedString {
        streams.removeCode(code, language: language)
        let key = digest(language ?? "", code)
        if let hit = highlighted.object(forKey: key) { return hit.text }
        let text = build(tokens(for: code, language: language))
        highlighted.setObject(HighlightBox(text), forKey: key, cost: MarkdownCacheCost.highlighted(text))
        return text
    }

    // MARK: Streaming

    // A reply still arriving grows with every token and is drawn again each time. Its finished
    // paragraphs are parsed once and kept (`MarkdownDocument.Stream`), and so are the finished
    // lines of a code block, tinted (`CodeHighlighter.Stream`), for the few replies streaming
    // now; each redraw parses and tints only what is new, so the cost stays flat however long the
    // reply grows.
    /// Replies streaming at once (a group chat's Bots), and the code blocks in them. Every code
    /// block of a streaming reply is drawn again on each redraw, in order, and each one drawn goes
    /// to the front: a reply with more blocks than are kept would push out each block just before
    /// it is drawn and tint them all from scratch every time, so a long tutorial's worth are kept.
    /// All of them together are capped in bytes and dropped under memory pressure.
    private static let repliesKept = 6
    private static let codeKept = 64
    private static let streams: MarkdownStreamCache = {
        _ = observeMemory
        return MarkdownStreamCache(repliesKept: repliesKept, codeKept: codeKept)
    }()

    #if os(iOS)
    nonisolated(unsafe) private static let memoryObserver: (any NSObjectProtocol)? = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
    ) { _ in
        MarkdownCache.clearStreams()
    }
    #else
    private static let memoryPressureSource: any DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { MarkdownCache.clearStreams() }
        source.resume()
        return source
    }()
    #endif

    private static let observeMemory: Void = {
        #if os(iOS)
        _ = memoryObserver
        #else
        _ = memoryPressureSource
        #endif
    }()

    private static func clearStreams() {
        streams.removeAll()
    }

    /// The blocks of a reply still streaming, the same as parsing the whole text.
    static func streamingBlocks(for text: String) -> [MarkdownBlock] {
        streams.blocks(for: text)
    }

    /// Code still streaming, tinted with `build`: the lines tinted before are kept, only the new
    /// ones are tokenized.
    static func streamingHighlight(_ code: String, language: String?, build: ([CodeHighlighter.Token]) -> AttributedString) -> AttributedString {
        streams.highlight(code, language: language, build: build)
    }

    // MARK: Finished text

    static func document(for text: String) -> MarkdownDocument {
        streams.removeReply(for: text)
        let key = digest(text)
        if let hit = documents.object(forKey: key) { return hit.document }
        let document = MarkdownDocument(parsing: text)
        documents.setObject(DocumentBox(document), forKey: key, cost: MarkdownCacheCost.text(text))
        return document
    }

    static func tokens(for code: String, language: String?) -> [CodeHighlighter.Token] {
        let key = digest(language ?? "", code)
        if let hit = tokens.object(forKey: key) { return hit.tokens }
        let result = CodeHighlighter.tokenize(code, language: language)
        tokens.setObject(TokensBox(result), forKey: key, cost: MarkdownCacheCost.tokens(result))
        return result
    }

    private final class ReplyBox {
        let reply: ReplyText?
        init(_ reply: ReplyText?) { self.reply = reply }
    }

    /// A finished reply as one text: 96 MB, at most 200.
    nonisolated(unsafe) private static let replies: NSCache<DigestKey, ReplyBox> = {
        let cache = NSCache<DigestKey, ReplyBox>()
        cache.countLimit = 200
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    /// The screen scale replies last drew at, which `prewarm(_:)` builds them for: a window on a
    /// non-Retina screen would otherwise build every reply again on the main thread.
    private static let shownScale = OSAllocatedUnfairLock<CGFloat>(initialState: 2)

    /// A finished reply as one selectable text (`ReplyTextView` on the Mac, `ReplyUIKitTextView` on
    /// iPhone and iPad), for a screen of `scale` pixels per point at a text size, with the `named`
    /// paragraphs drawn by their own view. Built from the parsed blocks once and kept, like them;
    /// on the Mac `prewarm(_:)` builds it off the main thread.
    static func reply(
        for text: String, compact: Bool, scale: CGFloat, named: Set<Int> = [],
        typeSize: DynamicTypeSize = .large, legibility: LegibilityWeight? = nil
    ) -> ReplyText? {
        shownScale.withLock { $0 = scale }
        let names = named.sorted().map(String.init).joined(separator: ",")
        let look = "\(scale)\u{0}\(typeSize)\u{0}\(legibility == .bold ? 1 : 0)"
        let key = digest("\(compact ? 1 : 0)", look, names, text)
        if let hit = replies.object(forKey: key) { return hit.reply }
        let reply = ReplyText.build(
            document(for: text).blocks, compact: compact, scale: scale, named: named, typeSize: typeSize, legibility: legibility)
        // A reply that built to nothing holds nothing.
        replies.setObject(ReplyBox(reply), forKey: key, cost: MarkdownCacheCost.reply(reply?.storage))
        return reply
    }

    private final class SegmentsBox {
        let segments: [ReplySegment]
        init(_ segments: [ReplySegment]) { self.segments = segments }
    }

    /// A finished reply's pieces: 16 MB, at most 200.
    nonisolated(unsafe) private static let splitReplies: NSCache<DigestKey, SegmentsBox> = {
        let cache = NSCache<DigestKey, SegmentsBox>()
        cache.countLimit = 200
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    /// A finished reply, split where its files and widgets are (`ReplySplitter`), once: not on
    /// every redraw nor every scroll back into view (`docs/chat.md` §3a).
    static func segments(for text: String, inlineWidgets: Bool, typedAsText: Bool, attachments: [ReplyAttachment]) -> [ReplySegment] {
        let files = attachments.map(\.path).joined(separator: "\u{0}")
        let key = digest("\(inlineWidgets ? 1 : 0)\(typedAsText ? 1 : 0)", files, text)
        if let hit = splitReplies.object(forKey: key) { return hit.segments }
        let split = ReplySplitter.split(text, inlineWidgets: inlineWidgets, typedAsText: typedAsText, attachments: attachments)
        // The pieces share the text's storage: what they add is the split itself.
        splitReplies.setObject(SegmentsBox(split), forKey: key, cost: MarkdownCacheCost.text(text))
        return split
    }

    /// One reply for `prewarm`: a finished one is split into its Markdown pieces and kept, a
    /// streaming one is parsed as it stands.
    struct Prewarm: Sendable {
        var text: String
        var attachments: [ReplyAttachment] = []
        var finished = true
        var inlineWidgets = false
        var typedAsText = false

        init(text: String, attachments: [ReplyAttachment] = [], finished: Bool = true,
             inlineWidgets: Bool = false, typedAsText: Bool = false) {
            self.text = text
            self.attachments = attachments
            self.finished = finished
            self.inlineWidgets = inlineWidgets
            self.typedAsText = typedAsText
        }
    }

    /// Parses these texts (and tokenizes their code) off the main thread.
    static func prewarm(_ texts: [String]) async {
        await prewarm(texts.map { Prewarm(text: $0, finished: false) })
    }

    /// Splits finished replies into their Markdown pieces and parses them (and their code) off
    /// the main thread. The split itself is done here too, so a reply with widgets, pages or
    /// files is not split on the main thread when it draws.
    static func prewarm(_ replies: [Prewarm]) async {
        guard !replies.isEmpty else { return }
        await Task.detached(priority: .userInitiated) {
            for reply in replies {
                if reply.finished {
                    let text = ArtifactDetector.liftingArtifacts(from: reply.text).text
                    let segments = segments(for: text, inlineWidgets: reply.inlineWidgets,
                                            typedAsText: reply.typedAsText, attachments: reply.attachments)
                    for case .markdown(let markdown) in segments { warm(markdown) }
                } else {
                    warm(reply.text)
                }
            }
        }.value
    }

    private static func warm(_ text: String) {
        for block in document(for: text).blocks {
            if case .codeBlock(let language, let code) = block {
                // The highlighted text itself, not only its tokens: building it run by run
                // on the main thread cost tens of milliseconds per long block as it drew.
                // Keyed by what the block shows, as `CodeBlockView` asks for it.
                _ = highlighted(CodeBlockLayout.shown(code).text, language: language, build: CodeBlockView.attributed)
            }
        }
        #if os(macOS)
        // The reply as one text, as the transcript draws a finished reply: at the message
        // size (the compact size is a Bot's delivery, which is never prewarmed), on the
        // screen replies last drew on. iPhone and iPad build it only for a long press.
        _ = reply(for: text, compact: false, scale: shownScale.withLock { $0 })
        #endif
    }
}
