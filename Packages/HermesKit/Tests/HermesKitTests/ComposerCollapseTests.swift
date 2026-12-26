import Foundation
import Testing
@testable import HermesKit

@Suite("Composer collapse")
struct ComposerCollapseTests {
    @Test func effectiveDistanceStaysInvariantWhenCollapsed() {
        // P0 measured: expanded inset 132 pt, collapsed inset 98 pt (Δ = 34 pt).
        // Raw distance drops from 90 pt to 56 pt on collapse; effective distance must remain 90 pt.
        let expanded = ComposerCollapse.effectiveDistance(
            rawDistance: 90, isCollapsed: false, expandedBottomInset: 132, currentBottomInset: 132
        )
        let collapsed = ComposerCollapse.effectiveDistance(
            rawDistance: 56, isCollapsed: true, expandedBottomInset: 132, currentBottomInset: 98
        )
        #expect(expanded == 90)
        #expect(collapsed == 90)
        #expect(ComposerCollapse.isAtEnd(effectiveDistance: collapsed, hasLaterRows: false) == false)
    }

    @Test func effectiveDistanceStaysInvariantOnFrame1BeforeInsetAnimates() {
        // On iOS 27, frame 1 of `.safeAreaBar` collapse grows `containerSize.height` immediately
        // (626 -> 674, +48 pt) while `contentInsets.bottom` still reads 132 pt. Raw distance drops
        // immediately from 105 pt to 57 pt; normalizing via containerDelta keeps it at 105 pt.
        let frame1 = ComposerCollapse.effectiveDistance(
            rawDistance: 57,
            isCollapsed: true,
            expandedBottomInset: 132,
            currentBottomInset: 132,
            expandedContainerHeight: 626,
            currentContainerHeight: 674
        )
        #expect(frame1 == 105)
        #expect(ComposerCollapse.isAtEnd(effectiveDistance: frame1, hasLaterRows: false) == false)

        // Settled collapsed state: both insetDelta and containerDelta equal 48 pt.
        let settled = ComposerCollapse.effectiveDistance(
            rawDistance: 57,
            isCollapsed: true,
            expandedBottomInset: 132,
            currentBottomInset: 84,
            expandedContainerHeight: 626,
            currentContainerHeight: 674
        )
        #expect(settled == 105)
    }

    @Test func effectiveDistanceNeverSubtractsWhenInsetGrows() {
        let value = ComposerCollapse.effectiveDistance(
            rawDistance: 120, isCollapsed: true, expandedBottomInset: 132, currentBottomInset: 150
        )
        #expect(value == 120)
    }

    @Test func effectiveDistanceFallsBackWhenExpandedInsetUnknown() {
        let value = ComposerCollapse.effectiveDistance(
            rawDistance: 85, isCollapsed: true, expandedBottomInset: 0, currentBottomInset: 84
        )
        #expect(value == 85)
    }

    @Test func collapseThresholdAppliesHysteresisForTallBar() {
        // Normal bar Δ = 48 pt -> max(72, 64) = 72 pt.
        #expect(ComposerCollapse.collapseThreshold(estimatedCollapseDelta: 48) == 72)
        // Tall bar (Inspector pill + multi-line draft) Δ = 110 pt -> max(72, 126) = 126 pt.
        #expect(ComposerCollapse.collapseThreshold(estimatedCollapseDelta: 110) == 126)
        // Negative delta clamps to 0 -> 72 pt.
        #expect(ComposerCollapse.collapseThreshold(estimatedCollapseDelta: -20) == 72)
    }

    @Test func foldedComposerReturnsAtTheBottomWithoutOverscroll() {
        // iPhone 17 Pro, no keyboard. At rest the last row is flush with the folded viewport.
        let distance = ComposerCollapse.effectiveDistance(
            rawDistance: 0, isCollapsed: true, expandedBottomInset: 132, currentBottomInset: 34,
            expandedContainerHeight: 626, currentContainerHeight: 724
        )
        let atBottom = ComposerCollapse.State(
            isCollapsed: true, effectiveDistance: distance, rawDistance: 0, collapseDelta: 98
        )
        #expect(distance == 98)
        #expect(ComposerCollapse.decide(atBottom) == false)
    }

