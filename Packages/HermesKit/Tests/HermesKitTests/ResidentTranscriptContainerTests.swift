#if os(macOS)
import Foundation
import Testing

/// Exercise the real AppKit page with synthetic rows and no window or input events.
@Suite("Resident transcript container")
struct ResidentTranscriptContainerTests {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    @Test func suspendedPageAndDelayedMeasurements() throws {
        let renderer = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptCollection.swift"), encoding: .utf8)
        let source = renderer + #"""

        private typealias RowHost = NSHostingView<TranscriptHostRoot>
        let scroll = TranscriptCollectionScroll(frame: CGRect(x: 0, y: 0, width: 440, height: 280))
        scroll.install()
        var placement = TranscriptPlacement()
        var changes = 0
        var phases: [ScrollPhase] = []
        var following = false
        var failures = 0
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures += 1 }
            print(name, condition, "top", scroll.contentView.bounds.minY, "changes", changes, "phases", phases.count)
        }
        func flush() {
            scroll.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        func render(_ ids: [String], active: Bool = true, column: CGFloat = 360, firstHeight: CGFloat = 200, tail: CGFloat? = nil) {
            var entries = ids.map { key in
                TranscriptCollection.Entry(id: .message(key), content: AnyView(Color.blue.frame(height: key == "a" ? firstHeight : 200)))
            }
            if let tail {
                entries.append(.init(id: .tail, content: AnyView(Color.blue.frame(height: tail))))
            }
            var input = TranscriptCollection(
                entries: entries, column: column, spacing: 10, topPadding: 10, bottomPadding: 10, runway: 0,
                following: { following }, attach: { _ in }, phase: { phases.append($0) },
                changed: { layout, _, _ in placement = layout; changes += 1 }
            )
            input.isFrontPage = active
            scroll.update(input, environment: EnvironmentValues())
        }
        var top: CGFloat { scroll.contentView.bounds.minY }
        let rows = ["a", "b", "c", "d"]
        scroll.move(to: .point(263))
        render(rows)
        flush()
        let page = scroll.documentView!
        private let first = page.subviews[0] as! RowHost
        private let reading = page.subviews[1] as! RowHost
        check(top == 263 && reading.frame.minY - top == -43, "warm offset before attach")
        let initialResize = first.rootView.resized
        let initialCount = changes
        scroll.move(to: .bottom)
        render(["older"] + rows, active: false)
        flush()
        initialResize(CGSize(width: 360, height: 490))
        scroll.move(to: .point(0))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        flush()
        check(changes == initialCount && phases.isEmpty, "no hidden callbacks")
        check(top == 263 && page.subviews.count == 4 && reading.frame.minY == 220, "no hidden placement")
        // AppKit may clamp the clip when another page resizes the window.
        scroll.contentView.scroll(to: .zero)
        render(["older"] + rows)
        flush()
        check(page === scroll.documentView && reading.superview === page && reading.frame.minY - top == -43,
              "same host and intra-row offset after prepend")
        check(first.frame.height == 200 && top == 473, "ignore hidden size")
        let beforeStale = changes
        initialResize(CGSize(width: 360, height: 610))
        flush()
        check(changes == beforeStale && first.frame.height == 200, "ignore previous root at same width")
        let resize = first.rootView.resized
        resize(CGSize(width: 180, height: 2000))
        resize(CGSize(width: 360, height: -1))
        resize(CGSize(width: 360, height: CGFloat.nan))
        flush()
        check(changes == beforeStale, "ignore invalid size and wrong width")
        resize(CGSize(width: 360, height: 320))
        flush()
        check(first.frame.height == 320 && top == 593, "accept current async size and preserve offset")
        render(["b", "c", "d"])
        flush()
        render(rows)
        flush()
        let beforeReuse = changes
        resize(CGSize(width: 360, height: 870))
        flush()
        check(changes == beforeReuse && first.superview == nil && placement.frames["a"]?.height == 200, "ignore recycled id")
        check(reading.superview === page && reading.frame.minY - top == -43, "reuse surviving row")
        let beforeReplacement = reading.rootView.resized
        render(rows)
        beforeReplacement(CGSize(width: 360, height: 500))
        flush()
        check(reading.frame.height == 200, "old size after update before replacement")
        reading.rootView.resized(CGSize(width: 360, height: 550))
        render(rows, active: false)
        render(rows)
        flush()
        check(reading.frame.height == 200, "pending size before hide and immediate resume")

        let beforeEnd = changes
        scroll.move(to: .point(123))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        flush()
        check(changes == beforeEnd + 1 && top == 123, "flush queued geometry just once")
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        render(rows, active: false)
        flush()
        check(phases.last == .interacting, "no hidden phase change")
        following = true
        render(rows + ["e"], column: 300)
        flush()
        check(top == placement.height - 280 && reading.frame.width == 300, "resume at new end and width")
        check(phases.suffix(2) == [.interacting, .idle], "finish interrupted phase on resume")
        following = false
        render(rows, active: false)
        scroll.contentView.scroll(to: .zero)
        render(rows)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 17))
        flush()
        check(top == 17, "new gesture wins over restoration")
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        scroll.move(to: .point(263))
        flush()
        // Interleave each stale callback with a valid one for the row just above "b".
        private let current = page.subviews.first { $0.frame.minY == 10 } as! RowHost
        func checkHeight(_ height: CGFloat, _ name: String) {
            flush()
            // Deliver the new root's own geometry before injecting a subsequent size.
            current.layoutSubtreeIfNeeded()
            flush()
            check(current.frame.height == height && reading.frame.minY - top == -43 && top == height + 63, name)
        }
        current.rootView.resized(CGSize(width: 360, height: 220))
        resize(CGSize(width: 360, height: 720))
        checkHeight(220, "current size after reuse")
        let wide = current.rootView.resized
        render(rows, firstHeight: 230)
        wide(CGSize(width: 360, height: 730))
        checkHeight(230, "new same-width content wins before installation")
        current.rootView.resized(CGSize(width: 360, height: 240))
        wide(CGSize(width: 360, height: 740))
        checkHeight(240, "current size after replacement")
        let replaced = current.rootView.resized
        render(rows, active: false)
        render(rows, firstHeight: 250)
        replaced(CGSize(width: 360, height: 750))
        checkHeight(250, "stale callback during resume")
        current.rootView.resized(CGSize(width: 360, height: 260))
        replaced(CGSize(width: 360, height: 760))
        checkHeight(260, "current size after resume")
        let beforeNarrow = current.rootView.resized
        render(rows, column: 300)
        checkHeight(200, "narrow reflow")
        let narrow = current.rootView.resized
        render(rows, firstHeight: 270, tail: 0)
        narrow(CGSize(width: 300, height: 770))
        checkHeight(270, "width round trip and queued narrow callback")
        check(page.subviews.count == 4, "zero tail detached")
        current.rootView.resized(CGSize(width: 360, height: 280))
        narrow(CGSize(width: 300, height: 780))
        beforeNarrow(CGSize(width: 360, height: 880))
        checkHeight(280, "original width stale after round trip")
        render(rows, firstHeight: 280, tail: 80)
        flush()
        check(page.subviews.count == 5 && page.subviews.last?.frame.height == 80
              && reading.frame.minY - top == -43, "zero tail returns")

        let beforeStop = changes
        scroll.move(to: .point(222))
        scroll.stop()
        flush()
        check(changes == beforeStop && page.subviews.isEmpty, "teardown drops queued work and hosts")

        // Compare against the original overlap rule, including gaps, zero-height rows and
        // the 40% threshold on a reply taller than the viewport.
        var sample = TranscriptPlacement()
        let heights: [CGFloat] = [0, 30, 84.5, 1230, 401, 37]
        var mismatches = 0
        for i in 0..<160 {
            let key = String(i), height = heights[i % heights.count]
            sample.keys.append(key)
            sample.frames[key] = CGRect(x: 0, y: sample.height, width: 300, height: height)
            sample.height += height + 30
            guard [0, 5, 19, 79, 159].contains(i) else { continue }
            for y in stride(from: -30, through: sample.height + 30, by: 49.5) {
                let expected = sample.keys.filter { key in
                    let frame = sample.frames[key]!
                    let overlap = min(y + 300, frame.maxY) - max(y, frame.minY)
                    return overlap > 0 && overlap >= min(300, frame.height) * 0.4
                }
                if sample.visible(top: y, viewport: 300) != expected { mismatches += 1 }
            }
        }
        check(mismatches == 0, "visible keys match full scan")
        print("failures", failures)
        """#
        let result = try run(source)
        #expect(result.contains("failures 0"), "\(result)")
    }

    @Test func laterBatchesBelongToTheOriginalPageAndRows() throws {
        let view = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptView.swift"), encoding: .utf8)
        let kit = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesKit/Transcript/Transcript.swift"), encoding: .utf8)
        let result = try run(#"""
        import SwiftUI
        \#(try block("public enum TranscriptWindow {", in: kit, indent: ""))
        struct TranscriptDisclosureFollow {}
        struct TranscriptWarmRestore {}
        enum TranscriptCollection { enum Destination {} }
        final class TranscriptCollectionScroll { func move(to destination: TranscriptCollection.Destination) {} }
        enum MarkdownCache { static func prewarm(_ answers: [String]) async {} }
        enum NextFrame { static func run(_ action: () -> Void) { action() } }
        final class ConversationModel {
            var rows = (0...14).map(String.init)
            func displayID(for item: String) -> String { item }
            static func answers(in rows: ArraySlice<String>) -> [String] { Array(rows) }
        }
        @MainActor final class Page {
            \#(try block("final class EdgeTracker {", in: view))
            \#(try block("private func showLater() {", in: view))
            static let fillStep = TranscriptWindow.fillStep, nearEdge: CGFloat = 1200
            let edge = EdgeTracker(), conversation = ConversationModel(), scroll = TranscriptCollectionScroll()
            var isAppending = false, isPrepending = false
            var change = "", added: [String] = []
            var lastShownKey: String? = "4" {
                didSet {
                    added.append(lastShownKey ?? "-")
                    guard added.count == 1 else { return }
                    switch change {
                    case "hide": edge.isDisappeared = true
                    case "return": edge.warmGeneration += 1
                    case "revisit": edge.pageGeneration += 1
                    case "detach": edge.collection = nil
                    case "jump": lastShownKey = nil
                    case "reload": conversation.rows.remove(at: 10)
                    case "prepend": conversation.rows.insert("older", at: 0)
                    default: break
                    }
                }
            }
            func dropAbove() -> Bool { false }
            func apply(_ action: String) async {
                change = action
                edge.collection = scroll
                showLater()
                for _ in 0..<100 where isAppending { try? await Task.sleep(for: .milliseconds(5)) }
                print(change, added.joined(separator: ","), lastShownKey ?? "-", !isAppending)
            }
        }
        for action in ["hide", "return", "revisit", "detach", "jump", "reload", "prepend", "control"] {
            await Page().apply(action)
        }
        """#)
        let expected = ["hide 7 7 true", "return 7 7 true", "detach 7 7 true", "jump 7 - true",
                        "revisit 7 7 true",
                        "reload 7 7 true", "prepend 7,10,13,- - true", "control 7,10,13,- - true"]
        for line in expected { #expect(result.split(separator: "\n").contains(Substring(line)), "\(result)") }
    }

    @Test func residentBatchOwnership() throws {
        let view = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptView.swift"), encoding: .utf8)
        let renderer = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptCollection.swift"), encoding: .utf8)
        let kit = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesKit/Transcript/Transcript.swift"), encoding: .utf8)
        let result = try run(#"""
        import SwiftUI
        \#(try block("@Observable final class TranscriptSelection:", in: renderer, indent: ""))
        \#(try block("public enum TranscriptWindow {", in: kit, indent: ""))
        struct TranscriptDisclosureFollow { func cancel() {} }
        struct TranscriptWarmRestore {}
        enum TranscriptCollection { enum Destination {} }
        final class TranscriptCollectionScroll { func move(to destination: TranscriptCollection.Destination) {} }
        @MainActor enum MarkdownCache {
            static var warming: (() -> Void)?
            static var batches: [[String]] = []
            static func prewarm(_ answers: [String]) async {
                batches.append(answers)
                warming?()
            }
        }
        @MainActor enum NextFrame {
            static var hold = false
            static var waiting: [() -> Void] = []
            static func run(_ action: @escaping () -> Void) {
                if hold { waiting.append(action) } else { action() }
            }
            static func wakeOldest() async {
                guard !waiting.isEmpty else { return }
                waiting.removeFirst()()
                // Let the resumed main-actor task reach its next suspension or finish.
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            }
            static func release() async {
                hold = false
                while !waiting.isEmpty { await wakeOldest() }
            }
        }
        final class ConversationModel {
            var rows = (0...14).map(String.init)
            var hasEarlierMessages = false, isLoadingEarlier = false
            struct Focus { let id = UUID() }
            var searchFocus: Focus?, findText: String?
            func displayID(for item: String) -> String { item }
            static func answers(in rows: ArraySlice<String>) -> [String] { Array(rows) }
            func loadEarlier() async -> Bool { false }
        }
        @MainActor final class Page {
            \#(try block("final class EdgeTracker {", in: view))
            \#(try block("private func stopPageTasks() {", in: view))
            \#(try block("private func cancelRowScroll(", in: view))
            \#(try block("private func showLater() {", in: view))
            \#(try block("private func showEarlier() {", in: view))
            \#(try block("private func bringBackAbove() {", in: view))
            static let fillStep = TranscriptWindow.fillStep, nearEdge: CGFloat = 1200
            static let logsScroll = false, loadingRoom: CGFloat = 50
            let edge = EdgeTracker(), conversation = ConversationModel(), scroll = TranscriptCollectionScroll()
            var isAppending = false, isPrepending = false, isScrolledByHand = false
            var keepsTopReset: Task<Void, Never>?, keepsTop = false, flashOn = false
            var flashKey: String?, heldKey: String?, aboveRoom: CGFloat = 0
            var voiceOver = false, settled = true, isFollowing = false, isGliding = false
            struct Landing { var retry: Task<Void, Never>? }
            var voiceOverLanding: Landing?
            final class Hold {
                let selection = TranscriptSelection()
                var view: Hold? { self }
                var window: Int? { 1 }
                var reading: Int?, trackingTop: CGFloat?
            }
            let hold = Hold()
            var readingRow: String?
            var added: [String] = []
            var lastShownKey: String? = "4" { didSet { added.append(lastShownKey ?? "-") } }
            var earlierKeys: [String] = []
            var firstShownKey: String? = "10" { didSet { earlierKeys.append(firstShownKey ?? "-") } }
            func firstShownIndex(in all: [String]) -> Int { all.firstIndex(of: firstShownKey!)! }
            func pageStart(in all: [String], above: Int) -> Int { 3 }
            func rowRoomChange(first: Int, to: Int) -> CGFloat { 0 }
            func dropAbove() -> Bool { false }
            func dropBelow() {}
            func landVoiceOver() {}
            func showEarlierIfNearTop() {}

            init() {
                edge.collection = scroll
                edge.visibleTop = 900
                edge.fillsScreen = true
            }
            func switchBack(keyed: Bool = false) {
                stopPageTasks()
                if keyed { edge.warmGeneration += 1 }
                edge.isDisappeared = false
            }
            func wait(until ready: () -> Bool) async {
                for _ in 0..<200 where !ready() { try? await Task.sleep(for: .milliseconds(5)) }
            }
            func revisit(keyed: Bool, rounds: Int, overlap: Bool) async {
                NextFrame.hold = true
                showLater()
                await wait { NextFrame.waiting.count == 1 }
                for _ in 0..<rounds { switchBack(keyed: keyed) }
                if overlap {
                    showLater()
                    await wait { NextFrame.waiting.count == 2 || !isAppending }
                    let bothWaiting = NextFrame.waiting.count == 2
                    // Wake the previous visit while the new visit is waiting at 10.
                    await NextFrame.wakeOldest()
                    print("owner", keyed, bothWaiting && added == ["7", "10"] && isAppending && NextFrame.waiting.count == 1)
                }
                await NextFrame.release()
                await wait { !isAppending }
                if !overlap {
                    print("stop", keyed, rounds, added.joined(separator: ","), lastShownKey ?? "-", !isAppending)
                    showLater()
                    await wait { !isAppending }
                }
                print("finish", keyed, rounds, overlap, added == ["7", "10", "13", "-"] && !isAppending)
            }
            func appendDuringWarmup() async {
                MarkdownCache.batches = []
                MarkdownCache.warming = {
                    self.conversation.rows += (15...114).map(String.init)
                    MarkdownCache.warming = nil
                }
                showLater()
                await wait { !isAppending }
                print("boundary", added.joined(separator: ","), lastShownKey ?? "-")
                edge.distance = 0
                showLater()
                await wait { !isAppending }
                let expected = (0...10).flatMap { page in
                    [7, 10, 13, 14].map { String($0 + 10 * page) }
                }
                print("continued", added == Array(expected.dropLast()) + ["-"] && !isAppending
                      && MarkdownCache.batches.flatMap { $0 } == (5...114).map(String.init),
                      MarkdownCache.batches.count, added.count)
            }
            func earlier() async {
                MarkdownCache.batches = []
                MarkdownCache.warming = {
                    MarkdownCache.warming = nil
                    self.switchBack()
                    self.showEarlier()
                }
                showEarlier()
                await wait { !isPrepending }
                print("earlier", MarkdownCache.batches.count == 2 && earlierKeys == ["8", "6", "4", "3"]
                      && heldKey == nil && !isPrepending)
            }
            func restoreAbove() async {
                edge.droppedAboveWidth = 400
                edge.columnWidth = 400
                edge.droppedAbove = [(key: "4", height: 100), (key: "7", height: 100)]
                aboveRoom = 200
                NextFrame.hold = true
                showEarlier()
                await wait { NextFrame.waiting.count == 1 }
                switchBack()
                showEarlier()
                await wait { NextFrame.waiting.count == 2 }
                let bothWaiting = NextFrame.waiting.count == 2
                await NextFrame.wakeOldest()
                let keptOwner = bothWaiting && isPrepending && NextFrame.waiting.count == 1
                await NextFrame.release()
                await wait { !isPrepending }
                print("restore", keptOwner && earlierKeys == ["7", "4"] && !isPrepending && aboveRoom == 0)
            }
        }
        for keyed in [false, true] {
            await Page().revisit(keyed: keyed, rounds: 1, overlap: false)
            await Page().revisit(keyed: keyed, rounds: 2, overlap: false)
            await Page().revisit(keyed: keyed, rounds: 2, overlap: true)
        }
        await Page().appendDuringWarmup()
        await Page().earlier()
        await Page().restoreAbove()
        """#)
        let lines = result.split(separator: "\n").map(String.init)
        for keyed in [false, true] {
            for rounds in 1...2 {
                #expect(lines.contains("stop \(keyed) \(rounds) 7 7 true"), "\(result)")
                #expect(lines.contains("finish \(keyed) \(rounds) false true"), "\(result)")
            }
            #expect(lines.contains("owner \(keyed) true"), "\(result)")
            #expect(lines.contains("finish \(keyed) 2 true true"), "\(result)")
        }
        #expect(lines.contains("boundary 7,10,13,14 14"), "\(result)")
        #expect(lines.contains("continued true 11 44"), "\(result)")
        #expect(lines.contains("earlier true"), "\(result)")
        #expect(lines.contains("restore true"), "\(result)")
    }

    @Test func mountedRowsPauseAndResume() throws {
        let renderer = try String(contentsOf: root.appending(path: "App/Views/Chat/TranscriptCollection.swift"), encoding: .utf8)
        let result = try run(#"""
        \#(renderer)
        enum Pause: EnvironmentKey { static let defaultValue = false }
        extension EnvironmentValues {
            var pausesDecorativeMotion: Bool {
                get { self[Pause.self] }
                set { self[Pause.self] = newValue }
            }
        }
        final class Sample {
            var pauses: [Bool] = []
            var mounts = 0
            var placements = 0
            var enabled = false
        }
        struct Row: NSViewRepresentable {
            let sample: Sample
            func makeNSView(context: Context) -> NSView {
                sample.mounts += 1
                return NSView()
            }
            func updateNSView(_ view: NSView, context: Context) {
                sample.pauses.append(context.environment.pausesDecorativeMotion)
                sample.enabled = context.environment.isEnabled
            }
        }
        let scroll = TranscriptCollectionScroll(frame: CGRect(x: 0, y: 0, width: 440, height: 280))
        scroll.install()
        let sample = Sample()
        func render(active: Bool, paused: Bool) {
            var environment = EnvironmentValues()
            environment.pausesDecorativeMotion = paused
            environment.isEnabled = active
            let entries = active ? [
                TranscriptCollection.Entry(id: .message("one"), content: AnyView(Row(sample: sample).frame(height: 600)))
            ] : []
            let input = TranscriptCollection(
                entries: entries, column: 360, spacing: 10, topPadding: 0, bottomPadding: 0, runway: 0,
                following: { false }, attach: { _ in }, phase: { _ in },
                changed: { _, _, _ in sample.placements += 1 }, isFrontPage: active
            )
            scroll.update(input, environment: environment)
            for _ in 0..<3 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
        }
        scroll.move(to: .point(123))
        render(active: true, paused: false)
        let host = scroll.documentView!.subviews.first!
        let placements = sample.placements
        print("front", sample.pauses.last == false)
        render(active: false, paused: true)
        print("hidden", sample.pauses.last == true)
        let updates = sample.pauses.count
        render(active: false, paused: true)
        print("still", updates == sample.pauses.count && placements == sample.placements)
        render(active: true, paused: true)
        print("window paused", sample.pauses.last == true)
        render(active: true, paused: false)
        print("resumed", sample.pauses.last == false)
        render(active: false, paused: true)
        print("hidden again", sample.pauses.last == true)
        render(active: true, paused: false)
        print("returned", sample.pauses.last == false && sample.enabled)
        print("retained", host === scroll.documentView?.subviews.first && sample.mounts == 1
              && host.frame.height == 600 && scroll.contentView.bounds.minY == 123)
        scroll.stop()
        """#)
        for name in ["front", "hidden", "still", "window paused", "resumed", "hidden again", "returned", "retained"] {
            #expect(result.split(separator: "\n").contains(Substring(name + " true")), "\(result)")
        }
    }

    private func block(_ signature: String, in source: String, indent: String = "    ") throws -> Substring {
        let start = try #require(source.range(of: signature))
        let end = try #require(source[start.upperBound...].range(of: "\n\(indent)}"))
        return source[start.lowerBound..<end.upperBound]
    }

    private func run(_ source: String) throws -> String {
        let file = FileManager.default.temporaryDirectory.appending(path: "resident-\(UUID().uuidString).swift")
        try source.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", "-DDEBUG", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let result = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(result)")
        return result
    }
}
#endif
