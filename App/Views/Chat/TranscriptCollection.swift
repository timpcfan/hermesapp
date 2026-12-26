#if os(macOS)
import AppKit
import Combine
import SwiftUI

/// A drag needn't scroll. Tell SwiftUI to release the bottom anchor before the next line arrives.
@Observable final class TranscriptSelection: NSObject {
    @ObservationIgnored private weak var scroll: NSScrollView?
    @ObservationIgnored private weak var owner: NSTextView?
    @ObservationIgnored private var focus: NSKeyValueObservation?
    @ObservationIgnored private var followed: FollowedSelection?
    @ObservationIgnored private var handTop: CGFloat?
    @ObservationIgnored var cancelJump: (() -> Void)?
    private var reading = false

    /// Reinstalling observers on the same resident page doesn't create a new selection.
    private struct FollowedSelection {
        weak var window: NSWindow?
        weak var scroll: NSScrollView?
        weak var text: NSTextView?
        let range: NSRange

        func matches(_ view: NSTextView, in page: NSScrollView?, range current: NSRange) -> Bool {
            text === view && scroll === page && window === view.window && range == current
        }
    }

    var isHolding: Bool { heldText != nil }

    var heldText: NSTextView? {
        guard reading, let owner, activeText === owner, owner.selectedRange().length > 0 else { return nil }
        return owner
    }

    private var activeText: NSTextView? {
        guard let scroll, let window = scroll.window, let text = window.firstResponder as? NSTextView,
              text.window === window, text.enclosingScrollView === scroll,
              text.isSelectable, !text.isEditable, !text.isFieldEditor else { return nil }
        return text
    }

    func watch(_ view: NSScrollView?) {
        if view !== scroll {
            handTop = nil
            cancelJump = nil
        }
        focus = nil
        scroll = view
        focus = view?.window?.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.focusChanged() }
        }
        focusChanged()
    }

    private func focusChanged() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: owner)
        owner = activeText
        if let owner {
            center.addObserver(self, selector: #selector(readSelection),
                               name: NSTextView.didChangeSelectionNotification, object: owner)
        }
        readSelection()
    }

    @objc private func readSelection() {
        let range = owner === activeText ? owner?.selectedRange() : nil
        // Clearing this reply ends the exemption even if the next drag selects the
        // same range. Merely focusing another reply with no selection doesn't.
        if let followed, let owner, let range, range.length > 0 || followed.text === owner,
           !followed.matches(owner, in: scroll, range: range) {
            self.followed = nil
        }
        let selected = followed == nil && (range?.length ?? 0) > 0
        if reading != selected { reading = selected }
        if selected { cancelPendingJump() }
    }

    private func cancelPendingJump() {
        guard let cancelJump else { return }
        self.cancelJump = nil
        cancelJump()
    }

    func jumpToEnd() {
        // Only motion after this click can supersede it, even during momentum.
        if handTop != nil, let clip = scroll?.contentView {
            handTop = clip.constrainBoundsRect(clip.bounds).minY
        }
        guard let text = heldText else { return }
        followed = FollowedSelection(window: text.window, scroll: scroll, text: text, range: text.selectedRange())
        reading = false
    }

    /// A tick at the end might not move the clip. Check again during the same gesture
    /// so reversing direction takes over before idle, even within the follow threshold.
    func scrollPhaseChanged(to phase: ScrollPhase) {
        if phase == .interacting || phase == .tracking || phase == .decelerating {
            if handTop == nil, let clip = scroll?.contentView {
                handTop = clip.constrainBoundsRect(clip.bounds).minY
            }
        } else if phase == .idle {
            scrolledByHand()
            handTop = nil
        }
    }

    func scrolledByHand() {
        guard followed != nil || cancelJump != nil, let handTop, let clip = scroll?.contentView else { return }
        let top = clip.constrainBoundsRect(clip.bounds).minY
        if top < handTop {
            followed = nil
            readSelection()
            cancelPendingJump()
        } else {
            self.handTop = top
        }
    }
}

