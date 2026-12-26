#if os(macOS)
import Foundation
import Testing

/// Offscreen Swift 6 / AppKit behavioral regressions for macOS selection quoting while
/// a reply is streaming. Every test extracts and executes the real production declarations
/// from the app sources rather than matching source strings.
private enum StreamingQuoteProbe {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    static func slice(in source: String, from startMarker: String, to endMarker: String) throws -> String {
        guard let start = source.range(of: startMarker) else {
            throw Failure(description: "Missing start marker: \(startMarker)")
        }
        guard let end = source.range(of: endMarker, range: start.upperBound..<source.endIndex) else {
            throw Failure(description: "Missing end marker: \(endMarker)")
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }

    static func declaration(in source: String, signature: String) throws -> String {
        guard let start = source.range(of: signature) else {
            throw Failure(description: "Missing declaration: \(signature)")
        }
        guard let brace = source[start.lowerBound...].firstIndex(of: "{") else {
            throw Failure(description: "No body for: \(signature)")
        }
        var depth = 1
        var index = source.index(after: brace)
        while depth > 0 {
            guard index < source.endIndex else {
                throw Failure(description: "Unclosed declaration: \(signature)")
            }
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        return String(source[start.lowerBound..<index])
    }

    static func run(_ program: String) throws -> String {
        let baseTmp: URL
        if let tmpDir = ProcessInfo.processInfo.environment["TMPDIR"], !tmpDir.isEmpty {
            baseTmp = URL(fileURLWithPath: tmpDir, isDirectory: true)
        } else {
            baseTmp = FileManager.default.temporaryDirectory
        }
        let directory = baseTmp.appending(path: "hermes-stream-quote-\(UUID().uuidString)", directoryHint: .isDirectory)
        let isoHome = directory.appending(path: "home", directoryHint: .isDirectory)
        let isoTmp = directory.appending(path: "tmp", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: isoHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isoTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appending(path: "main.swift")
        try program.write(to: file, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", "-swift-version", "6", file.path]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = isoHome.path
        env["CFFIXED_USER_HOME"] = isoHome.path
        env["TMPDIR"] = isoTmp.path
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw Failure(description: "Probe failed (\(process.terminationStatus)):\n\(text)")
        }
        return text
    }
}

@Suite("Mac streaming selection quote")
struct MacStreamingQuoteTests {

    @Test func assistantTurnAllowsSelectionReplyDuringStreamingWithoutOpeningWholeReplyOrDisabledChats() throws {
        let turnViewSource = try StreamingQuoteProbe.source("App/Views/Chat/AssistantTurnView.swift")
        let streamingMarkdownSource = try StreamingQuoteProbe.source("Packages/HermesKit/Sources/HermesMarkdown/StreamingMarkdown.swift")
        let reviewNoteSource = try StreamingQuoteProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/ReviewNote.swift")
        let quoteSlice = try StreamingQuoteProbe.slice(
            in: turnViewSource,
            from: "private var canQuote: Bool {",
            to: "#else\n    /// Words selected in a finished reply"
        )
        let readingDecl = try StreamingQuoteProbe.declaration(
            in: reviewNoteSource,
            signature: "public func reading(stepsOpen: Bool) -> (text: String, isInterim: Bool)?"
        )

        let program = #"""
        import Foundation

        enum MarkdownDocument {
            static func startAfterClosedFence(_ text: String) -> Int? { 0 }
        }
        \#(streamingMarkdownSource)

        enum QuotedReply {
            static func trimmed(_ passage: String) -> String {
                passage.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            }
            static func quotes(_ selection: String) -> Bool { !trimmed(selection).isEmpty }
        }

        enum AssistantStep: Equatable {
            case narration(id: String, text: String)
        }

        struct AssistantTurn: Equatable {
            enum State: Equatable { case complete, streaming, waitingForApproval, stopped }
            var id: String
            var steps: [AssistantStep] = []
            var answer: String = ""
            var state: State = .complete
            var isWorking: Bool { state == .streaming || state == .waitingForApproval }
            var copyableText: String {
                if !answer.isEmpty { return answer }
                return steps.compactMap { if case .narration(_, let text) = $0 { text } else { nil } }.joined(separator: "\n\n")
            }
            \#(readingDecl)
        }

        enum TranscriptItem { case assistant(AssistantTurn) }

        final class SelectedReplyWords {}

        struct SelectionReply {
            let words: SelectedReplyWords
            let quote: @MainActor (String) -> Void
        }

        struct QuoteActions {
            var reply: @MainActor (TranscriptItem, String, String) -> Void = { _, _, _ in }
            var assistantName = "Hermes"
            var isEnabled = true
        }

        @MainActor
        struct ProbeAssistantTurnView {
            let turn: AssistantTurn
            var isExpanded = false
            var quoteActions: QuoteActions
            var selectedReplyWords: SelectedReplyWords?
            private var shownText: (text: String, isInterim: Bool)? { turn.reading(stepsOpen: isExpanded) }

            \#(quoteSlice)
            #endif

            func probe() -> (canQuote: Bool, selectionReply: SelectionReply?) {
                (canQuote, selectionReply)
            }
        }

        @MainActor
        func run() {
            let words = SelectedReplyWords()
            var captured: [(rowID: String, author: String, passage: String)] = []
            let enabled = QuoteActions(reply: { item, author, passage in
                if case .assistant(let turn) = item { captured.append((turn.id, author, passage)) }
            }, assistantName: "Hermes", isEnabled: true)
            let disabled = QuoteActions(reply: { _, _, _ in }, assistantName: "Bot", isEnabled: false)

            // 1. Streaming assistant reply body in normal chat: selectionReply ON, whole-reply canQuote stays OFF.
            let streamingTurn = AssistantTurn(id: "live-1", answer: "First streamed paragraph.", state: .streaming)
            let streaming = ProbeAssistantTurnView(turn: streamingTurn, quoteActions: enabled, selectedReplyWords: words).probe()
            print("streaming_selection", streaming.selectionReply != nil)
            print("streaming_whole_canQuote", streaming.canQuote)
            streaming.selectionReply?.quote("streamed")
            print("streaming_quoted", captured.last?.rowID == "live-1" && captured.last?.passage == "streamed")

            // 2. Streaming reply with quoting disabled (e.g. disabled Bot Chat / preview): selectionReply stays nil.
            let disabledStreaming = ProbeAssistantTurnView(turn: streamingTurn, quoteActions: disabled, selectedReplyWords: words).probe()
            print("disabled_streaming", disabledStreaming.selectionReply == nil && !disabledStreaming.canQuote)

            // 3. Streaming interim narration before answer arrives: stays protected (nil).
            let interimTurn = AssistantTurn(id: "live-2", steps: [.narration(id: "n1", text: "Checking files...")], answer: "", state: .streaming)
            let interim = ProbeAssistantTurnView(turn: interimTurn, quoteActions: enabled, selectedReplyWords: words).probe()
            print("interim_streaming", interim.selectionReply == nil && !interim.canQuote)

            // 4. Finished reply in normal chat: both canQuote and selectionReply ON.
            let doneTurn = AssistantTurn(id: "tm42", answer: "Completed answer.", state: .complete)
            let done = ProbeAssistantTurnView(turn: doneTurn, quoteActions: enabled, selectedReplyWords: words).probe()
            print("done_selection", done.selectionReply != nil && done.canQuote)

            // 5. Finished reply when quoting disabled: both OFF.
            let disabledDone = ProbeAssistantTurnView(turn: doneTurn, quoteActions: disabled, selectedReplyWords: words).probe()
            print("disabled_done", disabledDone.selectionReply == nil && !disabledDone.canQuote)

            // 6. Missing selectedReplyWords: selectionReply stays nil.
            let noWords = ProbeAssistantTurnView(turn: streamingTurn, quoteActions: enabled, selectedReplyWords: nil).probe()
            print("no_words", noWords.selectionReply == nil)
        }

        run()
        """#

        let output = try StreamingQuoteProbe.run(program)
        #expect(output.contains("streaming_selection true"))
        #expect(output.contains("streaming_whole_canQuote false"))
        #expect(output.contains("streaming_quoted true"))
        #expect(output.contains("disabled_streaming true"))
        #expect(output.contains("interim_streaming true"))
        #expect(output.contains("done_selection true"))
        #expect(output.contains("disabled_done true"))
        #expect(output.contains("no_words true"))
    }

    @Test func macMarkdownViewRoutesStreamingQuotableReplyThroughReplyTextViewWithoutCachePollution() throws {
        let markdownViewSource = try StreamingQuoteProbe.source("App/Views/Markdown/MarkdownView.swift")
        let contentBranch = try StreamingQuoteProbe.slice(
            in: markdownViewSource,
            from: "#if os(macOS)\n        if let compact = wholeReplySize",
            to: "#else\n        if let compact = wholeReplySize"
        )
        let wholeReplySizeDecl = try StreamingQuoteProbe.declaration(
            in: markdownViewSource,
            signature: "private var wholeReplySize: Bool?"
        )

        let program = #"""
        import Foundation
        import SwiftUI

        enum Theme {
            enum Typography {
                static let message = Font.system(size: 15)
                static let compactMessage = Font.system(size: 13)
            }
        }

        struct SpokenSentence: Equatable {}
        struct ReferenceVocabulary {}
        struct ReferenceContext { var vocabulary = ReferenceVocabulary() }
        struct SelectionReply {}
        struct MarkdownBlock {}

        final class ReplyText {
            let source: String
            let fromCache: Bool
            init(source: String, fromCache: Bool) { self.source = source; self.fromCache = fromCache }
            static func build(_ blocks: [MarkdownBlock], compact: Bool, scale: CGFloat, named: Set<Int>) -> ReplyText? {
                ReplyText(source: "streaming", fromCache: false)
            }
        }

        @MainActor
        enum MarkdownCache {
            static var cachedReplyCalls = 0
            static var streamingBlockCalls = 0
            static func reply(for text: String, compact: Bool, scale: CGFloat, named: Set<Int>) -> ReplyText? {
                cachedReplyCalls += 1
                return ReplyText(source: "cached", fromCache: true)
            }
            static func streamingBlocks(for text: String) -> [MarkdownBlock] {
                streamingBlockCalls += 1
                return [MarkdownBlock()]
            }
        }

        enum RenderedKind {
            case replyTextView(ReplyText)
            case blocks
        }

        @MainActor
        struct ProbeMarkdownView {
            enum Tone { case primary, secondary }
            let text: String
            var tone: Tone = .primary
            var caches: Bool
            var highlight: SpokenSentence? = nil
            var selectsWhole = true
            var selectsText = true
            var bodyFont: Font = Theme.Typography.message
            var displayScale: CGFloat = 2
            var references = ReferenceContext()
            var selectionReply: SelectionReply? = nil

            private func ReplyTextView(reply: ReplyText, highlight: SpokenSentence?) -> RenderedKind {
                .replyTextView(reply)
            }
            private var blocks: RenderedKind { .blocks }

            private static func wholeReply(
                _ text: String, compact: Bool, vocabulary: ReferenceVocabulary, build: (Set<Int>) -> ReplyText?
            ) -> ReplyText? {
                build([])
            }

            \#(wholeReplySizeDecl)

            func render() -> RenderedKind {
                \#(contentBranch)
                #endif
            }
        }

        @MainActor
        func run() {
            // 1. Streaming reply with selectionReply enabled -> ReplyTextView via streamingBlocks (no MarkdownCache.reply pollution).
            MarkdownCache.cachedReplyCalls = 0
            MarkdownCache.streamingBlockCalls = 0
            let streamingQuotable = ProbeMarkdownView(text: "Hello streaming", caches: false, selectionReply: SelectionReply())
            switch streamingQuotable.render() {
            case .replyTextView(let reply):
                print("streaming_uses_reply_view", !reply.fromCache && MarkdownCache.cachedReplyCalls == 0 && MarkdownCache.streamingBlockCalls == 1)
            case .blocks:
                print("streaming_uses_reply_view", false)
            }

            // 2. Streaming reply WITHOUT selectionReply (disabled quoting / Bot Chat / interim) -> stays on blocks.
            let streamingDisabled = ProbeMarkdownView(text: "Hello streaming", caches: false, selectionReply: nil)
            if case .blocks = streamingDisabled.render() {
                print("streaming_disabled_stays_blocks", true)
            } else {
                print("streaming_disabled_stays_blocks", false)
            }

            // 3. Finished reply (caches = true) -> ReplyTextView via MarkdownCache.reply.
            MarkdownCache.cachedReplyCalls = 0
            let finished = ProbeMarkdownView(text: "Done reply", caches: true, selectionReply: nil)
            switch finished.render() {
            case .replyTextView(let reply):
                print("finished_uses_cache", reply.fromCache && MarkdownCache.cachedReplyCalls == 1)
            case .blocks:
                print("finished_uses_cache", false)
            }
        }

        run()
        """#

        let output = try StreamingQuoteProbe.run(program)
        #expect(output.contains("streaming_uses_reply_view true"))
        #expect(output.contains("streaming_disabled_stays_blocks true"))
        #expect(output.contains("finished_uses_cache true"))
    }

    @Test func offscreenAppKitStreamingSelectionKeepsExactQuoteAndButtonWhileProtectingDragScrollMenuAndInvalidation() throws {
        let replyTextViewSource = try StreamingQuoteProbe.source("App/Views/Markdown/ReplyTextView.swift")
        let quotedReplySource = try StreamingQuoteProbe.source("Packages/HermesKit/Sources/HermesKit/Inbox/QuotedReply.swift")
        let layoutSyncSource = try StreamingQuoteProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/ReplyLayoutSync.swift")

        let selectionPlacementSlice = try StreamingQuoteProbe.slice(
            in: quotedReplySource,
            from: "extension QuotedReply {\n    /// Whether a selection holds words to quote.",
            to: "        }\n    }\n}"
        ) + "        }\n    }\n}"

        let selectedReplyWordsDecl = try StreamingQuoteProbe.declaration(
            in: replyTextViewSource,
            signature: "final class SelectedReplyWords"
        )
        let showAndLoadSlice = try StreamingQuoteProbe.slice(
            in: replyTextViewSource,
            from: "    // MARK: Contents\n",
            to: "    /// The top of the first line:"
        )
        let selectionSlice = try StreamingQuoteProbe.slice(
            in: replyTextViewSource,
            from: "    // MARK: Selection\n",
            to: "    /// While something is selected,"
        )

        let program = #"""
        import AppKit
        import Foundation
        import Observation

        public struct QuotedReply: Hashable, Sendable {
            public static func trimmed(_ passage: String) -> String {
                passage.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            }
        }
        \#(selectionPlacementSlice)

        \#(layoutSyncSource)

        extension NSAttributedString.Key {
            nonisolated static let replyBlock = NSAttributedString.Key("HermesReplyBlock")
        }

        struct SpokenSentence: Equatable {}
        struct MarkdownBlock {}

        final class ReplyBlockState {
            var isSelected = false
            var isQuoted = false
        }

        nonisolated final class ReplyBlockAttachment: NSTextAttachment {
            let paragraph: Int
            let block: MarkdownBlock
            let indent: CGFloat
            let state = ReplyBlockState()
            @MainActor init(paragraph: Int, block: MarkdownBlock, indent: CGFloat, owner: AnyObject) {
                self.paragraph = paragraph
                self.block = block
                self.indent = indent
                super.init(data: nil, ofType: nil)
            }
            @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        }

        nonisolated final class ReplyText: @unchecked Sendable {
            struct Paragraph: Sendable {
                let range: NSRange
                let indent: CGFloat = 0
                let isQuoted: Bool = false
                let hosted: MarkdownBlock? = nil
            }
            let storage: NSAttributedString
            let paragraphs: [Paragraph]
            init(text: String) {
                let font = NSFont.systemFont(ofSize: 15)
                let style = NSMutableParagraphStyle()
                style.minimumLineHeight = 19
                style.maximumLineHeight = 19
                style.lineBreakMode = .byWordWrapping
                self.storage = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: style])
                self.paragraphs = [Paragraph(range: NSRange(location: 0, length: storage.length))]
            }
            func plainText(in range: NSRange) -> String {
                let string = storage.string as NSString
                guard range.location >= 0, NSMaxRange(range) <= string.length else { return "" }
                return string.substring(with: range)
            }
        }

        struct SelectionReply {
            let words: SelectedReplyWords
            let quote: @MainActor (String) -> Void
        }

        struct ProbeEnvironmentValues {
            var selectionReply: SelectionReply? = nil
        }

        final class ProbeEnvironment {
            var values = ProbeEnvironmentValues()
        }

        final class DummyMeasure {
            func load(_ text: NSAttributedString) {}
        }

        @MainActor
        @Observable
        \#(selectedReplyWordsDecl)

        final class FlippedView: NSView {
            override var isFlipped: Bool { true }
        }

        final class ReplyNSTextView: NSTextView {
            private(set) var reply: ReplyText
            let environment = ProbeEnvironment()
            private var spoken: SpokenSentence?
            private var heights: [CGFloat: CGFloat] = [:]
            private var layoutSync = ReplyLayoutSync()
            private var barRects: [NSRect] = []
            private var blocks: [Int: ReplyBlockAttachment] = [:]
            private var blockViews: [Int: NSView] = [:]
            private var checkboxViews: [Int: NSView] = [:]
            private var blockMeasures: [Int: AnyObject] = [:]
            private var blockHeights: [Int: Any] = [:]
            private var headings: [Int: AnyObject] = [:]
            private var isSelecting = false
            private var isReloading = false
            private weak var publishedWords: SelectedReplyWords?

            private let contentStorage = NSTextContentStorage()
            private let textLayout = NSTextLayoutManager()
            private let measure = DummyMeasure()

            init(reply: ReplyText) {
                self.reply = reply
                let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
                container.lineFragmentPadding = 0
                container.widthTracksTextView = false
                container.heightTracksTextView = false
                textLayout.textContainer = container
                contentStorage.addTextLayoutManager(textLayout)
                super.init(frame: .zero, textContainer: container)
                isEditable = false
                isSelectable = true
                isRichText = true
                drawsBackground = false
                textContainerInset = .zero
                isVerticallyResizable = false
                isHorizontallyResizable = false
                load()
            }

            @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

            \#(showAndLoadSlice)

            override var textContainerOrigin: NSPoint { .zero }

            private func layOutAtCurrentWidth(force: Bool = false) {
                let containerWidth = textContainer?.size.width ?? 0
                guard let plan = layoutSync.plan(boundsWidth: bounds.width, containerWidth: containerWidth, force: force) else { return }
                if plan.syncContainerWidth {
                    textContainer?.size = CGSize(width: plan.width, height: CGFloat.greatestFiniteMagnitude)
                }
                if plan.invalidateLayout {
                    textLayout.invalidateLayout(for: textLayout.documentRange)
                }
                textLayout.ensureLayout(for: textLayout.documentRange)
                measureBars()
                placeBlocks()
                needsDisplay = true
            }

            private func measureBars() {}
            private func placeBlocks() {}
            private func watchClicks(_ on: Bool) {}

            func plainText(in range: NSRange) -> String { reply.plainText(in: range) }
            private var selectionText: String {
                let selection = selectedRange()
                return selection.length > 0 ? plainText(in: selection) : ""
            }

            \#(selectionSlice)
        }

        @MainActor
        func pump() {
            for _ in 0..<4 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
            }
        }

