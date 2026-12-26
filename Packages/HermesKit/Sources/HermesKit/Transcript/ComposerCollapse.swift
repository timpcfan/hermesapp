import Foundation

/// When the iPhone or Mac chat composer folds away while reading back (`docs/chat.md` §4,
/// `docs/composer.md` §5) and how the transcript normalizes its distance from the bottom so
/// collapsing or expanding never flips `isFollowing` or yanks the scroll view.
public enum ComposerCollapse {
    /// Distance from the bottom (in expanded-composer coordinates) at or below which the reader is
    /// at the end. Matches `TranscriptView`'s `atEnd` threshold so following and collapsing share
    /// one rule.
    public static let expandThreshold: Double = 72

    /// Extra margin above the expected inset drop before collapsing, so collapsing never shrinks
    /// `UIScrollView`'s maximum offset past the current position and pushes content down.
    public static let hysteresisMargin: Double = 16

    /// The last row can settle 8 pt short of the scroll limit after a jump to latest.
    /// Keep this below the folding margin so the two transitions cannot trigger each other.
    private static let returnTolerance: Double = 8

    /// Minimum time after an interactive drag starts before folding the bar, so a quick tap on a
    /// link or button never flickers the composer away.
    public static let debounceMilliseconds: Int = 120

    /// Minimum vertical movement (points) to treat a drag shorter than `debounceMilliseconds` as
    /// a real scroll rather than a touch jitter.
    public static let minimumScrollDisplacement: Double = 4

    /// Everything the collapse decision reads.
    public struct State: Equatable, Sendable {
        public var isCollapsed: Bool
        public var isPhoneCompact: Bool
        public var fillsScreen: Bool
        public var isEmpty: Bool
        public var settled: Bool
        public var effectiveDistance: Double
        /// Measurements `decide` never reads, kept for `CollapseProbe` to log so a replay can see
        /// what the geometry did around a flip. Adding them here changes no decision.
        public var rawDistance: Double?
        public var inset: Double
        public var container: Double
        public var collapseDelta: Double
        public var hasLaterRows: Bool
        public var keyboardUp: Bool
        public var hasBlockingCard: Bool
        public var isListening: Bool
        public var isDictatingOrRecording: Bool
        public var isLandingOrGliding: Bool
        /// Milliseconds since interactive scrolling began, or `nil` when idle outside a suppressed
        /// brief touch.
        public var scrollElapsedMs: Int?
        /// The person explicitly expanded the composer (for example by tapping Reply).
        public var userExpanded: Bool
        /// A composer-hosted picker, sheet, popover, trim queue, alert, or attachment import is active.
        public var isInteracting: Bool
        /// On macOS, expanding -> collapsing requires an intentional upward scroll away from the
        /// bottom so opening at unread, search results, warm restore, or a growing reply never
        /// auto-collapses the bar.
        public var requiresUserScrollToCollapse: Bool
        /// Whether the person has actively scrolled up away from the bottom in the current visit.
        public var hasUserScrolledAway: Bool

        /// At the folded viewport's end the normalized distance still includes the height
        /// freed by the bar. Count that space only when bringing the bar back.
        public var isAtEnd: Bool {
            ComposerCollapse.isAtEnd(effectiveDistance: effectiveDistance, hasLaterRows: hasLaterRows)
                || (isCollapsed && !hasLaterRows && effectiveDistance <= collapseDelta + ComposerCollapse.returnTolerance)
        }

