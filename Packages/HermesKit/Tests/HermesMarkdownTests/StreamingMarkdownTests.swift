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

    @Test func openInlineCodeAndBoldAreClosed() {
        #expect(StreamingMarkdown.displayed("Use `foo") == "Use `foo`")
        #expect(StreamingMarkdown.displayed("**Bold") == "**Bold**")
        #expect(StreamingMarkdown.displayed("Use `") == "Use ")
        #expect(StreamingMarkdown.displayed("**Bold** done.") == "**Bold** done.")
        #expect(StreamingMarkdown.displayed("*Attachment on server: file.txt") == "*Attachment on server: file.txt")
    }
}
