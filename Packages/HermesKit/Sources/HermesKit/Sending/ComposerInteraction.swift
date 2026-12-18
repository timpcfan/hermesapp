/// Composer key decisions kept outside the views so they can be tested (`docs/composer.md` §5,
/// `docs/commands-and-references.md` §2, `docs/inbox.md` §4).
public enum ComposerEscape {
    public enum Action: Equatable, Sendable {
        case dismissQuery
        case leaveCommand
        case dismissPromptSuggestion
        case none
    }

    /// Escape closes the open slash menu first; otherwise it leaves command mode, keeping the
    /// argument in the field; otherwise it hides an active prompt-history suggestion until the
    /// input changes.
    public static func action(hasQuery: Bool, hasCommand: Bool, hasPromptSuggestion: Bool = false) -> Action {
        if hasQuery { return .dismissQuery }
        if hasCommand { return .leaveCommand }
        if hasPromptSuggestion { return .dismissPromptSuggestion }
        return .none
    }
}

/// Mac keyboard acceptance gate for inline prompt-history completion (`docs/composer.md` §5).
/// Only bare Right Arrow or bare End accepts a visible suggestion, never while an input method
/// is composing marked text or when modifier keys are held.
public enum PromptHistoryKeyGate {
    public enum Trigger: Equatable, Sendable {
        case rightArrow
        case endKey
        case other
    }

    public static func accepts(
        trigger: Trigger,
        hasSuggestion: Bool,
        hasMarkedText: Bool,
        hasModifierKeys: Bool
    ) -> Bool {
        guard hasSuggestion, !hasMarkedText, !hasModifierKeys else { return false }
        return trigger == .rightArrow || trigger == .endKey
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
