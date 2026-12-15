import Foundation
import Testing
@testable import HermesMarkdown

@Suite("Markdown cache support")
struct MarkdownCacheSupportTests {
    @Test func costsAreChargedInBytes() {
        let emoji = "😀"
        #expect(MarkdownCacheCost.text(emoji) == emoji.utf8.count)
        let token = CodeHighlighter.Token(.plain, emoji)
        #expect(MarkdownCacheCost.tokens([token]) >= MemoryLayout<CodeHighlighter.Token>.stride + emoji.utf8.count)
        let highlighted = AttributedString(emoji)
        #expect(MarkdownCacheCost.highlighted(highlighted) >= emoji.utf8.count)
        let reply = NSAttributedString(string: emoji)
        #expect(MarkdownCacheCost.reply(reply) == emoji.utf8.count)
        #expect(MarkdownCacheCost.streamingCode(emoji) >= emoji.utf8.count)
        #expect(MarkdownCacheCost.reply(nil) == 0)
    }

    @Test func finishedReplyStreamIsRemoved() {
        let cache = MarkdownStreamCache()
        let text = "Hello **world**"
        #expect(cache.blocks(for: text) == MarkdownDocument(parsing: text).blocks)
        #expect(cache.retainedReplies == 1)
        #expect(cache.retainedBytes == MarkdownCacheCost.text(text))
        cache.removeReply(for: text)
        #expect(cache.retainedReplies == 0)
        #expect(cache.retainedBytes == 0)

        _ = cache.blocks(for: text)
        cache.removeReply(for: text + " and the last delta.")
        #expect(cache.retainedReplies == 0)
    }

    @Test func finishedCodeStreamIsRemoved() {
        let cache = MarkdownStreamCache()
        let build: ([CodeHighlighter.Token]) -> AttributedString = {
            AttributedString($0.map(\.text).joined())
        }
        let first = "let a = 1\n"
        _ = cache.highlight(first, language: "swift", build: build)
        let second = first + "let b = 2\n"
        let drawn = cache.highlight(second, language: "swift", build: build)
        #expect(String(drawn.characters) == second)
        #expect(cache.retainedCode == 1)
        #expect(cache.retainedBytes == MarkdownCacheCost.streamingCode(second))
        cache.removeCode(second, language: "swift")
        #expect(cache.retainedCode == 0)
        #expect(cache.retainedBytes == 0)
    }

    @Test func byteLimitEvictsLeastRecentlyUsedStreams() {
        let cache = MarkdownStreamCache(repliesKept: 10, codeKept: 10, byteLimit: 150)
        let first = String(repeating: "x", count: 80) + "\n\nFirst"
        let second = String(repeating: "y", count: 80) + "\n\nSecond"
        _ = cache.blocks(for: first)
        _ = cache.blocks(for: second)
        #expect(cache.retainedBytes <= 150)
        #expect(cache.retainedReplies == 1)
        _ = cache.blocks(for: second)
        #expect(cache.retainedBytes <= 150)
    }

    @Test func countLimitsAndRemoveAllStillHold() {
        let cache = MarkdownStreamCache(repliesKept: 2, codeKept: 2, byteLimit: 1_000_000)
        for index in 0..<4 {
            _ = cache.blocks(for: "Intro \(index)\n\nMore \(index)")
            _ = cache.highlight("let x = \(index)\n", language: nil) { tokens in
                AttributedString(tokens.map(\.text).joined())
            }
        }
        #expect(cache.retainedReplies == 2)
        #expect(cache.retainedCode == 2)
        cache.removeAll()
        #expect(cache.retainedBytes == 0)
        #expect(cache.retainedReplies == 0)
        #expect(cache.retainedCode == 0)
    }
}