struct TranscriptPlacement {
    var keys: [String] = []
    var frames: [String: CGRect] = [:]
    var height: CGFloat = 0

    func visible(top: CGFloat, viewport: CGFloat) -> [String] {
        keys.filter { key in
            guard let frame = frames[key] else { return false }
            let overlap = min(top + viewport, frame.maxY) - max(top, frame.minY)
            return overlap > 0 && overlap >= min(viewport, frame.height) * 0.4
        }
    }

    func offset(from old: Self, top: CGFloat, viewport: CGFloat, following: Bool) -> CGFloat {
        let end = max(0, height - viewport)
        if following { return end }
        for key in old.keys {
            guard let before = old.frames[key], before.maxY > top, let after = frames[key] else { continue }
            return min(max(0, top + after.minY - before.minY), end)
        }
        return min(max(0, top), end)
    }
}

/// Retain one host per message in the current reading window to keep selections and local state.
struct TranscriptCollection: NSViewRepresentable {
    nonisolated enum ID: Hashable {
        case loading, message(String), tail
    }

    struct Entry {
        let id: ID
        let content: AnyView
    }

    enum Destination {
        case bottom, point(CGFloat), row(String, CGFloat, animated: Bool = false)
    }

    let entries: [Entry]
    let column: CGFloat
    let spacing: CGFloat
    let topPadding: CGFloat
    let bottomPadding: CGFloat
    let runway: CGFloat
    let following: () -> Bool
    let attach: (TranscriptCollectionScroll) -> Void
    let phase: (ScrollPhase) -> Void
    let changed: (TranscriptPlacement, CGFloat, CGSize) -> Void
    var onSelectionHold: (() -> Void)?
    var isFrontPage = true

    func makeNSView(context: Context) -> TranscriptCollectionScroll {
        let scroll = TranscriptCollectionScroll(frame: .zero)
        scroll.install()
        attach(scroll)
        return scroll
    }

    func updateNSView(_ scroll: TranscriptCollectionScroll, context: Context) {
        scroll.update(self, environment: context.environment)
    }

    static func dismantleNSView(_ scroll: TranscriptCollectionScroll, coordinator: ()) {
        scroll.stop()
    }
}

private struct TranscriptBottomInset: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private extension EnvironmentValues {
    var transcriptBottomInset: CGFloat {
        get { self[TranscriptBottomInset.self] }
        set { self[TranscriptBottomInset.self] = newValue }
    }
}

extension View {
    @ViewBuilder
    func nativeTranscript<C: View>(uniqueIDs: Bool, @ViewBuilder _ collection: () -> C) -> some View {
        // Each message needs a distinct native host. Keep the stack for ambiguous IDs.
        if uniqueIDs {
            let transcript = collection()
            GeometryReader { geometry in
                transcript
                    .environment(\.transcriptBottomInset, geometry.safeAreaInsets.bottom)
                    .ignoresSafeArea(.container, edges: .bottom)
            }
        } else {
            self
        }
    }
}

/// The mounted rows live in separate hosting trees. Publish the paused environment
/// once on suspension without replacing their content or measurement callbacks.
private final class TranscriptHostSuspension: ObservableObject {
    @Published var environment: EnvironmentValues?
}

/// Supply the very same environment (including quote actions and disclosure storage) to each
/// new hosting tree. Measure at the reading width, unconstrained by the previous item height.
private struct TranscriptHostRoot: View {
    let content: AnyView
    let inherited: EnvironmentValues
    @ObservedObject var suspension: TranscriptHostSuspension
    let width: CGFloat
    let resized: (CGSize) -> Void

    var body: some View {
        let row = content
            .environment(\.self, suspension.environment ?? inherited)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self, of: { $0.size }, action: resized)
        // Use the current frame until the next measurement, keeping the first line fixed.
        row.frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }
}