        public init(
            isCollapsed: Bool = false,
            isPhoneCompact: Bool = true,
            fillsScreen: Bool = true,
            isEmpty: Bool = false,
            settled: Bool = true,
            effectiveDistance: Double = 0,
            rawDistance: Double? = nil,
            inset: Double = 0,
            container: Double = 0,
            collapseDelta: Double = 48,
            hasLaterRows: Bool = false,
            keyboardUp: Bool = false,
            hasBlockingCard: Bool = false,
            isListening: Bool = false,
            isDictatingOrRecording: Bool = false,
            isLandingOrGliding: Bool = false,
            scrollElapsedMs: Int? = nil,
            userExpanded: Bool = false,
            isInteracting: Bool = false,
            requiresUserScrollToCollapse: Bool = false,
            hasUserScrolledAway: Bool = false
        ) {
            self.isCollapsed = isCollapsed
            self.isPhoneCompact = isPhoneCompact
            self.fillsScreen = fillsScreen
            self.isEmpty = isEmpty
            self.settled = settled
            self.effectiveDistance = effectiveDistance
            self.rawDistance = rawDistance
            self.inset = inset
            self.container = container
            self.collapseDelta = collapseDelta
            self.hasLaterRows = hasLaterRows
            self.keyboardUp = keyboardUp
            self.hasBlockingCard = hasBlockingCard
            self.isListening = isListening
            self.isDictatingOrRecording = isDictatingOrRecording
            self.isLandingOrGliding = isLandingOrGliding
            self.scrollElapsedMs = scrollElapsedMs
            self.userExpanded = userExpanded
            self.isInteracting = isInteracting
            self.requiresUserScrollToCollapse = requiresUserScrollToCollapse
            self.hasUserScrolledAway = hasUserScrolledAway
        }
    }

    /// Tracks explicit composer expansion on iPhone across keyboard event orderings,
    /// active composer pickers/sheets/imports, explicit dismissal, and renewed scrolling.
    public struct Expansion: Equatable, Sendable {
        public var userExpanded: Bool
        public var composerFocused: Bool
        public var keyboardVisible: Bool
        public var isInteracting: Bool
        /// True when focus loss or keyboard dismissal began because a composer interaction
        /// (picker, sheet, popover, trim queue, or async import) took over, so a late
        /// `keyboardDidHide` or `focusChanged(false)` from that transient dismissal never folds
        /// the composer before selection delivery or focus restoration finishes.
        public var hadTransientKeyboardDismissal: Bool

        public init(
            userExpanded: Bool = false,
            composerFocused: Bool = false,
            keyboardVisible: Bool = false,
            isInteracting: Bool = false,
            hadTransientKeyboardDismissal: Bool = false
        ) {
            self.userExpanded = userExpanded
            self.composerFocused = composerFocused
            self.keyboardVisible = keyboardVisible
            self.isInteracting = isInteracting
            self.hadTransientKeyboardDismissal = hadTransientKeyboardDismissal
        }

        public var keyboardUp: Bool {
            composerFocused || keyboardVisible
        }

        /// On macOS, idle first-responder focus after opening a chat or sending a message must not
        /// block upward scrolling from collapsing the bar; only an explicitly expanded, focused
        /// editing session (e.g. clicking Reply, Edit, or Quote) holds the bar open.
        public var isExplicitlyEditing: Bool {
            userExpanded && composerFocused
        }

        /// Whether tapping the transcript should explicitly dismiss the keyboard or expanded bar.
        public var allowsExplicitTapDismiss: Bool {
            composerFocused || (userExpanded && !isInteracting)
        }

        /// On macOS, clicking the transcript body exits an explicitly expanded composer without
        /// intercepting clicks during normal reading.
        public var allowsMacExplicitTapDismiss: Bool {
            userExpanded && !isInteracting
        }

        /// User explicitly opened the composer (tapped collapsed Reply, Quote, or Edit).
        public mutating func expandAndFocus() {
            userExpanded = true
            composerFocused = true
            hadTransientKeyboardDismissal = false
        }

        /// Active composer presentation, handoff, or async attachment import changed.
        public mutating func interactionChanged(_ active: Bool) {
            let wasActive = isInteracting
            isInteracting = active
            if active, !wasActive {
                if userExpanded || keyboardUp {
                    userExpanded = true
                }
                if keyboardUp {
                    hadTransientKeyboardDismissal = true
                }
            }
        }

        /// Composer text field focus changed.
        public mutating func focusChanged(_ focused: Bool) {
            composerFocused = focused
            if focused {
                hadTransientKeyboardDismissal = false
            } else if isInteracting {
                hadTransientKeyboardDismissal = true
            } else if !keyboardVisible, !hadTransientKeyboardDismissal {
                userExpanded = false
            }
        }

        /// `UIResponder.keyboardWillShowNotification`.
        public mutating func keyboardWillShow() {
            keyboardVisible = true
            if composerFocused {
                hadTransientKeyboardDismissal = false
            }
        }

