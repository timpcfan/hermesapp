import Testing
@testable import HermesMarkdown

@Suite("Streaming fences")
struct StreamingFenceRegressionTests {
    private func expectStream(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        var stream = MarkdownDocument.Stream()
        var prefix = ""
        for character in text {
            prefix.append(character)
            let blocks = stream.blocks(for: prefix)
            #expect(blocks == MarkdownDocument(parsing: prefix).blocks,
                    "at \(prefix.utf8.count) bytes: \(prefix.debugDescription)", sourceLocation: sourceLocation)
        }
    }

    /// A literal ``` inside a code block is code, not a fence: the stream must not cut the block in two.
    @Test func literalTripleBacktickInsideCodeDoesNotSplit() {
        let text = """
        Intro.

        ```swift
        let a = 1

        let s = "```"

        let b = 2
        ```
        """
        expectStream(text)
    }

    /// A four-backtick fence contains a line of three backticks; neither ends the block.
    @Test func longerFenceContainsShorterFenceLine() {
        let text = """
        Intro.

        ````markdown
        before

        ```
        inside

        after
        ````

        Ending paragraph.
        """
        expectStream(text)
    }

    /// A closed ~~~ fence doesn't turn off safe cuts for the rest of the reply.
    @Test func tildeFenceAllowsLaterCuts() {
        let text = "Intro.\n\n~~~swift\nlet a = 1\n~~~\n\nAfter.\n\nMore"
        let cut = MarkdownDocument.streamingCut(in: text)
        #expect(cut.map { String(text[$0...]) } == "More")
        if let cut {
            let split = MarkdownDocument(parsing: String(text[..<cut])).blocks
                + MarkdownDocument(parsing: String(text[cut...])).blocks
            #expect(split == MarkdownDocument(parsing: text).blocks)
        }
        var stream = MarkdownDocument.Stream()
        var prefix = ""
        for character in text {
            prefix.append(character)
            #expect(stream.blocks(for: prefix) == MarkdownDocument(parsing: prefix).blocks)
        }
        #expect(stream.parsedLength >= "Intro.\n\n~~~swift\nlet a = 1\n~~~\n\nAfter.\n\n".utf8.count)
    }

    /// A long open fence streamed line by line is not parsed whole on every redraw.
    @Test func longOpenFenceStreamsIncrementally() {
        var prefixes = ["Intro.\n\n```swift\n"]
        var text = prefixes[0]
        for line in 0..<350 {
            text += "let value\(line) = compute(\(line), \"a long line of source code\")\n"
            prefixes.append(text)
        }
        let clock = ContinuousClock()
        var stream = MarkdownDocument.Stream()
        var incremental = Duration.zero
        for prefix in prefixes {
            incremental += clock.measure { _ = stream.blocks(for: prefix) }
        }
        var whole = Duration.zero
        for prefix in prefixes {
            whole += clock.measure { _ = MarkdownDocument(parsing: prefix).blocks }
        }
        #expect(stream.blocks(for: prefixes.last!) == MarkdownDocument(parsing: prefixes.last!).blocks)
        #expect(incremental < whole / 4, "streaming \(incremental) vs whole reparse \(whole)")
    }
}
