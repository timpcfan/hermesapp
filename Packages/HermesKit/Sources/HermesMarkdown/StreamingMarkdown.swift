import Foundation

/// While a reply streams, a bold or code span that has opened but not closed yet would show its
/// raw markers (`**`, a backtick) until the rest arrives; shown closed, it reads as it will.
public enum StreamingMarkdown {
    public static func displayed(_ text: String) -> String {
        // Inside an open code block the text is code already, even when it contains backticks.
        guard let afterClosedFence = MarkdownDocument.startAfterClosedFence(text) else { return text }
        let afterBlankLine = text.range(of: "\n\n", options: .backwards)?.upperBound ?? text.startIndex
        // Markers inside a closed fence with no blank line after it aren't part of the paragraph
        // that can be left open, so the paragraph starts no earlier than the fence's end.
        let afterFence = text.utf8.index(text.utf8.startIndex, offsetBy: afterClosedFence)
        let start = max(afterBlankLine, afterFence)
        guard start < text.endIndex else { return text }
        // Only the last paragraph can have a marker left open, and it is read as a slice of the
        // text: with nothing to close in it, the usual frame, the text is handed back as it is
        // rather than copied to have that paragraph pasted on again.
        let lastParagraph = text[start...]
        // Half of a "**" that has just arrived; not the end of a file's note, which arrives whole
        // and is drawn as the file (`docs/chat.md` §3a).
        let endsOnNote = lastParagraph.split(separator: "\n").last?.trimmingCharacters(in: .whitespaces).hasPrefix("*Attachment on server: ") == true
        let halfBold = lastParagraph.hasSuffix("*") && !lastParagraph.hasSuffix("**") && !lastParagraph.hasSuffix(" *")
            && lastParagraph.count > 1 && !endsOnNote
        let paragraph = halfBold ? lastParagraph.dropLast() : lastParagraph
        let spans = paragraph.replacingOccurrences(of: "```", with: "")
        let opensCode = spans.filter { $0 == "`" }.count % 2 == 1
        let opensBold = !opensCode && spans.components(separatedBy: "**").count % 2 == 0
        guard halfBold || opensCode || opensBold else { return text }
        let head = String(text[..<start])
        var closed = String(paragraph)
        if opensCode {
            if closed.hasSuffix("`") {
                closed.removeLast() // only just opened: nothing to show in it yet
            } else {
                closed += "`"
            }
        } else if opensBold {
            if closed.hasSuffix("**") {
                closed.removeLast(2)
            } else {
                // A closer must touch the text before it to close anything.
                while closed.last?.isWhitespace == true { closed.removeLast() }
                closed += "**"
            }
        }
        return head + closed
    }
}
