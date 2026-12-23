import Foundation
import Testing
@testable import HermesKit

/// What the composer holds is set aside whole while a queued message is edited in the field, and
/// comes back whole when the edit is saved or cancelled (`docs/follow-ups.md` §4b).
@Suite("The composer's draft, set aside and back")
struct ComposerDraftTests {
    private typealias Draft = ComposerDraft<String, String>

    private let quote = QuotedReply.Draft([.init(author: "Hermes", quote: "Ship it on Friday", rowID: "m1")])

    @Test func everythingInTheComposerComesBack() {
        let draft = Draft(
            text: "ask @writer about this", references: [MessageReference(kind: .bot, value: "writer", location: 4)],
            quotes: quote, images: ["photo 1", "photo 2"], files: ["notes.pdf"], skills: ["research", "humanizer"]
        )
        #expect(draft.setAside?.restored(beside: QuotedReply.Draft()) == draft)
    }

    @Test(arguments: [
        Draft(images: ["photo"]),
        Draft(files: ["notes.pdf"]),
        Draft(skills: ["research"]),
        Draft(command: "goal"),
        Draft(images: ["photo"], files: ["notes.pdf"], skills: ["research"]),
        Draft(text: "words", images: ["photo"], files: ["notes.pdf"], skills: ["research"]),
        Draft(text: "words"),
        Draft(command: "goal", quotes: QuotedReply.Draft([.init(author: "Hermes", quote: "Friday", rowID: "m1")])),
    ])
    func anyOneThingIsEnoughToSetAside(_ draft: ComposerDraft<String, String>) {
        #expect(!draft.isEmpty)
        #expect(draft.setAside?.restored(beside: QuotedReply.Draft()) == draft)
    }

    @Test func anEmptyComposerSetsNothingAside() {
        #expect(Draft().setAside == nil)
        #expect(Draft(text: " \n ").setAside == nil)
    }

    /// Edit one row, then another, then cancel: the first edit's content never joins the draft.
    @Test func editingASecondRowKeepsTheDraftAsItWas() {
        let draft = Draft(text: "mine", images: ["mine.jpg"], files: ["mine.pdf"], skills: ["mine"])
        var composer = draft
        for row in ["first", "second"] {
            let aside = composer.setAside
            composer = Draft(text: row, images: ["\(row).jpg"], files: ["\(row).pdf"], skills: [row])
            composer = aside?.restored(beside: QuotedReply.Draft()) ?? Draft()
        }
        #expect(composer == draft)
    }

    @Test func quotesLeftInTheBarStayFirstAndNeverDouble() {
        let left = QuotedReply.Draft([.init(author: "You", quote: "Which day?", rowID: "m0")])
        let back = Draft(quotes: quote, images: ["photo"]).restored(beside: left)
        #expect(back.quotes.passages.map(\.quote) == ["Which day?", "Ship it on Friday"])
        #expect(back.images == ["photo"])
        #expect(Draft(quotes: quote).restored(beside: quote).quotes == quote)
    }

    @Test func aReferenceWhoseWordsAreGoneStaysOut() {
        let draft = Draft(text: "hello", references: [MessageReference(kind: .bot, value: "writer", location: 0)], images: ["photo"])
        let back = draft.restored(beside: QuotedReply.Draft())
        #expect(back.references.isEmpty)
        #expect(back.images == ["photo"])
    }

    /// Pilot multiple passage comments: distinct comments (even on identical quoted words, with no
    /// text in the composer) survive set-aside and merge beside leftover quotes without collapsing.
    @Test func multiplePassageCommentsWithoutTextSurviveSetAsideAndRestore() {
        let first = QuotedReply.Passage(author: "Hermes", quote: "Ship it on Friday", rowID: "m1", comment: "Confirm CI green first")
        let second = QuotedReply.Passage(author: "Hermes", quote: "Ship it on Friday", rowID: "m1", comment: "Also update release notes")
        let quotes = QuotedReply.Draft([first, second])
        let draft = Draft(quotes: quotes, images: ["screenshot.png"], files: ["clip.mp4"], skills: ["release"])

        #expect(!draft.isEmpty)
        let aside = draft.setAside
        #expect(aside != nil)

        // Cancel / normal restore with empty bar brings every comment, attachment and skill back.
        let cancelled = aside?.restored(beside: QuotedReply.Draft())
        #expect(cancelled == draft)
        #expect(cancelled?.quotes.passages.map(\.comment) == ["Confirm CI green first", "Also update release notes"])

        // Edited message sent with an unconsumed quote keeps that quote first, then both comments.
        let leftover = QuotedReply.Draft([.init(author: "You", quote: "Check staging", rowID: "m2")])
        let restoredBeside = aside?.restored(beside: leftover)
        #expect(restoredBeside?.quotes.passages.map(\.quote) == ["Check staging", "Ship it on Friday", "Ship it on Friday"])
        #expect(restoredBeside?.quotes.passages.map(\.comment) == ["", "Confirm CI green first", "Also update release notes"])
        #expect(restoredBeside?.images == ["screenshot.png"])
        #expect(restoredBeside?.files == ["clip.mp4"])
        #expect(restoredBeside?.skills == ["release"])
    }

    /// A command pill with its argument text and valid references survives set-aside and restore.
    @Test func commandWithArgumentAndReferencesSurvivesSetAside() {
        let ref = MessageReference(kind: .file, value: "docs/follow-ups.md", location: 7)
        let draft = Draft(text: "review @file:docs/follow-ups.md", references: [ref], command: "goal")
        #expect(!draft.isEmpty)
        let restored = draft.setAside?.restored(beside: QuotedReply.Draft())
        #expect(restored == draft)
        #expect(restored?.command == "goal")
        #expect(restored?.text == "review @file:docs/follow-ups.md")
        #expect(restored?.references == [ref])
    }
}