    @Test(arguments: [48.0, 98.0, 144.0, 216.0])
    func foldingDoesNotTriggerItsOwnReturn(height: Double) {
        let fold = ComposerCollapse.collapseThreshold(estimatedCollapseDelta: height)
        var state = ComposerCollapse.State(effectiveDistance: fold + 1, collapseDelta: height)
        #expect(ComposerCollapse.decide(state))
        state.isCollapsed = true
        // The container can grow before the inset changes. The fold alone must never reopen it.
        state.effectiveDistance = ComposerCollapse.effectiveDistance(
            rawDistance: fold + 1 - height, isCollapsed: true,
            expandedBottomInset: height + 34, currentBottomInset: height + 34,
            expandedContainerHeight: 600, currentContainerHeight: 600 + height
        )
        #expect(ComposerCollapse.decide(state))
        state.effectiveDistance = height + 0.33
        state.scrollElapsedMs = 30
        #expect(!ComposerCollapse.decide(state))
        state.hasLaterRows = true
        #expect(ComposerCollapse.decide(state))
    }

    @Test func jumpToLatestCanSettleJustShortOfThePhysicalBottom() {
        // A jump to the latest row settled at 8 pt on the iPhone simulator.
        var state = ComposerCollapse.State(isCollapsed: true, effectiveDistance: 106, collapseDelta: 98)
        #expect(!ComposerCollapse.decide(state))
        state.effectiveDistance += 1
        #expect(ComposerCollapse.decide(state))
    }

    @Test func nearBottomRangeDoesNotOscillate() {
        // A distance within the gap between reopening (108) and folding (116) preserves either state.
        var expanded = ComposerCollapse.State(isCollapsed: false, effectiveDistance: 112, collapseDelta: 100)
        #expect(ComposerCollapse.decide(expanded) == false)

        expanded.effectiveDistance = 117
        #expect(ComposerCollapse.decide(expanded) == true)

        var collapsed = ComposerCollapse.State(isCollapsed: true, effectiveDistance: 112, collapseDelta: 100)
        #expect(ComposerCollapse.decide(collapsed) == true)

        collapsed.effectiveDistance = 108
        #expect(ComposerCollapse.decide(collapsed) == false)
        collapsed.effectiveDistance = 90
        #expect(ComposerCollapse.decide(collapsed) == false)
        collapsed.effectiveDistance = 72
        #expect(ComposerCollapse.decide(collapsed) == false)
    }

    @Test func p0FailureCaseAt90ptNeverFlipsToAtEnd() {
        // Reproduces P0 test 2B: scrolled to 90 pt from bottom, collapsed inset drops by 34 pt.
        let eff = ComposerCollapse.effectiveDistance(
            rawDistance: 56, isCollapsed: true, expandedBottomInset: 132, currentBottomInset: 98
        )
        #expect(eff == 90)
        #expect(ComposerCollapse.isAtEnd(effectiveDistance: eff, hasLaterRows: false) == false)
        let state = ComposerCollapse.State(isCollapsed: true, effectiveDistance: eff, collapseDelta: 34)
        #expect(ComposerCollapse.decide(state) == true)
    }

    @Test func allHardGatesBlockCollapse() {
        let base = ComposerCollapse.State(isCollapsed: false, effectiveDistance: 300)
        #expect(ComposerCollapse.decide(base) == true)

        var nonPhone = base
        nonPhone.isPhoneCompact = false
        #expect(ComposerCollapse.decide(nonPhone) == false)

        var shortChat = base
        shortChat.fillsScreen = false
        #expect(ComposerCollapse.decide(shortChat) == false)

        var emptyChat = base
        emptyChat.isEmpty = true
        #expect(ComposerCollapse.decide(emptyChat) == false)

        var unsettled = base
        unsettled.settled = false
        #expect(ComposerCollapse.decide(unsettled) == false)

        var keyboard = base
        keyboard.keyboardUp = true
        #expect(ComposerCollapse.decide(keyboard) == false)

        var blocking = base
        blocking.hasBlockingCard = true
        #expect(ComposerCollapse.decide(blocking) == false)

        var listening = base
        listening.isListening = true
        #expect(ComposerCollapse.decide(listening) == false)

        var dictating = base
        dictating.isDictatingOrRecording = true
        #expect(ComposerCollapse.decide(dictating) == false)

        var gliding = base
        gliding.isLandingOrGliding = true
        #expect(ComposerCollapse.decide(gliding) == false)

        var expanded = base
        expanded.userExpanded = true
        #expect(ComposerCollapse.decide(expanded) == false)

        var interacting = base
        interacting.isInteracting = true
        #expect(ComposerCollapse.decide(interacting) == false)
    }

