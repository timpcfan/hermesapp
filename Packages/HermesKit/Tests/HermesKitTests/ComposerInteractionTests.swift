import Testing
@testable import HermesKit

@Suite("Composer interaction decisions")
struct ComposerInteractionTests {
    @Test func escapeDismissesQueryThenLeavesCommandModeWithAnArgument() {
        #expect(ComposerEscape.action(hasQuery: true, hasCommand: true) == .dismissQuery)
        #expect(ComposerEscape.action(hasQuery: false, hasCommand: true) == .leaveCommand)
        #expect(ComposerEscape.action(hasQuery: false, hasCommand: false) == .none)
    }

    @Test func commandReturnRedirectIsIgnoredWhileAnInputMethodComposes() {
        #expect(!ComposerKeyEquivalent.redirects(isFirstResponder: true, hasMarkedText: true, isReturn: true, isCommandOnly: true))
        #expect(ComposerKeyEquivalent.redirects(isFirstResponder: true, hasMarkedText: false, isReturn: true, isCommandOnly: true))
        #expect(!ComposerKeyEquivalent.redirects(isFirstResponder: false, hasMarkedText: false, isReturn: true, isCommandOnly: true))
        #expect(!ComposerKeyEquivalent.redirects(isFirstResponder: true, hasMarkedText: false, isReturn: false, isCommandOnly: true))
        #expect(!ComposerKeyEquivalent.redirects(isFirstResponder: true, hasMarkedText: false, isReturn: true, isCommandOnly: false))
    }

    @Test func closingTheQuoteCommentEditorFocusesTheComposerAgain() {
        #expect(QuoteCommentFocus.change(from: nil as Int?, to: nil) == .unchanged)
        #expect(QuoteCommentFocus.change(from: nil as Int?, to: 1) == .releaseComposer)
        #expect(QuoteCommentFocus.change(from: 1, to: 1) == .releaseComposer)
        #expect(QuoteCommentFocus.change(from: 1, to: 2) == .releaseComposer)
        #expect(QuoteCommentFocus.change(from: 1, to: nil as Int?) == .restoreComposer)
    }
}