        @MainActor
        func run() {
            _ = NSApplication.shared
            // Offscreen window only (never ordered front).
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let root = FlippedView(frame: NSRect(x: 0, y: 0, width: 460, height: 320))
            window.contentView = root

            let scroll = NSScrollView(frame: root.bounds)
            scroll.hasVerticalScroller = true
            let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 460, height: 1400))
            scroll.documentView = document
            root.addSubview(scroll)

            let canvas = FlippedView(frame: root.bounds)
            root.addSubview(canvas)

            let words = SelectedReplyWords()
            words.canvas = canvas

            var quotedLog: [(source: String, passage: String, hadAnchor: Bool)] = []

            // Previously completed reply near top of document.
            let completedView = ReplyNSTextView(reply: ReplyText(text: "Earlier completed reply with important phrase inside."))
            completedView.frame = NSRect(x: 40, y: 40, width: 360, height: 80)
            completedView.environment.values.selectionReply = SelectionReply(words: words) { passage in
                quotedLog.append(("completed", passage, words.commentAnchor != nil))
            }
            document.addSubview(completedView)
            completedView.setFrameSize(completedView.frame.size)

            // Currently streaming reply below it.
            let streamingView = ReplyNSTextView(reply: ReplyText(text: "Alpha beta gamma"))
            streamingView.frame = NSRect(x: 40, y: 150, width: 360, height: 120)
            let currentTurnID = "live-1"
            streamingView.environment.values.selectionReply = SelectionReply(words: words) { passage in
                quotedLog.append((currentTurnID, passage, words.commentAnchor != nil))
            }
            document.addSubview(streamingView)
            streamingView.setFrameSize(streamingView.frame.size)
            root.layoutSubtreeIfNeeded()