        /// `UIResponder.keyboardDidHideNotification`.
        public mutating func keyboardDidHide() {
            keyboardVisible = false
            if isInteracting {
                hadTransientKeyboardDismissal = true
            } else if !composerFocused, !hadTransientKeyboardDismissal {
                userExpanded = false
            }
        }

        /// User explicitly tapped the transcript to dismiss the keyboard or expanded bar.
        public mutating func explicitDismiss() {
            guard !isInteracting else { return }
            composerFocused = false
            hadTransientKeyboardDismissal = false
            if !keyboardVisible {
                userExpanded = false
            }
        }

        /// Focus left the field on macOS because a transient popover or sheet opened on the same
        /// window. Keeps `userExpanded` alive until that interaction finishes.
        public mutating func transientFocusLoss() {
            composerFocused = false
            if userExpanded {
                hadTransientKeyboardDismissal = true
            }
        }

        /// User resumed intentional transcript scrolling while idle.
        public mutating func renewedScroll() {
            guard !isInteracting, !keyboardUp else { return }
            userExpanded = false
            hadTransientKeyboardDismissal = false
        }

        /// On macOS, an intentional upward scroll while idle (not interacting and not in an
        /// explicitly expanded + focused editing session) clears `userExpanded`.
        public mutating func renewedScrollOnDesktop() {
            guard !isInteracting, !isExplicitlyEditing else { return }
            userExpanded = false
            hadTransientKeyboardDismissal = false
        }

        /// Transcript returned to the bottom while idle; normal at-bottom rules keep the bar open.
        public mutating func reachedBottom() {
            guard !isInteracting, !keyboardUp else { return }
            userExpanded = false
            hadTransientKeyboardDismissal = false
        }

        /// On macOS, returning to the bottom clears `userExpanded` even if the field keeps idle
        /// first-responder focus, so a later upward scroll can collapse again without stealing
        /// the cursor.
        public mutating func reachedBottomOnDesktop() {
            guard !isInteracting else { return }
            userExpanded = false
            hadTransientKeyboardDismissal = false
        }

        /// Conversation switched: clear chat-scoped expansion, focus, and interaction state.
        public mutating func resetForConversationSwitch() {
            userExpanded = false
            composerFocused = false
            isInteracting = false
            hadTransientKeyboardDismissal = false
        }
    }

    /// Tracks one presentation of a composer media, file, or camera picker so late selection
    /// delivery after sheet dismissal imports at most once and never leaks across conversations.
    public struct PickerSession: Equatable, Sendable {
        public var isPresented: Bool
        public var originConversationID: UUID?

        public init(isPresented: Bool = false, originConversationID: UUID? = nil) {
            self.isPresented = isPresented
            self.originConversationID = originConversationID
        }

        public mutating func open(for conversationID: UUID) {
            originConversationID = conversationID
            isPresented = true
        }

        /// Consumes a non-empty picker delivery at most once per opening, verifying it still
        /// belongs to `activeConversationID`.
        public mutating func consume(itemCount: Int, activeConversationID: UUID) -> UUID? {
            guard itemCount > 0, let origin = originConversationID else { return nil }
            originConversationID = nil
            guard origin == activeConversationID else { return nil }
            return origin
        }

        /// Consumes a picker failure at most once per opening for `activeConversationID`.
        public mutating func consumeFailure(activeConversationID: UUID) -> Bool {
            guard let origin = originConversationID else { return false }
            originConversationID = nil
            return origin == activeConversationID
        }

        public mutating func reset() {
            isPresented = false
            originConversationID = nil
        }
    }

    /// Distance from the end normalized to the expanded composer's geometry.
    ///
    /// While collapsed, `containerSize.height` grows immediately on frame 1 (often before SwiftUI
    /// finishes animating `contentInsets.bottom`), which immediately shrinks the raw distance by
    /// `Δ`. Taking `max(insetDelta, containerDelta)` keeps `effectiveDistance` invariant from the
    /// very first collapse frame through spring settle and eliminates `[72, 72 + Δ]` false `atEnd`
    /// flips and oscillation.
    public static func effectiveDistance(
        rawDistance: Double,
        isCollapsed: Bool,
        expandedBottomInset: Double,
        currentBottomInset: Double,
        expandedContainerHeight: Double = 0,
        currentContainerHeight: Double = 0
    ) -> Double {
        guard isCollapsed else { return rawDistance }
        let insetDelta = expandedBottomInset > 0 ? max(0, expandedBottomInset - currentBottomInset) : 0
        let containerDelta = expandedContainerHeight > 0 ? max(0, currentContainerHeight - expandedContainerHeight) : 0
        return rawDistance + max(insetDelta, containerDelta)
    }

