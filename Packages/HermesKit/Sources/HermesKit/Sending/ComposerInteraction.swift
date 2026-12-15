/// Composer key decisions kept outside the views so they can be tested (`docs/composer.md` §5,
/// `docs/commands-and-references.md` §2, `docs/inbox.md` §4).
public enum ComposerEscape {
    public enum Action: Equatable, Sendable {
        case dismissQuery
        case leaveCommand
        case none
    }

    /// Escape closes the open slash menu first; otherwise it leaves command mode, keeping the
    /// argument in the field.
    public static func action(hasQuery: Bool, hasCommand: Bool) -> Action {
        if hasQuery { return .dismissQuery }
        if hasCommand { return .leaveCommand }
        return .none
    }
}

/// What the Mac's composer text view does with a key equivalent before AppKit inserts text.
public enum ComposerKeyEquivalent {
    /// ⌘Return redirects or sends only while the field is first responder and no input method is
    /// composing marked text (`docs/composer.md` §5).
    public static func redirects(isFirstResponder: Bool, hasMarkedText: Bool, isReturn: Bool, isCommandOnly: Bool) -> Bool {
        isFirstResponder && !hasMarkedText && isReturn && isCommandOnly
    }
}

/// Where the composer's keyboard focus goes around the quote comment editor (`docs/inbox.md` §4).
public enum QuoteCommentFocus {
    public enum Change: Equatable, Sendable {
        case releaseComposer
        case restoreComposer
        case unchanged
    }

    /// The field releases the keys when the editor opens and takes them back when it closes,
    /// whether it was saved, cancelled or dismissed.
    public static func change<ID: Equatable>(from oldID: ID?, to newID: ID?) -> Change {
        if newID != nil { return .releaseComposer }
        if oldID != nil { return .restoreComposer }
        return .unchanged
    }
}