            // --- Case 1: Completed reply selected while another turn is streaming ---
            words.streaming = true
            let completedRange = NSRange(location: 29, length: 16) // "important phrase"
            completedView.setSelectedRanges([NSValue(range: completedRange)], affinity: .downstream, stillSelecting: false)
            pump()
            let completedFrame = words.buttonFrame
            print("completed_during_stream_visible", completedFrame != nil && words.canReply)
            if let f = completedFrame {
                print("completed_during_stream_in_bounds", f.minY >= 0 && f.maxY <= root.bounds.maxY && f.width > 0)
            } else {
                print("completed_during_stream_in_bounds", false)
            }
            words.reply()
            print("completed_quote_exact", quotedLog.last?.source == "completed" && quotedLog.last?.passage == "important phrase" && quotedLog.last?.hadAnchor == true)
            print("completed_cleared_after_quote", completedView.selectedRange().length == 0 && words.buttonFrame == nil)

            // --- Case 2: Streaming reply selected, mouse released, output keeps appending ---
            let midRange = NSRange(location: 6, length: 4) // "beta"
            streamingView.setSelectedRanges([NSValue(range: midRange)], affinity: .downstream, stillSelecting: false)
            pump()
            let beforeAppendFrame = words.buttonFrame
            print("streaming_initial_visible", beforeAppendFrame != nil && words.canReply)