    @Test func debounceHoldsCollapseForFirst120msOfDrag() {
        var state = ComposerCollapse.State(isCollapsed: false, effectiveDistance: 200, scrollElapsedMs: 0)
        #expect(ComposerCollapse.decide(state) == false)

        state.scrollElapsedMs = 119
        #expect(ComposerCollapse.decide(state) == false)

        state.scrollElapsedMs = 120
        #expect(ComposerCollapse.decide(state) == true)

        // Already collapsed ignores debounce (e.g. a new scroll away from bottom keeps it collapsed).
        var alreadyCollapsed = ComposerCollapse.State(isCollapsed: true, effectiveDistance: 200, scrollElapsedMs: 10)
        #expect(ComposerCollapse.decide(alreadyCollapsed) == true)

        // Idle outside a brief tap collapses immediately (e.g. keyboard dismissed while away from bottom).
        alreadyCollapsed.isCollapsed = false
        alreadyCollapsed.scrollElapsedMs = nil
        #expect(ComposerCollapse.decide(alreadyCollapsed) == true)
    }

    @Test func briefTapDetection() {
        #expect(ComposerCollapse.isBriefTap(elapsedMs: 80, displacement: 1.5) == true)
        #expect(ComposerCollapse.isBriefTap(elapsedMs: 80, displacement: -3.9) == true)
        #expect(ComposerCollapse.isBriefTap(elapsedMs: 80, displacement: 4.0) == false)
        #expect(ComposerCollapse.isBriefTap(elapsedMs: 120, displacement: 0.5) == false)
    }

    @Test func laterRowsCountsAsAwayFromBottom() {
        // Window trimmed below: even if distance to window tail is 0, reader is far back in history.
        let state = ComposerCollapse.State(isCollapsed: false, effectiveDistance: 0, hasLaterRows: true)
        #expect(ComposerCollapse.isAtEnd(effectiveDistance: 0, hasLaterRows: true) == false)
        #expect(ComposerCollapse.decide(state) == true)
    }

