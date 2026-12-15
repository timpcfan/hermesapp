import Foundation
import os

/// What the app's Markdown caches charge each entry, in UTF-8 bytes, so every cache has one unit
/// for its budget. Charging characters or UTF-16 code units on some caches undercounted text that
/// isn't ASCII, and token text alone left out the tokens themselves.
public enum MarkdownCacheCost {
    public static func text(_ text: String) -> Int {
        text.utf8.count
    }

    public static func tokens(_ tokens: [CodeHighlighter.Token]) -> Int {
        tokens.reduce(0) { $0 + MemoryLayout<CodeHighlighter.Token>.stride + $1.text.utf8.count }
    }

    public static func highlighted(_ text: AttributedString) -> Int {
        // The characters are UTF-8, and each attribute run keeps its attributes too.
        String(text.characters).utf8.count + text.runs.count * 64
    }

    public static func reply(_ storage: NSAttributedString?) -> Int {
        // `NSString` stores and counts UTF-16 code units: two bytes each.
        (storage?.length ?? 0) * MemoryLayout<unichar>.size
    }

    public static func streamingCode(_ code: String) -> Int {
        // A streaming code block keeps the code last asked for, the tokens handed out and two
        // attributed copies of what it draws.
        max(1, code.utf8.count * 3)
    }
}

/// The streams of replies and code blocks still arriving, shared by the app's Markdown cache.
/// Every entry is charged its bytes; the least recently used go when a byte limit or count is
/// exceeded, and finished or memory-pressured entries are removed.
public final class MarkdownStreamCache: Sendable {
    private struct ReplyStream: Sendable {
        var stream: MarkdownDocument.Stream
        var cost: Int
        var used: UInt64
    }

    private struct CodeStream: Sendable {
        var stream: CodeHighlighter.Stream
        /// The tokens handed out for good, tinted.
        var text = AttributedString()
        /// The code last asked for and what it drew, for a block that has finished arriving
        /// but is drawn again while the rest of its reply streams.
        var code = ""
        var drawn = AttributedString()
        var cost = 0
        var used: UInt64 = 0
    }

    private struct State: Sendable {
        var replies: [ReplyStream] = []
        var code: [CodeStream] = []
        var tick: UInt64 = 0

        var totalCost: Int {
            replies.reduce(0) { $0 + $1.cost } + code.reduce(0) { $0 + $1.cost }
        }

        mutating func nextTick() -> UInt64 {
            tick &+= 1
            return tick
        }

        mutating func trim(repliesKept: Int, codeKept: Int, byteLimit: Int) {
            if replies.count > repliesKept { replies.removeLast(replies.count - repliesKept) }
            if code.count > codeKept { code.removeLast(code.count - codeKept) }
            while totalCost > byteLimit {
                let replyUsed = replies.last?.used ?? UInt64.max
                let codeUsed = code.last?.used ?? UInt64.max
                if replyUsed == UInt64.max, codeUsed == UInt64.max { break }
                if replyUsed <= codeUsed {
                    replies.removeLast()
                } else {
                    code.removeLast()
                }
            }
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let repliesKept: Int
    private let codeKept: Int
    private let byteLimit: Int

    public init(repliesKept: Int = 6, codeKept: Int = 64, byteLimit: Int = 8 * 1024 * 1024) {
        self.repliesKept = max(0, repliesKept)
        self.codeKept = max(0, codeKept)
        self.byteLimit = max(0, byteLimit)
        state = OSAllocatedUnfairLock(initialState: State())
    }

    /// The blocks of a reply still streaming, the same as parsing the whole text.
    public func blocks(for text: String) -> [MarkdownBlock] {
        // The stream is taken out while it parses, so the lock is never held for a parse.
        var stream: MarkdownDocument.Stream = state.withLock { state in
            let best = state.replies.indices
                .filter { state.replies[$0].stream.continues(text) }
                .max { state.replies[$0].stream.parsedLength < state.replies[$1].stream.parsedLength }
            guard let best else { return MarkdownDocument.Stream() }
            return state.replies.remove(at: best).stream
        }
        let blocks = stream.blocks(for: text)
        let cost = MarkdownCacheCost.text(text)
        let parsed = stream
        state.withLock { state in
            let used = state.nextTick()
            state.replies.insert(ReplyStream(stream: parsed, cost: cost, used: used), at: 0)
            state.trim(repliesKept: repliesKept, codeKept: codeKept, byteLimit: byteLimit)
        }
        return blocks
    }

    /// Code still streaming, tinted with `build`: the lines tinted before are kept, only the new
    /// ones are tokenized.
    public func highlight(
        _ code: String, language: String?, build: ([CodeHighlighter.Token]) -> AttributedString
    ) -> AttributedString {
        // A block already drawn as it is now is answered as it was; otherwise the stream that has
        // the most of it finished goes on from there.
        let found: (kept: CodeStream, same: Bool) = state.withLock { state in
            if let same = state.code.firstIndex(where: { $0.code == code && $0.stream.language == language }) {
                var kept = state.code.remove(at: same)
                kept.used = state.nextTick()
                state.code.insert(kept, at: 0)
                return (kept, true)
            }
            let best = state.code.indices
                .filter { state.code[$0].stream.continues(code, language: language) }
                .max { state.code[$0].stream.finishedLength < state.code[$1].stream.finishedLength }
            let kept = best.map { state.code.remove(at: $0) }
                ?? CodeStream(stream: CodeHighlighter.Stream(language: language))
            return (kept, false)
        }
        guard !found.same else { return found.kept.drawn }
        var kept = found.kept
        let (final, rest) = kept.stream.advance(to: code)
        if !final.isEmpty { kept.text.append(build(final)) }
        var result = kept.text
        result.append(build(rest))
        kept.code = code
        kept.drawn = result
        kept.cost = MarkdownCacheCost.streamingCode(code)
        let finished = kept
        state.withLock { state in
            var entry = finished
            entry.used = state.nextTick()
            state.code.insert(entry, at: 0)
            state.trim(repliesKept: repliesKept, codeKept: codeKept, byteLimit: byteLimit)
        }
        return result
    }

    /// Removes the streams of a reply that finished arriving (its document is now cached).
    public func removeReply(for text: String) {
        state.withLock { state in
            state.replies.removeAll { $0.stream.isFor(text) }
        }
    }

    /// Removes the stream of a code block that finished arriving (its highlighted text is cached).
    public func removeCode(_ code: String, language: String?) {
        state.withLock { state in
            state.code.removeAll { $0.code == code && $0.stream.language == language }
        }
    }

    /// Drops everything under memory pressure; the next redraw starts fresh.
    public func removeAll() {
        state.withLock { $0 = State() }
    }

    var retainedBytes: Int { state.withLock { $0.totalCost } }
    var retainedReplies: Int { state.withLock { $0.replies.count } }
    var retainedCode: Int { state.withLock { $0.code.count } }
}