            streamingView.show(ReplyText(text: "Alpha beta gamma delta"))
            pump()
            let afterAppend1 = words.buttonFrame
            let range1 = streamingView.selectedRange()
            let text1 = streamingView.plainText(in: range1)

            streamingView.show(ReplyText(text: "Alpha beta gamma delta\n\nSecond paragraph arriving now while button stays up."))
            streamingView.frame.size.height = 180
            streamingView.setFrameSize(streamingView.frame.size)
            pump()
            let afterAppend2 = words.buttonFrame
            let range2 = streamingView.selectedRange()
            let text2 = streamingView.plainText(in: range2)
            print("streaming_survives_appends", range1 == midRange && text1 == "beta" && afterAppend1 != nil && range2 == midRange && text2 == "beta" && afterAppend2 != nil)

            // --- Case 3: Selection reaching current end must NOT absorb appended tokens ---
            let tailViewText = "Exact prefix"
            streamingView.show(ReplyText(text: tailViewText))
            let tailRange = NSRange(location: 0, length: (tailViewText as NSString).length)
            streamingView.setSelectedRanges([NSValue(range: tailRange)], affinity: .downstream, stillSelecting: false)
            pump()
            streamingView.show(ReplyText(text: "Exact prefix plus newly streamed suffix"))
            pump()
            let tailPreserved = streamingView.selectedRange() == tailRange && streamingView.plainText(in: streamingView.selectedRange()) == "Exact prefix"
            let tailButtonVisible = words.buttonFrame != nil
            words.reply()
            print("tail_excludes_appended", tailPreserved && tailButtonVisible && quotedLog.last?.passage == "Exact prefix" && quotedLog.last?.source == "live-1")