final class TranscriptCollectionScroll: NSScrollView {
    private typealias ID = TranscriptCollection.ID
    private typealias Host = NSHostingView<TranscriptHostRoot>
    /// A resident page keeps each message's text view attached while it stays in the reading window.
    private final class Page: NSView {
        override var isFlipped: Bool { true }
    }

    // Ask nested horizontal scroll views (wide Markdown tables) for the vertical axis.
    // Let AppKit keep the gesture, including momentum, on the axis where it began.
    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        if axis == .vertical { return true }
        return super.wantsForwardedScrollEvents(for: axis)
    }

    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    private let page = Page()
    private var placedFrames: [CGRect] = []
    private var placedSize: CGSize = .zero
    private var ids: [ID] = []
    private var hosts: [ID: Host] = [:]
    private var heights: [ID: CGFloat] = [:]
    private var input: TranscriptCollection?
    private var inherited = EnvironmentValues()
    private var placement = TranscriptPlacement()
    private var viewport: CGSize = .zero
    private var rebuild = false
    private let suspension = TranscriptHostSuspension()
    private var resizedHosts: Set<ID> = []
    private var queued = false
    private var adjusting = false
    private var pending: TranscriptCollection.Destination?
    // A reveal can run before SwiftUI supplies the newly requested range of rows.
    private var deferredRow: (key: String, anchor: CGFloat, animated: Bool, deadline: ContinuousClock.Instant)?
    private var interacting = false
    private var jump: (key: String, task: Task<Void, Never>)? {
        didSet { oldValue?.task.cancel() }
    }
    private var wheelEnd: Task<Void, Never>?
    private var idleRefreshUntil: ContinuousClock.Instant?
    private var suspendedTop: CGFloat?
    private var hostRevision: UInt = 0
    var selection = TranscriptSelection()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        selection.watch(input == nil ? nil : self)
    }

    fileprivate func install() {
        drawsBackground = false
        hasVerticalScroller = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        page.wantsLayer = true
        documentView = page
        observeScrolling()
    }

    private func observeScrolling() {
        contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        center.addObserver(self, selector: #selector(startScrolling), name: NSScrollView.willStartLiveScrollNotification, object: self)
        center.addObserver(self, selector: #selector(endScrolling), name: NSScrollView.didEndLiveScrollNotification, object: self)
    }

    fileprivate func stop() {
        selection.watch(nil)
        queued = false
        pending = nil
        suspendedTop = nil
        cancelWheelMotion()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: contentView)
        NotificationCenter.default.removeObserver(self, name: NSScrollView.willStartLiveScrollNotification, object: self)
        NotificationCenter.default.removeObserver(self, name: NSScrollView.didEndLiveScrollNotification, object: self)
        wheelEnd?.cancel()
        wheelEnd = nil
        idleRefreshUntil = nil
        jump = nil
        if interacting, let phase = input?.phase {
            interacting = false
            // Dismantling can happen inside a SwiftUI update. Balance the phase afterwards.
            DispatchQueue.main.async { phase(.idle) }
        }
        input = nil
        stopRefresh()
        distant.removeAll()
        order.removeAll()
        pending = nil
        deferredRow = nil
        for host in hosts.values { host.removeFromSuperview() }
        hosts.removeAll()
    }

    fileprivate func update(_ input: TranscriptCollection, environment: EnvironmentValues) {
        if !input.isFrontPage {
            // Keep the mounted rows, but ignore the hidden clip and any jumps from the old page.
            if suspendedTop == nil {
                selection.watch(nil)
                suspendedTop = contentView.bounds.minY
            }
            cancelWheelMotion()
            wheelEnd?.cancel()
            wheelEnd = nil
            pending = nil
            deferredRow = nil
            jump = nil
            queued = false
            self.input = nil
            idleRefreshUntil = nil
            stopRefresh()
            order.removeAll()
            distant.removeAll()
            if suspension.environment == nil { suspension.environment = environment }
            return
        }
        if self.input == nil { selection.watch(self) }
        self.input = input
        if let row = deferredRow {
            deferredRow = nil
            if row.deadline >= .now, input.entries.contains(where: { $0.id == .message(row.key) }) {
                pending = .row(row.key, row.anchor, animated: row.animated)
            }
        }
        if contentInsets.bottom != environment.transcriptBottomInset {
            contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: environment.transcriptBottomInset, right: 0)
        }
        inherited = environment
        rebuild = true
        schedule()
    }

    func move(to destination: TranscriptCollection.Destination) {
        jump = nil
        guard suspendedTop == nil || input != nil else { return }
        // This container consumes pending destinations itself, outside ScrollPosition.
        selection.cancelJump = nil
        if case .bottom = destination {
            selection.jumpToEnd()
            selection.cancelJump = { [weak self] in
                self?.pending = nil
                self?.input?.onSelectionHold?()
            }
        }
        cancelWheelMotion()
        idleRefreshUntil = nil
        deferredRow = nil
        pending = destination
        schedule()
    }

    // AppKit includes the underlap in its clip bounds. The scroll range, read receipts and
    // jumps use only the height above the composer, including when the bar changes size.
    private var readableSize: CGSize {
        var size = contentView.bounds.size
        size.height = max(0, size.height - contentInsets.bottom)
        return size
    }

    override func layout() {
        super.layout()
        if readableSize != viewport {
            cancelWheelMotion()
            schedule()
        }
    }

    @objc private func boundsChanged() {
        if !adjusting { schedule() }
    }

    // AppKit owns the clip position. Only the resident page interpolates the small
    // distance between successive wheel events. Leave other layer animations alone.
    private static let wheelKey = "Transcript.wheel."
    private var wheelSequence: UInt = 0
    private var wheelDirection: FloatingPointSign?

    private func cancelWheelMotion() {
        guard wheelDirection != nil else { return }
        wheelDirection = nil
        guard let layer = page.layer else { return }
        for key in layer.animationKeys() ?? [] where key.hasPrefix(Self.wheelKey) {
            layer.removeAnimation(forKey: key)
        }
    }

    private func interpolateWheel(_ event: NSEvent, from top: CGFloat, at time: CFTimeInterval) {
        guard let layer = page.layer else { return }
        let delta = contentView.bounds.minY - top
        guard event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0,
              !event.phase.contains(.cancelled), let screen = window?.screen,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !NSWorkspace.shared.isVoiceOverEnabled,
              abs(delta) < contentView.bounds.height / 3 else {
            cancelWheelMotion()
            return
        }
        guard delta != 0 else { return }
        if wheelDirection != delta.sign { cancelWheelMotion() }
        wheelDirection = delta.sign
        let shift = CABasicAnimation(keyPath: "position.y")
        shift.isAdditive = true
        shift.fromValue = delta
        shift.toValue = 0
        shift.duration = 2.5 / Double(max(60, screen.maximumFramesPerSecond))
        shift.beginTime = layer.convertTime(time, from: nil)
        shift.timingFunction = CAMediaTimingFunction(name: .linear)
        wheelSequence &+= 1
        layer.add(shift, forKey: Self.wheelKey + String(wheelSequence))
    }

    // A traditional wheel can deliver isolated ticks without a live scrolling phase.
    override func scrollWheel(with event: NSEvent) {
        jump = nil
        let tick = event.phase.isEmpty && event.momentumPhase.isEmpty
        if tick && wheelEnd == nil { startScrolling() }
        let top = contentView.bounds.minY
        let now = CACurrentMediaTime()
        super.scrollWheel(with: event)
        interpolateWheel(event, from: top, at: now)
        guard tick else { return }
        // The wheel has no end phase. Keep a burst in one interaction so selection and
        // bottom following don't flip between adjacent ticks.
        wheelEnd?.cancel()
        wheelEnd = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(95))
            guard !Task.isCancelled else { return }
            self?.endScrolling()
        }
    }

    @objc private func startScrolling() {
        guard input != nil else { return }
        suspendedTop = nil
        wheelEnd?.cancel()
        wheelEnd = nil
        idleRefreshUntil = nil
        pending = nil
        deferredRow = nil
        jump = nil
        guard !interacting, let input else { return }
        interacting = true
        input.phase(.interacting)
    }

    @objc private func endScrolling() {
        guard input != nil else { return }
        queued = false
        let endedWheel = wheelEnd != nil
        wheelEnd?.cancel()
        applyChanges()
        wheelEnd = nil
        // Leaving the scrolling phase can republish the transcript on the next turn.
        // Pace that first update, expiring the allowance if there is no publication.
        idleRefreshUntil = endedWheel ? .now + .milliseconds(50) : nil
        guard interacting else { return }
        interacting = false
        input?.phase(.idle)
    }

    private func schedule() {
        guard !queued, input != nil else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.queued else { return }
            self.queued = false
            self.applyChanges()
        }
    }

    // Keep updates to resident views near the clip synchronous. Coalesce revisions to
    // distant rows by ID, keeping their queue positions so continuous input makes progress.
    private var distant: [ID: TranscriptHostRoot] = [:]
    private var order: [ID] = []
    private var refreshTask: Task<Void, Never>?

    private var refreshArea: CGRect {
        let clip = contentView.bounds
        return clip.insetBy(dx: 0, dy: -clip.height)
    }

    private func refresh(_ id: ID) {
        guard let root = distant.removeValue(forKey: id), let host = hosts[id] else { return }
        host.rootView = root
    }

    private func refreshNearClip() {
        guard !distant.isEmpty else { return }
        let area = refreshArea
        for id in order where distant[id] != nil && hosts[id]?.frame.intersects(area) == true {
            refresh(id)
        }
    }

    // The wheel debounce has already used part of the time to catch up.
    // The main loop can take a full display period to honor an idle deadline.
    private var refreshPeriod: Duration { .milliseconds(wheelEnd == nil ? 8 : 16) }

    private func paceRefresh() {
        guard !distant.isEmpty else { stopRefresh(); return }
        guard refreshTask == nil else { return }
        let clock = ContinuousClock()
        let first = clock.now + refreshPeriod
        refreshTask = Task { @MainActor [weak self] in
            // Use absolute deadlines so that delays do not accumulate between batches.
            // A missed deadline must still give the main loop a turn before more work.
            var next = first
            while !Task.isCancelled {
                do { try await clock.sleep(until: next, tolerance: .milliseconds(1)) }
                catch { return }
                guard !Task.isCancelled, let self else { return }
                guard !self.rebuild else { self.refreshTask = nil; self.schedule(); return }
                self.refreshNearClip()
                var remaining = self.wheelEnd == nil ? 8 : 4
                while remaining > 0, !self.order.isEmpty {
                    let id = self.order.removeFirst()
                    if self.distant[id] != nil { self.refresh(id); remaining -= 1 }
                }
                if self.distant.isEmpty { self.refreshTask = nil; return }
                next = max(next + self.refreshPeriod, clock.now + .milliseconds(4))
            }
        }
    }

    private func stopRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func updateHosts(_ entries: [TranscriptCollection.Entry], width: CGFloat) {
        hostRevision &+= 1
        if suspension.environment != nil { suspension.environment = nil }
        let keep = Set(entries.map(\.id))
        for (id, host) in hosts where !keep.contains(id) { host.removeFromSuperview() }
        hosts = hosts.filter { keep.contains($0.key) }
        heights = heights.filter { keep.contains($0.key) }
        distant = distant.filter { keep.contains($0.key) }
        order.removeAll { distant[$0] == nil }
        let area = refreshArea
        let justEnded = idleRefreshUntil.map { .now <= $0 } ?? false
        idleRefreshUntil = nil
        let canPace = (wheelEnd != nil || justEnded) && pending == nil && page.window != nil
            && !NSWorkspace.shared.isVoiceOverEnabled && viewport == readableSize
        for entry in entries {
            let id = entry.id
            let root = TranscriptHostRoot(
                content: entry.content, inherited: inherited, suspension: suspension, width: width
            ) { [weak self, hostRevision] size in
                // An older root can report after a replacement with the same ID and width.
                guard let self, self.hostRevision == hostRevision, let host = self.hosts[id], host.rootView.width == size.width,
                      size.height.isFinite, size.height >= 0, self.heights[id] != size.height else { return }
                if self.suspendedTop != nil {
                    // Measure this row against the current content when the page returns.
                    self.heights[id] = nil
                    return
                }
                self.heights[id] = size.height
                self.resizedHosts.insert(id)
                self.schedule()
            }
            let host: Host
            if let previous = hosts[id] {
                host = previous
                // Stable IDs can gain text, change tool state or inherit new actions.
                let sameWidth = host.rootView.width == width
                if canPace, case .message = id, sameWidth, host.superview === page,
                   heights[id] != nil, !host.frame.intersects(area) {
                    if distant.updateValue(root, forKey: id) == nil { order.append(id) }
                    continue
                }
                distant[id] = nil
                host.rootView = root
                // A zero-height tail is detached and cannot report its next size through geometry.
                if host.superview === page, sameWidth, heights[id] != nil { continue }
            } else {
                host = Host(rootView: root)
                host.sizingOptions = [.intrinsicContentSize]
                // The scroll view handles window insets. A resident row owns only its reading column.
                host.safeAreaRegions = []
                hosts[id] = host
                // During a wheel burst, measure new rows in their final window so the first
                // layout can reuse that work. The tail can have zero height and stay detached.
                if wheelEnd != nil, case .message = id, page.window != nil {
                    page.addSubview(host)
                }
            }
            let measured = host.fittingSize.height
            if measured.isFinite, measured >= 0 { heights[id] = measured }
        }
    }

    private func place(on page: Page, ids: [ID], frames: [CGRect], size: CGSize) {
        page.setFrameSize(size)
        for (id, frame) in zip(ids, frames) {
            guard let host = hosts[id] else { continue }
            if host.frame != frame { host.frame = frame }
            if host.superview !== page { page.addSubview(host) }
        }
        if !ids.contains(.tail) { hosts[.tail]?.removeFromSuperview() }
    }

    private func setTop(_ top: CGFloat) {
        contentView.scroll(to: NSPoint(x: 0, y: top))
        reflectScrolledClipView(contentView)
    }

    private func rowTop(_ key: String, anchor: CGFloat) -> CGFloat? {
        guard let frame = placement.frames[key] else { return nil }
        let top = frame.minY + (frame.height - viewport.height) * anchor
        return min(max(0, top), max(0, placement.height - viewport.height))
    }

    // Move the actual clip, including hit testing and accessibility, for explicit row reveals.
    private func animateJump(to key: String, anchor: CGFloat) {
        let start = CACurrentMediaTime()
        let interval = 1.0 / Double(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
        let task = Task { @MainActor [weak self] in
            var previous = 0.0
            while !Task.isCancelled, let self, self.input != nil {
                // A queued layout can still change the destination on the last frame.
                if self.rebuild || !self.resizedHosts.isEmpty || self.readableSize != self.viewport { self.applyChanges() }
                guard !Task.isCancelled, let target = self.rowTop(key, anchor: anchor) else { return }
                let t = min(1, (CACurrentMediaTime() - start) / 0.35)
                let progress = t * t * (3 - 2 * t)
                if progress >= 1 {
                    self.jump = nil
                    self.setTop(target)
                    return
                }
                // A prepend already shifted the clip. Ease only the remaining distance on the original clock.
                let top = self.contentView.bounds.minY
                self.setTop(top + (target - top) * (progress - previous) / (1 - previous))
                previous = progress
                try? await Task.sleep(for: .seconds(interval))
            }
        }
        jump = (key, task)
    }

    private func applyChanges() {
        let size = readableSize
        guard let input, !adjusting, size.width > 40, size.height > 0 else { return }
        adjusting = true
        defer { adjusting = false }
        let old = placement
        let resuming = suspendedTop != nil
        let top = suspendedTop ?? contentView.bounds.minY
        suspendedTop = nil
        if case .bottom = pending {
            selection.scrolledByHand()
            selection.cancelJump = nil
            if selection.isHolding {
                pending = nil
                input.onSelectionHold?()
            }
        }
        var target: CGFloat?
        if rebuild || !resizedHosts.isEmpty || size != viewport {
            let width = min(size.width - 40, input.column)
            if rebuild || size.width != viewport.width {
                rebuild = false
                // A size can arrive between queuing a new root and installing it.
                // Remeasure only those unplaced changes against their replacements.
                for id in resizedHosts { heights[id] = nil }
                updateHosts(input.entries, width: width)
            }
            resizedHosts.removeAll(keepingCapacity: true)
            var next = TranscriptPlacement()
            var nextIDs: [ID] = []
            var frames: [CGRect] = []
            var y = input.topPadding
            for entry in input.entries {
                let height = heights[entry.id] ?? 0
                if entry.id == .tail, height == 0 { continue }
                if !frames.isEmpty { y += input.spacing }
                let rect = CGRect(x: (size.width - width) / 2, y: y, width: width, height: height)
                nextIDs.append(entry.id)
                frames.append(rect)
                if case .message(let key) = entry.id {
                    next.keys.append(key)
                    next.frames[key] = rect
                }
                y += height
            }
            next.height = ceil(y + input.runway + input.bottomPadding)
            let contentSize = CGSize(width: size.width, height: max(next.height, size.height))
            if resuming || nextIDs != ids || frames != placedFrames || placedSize != contentSize || size != viewport {
                if let jump, next.frames[jump.key] == nil { self.jump = nil }
                let follows = jump == nil && input.following()
                let holding = follows && pending == nil && selection.isHolding
                target = next.offset(from: old, top: top, viewport: size.height, following: follows && !holding)
                if holding, let target, next.height - size.height > target + 0.5 {
                    input.onSelectionHold?()
                }
                placement = next
                viewport = size
                placedFrames = frames
                placedSize = contentSize
                ids = nextIDs
                place(on: page, ids: ids, frames: frames, size: contentSize)
            }
        }
        let end = max(0, placement.height - size.height)
        var animatedRow: (key: String, anchor: CGFloat)?
        switch pending {
        case .bottom: target = end
        case .point(let y): target = y
        case .row(let key, let anchor, let animated):
            if let top = rowTop(key, anchor: anchor) {
                if animated { animatedRow = (key, anchor) }
                target = top
            } else {
                deferredRow = (key, anchor, animated, .now + .milliseconds(500))
            }
        case nil: break
        }
        pending = nil
        if let target {
            let clamped = min(max(0, target), end)
            if abs(contentView.bounds.minY - clamped) > 0.25 {
                if let animatedRow, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                   !NSWorkspace.shared.isVoiceOverEnabled {
                    animateJump(to: animatedRow.key, anchor: animatedRow.anchor)
                } else {
                    setTop(clamped)
                }
            }
        }
        refreshNearClip()
        paceRefresh()
        input.changed(placement, contentView.bounds.minY, size)
        if resuming, interacting {
            interacting = false
            input.phase(.idle)
        }
    }
}
#endif