    /// Normal follow distance. The folded composer also accounts for its freed height in `State.isAtEnd`.
    public static func isAtEnd(effectiveDistance: Double, hasLaterRows: Bool) -> Bool {
        effectiveDistance <= expandThreshold && !hasLaterRows
    }

    /// Distance required before collapsing from the expanded state. Always at least
    /// `expandThreshold`, and at least `collapseDelta + hysteresisMargin` when the bar is tall
    /// (Inspector pill, multi-line draft, etc.).
    public static func collapseThreshold(estimatedCollapseDelta: Double) -> Double {
        max(expandThreshold, max(0, estimatedCollapseDelta) + hysteresisMargin)
    }

    /// Whether a brief (< 120 ms) drag that already returned to `.idle` should be treated as a
    /// tap/jitter rather than an intentional scroll.
    public static func isBriefTap(elapsedMs: Int, displacement: Double) -> Bool {
        elapsedMs < debounceMilliseconds && abs(displacement) < minimumScrollDisplacement
    }

    /// Whether a scroll gesture moved upward (toward older messages, decreasing `top`) far enough
    /// to count as actively scrolling away from the bottom on macOS.
    public static func didScrollUp(from startTop: Double, to currentTop: Double) -> Bool {
        startTop - currentTop >= minimumScrollDisplacement
    }

    /// Whether the collapsed Reply button shows its orange indicator dot.
    ///
    /// Matches `ConversationModel`'s composer content check (`hasDraftText`, attachments, files,
    /// skills when idle), plus quoted replies, active edits, command mode, and queued follow-ups.
    public static func hasDraftBadge(
        hasDraftText: Bool,
        hasAttachments: Bool,
        hasFiles: Bool,
        hasSkills: Bool,
        isWorking: Bool,
        hasQuotes: Bool,
        hasDraftCommand: Bool,
        isEditing: Bool,
        hasQueued: Bool
    ) -> Bool {
        hasDraftText
            || hasAttachments
            || hasFiles
            || (hasSkills && !isWorking)
            || hasQuotes
            || hasDraftCommand
            || isEditing
            || hasQueued
    }

    /// Pure collapse decision: `true` folds the bottom bar into the two round buttons.
    public static func decide(_ state: State) -> Bool {
        // Hard gates: non-iPhone, unsettled, empty, short chat, keyboard, blocking cards,
        // active Listen/dictation/voice recording, sending glide, explicit user expansion,
        // or active composer interaction/picker/import.
        guard state.isPhoneCompact,
              state.settled,
              !state.isEmpty,
              state.fillsScreen,
              !state.keyboardUp,
              !state.hasBlockingCard,
              !state.isListening,
              !state.isDictatingOrRecording,
              !state.isLandingOrGliding,
              !state.userExpanded,
              !state.isInteracting
        else { return false }

        if state.isAtEnd { return false }
        if state.isCollapsed { return true }

        // On macOS, only active upward scrolling away from the bottom (or explicitly dismissing an
        // expanded composer after scrolling away) transitions from expanded to collapsed.
        if state.requiresUserScrollToCollapse, !state.hasUserScrolledAway {
            return false
        }

        // Expanding → collapsing requires clearing the hysteresis threshold so shrinking the bottom
        // inset cannot hit `UIScrollView`/`NSScrollView`'s maximum-offset clamp.
        let threshold = collapseThreshold(estimatedCollapseDelta: state.collapseDelta)
        guard state.hasLaterRows || state.effectiveDistance > threshold else {
            return false
        }

        // Active drag or suppressed brief touch: wait for the 120 ms debounce before folding.
        if let elapsed = state.scrollElapsedMs, elapsed < debounceMilliseconds {
            return false
        }

        return true
    }
}