            // --- Case 4: Active mouse drag stays hidden even across streaming updates ---
            streamingView.setSelectedRanges([NSValue(range: NSRange(location: 6, length: 6))], affinity: .downstream, stillSelecting: true)
            pump()
            let hiddenWhileDragging = words.buttonFrame == nil && !words.rests
            streamingView.show(ReplyText(text: "Exact prefix plus newly streamed suffix and more"))
            pump()
            let stillHiddenAfterStreamDuringDrag = words.buttonFrame == nil && !words.rests && streamingView.selectedRange() == NSRange(location: 6, length: 6)
            streamingView.setSelectedRanges([NSValue(range: NSRange(location: 6, length: 6))], affinity: .downstream, stillSelecting: false)
            pump()
            let shownOnMouseUp = words.buttonFrame != nil && words.rests
            print("drag_protection", hiddenWhileDragging && stillHiddenAfterStreamDuringDrag && shownOnMouseUp)

            // --- Case 5: Scroll and context menu protections still hide button ---
            words.scrolling = true
            let hiddenScrolling = words.buttonFrame == nil
            words.scrolling = false
            pump()
            let restoredAfterScroll = words.buttonFrame != nil
            words.menuOpened(true)
            let hiddenMenu = words.buttonFrame == nil
            words.menuOpened(false)
            let restoredAfterMenu = words.buttonFrame != nil
            print("scroll_menu_protection", hiddenScrolling && restoredAfterScroll && hiddenMenu && restoredAfterMenu)

