#if os(macOS)
import Foundation
import Testing

/// Exercise the Mac app's own scroll callbacks in a windowless process, without a gateway.
struct MacTranscriptReadingTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private func declaration(_ signature: String, in source: String) throws -> String {
        guard let start = source.range(of: signature)?.lowerBound,
              let brace = source[start...].firstIndex(of: "{") else { throw Failure(description: signature) }
        var depth = 0
        for index in source[brace...].indices {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            if depth == 0 { return String(source[start...index]) }
        }
        throw Failure(description: signature)
    }

    @Test func readingAndDisclosure() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let folder = root.appending(path: "Packages/HermesKit/Sources/HermesKit/Transcript")
        let view = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptView.swift"), encoding: .utf8)
        let renderer = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptCollection.swift"), encoding: .utf8)
        let transcript = try String(contentsOf: folder.appending(path: "Transcript.swift"), encoding: .utf8)
        let collapse = try String(contentsOf: folder.appending(path: "ComposerCollapse.swift"), encoding: .utf8)
        let markdown = try String(contentsOf: root.appending(path: "App/Views/Markdown/MarkdownView.swift"), encoding: .utf8)
        let hints = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesMarkdown/InlineImageLayout.swift"), encoding: .utf8)
        let program = #"""
        import SwiftUI
        import AppKit
        \#(try declaration("public struct TranscriptDisclosureFollow", in: transcript))
        \#(collapse)
        \#(try declaration("@Observable final class TranscriptSelection:", in: renderer))
        \#(try declaration("@MainActor\nfinal class ScrollHold", in: view))
        \#(hints)
        enum Theme { static let surface = Color.gray }
        struct Placeholder: View {
            let source: String
            \#(try declaration("@ViewBuilder private var inlinePlaceholder", in: markdown))
            var body: some View { inlinePlaceholder }
        }

        // Only the reply identity and hosted block kind are synthetic. AppKit lays out the text.
        typealias ReplyBlockHost = Color
        final class ReplyText {}
        final class ReplyNSTextView: NSTextView {
            var reply = ReplyText()
        }

        final class Canvas: NSView {
            override var isFlipped: Bool { true }
        }

        final class Reader {
            struct TranscriptWarmRestore {}
            enum TranscriptCollection {
                static let resident = true
                enum Destination { case point(CGFloat), bottom }
            }
            final class TranscriptCollectionScroll { func move(to destination: TranscriptCollection.Destination) {} }
            let collapseContext = (userExpanded: false, keyboardUp: false, isInteracting: false, isPhoneCompact: false)
            var onReachedBottom: (() -> Void)?
            \#(try declaration("final class EdgeTracker {", in: view))
            static func makeEdge() -> EdgeTracker {
                let edge = EdgeTracker()
                edge.effectiveDistance = 600
                edge.distance = 0
                edge.top = 500
                edge.warmGeneration = 1
                return edge
            }
            final class Store {
                var generation: UInt64 = 1
                func isActive(generation: UInt64) -> Bool { self.generation == generation }
            }
            let warmStore: Store? = Store()
            \#(try declaration("private var isActiveWarmSession:", in: view))
            let edge = Reader.makeEdge(), hold = ScrollHold()
            private var readingRow: ScrollHold.ReadingRow?
            var isFollowing = false, isScrolledByHand = false, isGliding = false, holdsTurn = false
            var voiceOver = false, isFrontPage = true, settled = true, isPrepending = false, isAppending = false
            var heldKey: String?, lastShownKey: String?
            var keepsTop = false, keepsTopReset: Task<Void, Never>?
            var runway: CGFloat = 0
            var conversation: Reader { self }
            var selectedWords: Reader { self }
            struct Focus { let id = UUID() }
            struct Landing { var retry: Task<Void, Never>? }
            var voiceOverLanding: Landing?
            var searchFocus: Focus?
            var flashKey: String?
            var flashOn = false
            var scrolling = false
            var snapshots = 0, trims = 0, dragging = false
            func saveWarmSnapshot() { snapshots += 1 }
            func scheduleTrim() { trims += 1 }
            func beginCollapseDrag() { dragging = true }
            func endCollapseDrag() { dragging = false }
            func abandonGlide() { isGliding = false }
            \#(try declaration("private var pageIsVisible:", in: view))
            \#(try declaration("private func cancelRowScroll(", in: view))
            \#(try declaration("private func stopPageTasks()", in: view))
            func hide() { stopPageTasks() }

            // Like TranscriptView, capture a value for the visit and references for live state.
            private struct Visit {
                let isFrontPage: Bool
                let edge: EdgeTracker
                let conversation: Reader
                \#(try declaration("private func pageCheck()", in: view))
                \#(try declaration("private func rowScrollCheck()", in: view))
                func check() -> @MainActor () -> Bool { rowScrollCheck() }
            }
            func currentRequest() -> @MainActor () -> Bool {
                Visit(isFrontPage: isFrontPage, edge: edge, conversation: self).check()
            }
            \#(try declaration("private func scrollPhaseChanged(to phase: ScrollPhase)", in: view))
            \#(try declaration("private var canHoldReading", in: view))
            \#(try declaration("private var ownsReadingPosition", in: view))
            \#(try declaration("private func captureReadingPosition()", in: view))
            \#(try declaration("private func updateReadingRow(", in: view))
            \#(try declaration("private func shiftReadingRow(", in: view))
            func see(_ keys: [String]) {
                updateReadingRow(keys.first)
                edge.visibleKeys = keys
            }
            func callback() -> (CGRect, CGRect) -> Void {
                guard let row = readingRow, let key = row.key, key == edge.visibleKeys.first else {
                    check("missing card observer", 0, 1)
                    return { _, _ in }
                }
                return { old, new in self.shiftReadingRow(row, from: old, to: new) }
            }
            func phase(_ phase: ScrollPhase) { scrollPhaseChanged(to: phase) }
        }

        nonisolated final class ReplyBlockAttachment: NSTextAttachment {
            enum Block { case paragraph([String]) }
            let block = Block.paragraph(["test"])
            override func attachmentBounds(
                for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                textContainer: NSTextContainer?, proposedLineFragment: CGRect, position: CGPoint
            ) -> CGRect { bounds }
        }

        enum MarkdownBlockView { static func standaloneImage(_ source: [String]) -> String? { source.first } }
        final class Scenario {
            let reading = Reader()
            let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 460, height: 480))
            let document = Canvas(frame: CGRect(x: 0, y: 0, width: 460, height: 4000))
            let wrapper = Canvas(frame: CGRect(x: 0, y: 300, width: 440, height: 1700))
            let reply = ReplyNSTextView(usingTextLayoutManager: true)
            let image = ReplyBlockAttachment()
            let below = ReplyBlockAttachment()
            let selection = NSRange(location: 240, length: 8)
            var layout: NSTextLayoutManager { reply.textLayoutManager! }
            var clip: NSClipView { scroll.contentView }

            init() {
                scroll.documentView = document
                document.addSubview(wrapper)
                reply.frame = wrapper.bounds
                wrapper.addSubview(reply)
                reply.isVerticallyResizable = false
                reply.isHorizontallyResizable = false
                image.bounds = CGRect(x: 0, y: 0, width: 320, height: 160)
                below.bounds = image.bounds
                let text = NSMutableAttributedString(attachment: image)
                text.append(NSAttributedString(string: "\n" + String(repeating: "the same paragraph wraps over several lines ", count: 16) + "\n"))
                text.append(NSAttributedString(attachment: below))
                reply.textStorage!.setAttributedString(text)
                layout.ensureLayout(for: layout.documentRange)
                reply.setSelectedRange(selection)
                clip.scroll(to: CGPoint(x: 0, y: paragraph + 37))
                reading.hold.view = scroll
            }

            var paragraph: CGFloat {
                let content = layout.textContentManager!
                let pos = content.location(content.documentRange.location, offsetBy: 2)!
                let top = layout.textLayoutFragment(for: pos)!.layoutFragmentFrame.minY + reply.textContainerOrigin.y
                return reply.convert(CGPoint(x: 0, y: top), to: document).y
            }
            var screenY: CGFloat { paragraph - clip.bounds.minY }

            func resize(_ attachment: NSTextAttachment, by delta: CGFloat) {
                attachment.bounds.size.height += delta
                layout.invalidateLayout(for: layout.documentRange)
                layout.ensureLayout(for: layout.documentRange)
                reply.frame.size.height += delta
                wrapper.frame.size.height += delta
            }
        }
        var failures = 0
        func check(_ label: String, _ measured: CGFloat, _ expected: CGFloat) {
            if abs(measured - expected) <= 0.5 { return }
            failures += 1
            print(label, "got", measured, "expected", expected)
        }
        func imageHeight(_ view: some View) -> CGFloat {
            let controller = NSHostingController(rootView: view
                .frame(maxWidth: 480, maxHeight: 480, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true))
            return controller.sizeThatFits(in: CGSize(width: 720, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAYAAAAECAIAAAAiZtkUAAAAE0lEQVR4nGOUlHFlQAVMaHyihQAklACCXAsBcAAAAABJRU5ErkJggg=="
        let decoded = NSImage(data: Data(base64Encoded: png)!)!
        let actual = imageHeight(Image(nsImage: decoded).resizable().scaledToFit())
        let unknown = imageHeight(Placeholder(source: "data:image/unknown;base64," + png))
        check("known PNG", imageHeight(Placeholder(source: "data:image/png;base64," + png)), actual)
        check("unknown header", unknown, 160)

        // Hold a point 37 pt inside a paragraph. A tool moves its host and an unknown
        // image changes an attachment before the paragraph without moving the host.
        let normal = Scenario()
        normal.reading.phase(.idle)
        let before = normal.screenY
        let y = normal.clip.bounds.minY
        normal.wrapper.frame.origin.y += 44
        check("tool", normal.screenY - before, 0)
        normal.resize(normal.image, by: actual - unknown)
        check("tool + image", normal.screenY - before, 0)
        check("clip", normal.clip.bounds.minY - y, 204)
        let held = normal.screenY
        normal.resize(normal.below, by: 83)
        check("below", normal.screenY - held, 0)
        normal.resize(normal.image, by: -127)
        check("shrink", normal.screenY - held, 0)
        check("selection", normal.reply.selectedRange() == normal.selection ? 1 : 0, 1)

        for mode in ["tracking", "drag", "momentum", "animating", "disappear", "switch", "replaced",
                     "another page", "voiceOver", "prepend", "following", "landing", "unchanged"] {
            let item = Scenario()
            let reader = item.reading
            reader.isFollowing = mode == "following"
            reader.voiceOver = mode == "voiceOver"
            reader.isPrepending = mode == "prepend"
            reader.edge.landing = mode == "landing"
            reader.phase(.idle)
            switch mode {
            case "tracking": reader.phase(.tracking)
            case "drag": reader.phase(.interacting)
            case "momentum": reader.phase(.decelerating)
            case "animating": reader.phase(.animating)
            case "disappear": reader.edge.isDisappeared = true
            case "switch": reader.warmStore!.generation += 1
            case "replaced": item.reply.reply = ReplyText()
            case "another page":
                reader.edge.warmGeneration += 1
                reader.warmStore!.generation += 1
            default: break
            }
            let top = item.clip.bounds.minY
            item.wrapper.frame.origin.y += mode == "unchanged" ? 0 : 44
            check(mode, item.clip.bounds.minY - top, 0)
        }

        let unregistered = Scenario()
        unregistered.reading.edge.warmGeneration = 0
        unregistered.reading.phase(.idle)
        let beforeKey = unregistered.screenY
        unregistered.wrapper.frame.origin.y += 44
        check("chat without a warm key", unregistered.screenY - beforeKey, 0)

        var parked = Reader()
        parked.edge.isDisappeared = true
        parked.phase(.tracking)
        check("parked tracking", parked.scrolling || parked.isScrolledByHand ? 1 : 0, 0)
        parked.isFrontPage = false
        parked.edge.isDisappeared = false
        parked.phase(.interacting)
        check("background page", parked.scrolling || parked.isScrolledByHand ? 1 : 0, 0)
        parked.isFrontPage = true
        parked.phase(.interacting)
        check("reactivated page", parked.scrolling && parked.isScrolledByHand ? 1 : 0, 1)
        parked.phase(.idle)
        check("reactivated idle", parked.scrolling || parked.isScrolledByHand ? 1 : 0, 0)

        // The queued request starts before this visit has taken a snapshot.
        parked = Reader()
        parked.edge.isDisappeared = false
        parked.isFrontPage = false
        let queued = Task { await Task.yield() }
        parked.edge.rowScroll = queued
        parked.phase(.interacting)
        parked.phase(.idle)
        check("hidden phase keeps request", !queued.isCancelled && !parked.dragging && parked.snapshots == 0 ? 1 : 0, 1)
        check("behind another page", parked.scrolling || parked.isScrolledByHand ? 1 : 0, 0)
        parked.isFrontPage = true
        parked.phase(.interacting)
        check("resumed drag", parked.scrolling && parked.isScrolledByHand ? 1 : 0, 1)
        check("resumed drag cancels request", queued.isCancelled && parked.dragging && parked.edge.rowScroll == nil ? 1 : 0, 1)
        parked.phase(.idle)
        check("resumed idle", parked.scrolling || parked.isScrolledByHand ? 1 : 0, 0)
        check("resumed snapshot", !parked.dragging && parked.snapshots == 1 ? 1 : 0, 1)

        // Keep the same focus, row and warm generation across two visits.
        let visit = Reader()
        visit.edge.warmGeneration = 0
        visit.searchFocus = Reader.Focus()
        let focus = visit.searchFocus!.id
        visit.edge.searchID = focus
        let previous = visit.currentRequest()
        let pending = Task { await Task.yield() }
        visit.edge.rowScroll = pending
        visit.hide()
        visit.phase(.interacting)
        check("parked request", pending.isCancelled && visit.edge.rowScroll == nil
              && visit.searchFocus?.id == focus && visit.edge.searchID == nil && !previous() ? 1 : 0, 1)
        visit.edge.isDisappeared = false
        let resumed = visit.currentRequest()
        check("same focus after return", !previous() && resumed() ? 1 : 0, 1)
        visit.edge.searchID = focus
        visit.searchFocus = Reader.Focus()
        let replacement = visit.searchFocus!.id
        visit.flashKey = "old"
        visit.flashOn = true
        visit.phase(.interacting)
        check("replacement survives cancellation", !resumed() && visit.searchFocus?.id == replacement
              && visit.edge.searchID == nil && visit.flashKey == nil && !visit.flashOn ? 1 : 0, 1)
        let latest = Task { await Task.yield() }
        visit.edge.rowScroll = latest
        visit.edge.searchID = replacement
        visit.phase(.animating)
        check("animation keeps request", !latest.isCancelled && visit.edge.searchID == replacement ? 1 : 0, 1)
        visit.phase(.decelerating)
        check("momentum cancels request", latest.isCancelled && visit.edge.rowScroll == nil
              && visit.edge.searchID == nil && visit.searchFocus == nil ? 1 : 0, 1)

        let touched = Reader()
        touched.isFollowing = true
        touched.keepsTop = true
        touched.edge.effectiveDistance = 45
        touched.edge.disclosure.begin(distance: 0, canFollow: true)
        touched.phase(.tracking)
        touched.edge.top += 20
        touched.phase(.idle)
        check("tracking interrupts disclosure", touched.edge.disclosure.finish(distance: 45, canFollow: touched.isFollowing) ? 1 : 0, 0)

        let unselected = Scenario()
        unselected.reply.setSelectedRange(NSRange(location: 0, length: 0))
        unselected.reading.phase(.idle)
        let prose = unselected.screenY
        unselected.resize(unselected.image, by: 160)
        check("no selection", unselected.screenY - prose, 0)

        let partial = Scenario()
        partial.reply.setSelectedRange(NSRange(location: 0, length: 0))
        partial.clip.scroll(to: CGPoint(x: 0, y: partial.paragraph - 80))
        partial.reading.phase(.idle)
        let initial = partial.screenY
        partial.resize(partial.image, by: 160)
        check("top inside image", partial.screenY - initial, 0)

        let replaced = Scenario()
        replaced.reading.phase(.idle)
        let start = replaced.clip.bounds.minY
        replaced.clip.scroll(to: CGPoint(x: 0, y: start + 40))
        replaced.wrapper.frame.origin.y += 44
        check("independent scroll", replaced.clip.bounds.minY - start, 40)
        replaced.clip.scroll(to: CGPoint(x: 0, y: start))
        replaced.wrapper.frame.origin.y += 44
        check("no revival", replaced.clip.bounds.minY - start, 0)
        let resized = Scenario()
        resized.reading.phase(.idle)
        let offset = resized.clip.bounds.minY
        resized.reply.frame.size.width -= 30
        resized.wrapper.frame.origin.y += 44
        resized.reply.frame.size.width += 30
        check("resize round-trip", resized.clip.bounds.minY - offset, 0)
        let accum = Scenario()
        accum.reading.phase(.idle)
        let pos = accum.screenY
        for _ in 0..<20 { accum.wrapper.frame.origin.y += 0.2 }
        check("tiny changes", accum.screenY - pos, 0)

        let other = Scenario()
        let another = ReplyNSTextView(usingTextLayoutManager: true)
        another.frame = CGRect(x: 0, y: 5, width: 430, height: 135)
        another.string = "The previous short reply"
        another.textLayoutManager!.ensureLayout(for: another.textLayoutManager!.documentRange)
        other.document.addSubview(another)
        other.clip.scroll(to: CGPoint(x: 0, y: 60))
        other.reading.phase(.idle)
        let original = other.screenY
        other.wrapper.frame.origin.y += 44
        check("visible selection in second reply", other.screenY - original, 0)

        let cards = Reader()
        let cardScroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 480, height: 500))
        cardScroll.documentView = Canvas(frame: CGRect(x: 0, y: 0, width: 480, height: 3000))
        cards.hold.view = cardScroll
        cards.phase(.idle)
        cards.see(["X"])
        let row = CGRect(x: 0, y: 0, width: 480, height: 800)
        let rowMove = cards.callback()
        rowMove(row, row.offsetBy(dx: 0, dy: 44))
        check("card row", cardScroll.contentView.bounds.minY, 44)
        cards.phase(.interacting)
        rowMove(row, row.offsetBy(dx: 0, dy: 44))
        check("dragging over card", cardScroll.contentView.bounds.minY, 44)

        // Deliver queued geometry to the observation that actually measured it.
        var cardTop: CGFloat { cardScroll.contentView.bounds.minY }
        func frame(_ top: CGFloat) -> CGRect { row.offsetBy(dx: 0, dy: top) }
        cards.phase(.idle)
        rowMove(frame(44), frame(88))
        check("old card after drag", cardTop, 44)
        let beforeHalves = cardTop
        let moveX = cards.callback()
        moveX(frame(44), frame(44.5))
        cards.see(["X", "Y"])
        moveX(frame(44.5), frame(45))
        check("two half points with the same first row", cardTop - beforeHalves, 1)
        let beforeReverse = cardTop
        moveX(frame(45), frame(44.5))
        moveX(frame(44.5), frame(44))
        check("two half points back", cardTop - beforeReverse, -1)

        let beforeChange = cardTop
        moveX(frame(44), frame(44.5))
        cards.see(["Y"])
        let moveY = cards.callback()
        moveY(frame(200), frame(200.5))
        check("no remainder from X", cardTop - beforeChange, 0)
        moveX(frame(44.5), frame(88.5))
        check("X arrives after Y", cardTop - beforeChange, 0)
        let beforeY = cardTop
        moveY(frame(200.5), frame(201))
        check("Y still held", cardTop - beforeY, 1)
        let afterY = cardTop
        cards.see(["X"])
        moveX(frame(88.5), frame(132.5))
        check("first X after X returns", cardTop - afterY, 0)

        let returned = cards.callback()
        let beforeGrowth = cardTop
        returned(frame(300), frame(344))
        returned(frame(344), frame(504))
        returned(frame(344), frame(504))
        check("card tool and image only once", cardTop - beforeGrowth, 204)
        cards.edge.warmGeneration += 1
        cards.warmStore!.generation += 1
        cards.phase(.idle)
        let afterSwitch = cardTop
        returned(frame(504), frame(548))
        check("old card after switch", cardTop - afterSwitch, 0)
        let fresh = cards.callback()
        let beforeFresh = cardTop
        fresh(frame(.nan), frame(20))
        fresh(frame(20), frame(64))
        check("same key on new page after invalid frame", cardTop - beforeFresh, 44)
        let resizedCard = frame(80).insetBy(dx: 10, dy: 0)
        let beforeResize = cardTop
        fresh(frame(64), resizedCard)
        fresh(resizedCard, resizedCard.offsetBy(dx: 0, dy: 1))
        check("new baseline after width change", cardTop - beforeResize, 1)
        let beforeScroll = cardTop
        cardScroll.contentView.scroll(to: CGPoint(x: 0, y: beforeScroll + 40))
        fresh(resizedCard.offsetBy(dx: 0, dy: 1), resizedCard.offsetBy(dx: 0, dy: 45))
        check("independent card scroll", cardTop - beforeScroll, 40)

        cards.edge.warmGeneration = 0
        cards.phase(.idle)
        let delayed = cards.callback()
        cards.hide()
        let beforeReturn = cardTop
        delayed(frame(20), frame(64))
        cards.edge.isDisappeared = false
        cards.phase(.idle)
        delayed(frame(20), frame(64))
        check("late geometry without a warm key", cardTop - beforeReturn, 0)
        cards.callback()(frame(20), frame(64))
        check("fresh geometry without a warm key", cardTop - beforeReturn, 44)

        let mixed = Scenario()
        mixed.wrapper.isHidden = true
        mixed.reading.see(["X"])
        mixed.reading.phase(.idle)
        let oldCard = mixed.reading.callback()
        mixed.wrapper.isHidden = false
        mixed.reading.phase(.idle)
        let mixedTop = mixed.clip.bounds.minY
        mixed.wrapper.frame.origin.y += 44
        oldCard(frame(0), frame(44))
        mixed.resize(mixed.image, by: 160)
        oldCard(frame(44), frame(204))
        check("text supersedes card", mixed.clip.bounds.minY - mixedTop, 204)
        check("selected words survive card callbacks", mixed.reply.selectedRange() == mixed.selection ? 1 : 0, 1)

        // Run the app's disclosure timer. Count requests, without claiming an on-screen result.
        final class FollowProbe {
            final class Surface {
                var window: Int? { 1 }
                var view: Surface? { self }
            }
            let hold = Surface()
            let edge = Reader.makeEdge()
            var isFrontPage = true
            var isActiveWarmSession = true, isFollowing = true, isScrolledByHand = false, isGliding = false
            var voiceOver = false, settled = true, holdsTurn = false, keepsTop = false
            var keepsTopReset: Task<Void, Never>?
            var lastShownKey: String?
            var scrolls = 0
            func captureReadingPosition() {}
            func scrollToLatest() { scrolls += 1 }
            \#(try declaration("private func disclosureWillToggle()", in: view))
            \#(try declaration("private var canResumeAfterDisclosure", in: view))
            \#(try declaration("private var ownsReadingPosition", in: view))
            func tap() { disclosureWillToggle() }
        }
        let modes = ["bottom", "double", "voiceOver", "landing", "switch", "new generation",
                     "away", "modal", "hand", "already correct", "last slice"]
        var probes: [String: FollowProbe] = [:]
        for mode in modes {
            let p = FollowProbe()
            p.edge.distance = mode == "away" ? 26 : 0
            p.tap()
            p.edge.distance = 44
            if mode == "double" { p.tap() }
            p.edge.distance = mode == "already correct" ? 0 : 204
            p.voiceOver = mode == "voiceOver"
            p.edge.landing = mode == "landing"
            p.isActiveWarmSession = mode != "switch"
            if mode == "new generation" { p.edge.warmGeneration += 1 }
            p.holdsTurn = mode == "modal"
            p.isScrolledByHand = mode == "hand"
            if mode == "last slice" { p.lastShownKey = "more" }
            probes[mode] = p
        }
        for mode in modes {
            let p = probes[mode]!
            await p.keepsTopReset?.value
            check("follow " + mode, CGFloat(p.scrolls), mode == "bottom" || mode == "double" ? 1 : 0)
        }

        let tap = Reader()
        tap.isFollowing = true
        tap.keepsTop = true
        tap.edge.effectiveDistance = 44
        tap.edge.disclosure.begin(distance: 0, canFollow: true)
        tap.phase(.tracking)
        tap.phase(.idle)
        tap.edge.disclosure.begin(distance: 44, canFollow: tap.isFollowing)
        check("second button tap", tap.edge.disclosure.finish(distance: 88, canFollow: tap.isFollowing) ? 1 : 0, 1)

        let balance = Scenario()
        let imageHost = NSHostingView(rootView: Color.gray)
        imageHost.frame = CGRect(x: 0, y: 0, width: 320, height: 160)
        balance.reply.addSubview(imageHost)
        balance.reading.phase(.idle)
        let originalY = balance.screenY
        balance.image.bounds.size.height += 64
        balance.below.bounds.size.height -= 64
        balance.layout.invalidateLayout(for: balance.layout.documentRange)
        balance.layout.ensureLayout(for: balance.layout.documentRange)
        imageHost.frame.size.height += 64
        check("same total", balance.screenY - originalY, 0)
        let huge = Scenario()
        huge.reading.phase(.idle)
        huge.wrapper.frame.origin.y += 3700
        check("document end", min(0, huge.document.frame.height - huge.clip.bounds.maxY), 0)

        // A reply can keep its selection after focus moves to another one. Both
        // ranges remain visible, in either order in the view hierarchy.
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        for activeFirst in [false, true] {
            let s = Scenario()
            let peer = ReplyNSTextView(usingTextLayoutManager: true)
            peer.frame = CGRect(x: 0, y: 355, width: 440, height: 90)
            peer.string = "The previous short reply"
            peer.isEditable = false
            s.reply.isEditable = false
            s.document.addSubview(peer, positioned: activeFirst ? .above : .below, relativeTo: s.wrapper)
            let window = NSWindow(contentRect: s.scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = s.scroll
            let hold = s.reading.hold
            hold.selection.watch(s.scroll)
            let old = NSRange(location: 2, length: 6)
            precondition(window.makeFirstResponder(s.reply))
            peer.setSelectedRange(old)
            s.reply.setSelectedRange(s.selection)
            peer.textLayoutManager!.ensureLayout(for: peer.textLayoutManager!.documentRange)
            s.clip.scroll(to: CGPoint(x: 0, y: 350))
            precondition(!window.isVisible && !window.isKeyWindow && !NSApp.isActive)
            precondition((s.document.subviews.first === s.wrapper) == activeFirst)
            precondition(!peer.visibleRect.isEmpty && !s.reply.visibleRect.isEmpty && hold.selection.isHolding)
            s.reading.phase(.idle)
            let y = s.screenY
            let start = s.clip.bounds.minY
            s.wrapper.frame.origin.y += 44
            check("dual tool, active first \(activeFirst)", s.screenY - y, 0)
            s.resize(s.image, by: 160)
            check("dual image, active first \(activeFirst)", s.screenY - y, 0)
            check("dual clip", s.clip.bounds.minY - start, 204)
            check("dual ranges", window.firstResponder === s.reply && peer.selectedRange() == old
                  && s.reply.selectedRange() == s.selection ? 1 : 0, 1)

            // A late frame from the former owner must not move the new reader.
            let top = s.clip.bounds.minY
            if activeFirst {
                s.reply.setSelectedRange(NSRange(location: 0, length: 0))
            } else {
                precondition(window.makeFirstResponder(peer))
            }
            s.wrapper.frame.origin.y += 44
            check(activeFirst ? "cleared selection" : "focus changed", s.clip.bounds.minY, top)
            precondition(window.makeFirstResponder(s.reply))
            s.reply.setSelectedRange(s.selection)
            s.reading.phase(.idle)
            s.clip.scroll(to: CGPoint(x: 0, y: 2300))
            let away = s.clip.bounds.minY
            s.wrapper.frame.origin.y += 44
            check("selection scrolled away", s.clip.bounds.minY, away)
            s.reading.phase(.idle)
            s.wrapper.frame.origin.y += 44
            check("offscreen selection ignored", s.clip.bounds.minY, away)
            s.clip.scroll(to: CGPoint(x: 0, y: s.paragraph))
            s.reading.phase(.idle)
            let parkedTop = s.clip.bounds.minY
            let previous = hold.reading
            precondition(previous != nil)
            s.reading.hide()
            s.reading.isFrontPage = false
            s.wrapper.frame.origin.y += 44
            check("previous page selection", s.clip.bounds.minY, parkedTop)
            withExtendedLifetime(previous) {}
        }
        print("probe failures", failures)
        """#

        let file = FileManager.default.temporaryDirectory.appending(path: "reading-\(UUID()).swift")
        defer { try? FileManager.default.removeItem(at: file) }
        try program.write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", "-swift-version", "6", "-default-isolation", "MainActor", file.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0 && result.contains("probe failures 0"), "\(result)")
    }
}
#endif
