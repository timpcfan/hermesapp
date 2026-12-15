import Testing
@testable import HermesMarkdown

@Suite("Fence edge cases")
struct FenceProbeTests {
    private func expectStream(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        var stream = MarkdownDocument.Stream()
        var prefix = ""
        for character in text {
            prefix.append(character)
            #expect(stream.blocks(for: prefix) == MarkdownDocument(parsing: prefix).blocks,
                    "at \(prefix.utf8.debugDescription)", sourceLocation: sourceLocation)
        }
    }

    @Test func backtickInfoWithBacktickIsNotAnOpeningFence() {
        expectStream("Intro.\n\n```foo`bar\n**not code**\n\nAfter.\n\nMore")
    }

    @Test func closerWithTrailingTextDoesNotClose() {
        expectStream("Intro.\n\n```swift\nlet a = 1\n```not a closer\nlet b = 2\n```\n\nAfter.\n\nMore")
    }

    @Test func indentedFenceThreeSpacesOpensAndFourIsCode() {
        expectStream("Intro.\n\n   ```swift\n   let a = 1\n   ```\n\n    indented? no\n\nAfter.\n\nMore")
    }

    @Test func longerTildeFenceNeedsALongerCloser() {
        expectStream("Intro.\n\n~~~~text\n~~~\ninside\n~~~~\n\nAfter.\n\nMore")
    }

    @Test func literalFenceInsideOpenCodeWithTildeDoesNotSplit() {
        expectStream("Intro.\n\n~~~\n```\nlet x = 1\n~~~\n\nAfter.\n\nMore")
    }
}