            // --- Case 6: Whitespace-only selection stays hidden ---
            streamingView.setSelectedRanges([NSValue(range: NSRange(location: 5, length: 1))], affinity: .downstream, stillSelecting: false)
            pump()
            print("whitespace_hidden", !words.canReply && words.buttonFrame == nil)

            // --- Case 7: Mutated/shifted prefix invalidates selection (never mis-quotes) ---
            streamingView.setSelectedRanges([NSValue(range: NSRange(location: 6, length: 6))], affinity: .downstream, stillSelecting: false)
            pump()
            streamingView.show(ReplyText(text: "DIFFERENT prefix plus newly streamed suffix"))
            pump()
            print("shifted_invalidated", streamingView.selectedRange().length == 0 && !words.canReply && words.buttonFrame == nil)

            // --- Case 8: Selection scrolled out of visible viewport hides button ---
            streamingView.show(ReplyText(text: "Visible then scrolled out"))
            streamingView.setSelectedRanges([NSValue(range: NSRange(location: 0, length: 7))], affinity: .downstream, stillSelecting: false)
            pump()
            let visibleBeforeScroll = words.buttonFrame != nil
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 600))
            scroll.reflectScrolledClipView(scroll.contentView)
            words.relocate()
            pump()
            let hiddenOffscreen = words.buttonFrame == nil
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            words.relocate()
            pump()
            print("offscreen_protection", visibleBeforeScroll && hiddenOffscreen && words.buttonFrame != nil)

            // --- Case 9: Quoting disabled dynamically drops active selection via syncSelectionReply ---
            streamingView.environment.values.selectionReply = nil
            streamingView.syncSelectionReply()
            pump()
            print("disabled_env_drops", !words.canReply && words.buttonFrame == nil)

            // --- Case 10: Settling turn refreshes quote closure without losing selection ---
            var settledID = "live-9"
            streamingView.environment.values.selectionReply = SelectionReply(words: words) { passage in
                quotedLog.append((settledID, passage, words.commentAnchor != nil))
            }
            streamingView.setSelectedRanges([NSValue(range: NSRange(location: 0, length: 7))], affinity: .downstream, stillSelecting: false)
            pump()
            settledID = "tm99"
            streamingView.environment.values.selectionReply = SelectionReply(words: words) { passage in
                quotedLog.append((settledID, passage, words.commentAnchor != nil))
            }
            streamingView.syncSelectionReply()
            words.streaming = false
            pump()
            let settledVisible = words.buttonFrame != nil
            words.reply()
            print("settled_sync_quotes_stable_id", settledVisible && quotedLog.last?.source == "tm99" && quotedLog.last?.passage == "Visible")
        }

        run()
        """#

        let output = try StreamingQuoteProbe.run(program)
        #expect(output.contains("completed_during_stream_visible true"))
        #expect(output.contains("completed_during_stream_in_bounds true"))
        #expect(output.contains("completed_quote_exact true"))
        #expect(output.contains("completed_cleared_after_quote true"))
        #expect(output.contains("streaming_initial_visible true"))
        #expect(output.contains("streaming_survives_appends true"))
        #expect(output.contains("tail_excludes_appended true"))
        #expect(output.contains("drag_protection true"))
        #expect(output.contains("scroll_menu_protection true"))
        #expect(output.contains("whitespace_hidden true"))
        #expect(output.contains("shifted_invalidated true"))
        #expect(output.contains("offscreen_protection true"))
        #expect(output.contains("disabled_env_drops true"))
        #expect(output.contains("settled_sync_quotes_stable_id true"))
    }

    @Test func transcriptJumpToQuoteResolvesSettledLiveRowIDViaDisplayAliasWithoutPagingUnstableID() throws {
        let transcriptSource = try StreamingQuoteProbe.source("App/Views/Chat/TranscriptView.swift")
        let stableDecl = try StreamingQuoteProbe.declaration(
            in: transcriptSource,
            signature: "private static func isStableQuoteRowID(_ rowID: String) -> Bool"
        )
        let jumpPrefix = try StreamingQuoteProbe.slice(
            in: transcriptSource,
            from: "private func jumpToQuote(_ rowID: String) {",
            to: "        cancelRowScroll()"
        )

        let program = #"""
        import Foundation

        struct TranscriptItem { let id: String }

        @MainActor
        final class FakeConversation {
            var rows: [TranscriptItem]
            var aliases: [String: String]
            init(rows: [TranscriptItem], aliases: [String: String]) {
                self.rows = rows
                self.aliases = aliases
            }
            func displayID(for item: TranscriptItem) -> String {
                aliases[item.id] ?? item.id
            }
        }

        @MainActor
        final class ProbeTranscriptView {
            var pageIsVisible = true
            var conversation: FakeConversation
            var landedID: String?
            var reachedPaging = false

            init(conversation: FakeConversation) { self.conversation = conversation }

            private func requestLanding(on item: TranscriptItem) { landedID = item.id }

            \#(stableDecl)

            \#(jumpPrefix)
                reachedPaging = true
            }

            func probe(_ rowID: String) -> (landed: String?, paged: Bool, stable: Bool) {
                landedID = nil
                reachedPaging = false
                jumpToQuote(rowID)
                return (landedID, reachedPaging, Self.isStableQuoteRowID(rowID))
            }
        }

        @MainActor
        func run() {
            // Live row settled to stored row "tm42" whose displayID alias is still "live-abc".
            let settled = ProbeTranscriptView(conversation: FakeConversation(
                rows: [TranscriptItem(id: "tm42")],
                aliases: ["tm42": "live-abc"]
            ))
            let sameSession = settled.probe("live-abc")
            print("settled_live_resolves", sameSession.landed == "tm42" && !sameSession.paged && !sameSession.stable)

            // Cold session (no alias): unstable live ID must NOT trigger earlier-page loads.
            let cold = ProbeTranscriptView(conversation: FakeConversation(
                rows: [TranscriptItem(id: "tm42")],
                aliases: [:]
            ))
            let coldResult = cold.probe("live-abc")
            print("cold_live_no_page", coldResult.landed == nil && !coldResult.paged && !coldResult.stable)

            // Stable stored ID not yet loaded still triggers paging.
            let missingStable = cold.probe("tm10")
            print("missing_stable_pages", missingStable.landed == nil && missingStable.paged && missingStable.stable)
        }

        run()
        """#

        let output = try StreamingQuoteProbe.run(program)
        #expect(output.contains("settled_live_resolves true"))
        #expect(output.contains("cold_live_no_page true"))
        #expect(output.contains("missing_stable_pages true"))
    }
}
#endif
