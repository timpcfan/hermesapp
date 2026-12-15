import Testing
import HermesMarkdown

@Suite("Streaming markdown display")
struct StreamingMarkdownTests {
    /// A literal ``` inside an open code block is code, not a fence: nothing in it is closed.
    @Test func literalTripleBacktickInsideOpenCodeDoesNotCloseMarkers() {
        let text = "```swift\nlet a = 1\n\nlet s = \"```\" **"
        #expect(StreamingMarkdown.displayed(text) == text)
    }

    /// A closed four-backtick fence that contained a line of three backticks leaves the reply
    /// outside code, so the open bold in the paragraph after it is shown closed.
    @Test func literalTripleBacktickInClosedFenceDoesNotHideLaterMarkers() {
        let text = "````markdown\n```\n````\n\n**Bold"
        #expect(StreamingMarkdown.displayed(text) == "````markdown\n```\n````\n\n**Bold**")
    }

    /// A tilde fence closes the same way: a ``` line inside it is code, not a fence.
    @Test func tildeFenceIsTrackedForDisplay() {
        let text = "~~~\n```\n~~~\n\n**Bold"
        #expect(StreamingMarkdown.displayed(text) == "~~~\n```\n~~~\n\n**Bold**")
    }

    /// A closed fence with nothing after it has no visible paragraph to balance: markers inside
    /// its code must not close a fence or have closers appended past the closing line.
    @Test func closedFenceWithNoParagraphAfterItIsLeftAlone() {
        let openBoldInCode = "```swift\nlet a = 1\n\nlet s = \"```\" **\n```"
        #expect(StreamingMarkdown.displayed(openBoldInCode) == openBoldInCode)
        let backtickInCode = "```swift\nlet s = \"````\"\n```"
        #expect(StreamingMarkdown.displayed(backtickInCode) == backtickInCode)
    }

    /// Text right after a closed fence, separated by a single newline, still has its open markers
    /// closed without reading code inside the fence back into it.
    @Test func closedFenceFollowedBySingleNewline() {
        #expect(
            StreamingMarkdown.displayed("```swift\nlet a = 1\n```\n**Bold")
                == "```swift\nlet a = 1\n```\n**Bold**")
        #expect(
            StreamingMarkdown.displayed("~~~\n````\n~~~\n**Bold")
                == "~~~\n````\n~~~\n**Bold**")
        #expect(
            StreamingMarkdown.displayed("```swift\nlet s = \"```\" **\n```\nUse `foo")
                == "```swift\nlet s = \"```\" **\n```\nUse `foo`")
    }

    /// A fence opened after a closed one still holds code: nothing after its opener is touched.
    @Test func openFenceAfterClosedFenceIsLeftAlone() {
        let reopened = "```\ncode\n```\n~~~\n**Bold"
        #expect(StreamingMarkdown.displayed(reopened) == reopened)
    }

    @Test func openInlineCodeAndBoldAreClosed() {
        #expect(StreamingMarkdown.displayed("Use `foo") == "Use `foo`")
        #expect(StreamingMarkdown.displayed("**Bold") == "**Bold**")
        #expect(StreamingMarkdown.displayed("Use `") == "Use ")
        #expect(StreamingMarkdown.displayed("**Bold** done.") == "**Bold** done.")
        #expect(StreamingMarkdown.displayed("*Attachment on server: file.txt") == "*Attachment on server: file.txt")
    }
}
