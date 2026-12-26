import Foundation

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

    /// What the macOS quote comment field should do when claiming keyboard focus.
    public enum ClaimAction: Equatable, Sendable {
        case none
        case focusOnly
        case activateWindowAndFocus
    }

    public struct ClaimResolution: Equatable, Sendable {
        public let action: ClaimAction
        public let shouldPositionCaret: Bool

        public init(action: ClaimAction, shouldPositionCaret: Bool) {
            self.action = action
            self.shouldPositionCaret = shouldPositionCaret
        }
    }

    public struct SaveShortcutResult: Equatable, Sendable {
        public let handled: Bool
        public let shouldSave: Bool

        public init(handled: Bool, shouldSave: Bool) {
            self.handled = handled
            self.shouldSave = shouldSave
        }
    }

    /// Generation-guarded focus claim state for macOS `CommentTextView` (`docs/inbox.md` §4).
    /// Promotes the popover window to key only when its own parent window is currently key
    /// (never stealing from another window or app), re-claims on reused edits, and sets the
    /// initial caret once per edit without disturbing active IME composition.
    public struct CommentClaimGate: Equatable, Sendable {
        public private(set) var generation: UInt64 = 0
        public private(set) var claimedEditID: String?
        public private(set) var positionedEditID: String?
        private var didPositionWithoutEditID = false

        public init() {}

        public mutating func shouldClaimForEditUpdate(_ editID: String?) -> Bool {
            guard let editID, editID != claimedEditID else { return false }
            claimedEditID = editID
            return true
        }

        public mutating func beginClaim(editID: String? = nil) -> UInt64 {
            if let editID { claimedEditID = editID }
            generation &+= 1
            return generation
        }

        public func resolveClaim(
            generation: UInt64,
            activateFromParent: Bool,
            isAttachedToWindow: Bool,
            windowIsVisible: Bool,
            windowCanBecomeKey: Bool,
            windowIsKey: Bool,
            parentWindowIsKey: Bool,
            isAlreadyFirstResponder: Bool,
            hasMarkedText: Bool,
            editID: String?
        ) -> ClaimResolution {
            guard generation == self.generation, isAttachedToWindow, windowIsVisible else {
                return ClaimResolution(action: .none, shouldPositionCaret: false)
            }
            let action: ClaimAction
            if windowIsKey {
                action = isAlreadyFirstResponder ? .none : .focusOnly
            } else if activateFromParent, parentWindowIsKey, windowCanBecomeKey {
                action = .activateWindowAndFocus
            } else {
                return ClaimResolution(action: .none, shouldPositionCaret: false)
            }
            let shouldPositionCaret: Bool
            if hasMarkedText {
                shouldPositionCaret = false
            } else if let editID {
                shouldPositionCaret = positionedEditID != editID
            } else {
                shouldPositionCaret = !didPositionWithoutEditID
            }
            return ClaimResolution(action: action, shouldPositionCaret: shouldPositionCaret)
        }

        public mutating func markCaretPositioned(editID: String?) {
            if let editID {
                positionedEditID = editID
            } else {
                didPositionWithoutEditID = true
            }
        }

        public mutating func noteDetached() {
            generation &+= 1
        }
    }

    /// The field releases the keys when the editor opens and takes them back when it closes,
    /// whether it was saved, cancelled or dismissed.
    public static func change<ID: Equatable>(from oldID: ID?, to newID: ID?) -> Change {
        if newID != nil { return .releaseComposer }
        if oldID != nil { return .restoreComposer }
        return .unchanged
    }

    /// ⌘Return (or ⌘Enter) inside the comment editor saves when no input method is composing,
    /// and is always consumed so it never reaches the composer's Send shortcut.
    public static func handlesSaveShortcut(
        isCommandOnly: Bool,
        isReturnOrEnter: Bool,
        hasMarkedText: Bool
    ) -> SaveShortcutResult {
        guard isCommandOnly, isReturnOrEnter else {
            return SaveShortcutResult(handled: false, shouldSave: false)
        }
        return SaveShortcutResult(handled: true, shouldSave: !hasMarkedText)
    }
}

/// Generation-guarded macOS focus coordination for the main chat composer (`docs/inbox.md` §4).
/// Prevents stale async `makeFirstResponder` calls, late `onFocusChange` writebacks, and AppKit
/// fallback focus moves from stealing input while the quote comment popover is open, while
/// reliably restoring focus when the popover closes and the main window becomes key again.
public struct MacComposerFocusGate: Equatable, Sendable {
    public enum SyncAction: Equatable, Sendable {
        case none
        case requestFirstResponder(generation: UInt64)
        case deferUntilWindowKey
        case resignFirstResponder(generation: UInt64)
    }

    public private(set) var generation: UInt64 = 0
    public private(set) var pendingFocusOnKey = false