    @Test func draftBadgeCoversAllComposerContentAndQueue() {
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == false)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: true, hasAttachments: false, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == true)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: true, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == true)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: true, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == true)
        // Skills count only when idle (matching ConversationModel.sendAction).
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: true,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == true)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: true,
            isWorking: true, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == false)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: true, hasDraftCommand: false, isEditing: false, hasQueued: false
        ) == true)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: true, isEditing: false, hasQueued: false
        ) == true)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: true, hasQueued: false
        ) == true)
        #expect(ComposerCollapse.hasDraftBadge(
            hasDraftText: false, hasAttachments: false, hasFiles: false, hasSkills: false,
            isWorking: false, hasQuotes: false, hasDraftCommand: false, isEditing: false, hasQueued: true
        ) == true)
    }

    // MARK: - Expansion & Picker Lifecycle Regressions

    private func decideAwayFromBottom(
        _ expansion: ComposerCollapse.Expansion,
        isCollapsed: Bool = false,
        isPhoneCompact: Bool = true,
        effectiveDistance: Double = 500,
        scrollElapsedMs: Int? = nil
    ) -> Bool {
        ComposerCollapse.decide(ComposerCollapse.State(
            isCollapsed: isCollapsed,
            isPhoneCompact: isPhoneCompact,
            fillsScreen: true,
            isEmpty: false,
            settled: true,
            effectiveDistance: effectiveDistance,
            keyboardUp: expansion.keyboardUp,
            scrollElapsedMs: scrollElapsedMs,
            userExpanded: expansion.userExpanded,
            isInteracting: expansion.isInteracting
        ))
    }

    @Test func explicitKeyboardDismissalFoldsInEveryKeyboardEventOrdering() {
        // Order A: focus lost -> keyboardDidHide.
        var orderA = ComposerCollapse.Expansion()
        orderA.expandAndFocus()
        orderA.keyboardWillShow()
        #expect(decideAwayFromBottom(orderA) == false)
        orderA.focusChanged(false)
        #expect(decideAwayFromBottom(orderA) == false)
        orderA.keyboardDidHide()
        #expect(orderA.userExpanded == false)
        #expect(decideAwayFromBottom(orderA) == true)

        // Order B: keyboardDidHide -> focus lost (interactive drag dismiss).
        var orderB = ComposerCollapse.Expansion()
        orderB.expandAndFocus()
        orderB.keyboardWillShow()
        orderB.keyboardDidHide()
        #expect(decideAwayFromBottom(orderB) == false)
        orderB.focusChanged(false)
        #expect(orderB.userExpanded == false)
        #expect(decideAwayFromBottom(orderB) == true)

        // Order C: hardware keyboard (keyboardWillShow never fires).
        var hardware = ComposerCollapse.Expansion()
        hardware.expandAndFocus()
        #expect(decideAwayFromBottom(hardware) == false)
        hardware.focusChanged(false)
        #expect(hardware.userExpanded == false)
        #expect(decideAwayFromBottom(hardware) == true)
    }

    @Test func quickPickProtectsComposerAcrossTransientKeyboardHideHandoffsAndRefocus() {
        var expansion = ComposerCollapse.Expansion()
        expansion.expandAndFocus()
        expansion.keyboardWillShow()

        // Tap model chip -> interaction starts synchronously before dropping focus.
        expansion.interactionChanged(true)
        expansion.focusChanged(false)
        expansion.keyboardDidHide()
        #expect(expansion.userExpanded == true)
        #expect(expansion.isInteracting == true)
        #expect(decideAwayFromBottom(expansion) == false)

        // Popover closes -> dismissal animation before onDisappear / restoreFocus.
        expansion.interactionChanged(false)
        #expect(expansion.userExpanded == true)
        #expect(decideAwayFromBottom(expansion) == false)

        // Focus restores after Quick Pick / Search / Favorites completes.
        expansion.focusChanged(true)
        expansion.keyboardWillShow()
        #expect(expansion.hadTransientKeyboardDismissal == false)
        #expect(decideAwayFromBottom(expansion) == false)

        // Subsequent explicit dismissal folds cleanly (never stuck expanded).
        expansion.explicitDismiss()
        #expect(decideAwayFromBottom(expansion) == false)
        expansion.keyboardDidHide()
        #expect(expansion.userExpanded == false)
        #expect(decideAwayFromBottom(expansion) == true)
    }

    @Test func quickPickSurvivesReverseAndLateKeyboardHideOrderings() {
        // Ordering 1: keyboardDidHide arrives BEFORE focusChanged(false).
        var reverse = ComposerCollapse.Expansion()
        reverse.expandAndFocus()
        reverse.keyboardWillShow()
        reverse.interactionChanged(true)
        reverse.keyboardDidHide()
        reverse.focusChanged(false)
        #expect(reverse.userExpanded == true)
        #expect(decideAwayFromBottom(reverse) == false)

        // Ordering 2: picker ends BEFORE delayed keyboardDidHide arrives.
        var lateHide = ComposerCollapse.Expansion()
        lateHide.expandAndFocus()
        lateHide.keyboardWillShow()
        lateHide.interactionChanged(true)
        lateHide.focusChanged(false)
        lateHide.interactionChanged(false)
        lateHide.keyboardDidHide()
        #expect(lateHide.userExpanded == true)
        #expect(decideAwayFromBottom(lateHide) == false)
    }

    @Test func photosPickerSurvivesDismissBeforeSelectionAndImportsExactlyOnce() {
        let chatA = UUID()
        var expansion = ComposerCollapse.Expansion()
        var photos = ComposerCollapse.PickerSession()

        expansion.expandAndFocus()
        expansion.keyboardWillShow()

        // Tap + -> Photos: opens picker, keyboard transiently hides.
        photos.open(for: chatA)
        expansion.interactionChanged(true)
        expansion.focusChanged(false)
        expansion.keyboardDidHide()
        #expect(decideAwayFromBottom(expansion) == false)

        // PhotosUI dismisses (isPresented = false) BEFORE selection arrives on the next turn.
        photos.isPresented = false
        expansion.interactionChanged(false)
        #expect(expansion.userExpanded == true)
        #expect(decideAwayFromBottom(expansion) == false)

        // Late selection arrives and is consumed exactly once.
        #expect(photos.consume(itemCount: 2, activeConversationID: chatA) == chatA)
        #expect(photos.consume(itemCount: 2, activeConversationID: chatA) == nil)

        // Async import runs with interaction active, then finishes leaving composer expanded.
        expansion.interactionChanged(true)
        #expect(decideAwayFromBottom(expansion) == false)
        expansion.interactionChanged(false)
        #expect(expansion.userExpanded == true)
        #expect(decideAwayFromBottom(expansion) == false)

        // Explicit tap on transcript folds the bar cleanly.
        #expect(expansion.allowsExplicitTapDismiss == true)
        expansion.explicitDismiss()
        #expect(expansion.userExpanded == false)
        #expect(decideAwayFromBottom(expansion) == true)
    }

    @Test func photosPickerSelectionBeforeDismissAndCancelThenRenewedScroll() {
        let chatA = UUID()
        var expansion = ComposerCollapse.Expansion()
        var photos = ComposerCollapse.PickerSession()

        expansion.expandAndFocus()
        expansion.keyboardWillShow()

        // Selection arrives BEFORE isPresented turns false.
        photos.open(for: chatA)
        expansion.interactionChanged(true)
        expansion.focusChanged(false)
        expansion.keyboardDidHide()
        #expect(photos.consume(itemCount: 1, activeConversationID: chatA) == chatA)
        photos.isPresented = false
        expansion.interactionChanged(false)
        #expect(photos.consume(itemCount: 1, activeConversationID: chatA) == nil)
        #expect(decideAwayFromBottom(expansion) == false)

        // Reopen and cancel (0 items).
        photos.open(for: chatA)
        expansion.interactionChanged(true)
        photos.isPresented = false
        expansion.interactionChanged(false)
        #expect(photos.consume(itemCount: 0, activeConversationID: chatA) == nil)
        #expect(decideAwayFromBottom(expansion) == false)

        // Renewed scrolling clears userExpanded and allows normal auto-collapse.
        expansion.renewedScroll()
        #expect(expansion.userExpanded == false)
        #expect(decideAwayFromBottom(expansion, scrollElapsedMs: 120) == true)
    }

    @Test func pickerOpenedAfterScrollingUpWithKeyboardProtectsPresenter() {
        // Started at bottom (userExpanded == false), raised keyboard, scrolled up while typing,
        // then tapped Photos/Model chip.
        var expansion = ComposerCollapse.Expansion()
        expansion.focusChanged(true)
        expansion.keyboardWillShow()
        #expect(expansion.userExpanded == false)

        expansion.interactionChanged(true)
        #expect(expansion.userExpanded == true)
        expansion.focusChanged(false)
        expansion.keyboardDidHide()
        #expect(decideAwayFromBottom(expansion) == false)

        expansion.interactionChanged(false)
        #expect(decideAwayFromBottom(expansion) == false)

        expansion.renewedScroll()
        #expect(decideAwayFromBottom(expansion) == true)
    }

    @Test func explicitDismissAndRenewedScrollAreIgnoredWhileInteractingOrTyping() {
        var expansion = ComposerCollapse.Expansion()
        expansion.expandAndFocus()
        expansion.keyboardWillShow()
        expansion.interactionChanged(true)
        expansion.focusChanged(false)
        expansion.keyboardDidHide()

        #expect(expansion.allowsExplicitTapDismiss == false)
        expansion.explicitDismiss()
        expansion.renewedScroll()
        expansion.reachedBottom()
        #expect(expansion.userExpanded == true)
        #expect(expansion.isInteracting == true)

        // Renewed scroll while keyboard is up does not drop userExpanded.
        expansion.interactionChanged(false)
        expansion.focusChanged(true)
        expansion.keyboardWillShow()
        expansion.renewedScroll()
        #expect(expansion.userExpanded == true)
    }

    @Test func conversationSwitchIsolatesPickerSessionsAndResetsExpansion() {
        let chatA = UUID()
        let chatB = UUID()
        var expansion = ComposerCollapse.Expansion()
        var photos = ComposerCollapse.PickerSession()
        var files = ComposerCollapse.PickerSession()

        expansion.expandAndFocus()
        expansion.keyboardWillShow()
        photos.open(for: chatA)
        files.open(for: chatA)
        expansion.interactionChanged(true)

        // Switch from chatA to chatB while pickers are in flight.
        expansion.resetForConversationSwitch()
        photos.reset()
        files.reset()

        #expect(expansion.userExpanded == false)
        #expect(expansion.composerFocused == false)
        #expect(expansion.isInteracting == false)
        #expect(expansion.hadTransientKeyboardDismissal == false)
        #expect(photos.isPresented == false)
        #expect(photos.consume(itemCount: 1, activeConversationID: chatB) == nil)
        #expect(files.consumeFailure(activeConversationID: chatB) == false)

        // Even if a picker wasn't reset before a stale delivery arrived for chatB, origin check rejects it.
        var stale = ComposerCollapse.PickerSession()
        stale.open(for: chatA)
        #expect(stale.consume(itemCount: 1, activeConversationID: chatB) == nil)
        var staleFailure = ComposerCollapse.PickerSession()
        staleFailure.open(for: chatA)
        #expect(staleFailure.consumeFailure(activeConversationID: chatB) == false)
    }

    @Test func reachedBottomAtEndAndNonCompactPlatformsStayPreserved() {
        var expansion = ComposerCollapse.Expansion()
        expansion.expandAndFocus()
        expansion.keyboardWillShow()
        expansion.interactionChanged(true)
        expansion.focusChanged(false)
        expansion.keyboardDidHide()
        expansion.interactionChanged(false)

        // At bottom: never collapses, and returning to bottom clears userExpanded so scrolling
        // away later auto-collapses normally.
        #expect(decideAwayFromBottom(expansion, effectiveDistance: 0) == false)
        expansion.reachedBottom()
        #expect(expansion.userExpanded == false)
        #expect(decideAwayFromBottom(expansion, effectiveDistance: 0) == false)
        #expect(decideAwayFromBottom(expansion, effectiveDistance: 500, scrollElapsedMs: 120) == true)

        // Non-collapsing platforms such as iPad (isPhoneCompact == false) never collapse in any state.
        #expect(decideAwayFromBottom(expansion, isPhoneCompact: false, effectiveDistance: 500) == false)
    }

    // MARK: - macOS Collapse & Desktop Expansion Lifecycle

    private func decideOnMac(
        _ expansion: ComposerCollapse.Expansion,
        isCollapsed: Bool = false,
        effectiveDistance: Double = 500,
        collapseDelta: Double = 96,
        hasLaterRows: Bool = false,
        scrollElapsedMs: Int? = nil,
        hasUserScrolledAway: Bool = true
    ) -> Bool {
        ComposerCollapse.decide(ComposerCollapse.State(
            isCollapsed: isCollapsed,
            isPhoneCompact: true,
            fillsScreen: true,
            isEmpty: false,
            settled: true,
            effectiveDistance: effectiveDistance,
            collapseDelta: collapseDelta,
            hasLaterRows: hasLaterRows,
            keyboardUp: expansion.isExplicitlyEditing,
            scrollElapsedMs: scrollElapsedMs,
            userExpanded: expansion.userExpanded,
            isInteracting: expansion.isInteracting,
            requiresUserScrollToCollapse: true,
            hasUserScrolledAway: hasUserScrolledAway
        ))
    }

    @Test func macRequiresActiveUpwardScrollBeforeCollapsing() {
        // Opening at unread, search results, warm restore, or a growing reply must not auto-collapse.
        let openedAway = ComposerCollapse.State(
            isCollapsed: false,
            effectiveDistance: 500,
            requiresUserScrollToCollapse: true,
            hasUserScrolledAway: false
        )
        #expect(ComposerCollapse.decide(openedAway) == false)

        var openedWithLaterRows = openedAway
        openedWithLaterRows.hasLaterRows = true
        #expect(ComposerCollapse.decide(openedWithLaterRows) == false)

        // didScrollUp requires at least minimumScrollDisplacement (4 pt) of upward travel.
        #expect(ComposerCollapse.didScrollUp(from: 500, to: 496) == true)
        #expect(ComposerCollapse.didScrollUp(from: 500, to: 480) == true)
        #expect(ComposerCollapse.didScrollUp(from: 500, to: 496.1) == false)
        #expect(ComposerCollapse.didScrollUp(from: 500, to: 500) == false)
        #expect(ComposerCollapse.didScrollUp(from: 500, to: 520) == false)

        // Once the person actively scrolls up past threshold and debounce, the bar folds.
        var scrolledUp = openedAway
        scrolledUp.hasUserScrolledAway = true
        scrolledUp.scrollElapsedMs = 119
        #expect(ComposerCollapse.decide(scrolledUp) == false)
        scrolledUp.scrollElapsedMs = 120
        #expect(ComposerCollapse.decide(scrolledUp) == true)
    }

    @Test func macIdleFocusAllowsCollapseWhileExplicitEditingHoldsBarOpen() {
        var expansion = ComposerCollapse.Expansion()
        // Idle first-responder focus after opening a chat or sending a message does not block collapse.
        expansion.focusChanged(true)
        #expect(expansion.keyboardUp == true)
        #expect(expansion.isExplicitlyEditing == false)
        #expect(expansion.allowsMacExplicitTapDismiss == false)
        #expect(decideOnMac(expansion, hasUserScrolledAway: true) == true)

        // Clicking Reply, Edit, or Quote enters explicit editing and holds the bar open.
        expansion.expandAndFocus()
        #expect(expansion.isExplicitlyEditing == true)
        #expect(expansion.allowsMacExplicitTapDismiss == true)
        #expect(decideOnMac(expansion, hasUserScrolledAway: true) == false)

        // Renewed upward scroll does not dismiss an active explicit editing session.
        expansion.renewedScrollOnDesktop()
        #expect(expansion.userExpanded == true)
        #expect(decideOnMac(expansion, hasUserScrolledAway: true) == false)

        // Clicking the transcript body explicitly dismisses the expanded bar.
        expansion.explicitDismiss()
        #expect(expansion.composerFocused == false)
        #expect(expansion.userExpanded == false)
        #expect(expansion.isExplicitlyEditing == false)
        #expect(decideOnMac(expansion, hasUserScrolledAway: true) == true)

        // Active interaction blocks tap-dismiss and renewed-scroll dismissal.
        expansion.expandAndFocus()
        expansion.interactionChanged(true)
        #expect(expansion.allowsMacExplicitTapDismiss == false)
        expansion.explicitDismiss()
        expansion.renewedScrollOnDesktop()
        #expect(expansion.userExpanded == true)
        #expect(decideOnMac(expansion, hasUserScrolledAway: true) == false)
    }

    @Test func macFocusLossAndTransientPopoverHandoff() {
        // Normal focus loss clears explicit expansion and lets the bar fold.
        var normal = ComposerCollapse.Expansion()
        normal.expandAndFocus()
        #expect(decideOnMac(normal, hasUserScrolledAway: true) == false)
        normal.focusChanged(false)
        #expect(normal.userExpanded == false)
        #expect(normal.isExplicitlyEditing == false)
        #expect(decideOnMac(normal, hasUserScrolledAway: true) == true)

        // Transient focus loss (popover/sheet on the same window) preserves userExpanded even when
        // resignFirstResponder immediately follows with focusChanged(false).
        var transient = ComposerCollapse.Expansion()
        transient.expandAndFocus()
        transient.transientFocusLoss()
        transient.focusChanged(false)
        #expect(transient.composerFocused == false)
        #expect(transient.userExpanded == true)
        #expect(transient.hadTransientKeyboardDismissal == true)
        #expect(transient.isExplicitlyEditing == false)
        #expect(decideOnMac(transient, hasUserScrolledAway: true) == false)

        // An intentional upward scroll while idle clears userExpanded and allows collapse again.
        transient.renewedScrollOnDesktop()
        #expect(transient.userExpanded == false)
        #expect(transient.hadTransientKeyboardDismissal == false)
        #expect(decideOnMac(transient, scrollElapsedMs: 120, hasUserScrolledAway: true) == true)

        // Transient focus loss without userExpanded never sets hadTransientKeyboardDismissal.
        var idle = ComposerCollapse.Expansion()
        idle.focusChanged(true)
        idle.transientFocusLoss()
        #expect(idle.composerFocused == false)
        #expect(idle.userExpanded == false)
        #expect(idle.hadTransientKeyboardDismissal == false)
    }

    @Test func macReturningToBottomClearsExpansionWithoutStealingFocus() {
        var expansion = ComposerCollapse.Expansion()
        expansion.expandAndFocus()
        #expect(expansion.userExpanded == true)
        #expect(expansion.composerFocused == true)

        // Active interaction prevents reachedBottomOnDesktop from clearing userExpanded.
        expansion.interactionChanged(true)
        expansion.reachedBottomOnDesktop()
        #expect(expansion.userExpanded == true)
        expansion.interactionChanged(false)

        // Returning to bottom while idle clears userExpanded even though first-responder focus stays.
        #expect(decideOnMac(expansion, effectiveDistance: 0, hasUserScrolledAway: false) == false)
        expansion.reachedBottomOnDesktop()
        #expect(expansion.userExpanded == false)
        #expect(expansion.hadTransientKeyboardDismissal == false)
        #expect(expansion.composerFocused == true)
        #expect(expansion.isExplicitlyEditing == false)

        // A later upward scroll can fold the bar again without stealing the cursor.
        #expect(decideOnMac(expansion, effectiveDistance: 300, scrollElapsedMs: 120, hasUserScrolledAway: true) == true)
    }

    @Test func legacyIOSDefaultsCollapseWithoutUserScrollGate() {
        let state = ComposerCollapse.State(isCollapsed: false, effectiveDistance: 200)
        #expect(state.requiresUserScrollToCollapse == false)
        #expect(state.hasUserScrolledAway == false)
        #expect(ComposerCollapse.decide(state) == true)

        let withLaterRows = ComposerCollapse.State(isCollapsed: false, effectiveDistance: 0, hasLaterRows: true)
        #expect(ComposerCollapse.decide(withLaterRows) == true)
    }

    @Test(arguments: [48.0, 96.0, 144.0])
    func macDistanceNormalizationPreventsOscillation(collapseDelta: Double) {
        let threshold = ComposerCollapse.collapseThreshold(estimatedCollapseDelta: collapseDelta)
        let startDistance = threshold + 1

        // Folding right above the hysteresis threshold.
        let beforeFold = ComposerCollapse.State(
            isCollapsed: false,
            effectiveDistance: startDistance,
            collapseDelta: collapseDelta,
            requiresUserScrollToCollapse: true,
            hasUserScrolledAway: true
        )
        #expect(ComposerCollapse.decide(beforeFold) == true)

        // Frame 1 of collapse: container grows before inset updates; normalized distance stays invariant.
        let frame1Effective = ComposerCollapse.effectiveDistance(
            rawDistance: startDistance - collapseDelta,
            isCollapsed: true,
            expandedBottomInset: collapseDelta + 24,
            currentBottomInset: collapseDelta + 24,
            expandedContainerHeight: 700,
            currentContainerHeight: 700 + collapseDelta
        )
        #expect(frame1Effective == startDistance)
        let frame1State = ComposerCollapse.State(
            isCollapsed: true,
            effectiveDistance: frame1Effective,
            collapseDelta: collapseDelta,
            requiresUserScrollToCollapse: true,
            hasUserScrolledAway: true
        )
        #expect(ComposerCollapse.decide(frame1State) == true)

        // Settled collapsed state: inset drops to match container growth.
        let settledEffective = ComposerCollapse.effectiveDistance(
            rawDistance: startDistance - collapseDelta,
            isCollapsed: true,
            expandedBottomInset: collapseDelta + 24,
            currentBottomInset: 24,
            expandedContainerHeight: 700,
            currentContainerHeight: 700 + collapseDelta
        )
        #expect(settledEffective == startDistance)

        // Midpoint inside the hysteresis dead-zone preserves either state without oscillating.
        let deadZone = collapseDelta + 12
        if deadZone <= ComposerCollapse.expandThreshold {
            // For a short bar the follow threshold absorbs the entire hysteresis band.
            var folded = ComposerCollapse.State(isCollapsed: true, effectiveDistance: threshold,
                                                collapseDelta: collapseDelta, requiresUserScrollToCollapse: true,
                                                hasUserScrolledAway: true)
            #expect(!ComposerCollapse.decide(folded))
            folded.effectiveDistance = threshold + 1
            #expect(ComposerCollapse.decide(folded))
        } else {
            let stayExpanded = ComposerCollapse.State(
                isCollapsed: false,
                effectiveDistance: deadZone,
                collapseDelta: collapseDelta,
                requiresUserScrollToCollapse: true,
                hasUserScrolledAway: true
            )
            let stayCollapsed = ComposerCollapse.State(
                isCollapsed: true,
                effectiveDistance: deadZone,
                collapseDelta: collapseDelta,
                requiresUserScrollToCollapse: true,
                hasUserScrolledAway: true
            )
            #expect(ComposerCollapse.decide(stayExpanded) == false)
            #expect(ComposerCollapse.decide(stayCollapsed) == true)
        }

        // Returning to the folded bottom (rawDistance == 0) cleanly reopens the bar.
        let atFoldedBottom = ComposerCollapse.effectiveDistance(
            rawDistance: 0,
            isCollapsed: true,
            expandedBottomInset: collapseDelta + 24,
            currentBottomInset: 24,
            expandedContainerHeight: 700,
            currentContainerHeight: 700 + collapseDelta
        )
        #expect(atFoldedBottom == collapseDelta)
        let reopenState = ComposerCollapse.State(
            isCollapsed: true,
            effectiveDistance: atFoldedBottom,
            rawDistance: 0,
            collapseDelta: collapseDelta,
            requiresUserScrollToCollapse: true,
            hasUserScrolledAway: false
        )
        #expect(ComposerCollapse.decide(reopenState) == false)
    }
}
