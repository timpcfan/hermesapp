import Foundation

/// A single-line suffix suggestion matched against the composer's current last line.
public struct PromptHistorySuggestion: Equatable, Sendable {
    /// The matched non-empty last line of the current draft.
    public let prefix: String
    /// The single-line suffix to preview and insert at the caret.
    public let suffix: String

    public init(prefix: String, suffix: String) {
        self.prefix = prefix
        self.suffix = suffix
    }

    /// The full matched history line (`prefix + suffix`).
    public var fullLine: String { prefix + suffix }
}

/// Composer context gating prompt-history preview and acceptance.
/// Every gate is checked before showing a suggestion and re-verified on acceptance.
public struct PromptHistoryGateState: Equatable, Sendable {
    public var isMainChatComposer: Bool
    public var isFocused: Bool
    public var isEnabled: Bool
    public var caretUTF16: Int
    public var selectionLengthUTF16: Int
    public var documentLengthUTF16: Int
    public var hasMarkedText: Bool
    public var isMenuOpen: Bool
    public var hasActiveQuery: Bool
    public var hasDraftCommand: Bool
    public var hasReferences: Bool
    public var hasAttachments: Bool
    public var isEditingQueued: Bool
    public var isEditingMessage: Bool
    public var isReplyingWithQuotes: Bool
    public var hasHelperSteerTarget: Bool
    public var isAnsweringRequest: Bool
    public var isDictatingOrRecording: Bool
    public var isQuoteCommentOpen: Bool
    public var isDismissedForCurrentInput: Bool

    public init(
        isMainChatComposer: Bool = true,
        isFocused: Bool = false,
        isEnabled: Bool = true,
        caretUTF16: Int = 0,
        selectionLengthUTF16: Int = 0,
        documentLengthUTF16: Int = 0,
        hasMarkedText: Bool = false,
        isMenuOpen: Bool = false,
        hasActiveQuery: Bool = false,
        hasDraftCommand: Bool = false,
        hasReferences: Bool = false,
        hasAttachments: Bool = false,
        isEditingQueued: Bool = false,
        isEditingMessage: Bool = false,
        isReplyingWithQuotes: Bool = false,
        hasHelperSteerTarget: Bool = false,
        isAnsweringRequest: Bool = false,
        isDictatingOrRecording: Bool = false,
        isQuoteCommentOpen: Bool = false,
        isDismissedForCurrentInput: Bool = false
    ) {
        self.isMainChatComposer = isMainChatComposer
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.caretUTF16 = caretUTF16
        self.selectionLengthUTF16 = selectionLengthUTF16
        self.documentLengthUTF16 = documentLengthUTF16
        self.hasMarkedText = hasMarkedText
        self.isMenuOpen = isMenuOpen
        self.hasActiveQuery = hasActiveQuery
        self.hasDraftCommand = hasDraftCommand
        self.hasReferences = hasReferences
        self.hasAttachments = hasAttachments
        self.isEditingQueued = isEditingQueued
        self.isEditingMessage = isEditingMessage
        self.isReplyingWithQuotes = isReplyingWithQuotes
        self.hasHelperSteerTarget = hasHelperSteerTarget
        self.isAnsweringRequest = isAnsweringRequest
        self.isDictatingOrRecording = isDictatingOrRecording
        self.isQuoteCommentOpen = isQuoteCommentOpen
        self.isDismissedForCurrentInput = isDismissedForCurrentInput
    }

    /// True only when the composer is focused at the very end of plain text with no selection,
    /// no IME marked text, and no competing menu or special input mode.
    public var allowsCompletion: Bool {
        isMainChatComposer
            && isFocused
            && isEnabled
            && selectionLengthUTF16 == 0
            && caretUTF16 == documentLengthUTF16
            && documentLengthUTF16 > 0
            && !hasMarkedText
            && !isMenuOpen
            && !hasActiveQuery
            && !hasDraftCommand
            && !hasReferences
            && !hasAttachments
            && !isEditingQueued
            && !isEditingMessage
            && !isReplyingWithQuotes
            && !hasHelperSteerTarget
            && !isAnsweringRequest
            && !isDictatingOrRecording
            && !isQuoteCommentOpen
            && !isDismissedForCurrentInput
    }
}

/// Pure case-sensitive prefix matcher for prompt history.
public enum PromptHistoryMatcher {
    /// Returns the last line of `text` (everything after the final newline, or all of `text` when
    /// single-line). Returns an empty string when `text` ends with a newline.
    public static func lastLine(of text: String) -> String {
        guard let newline = text.lastIndex(where: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) else {
            return text
        }
        return String(text[text.index(after: newline)...])
    }

    /// Splits a history entry into lines, preserving grapheme clusters.
    public static func lines(of entry: String) -> [String] {
        entry.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
            .map(String.init)
    }

    /// Matches the non-empty last line of `text` against every line of `localEntries` (current
    /// conversation, most-recent first) and then `remoteEntries` (profile history, most-recent
    /// first). Exact case-sensitive prefix match, skipping exact matches, returning one suffix.
    public static func match(
        text: String,
        gate: PromptHistoryGateState,
        localEntries: [String],
        remoteEntries: [String]
    ) -> PromptHistorySuggestion? {
        guard gate.allowsCompletion else { return nil }
        guard !text.contains("\u{FFFC}"), !text.hasPrefix("/") else { return nil }
        let prefix = lastLine(of: text)
        guard !prefix.isEmpty, !prefix.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard !prefix.hasPrefix("/") else { return nil }

        if let suffix = firstSuffix(matching: prefix, in: localEntries) {
            return PromptHistorySuggestion(prefix: prefix, suffix: suffix)
        }
        if let suffix = firstSuffix(matching: prefix, in: remoteEntries) {
            return PromptHistorySuggestion(prefix: prefix, suffix: suffix)
        }
        return nil
    }

    private static func firstSuffix(matching prefix: String, in entries: [String]) -> String? {
        let prefixCount = prefix.count
        for entry in entries {
            guard PromptHistoryFilter.isSafePlainUserPrompt(entry) else { continue }
            // Check each line of multi-line entries, most recent line first.
            for line in lines(of: entry).reversed() {
                guard line.count > prefixCount else { continue }
                let splitIndex = line.index(line.startIndex, offsetBy: prefixCount)
                // Grapheme-boundary exact case-sensitive comparison: never slices inside ZWJ emoji
                // or combining sequences, and never folds case.
                guard line[..<splitIndex] == prefix[...] else { continue }
                let suffix = String(line[splitIndex...])
                guard !suffix.isEmpty else { continue }
                return suffix
            }
        }
        return nil
    }
}