    public init() {}

    /// Whether a composer focus request (collapse expand, tap, edit, late callback) may take focus.
    public static func allowsComposerFocusRequest(quoteEditActive: Bool) -> Bool {
        !quoteEditActive
    }

    /// Whether `PillNSTextView` may become first responder right now.
    public static func allowsFirstResponder(
        isDismantled: Bool,
        suppressesFocus: Bool,
        hasTransientPresentation: Bool
    ) -> Bool {
        !isDismantled && !suppressesFocus && !hasTransientPresentation
    }

    /// Plans the AppKit responder sync for `PillTextView.updateNSView` / `onMoveToWindow`.
    public mutating func planSync(
        isDismantled: Bool,
        isFocused: Bool,
        suppressesFocus: Bool,
        isFirstResponder: Bool,
        hasWindow: Bool,
        windowIsKey: Bool,
        hasTransientPresentation: Bool
    ) -> SyncAction {
        if isDismantled {
            pendingFocusOnKey = false
            generation &+= 1
            return .none
        }
        if suppressesFocus || !isFocused {
            pendingFocusOnKey = false
            if isFirstResponder, hasWindow {
                generation &+= 1
                return .resignFirstResponder(generation: generation)
            }
            if suppressesFocus {
                generation &+= 1
            }
            return .none
        }
        if isFirstResponder {
            pendingFocusOnKey = false
            return .none
        }
        guard hasWindow else {
            pendingFocusOnKey = false
            return .none
        }
        if !windowIsKey || hasTransientPresentation {
            pendingFocusOnKey = true
            return .deferUntilWindowKey
        }
        pendingFocusOnKey = false
        generation &+= 1
        return .requestFirstResponder(generation: generation)
    }

    /// Re-verifies a queued async `makeFirstResponder` right before execution.
    public mutating func shouldExecuteRequest(
        generation: UInt64,
        isDismantled: Bool,
        isFocused: Bool,
        suppressesFocus: Bool,
        isFirstResponder: Bool,
        sameWindow: Bool,
        windowIsKey: Bool,
        hasTransientPresentation: Bool
    ) -> Bool {
        guard generation == self.generation,
              !isDismantled,
              isFocused,
              !suppressesFocus,
              !isFirstResponder,
              sameWindow else {
            return false
        }
        if !windowIsKey || hasTransientPresentation {
            pendingFocusOnKey = true
            return false
        }
        pendingFocusOnKey = false
        return true
    }

    /// Re-verifies a queued async `makeFirstResponder(nil)` right before execution.
    public func shouldExecuteResign(
        generation: UInt64,
        isDismantled: Bool,
        isFocused: Bool,
        suppressesFocus: Bool,
        isFirstResponder: Bool,
        sameWindow: Bool
    ) -> Bool {
        generation == self.generation
            && !isDismantled
            && (!isFocused || suppressesFocus)
            && isFirstResponder
            && sameWindow
    }

    /// Called when the composer's window becomes key again (for example right after a popover closes).
    public mutating func planWindowDidBecomeKey(
        isDismantled: Bool,
        isFocused: Bool,
        suppressesFocus: Bool,
        isFirstResponder: Bool,
        windowIsKey: Bool,
        hasTransientPresentation: Bool
    ) -> UInt64? {
        guard pendingFocusOnKey,
              !isDismantled,
              isFocused,
              !suppressesFocus,
              !isFirstResponder,
              windowIsKey,
              !hasTransientPresentation else {
            if isDismantled || suppressesFocus || !isFocused || isFirstResponder {
                pendingFocusOnKey = false
            }
            return nil
        }
        pendingFocusOnKey = false
        generation &+= 1
        return generation
    }

    /// Records a responder transition and returns a token when SwiftUI's binding needs an async update.
    public mutating func planFocusChangeWriteback(
        focused: Bool,
        currentBoundFocus: Bool,
        isDismantled: Bool,
        suppressesFocus: Bool
    ) -> UInt64? {
        generation &+= 1
        if focused { pendingFocusOnKey = false }
        guard !isDismantled else { return nil }
        if focused, suppressesFocus { return nil }
        guard currentBoundFocus != focused else { return nil }
        return generation
    }

    /// Re-verifies a queued async `onFocusChange` writeback against current live responder state.
    public func shouldCommitFocusChangeWriteback(
        generation: UInt64,
        focused: Bool,
        isDismantled: Bool,
        suppressesFocus: Bool,
        isCurrentlyFirstResponder: Bool,
        currentBoundFocus: Bool
    ) -> Bool {
        generation == self.generation
            && !isDismantled
            && !(focused && suppressesFocus)
            && isCurrentlyFirstResponder == focused
            && currentBoundFocus != focused
    }

    public mutating func noteDismantled() {
        pendingFocusOnKey = false
        generation &+= 1
    }
}