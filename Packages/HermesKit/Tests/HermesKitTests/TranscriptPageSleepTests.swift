#if os(macOS)
import Foundation
import Testing

/// Exercise the app's actual page host and callbacks without a gateway or a window.
struct TranscriptPageSleepTests {
    private static let chat = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "App/Views/Chat")

    private func run(_ executable: URL, arguments: [String]) throws -> [String] {
        let task = Process(), pipe = Pipe()
        task.executableURL = executable
        task.arguments = arguments
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw NSError(domain: "TranscriptPageSleep", code: Int(task.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: output])
        }
        return output.split(separator: "\n").filter { $0.hasPrefix("probe ") }.map(String.init)
    }

    private func probe(_ program: String) throws -> [String] {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "main.swift")
        try program.write(to: file, atomically: true, encoding: .utf8)
        let binary = directory.appending(path: "probe")
        _ = try run(URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: [
            "swiftc", "-j", "1", "-swift-version", "6", "-default-isolation", "MainActor", file.path, "-o", binary.path
        ])
        return try run(binary, arguments: [])
    }

    // Register the same reads and writes SwiftUI tracks on an @Observable model.
    private static let observed = #"""
    @propertyWrapper final class Observed<Value>: Observable {
        private let registrar = ObservationRegistrar()
        private var value: Value
        init(wrappedValue: Value) { value = wrappedValue }
        var wrappedValue: Value {
            get {
                registrar.access(self, keyPath: \.wrappedValue)
                return value
            }
            set {
                registrar.withMutation(of: self, keyPath: \.wrappedValue) { value = newValue }
            }
        }
    }
    """#

    @Test func residentHostIsolatesHiddenPagesAndKeepsTheSelection() throws {
        let source = try String(contentsOf: Self.chat.appending(path: "ChatScreen.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private func residentContent(")).lowerBound
        let end = try #require(source[start...].range(of: "\n    #endif\n\n    @ViewBuilder")).lowerBound
        let voice = try #require(source.range(of: #".environment(\.listenContext, listenContext)"#)).upperBound
        let voiceEnd = try #require(source[voice...].range(of: "\n            }")).lowerBound
        let lines = try probe(#"""
        import SwiftUI
        \#(Self.observed)

        typealias ConversationModel = Model
        final class Model: Observable {
            let id = UUID(), inspector = 1
            @Observed var version = 0
            var botName: String? { id.uuidString }
            var builds = 0, mounts = 0, painted = -1
            var dark = false
            var paused = false
            weak var scroll: NSScrollView?
        }
        enum Inspector: EnvironmentKey { static let defaultValue = 0 }
        enum Pause: EnvironmentKey { static let defaultValue = false }
        extension EnvironmentValues {
            var inspectorModel: Int {
                get { self[Inspector.self] }
                set { self[Inspector.self] = newValue }
            }
            var pausesDecorativeMotion: Bool {
                get { self[Pause.self] }
                set { self[Pause.self] = newValue }
            }
        }
        typealias BotWorkspace = WindowRouter
        typealias VoiceSetup = WindowRouter
        final class WindowRouter {
            @Observed var isConnected = false
            var roster: WindowRouter? { self }
            var checks: [String: [Bool]] = [:]
            static func of(_ workspace: WindowRouter) -> WindowRouter { workspace }
            func checkIfStale(profile: String?) async { checks[profile!, default: []].append(isConnected) }
            let windowID = UUID(), id = UUID()
            var transcriptWarmStore: WindowRouter { self }
            var pages: WindowRouter { self }
            var models: [Model] = []
            func visible(_ model: Model, workspace: UUID) -> [Model] { models }
            func select(_ model: Model, workspace: UUID, window: UUID) {}
            func discardInvalid() {}
            func clear(workspace: UUID) {}
        }
        struct Page: NSViewRepresentable {
            let model: Model
            let version: Int
            func makeNSView(context: Context) -> NSScrollView {
                let scroll = NSScrollView()
                let text = NSTextView()
                text.string = "a synthetic reply"
                scroll.documentView = text
                model.mounts += 1
                model.scroll = scroll
                return scroll
            }
            func updateNSView(_ view: NSScrollView, context: Context) {
                model.paused = context.environment.pausesDecorativeMotion
                model.painted = version
                model.dark = context.environment.colorScheme == .dark
            }
        }
        typealias ChatScreen = Screen
        struct Screen: View {
            @Bindable var conversation: Model
            let workspace: WindowRouter
            let revision: Int
            var body: some View {
                residentContent(workspace).environment(\.colorScheme, revision >= 15 ? .dark : .light)
            }
            func content(for model: Model, isFrontPage: Bool = true) -> some View {
                model.builds += 1
                let conversation = model
                return Page(model: model, version: model.version)
                    \#(source[voice..<voiceEnd])
            }
            \#(source[start..<end])
        }
        let router = WindowRouter(), a = Model(), b = Model()
        router.models = [a]
        let host = NSHostingView(rootView: Screen(conversation: a, workspace: router, revision: 0))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.layoutSubtreeIfNeeded()
        let original = a.scroll
        let text = original?.documentView as? NSTextView
        let range = NSRange(location: 2, length: 9)
        text?.setSelectedRange(range)
        func show(_ model: Model, _ revision: Int) {
            host.rootView = Screen(conversation: model, workspace: router, revision: revision)
            host.layoutSubtreeIfNeeded()
        }
        router.models = [a, b]
        show(b, 1)
        let before = a.builds
        for i in 2...13 {
            b.version = i
            show(b, i)
        }
        print("probe hidden", a.builds - before, a.paused, b.painted)
        func flush() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            host.layoutSubtreeIfNeeded()
        }
        flush()
        let builds = a.builds
        b.version = 22
        flush()
        print("probe front change", a.builds - builds, b.painted)
        a.version = 29
        flush()
        print("probe own change", a.builds > builds, a.painted)
        show(b, 15)
        flush()
        print("probe environment", a.dark, b.dark)
        for connected in [true, false, true] {
            router.isConnected = connected
            flush()
        }
        print("probe parked voice", router.checks[a.botName!] ?? [], router.checks[b.botName!] ?? [])
        router.models = [b, a]
        show(a, 14)
        print("probe resumed", a.painted, a.paused, a.mounts, original === a.scroll,
              text?.selectedRange() == range, (a.scroll?.documentView as? NSTextView) === text)
        flush()
        print("probe voice", router.checks[a.botName!] ?? [], a.dark)
        for i in 16...21 {
            show(i.isMultiple(of: 2) ? b : a, i)
            flush()
        }
        print("probe unchanged voice", router.checks[a.botName!] ?? [], a.mounts, original === a.scroll)
        show(b, 22)
        router.isConnected = false
        flush()
        router.isConnected = true
        flush()
        let parked = router.checks[a.botName!]?.count
        show(a, 23)
        flush()
        print("probe reconnected", parked ?? 0, router.checks[a.botName!] ?? [])
        """#)
        #expect(lines == ["probe hidden 0 true 13", "probe front change 0 22", "probe own change true 29",
                          "probe environment true true", "probe parked voice [false] [false, true, false, true]",
                          "probe resumed 29 false 1 true true true", "probe voice [false, true] false",
                          "probe unchanged voice [false, true] 1 true", "probe reconnected 2 [false, true, true]"])
    }

    @Test func parkedAndReactivatedCallbacksCannotTakeOver() throws {
        let source = try String(contentsOf: Self.chat.appending(path: "TranscriptView.swift"), encoding: .utf8)
        let renderer = try String(contentsOf: Self.chat.appending(path: "TranscriptCollection.swift"), encoding: .utf8)
        let root = Self.chat.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let quoteJumpStart = try #require(source.range(of: "}, jump: { rowID in\n")).upperBound
        let quoteJumpEnd = try #require(source[quoteJumpStart...].range(of: "\n            }, assistantName:")).lowerBound
        let counter = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesKit/Inbox/UnreadCounter.swift"), encoding: .utf8)
        let collapse = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesKit/Transcript/ComposerCollapse.swift"), encoding: .utf8)
        let folding = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesKit/Voice/CallFolding.swift"), encoding: .utf8)
        let quoted = try String(contentsOf: root.appending(path: "Packages/HermesKit/Sources/HermesKit/Inbox/QuotedReply.swift"), encoding: .utf8)
        let marker = try #require(counter.range(of: "public struct NewMessagesMarker:")).lowerBound
        let unread = try String(contentsOf: root.appending(path: "App/Model/UnreadStore.swift"), encoding: .utf8)
        func declaration(_ start: String, in file: String? = nil, indent: Int = 4) throws -> Substring {
            let text = file ?? source
            let body = text[(try #require(text.range(of: start))).lowerBound...]
            let end = try #require(body.range(of: "\n" + String(repeating: " ", count: indent) + "}")).upperBound
            return body[..<end]
        }

        let lines = try probe(#"""
        import SwiftUI
        \#(renderer)
        \#(Self.observed)

        struct TranscriptDisclosureFollow { func cancel() {} }
        struct TranscriptWarmRestore { var isFollowing = true }
        public enum TranscriptItem {
            case user(String)
            init(id: String) { self = .user(id) }
            var id: String { switch self { case .user(let id): id } }
        }
        final class TalkCenter {
            static let shared = TalkCenter()
            static let call = UUID()
            var lookups = 0
            struct Record { let id: UUID, startedAt: Date, endedAt: Date }
            func records(for session: String?) -> [Record] {
                lookups += 1
                guard session == "fixture" else { return [] }
                return [Record(id: Self.call, startedAt: .distantPast, endedAt: .distantFuture)]
            }
        }
        enum QuotedReply {
            \#(try declaration("public enum Flash: Sendable", in: quoted))
        }
        enum CallFolding {
            \#(try declaration("public struct Span:", in: folding))
            \#(try declaration("public struct Folds:", in: folding))
            static func folds(_ items: [TranscriptItem], spans: [Span]) -> Folds {
                guard let call = spans.first?.id else { return Folds() }
                let keys = items.map(\.id).filter { ["hidden", "last", "tm23"].contains($0) }
                return Folds(rows: Dictionary(uniqueKeysWithValues: keys.map { ($0, call) }),
                             cardAfter: keys.last.map { [$0: call] } ?? [:])
            }
        }
        enum ReadMark { static let slack = 0.0 }
        enum UnreadCounter {
            static func counts(_ row: TranscriptItem) -> Bool { true }
            static func landedTime(of row: TranscriptItem) -> Date? { nil }
            static func startTime(of row: TranscriptItem) -> Date? { nil }
        }
        \#(counter[marker...])
        struct PillRow {
            let key: String, counts: Bool, isRunning: Bool
        }
        extension PillRow {
            init(_ item: TranscriptItem, key: String) {
                self.init(key: key, counts: true, isRunning: false)
            }
        }
        enum Theme { static let spring = Animation.default }
        enum BotRoster { static let isInFront = true }
        enum TranscriptRefusal {
            static var blocked = false
            static func blocks(_ workspace: UUID) -> Bool { blocked }
        }
        enum LoadTrace { static func mark(_ key: String?, _ detail: String) {} }
        struct UnreadStore {
            \#(try declaration("struct Opening: Equatable", in: unread))
        }
        enum OpenChatsAt { case firstUnread, latest }
        struct SearchFocus {
            let key: String
            let id = UUID()
            func match(in rows: [TranscriptItem]) -> TranscriptItem? { rows.first { $0.id == key } }
            func target(in rows: [TranscriptItem]) -> TranscriptItem? { nil }
        }
        enum ComposerCollapse {
            \#(try #require(collapse.split(separator: "\n").first { $0.contains("static let expandThreshold:") }))
            \#(try declaration("public static func isAtEnd(", in: collapse))
        }
        final class Model {
            struct FlashRequest: Equatable {
                var rowID: String
                var count: Int
                var why: QuotedReply.Flash
            }
            var rows = [TranscriptItem(id: "row")]
            var inboxKey: String? = "test", stableKey: String? = "test"
            @Observed var searchFocus: SearchFocus? = nil
            @Observed var flashRequest: FlashRequest? = nil
            var displayIDs: [String: String] = [:]
            enum State { case loaded, loading }
            var loadState = State.loaded
            var hasEarlierMessages = false, loads = 0
            var moves: [String] = [], visible: [String] = []
            var firstLoad: CheckedContinuation<Void, Never>?
            var isLoadingEarlier = false, isFetchingTranscript = false
            var sessionID: String? = "fixture"
            var fetchWaits = 0
            var onWaitForFetch: (() async -> Void)?
            var onLoadEarlier: (() async -> Bool)?
            func waitForCurrentFetch() async {
                fetchWaits += 1
                if let onWaitForFetch { await onWaitForFetch() }
            }
            func loadEarlier() async -> Bool {
                loads += 1
                if let onLoadEarlier { return await onLoadEarlier() }
                if loads == 1 { await withCheckedContinuation { firstLoad = $0 } }
                return true
            }
            var reads = 0, seen = 0, scrolls = 0, drops = 0, openingCalls = 0, sessionQueries = 0
            var lastActive: Date? { nil }
            let id = UUID()
            var completedTurns = 0, liveEditedFiles = 0, refreshes = 0
            var isWorking = false
            var dragCount = 0, dragEnds = 0, trims = 0, follows = 0
            @Observed var usesGateway = false
            var items: [TranscriptItem] { rows }
            var lastLineVersion = 0
            var liveOutline: TranscriptItem?
            var redirectedParts: [TranscriptItem] = []
            var checkpoints: Model { self }
            func refresh() async { refreshes += 1 }
            var botName: String? { nil }
            var roster: Model? { nil }
            func bot(named: String) -> Model? { nil }
            func session(forKey: String) -> Model? { sessionQueries += 1; return self }
            var registered = false, ownsChat = true, isClosed = false
            var pages: Model { self }
            var generation: UInt64? = 1
            var transcriptAccessGeneration = UUID()
            func isActive(generation: UInt64) -> Bool { self.generation == generation }
            func isCurrent(generation: UInt64, for key: String) -> Bool { isActive(generation: generation) && key == inboxKey }
            func activate(_ key: String) -> UInt64 { generation = 1; return 1 }
            func loadedConversation(id: UUID) -> Model? { ownsChat && id == self.id ? self : nil }
            var selectedWords: Model { self }
            var scrolling = false
            var unread: Model { self }
            typealias Opening = UnreadStore.Opening
            var openings: [String: Opening] = [:]
            var seenID: String?, marked = false
            var unreadEvents: [String] = []
            func noteOpening(_ key: String) {
                guard key == inboxKey, marked else { return }
                openings[key] = Opening(since: nil, seenThrough: seenID)
            }
            \#(try declaration("func takeOpening(", in: unread))
            func opening(for key: String) async -> Opening? { openingCalls += 1; return takeOpening(key) }
            func displayID(for row: TranscriptItem) -> String { displayIDs[row.id] ?? row.id }
            func flash(_ rowID: String, why: QuotedReply.Flash = .shown) {
                flashRequest = FlashRequest(rowID: rowID, count: (flashRequest?.count ?? 0) + 1, why: why)
            }
            func markRead(_ key: String) { reads += 1 }
            func seenThrough(_ key: String) -> String? { seenID }
            func setSeenThrough(_ key: String, rowID: String) {
                unreadEvents.append("seen-" + rowID)
                seenID = rowID
                seen += 1
            }
        }
        @propertyWrapper final class Box<Value> {
            var wrappedValue: Value
            init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
        }
        struct Screen: View {
            \#(try declaration("final class EdgeTracker"))
            \#(try declaration("struct ReadTrigger:"))
            \#(try declaration("private struct CheckpointTrigger:"))
            \#(try declaration("private var checkpointTrigger:"))
            \#(try declaration("private func refreshCheckpoints()"))
            static func editsFiles(_ row: TranscriptItem) -> Bool { true }
            \#(try declaration("private func readTrigger("))
            \#(try declaration("private func resumeReading()"))
            \#(try declaration("private func stopPageTasks()"))
            \#(try declaration("private func landOnSearchMatch()"))
            \#(try declaration("private func cancelRowScroll("))
            \#(try declaration("private func rowScrollCheck()"))
            \#(try declaration("private func collapsedCall("))
            \#(try declaration("private func requestLanding("))
            \#(try declaration("private static func isStableQuoteRowID("))
            \#(try declaration("private func jumpToQuote("))
            \#(try declaration("private func landOnQuotedRow("))
            \#(try declaration("private func scrollPhaseChanged("))
            \#(try declaration("private func land(on target:"))
            \#(try declaration("fileprivate func reveal("))
            \#(try declaration("fileprivate func isRowVisible("))
            \#(try declaration("fileprivate func jumpToEnd()"))
            \#(try declaration("fileprivate func sawRows("))
            \#(try declaration("private func storedRevision("))
            \#(try declaration("private func visiblePillRows("))
            \#(try declaration("fileprivate var pillRows:"))
            \#(try declaration("fileprivate func markRead("))
            \#(try declaration("private var voiceOverStillOnLoading:"))
            \#(try declaration("private func openTranscript()"))
            \#(try declaration("private func finishOpening()"))
            \#(try declaration("private var pageIsVisible:"))
            \#(try declaration("private func pageCheck()"))
            let edge = EdgeTracker(), conversation = Model()
            var workspace: Model { conversation }
            var warmStore: Model? { conversation.registered ? conversation : nil }
            var warmKey: String? { conversation.inboxKey }
            var onTopScrolledChange: ((Bool) -> Void)? { nil }
            let collapsedUnreadCount = Box(wrappedValue: 0)
            var below: [String] = []
            var scenePhase: ScenePhase { .active }
            var rowCount: Int { conversation.rows.count }
            var revision = 0
            func rememberPlace() {}
            var body: some View {
                Text(String(revision))
                    \#(try declaration(".onChange(of: isFrontPage)", indent: 8))
                    \#(try declaration(".onChange(of: isFrontPage ?", indent: 8))
                    \#(try declaration(".task(id: checkpointTrigger)", indent: 8))
                    \#(try declaration(".task(id: readTrigger(", indent: 12))
                    \#(try declaration(".task(id: isFrontPage)", indent: 8))
                    \#(try declaration(".onChange(of: conversation.flashRequest)", indent: 12))
            }
            var isReadingWindow: Bool { isFrontPage }
            \#(try declaration("private var isCurrentWarmSession:"))
            \#(try declaration("private var isActiveWarmSession:"))
            var isFrontPage = true, isOpen = true, reduceMotion = false
            @Box var holdsTurn = false
            let collapseContext = (userExpanded: false, keyboardUp: false, isInteracting: false, isPhoneCompact: false)
            var onReachedBottom: (() -> Void)?
            @Box var isPrepending = false
            @Box var isFillDue = false
            let runway = 0
            @Box var firstShownKey: String? = nil
            @Box var lastShownKey: String? = nil
            @Box var openCalls: Set<UUID> = []
            @Box var divider: NewMessagesMarker? = nil
            var openChatsAt = OpenChatsAt.firstUnread
            static let pageSize = 20, keptBeyond = 5
            func firstShownIndex(in rows: [TranscriptItem]) -> Int { 0 }
            func abandonGlide() { isGliding = false }
            func beginCollapseDrag() { conversation.dragCount += 1 }
            func endCollapseDrag() { conversation.dragEnds += 1 }
            func scheduleTrim() { conversation.trims += 1 }
            @Box var isFollowing = true
            @Box var settled = true
            @Box var pageDue = false
            @Box var flashOn = false
            @Box var isScrolledByHand = false
            @Box var isGliding = false
            @Box var keepsTop = false
            @Box var keepsTopReset: Task<Void, Never>? = nil
            @Box var flashKey: String? = nil
            final class Cue { var retry: Task<Void, Never>? }
            @Box var voiceOverLanding: Cue? = nil
            // Only the text anchor is synthetic. Retain the app's card identity and capture rules.
            final class ScrollHold {
                let selection = TranscriptSelection()
                weak var view: NSScrollView?
                var textKey: String?
                var trackingTop: CGFloat? = 0
                struct Reading {
                    let key: String
                    init(_ key: String) { self.key = key }
                    init?(hold: ScrollHold, current: () -> Bool) {
                        guard current(), let key = hold.textKey else { return nil }
                        self.key = key
                    }
                }
                var reading: Reading? = Reading("original")
                \#(try declaration("fileprivate final class ReadingRow", indent: 4))
            }
            let hold = ScrollHold()
            @Box private var readingRow: ScrollHold.ReadingRow? = nil
            \#(try declaration("private func updateReadingRow("))
            @Box var heldKey: String? = nil
            @Box var isAppending = false
            let voiceOver = false
            \#(try declaration("private var canHoldReading"))
            \#(try declaration("private var ownsReadingPosition"))
            \#(try declaration("private func captureReadingPosition()"))
            struct Below {
                let model: Model
                func update(rows: [PillRow], visible: [String]) { model.visible = visible }
                func follow() { model.follows += 1 }
                func open(at key: String, rows: [PillRow]) { model.unreadEvents.append("open-" + key) }
            }
            func updateBelow(_ update: (Below) -> Void) { update(Below(model: conversation)) }
            func bringIntoWindow(_ index: Int, of rows: [TranscriptItem]) {}
            func scrollToRow(_ key: String, anchor: UnitPoint, animated: Bool = false) {
                conversation.scrolls += 1
                conversation.moves.append(key)
            }
            func scrollToLatest() { scrollToRow("end", anchor: .bottom) }
            func showEndPage() { scrollToLatest() }
            \#(try declaration("fileprivate func followIfAtEnd()"))
            func dropAbove() { conversation.drops += 1 }
            func dropBelow() { conversation.drops += 1 }
            func saveWarmSnapshot() {}
            \#(try declaration("fileprivate func openAtNew("))
            func scrollToPoint(_ top: CGFloat) { conversation.moves.append("point-" + String(Int(top))) }
            func openWhereLeft() async -> Bool { false }
            static func openingDetail(_ opening: UnreadStore.Opening?) -> String { "" }
            func start() async { await openTranscript() }
            func hide() { stopPageTasks() }
            func resetLanding() { cancelRowScroll() }
            func show() { edge.warmGeneration += 1; edge.isDisappeared = false }
            var wantsFocus: Bool { voiceOverStillOnLoading }
            func tapQuote(_ rowID: String) {
                \#(source[quoteJumpStart..<quoteJumpEnd])
            }
            func runQuoteJumps() async {
                func make(_ ids: [String], hasEarlier: Bool = true) -> Screen {
                    let s = Screen()
                    s.conversation.rows = ids.map(TranscriptItem.init(id:))
                    s.conversation.hasEarlierMessages = hasEarlier
                    s.edge.opened = true
                    s.pageDue = true
                    return s
                }
                func waitForMove(_ s: Screen, count: Int = 1) async {
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.moves.count < count, .now < deadline {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                // Already-loaded control (m501 and positional i0).
                do {
                    let s = make(["m500", "m501"])
                    s.tapQuote("m501")
                    await waitForMove(s)
                    print("probe quote loaded", s.conversation.loads, s.conversation.moves, s.isFollowing)
                    s.cancelRowScroll()
                }
                do {
                    let s = make(["i0", "i1"])
                    s.tapQuote("i0")
                    await waitForMove(s)
                    print("probe quote loaded-pos", s.conversation.loads, s.conversation.moves, s.isFollowing)
                    s.cancelRowScroll()
                }
                // Cross-page success (m23 on earlier page 1).
                do {
                    let s = make(["m500", "m501"])
                    s.conversation.onLoadEarlier = {
                        s.conversation.rows.insert(contentsOf: ["m23", "m24"].map(TranscriptItem.init(id:)), at: 0)
                        s.conversation.hasEarlierMessages = false
                        return true
                    }
                    s.tapQuote("m23")
                    await waitForMove(s)
                    print("probe quote earlier", s.conversation.loads, s.conversation.moves, s.isFollowing)
                    s.cancelRowScroll()
                }
                // Multi-page cross-page success into a folded call (tm23 on page 3).
                do {
                    let s = make(["m500", "m501"])
                    let unrelated = UUID()
                    s.openCalls.insert(unrelated)
                    let pages = [["m400"], ["m300"], ["tm23", "m24"]]
                    s.conversation.onLoadEarlier = {
                        let page = pages[s.conversation.loads - 1]
                        s.conversation.rows.insert(contentsOf: page.map(TranscriptItem.init(id:)), at: 0)
                        return true
                    }
                    s.tapQuote("tm23")
                    await waitForMove(s)
                    print("probe quote folded", s.conversation.loads, s.conversation.moves,
                          s.openCalls.contains(TalkCenter.call), s.openCalls.contains(unrelated))
                    s.cancelRowScroll()
                }
                // Coexist with active transcript fetch (cached rows had hasEarlierMessages == false).
                do {
                    let s = make(["m500"], hasEarlier: false)
                    s.conversation.isFetchingTranscript = true
                    s.conversation.onWaitForFetch = {
                        try? await Task.sleep(for: .milliseconds(20))
                        s.conversation.isFetchingTranscript = false
                        s.conversation.hasEarlierMessages = true
                    }
                    s.conversation.onLoadEarlier = {
                        s.conversation.rows.insert(TranscriptItem(id: "m300"), at: 0)
                        return true
                    }
                    s.tapQuote("m300")
                    await waitForMove(s)
                    print("probe quote fetch", s.conversation.fetchWaits, s.conversation.moves, s.conversation.loads)
                    s.cancelRowScroll()
                }
                // Coexist with already-running loadEarlier() that brings in the target and reaches start.
                do {
                    let s = make(["m500"], hasEarlier: true)
                    s.conversation.isLoadingEarlier = true
                    let inflight = Task {
                        try? await Task.sleep(for: .milliseconds(30))
                        s.conversation.rows.insert(TranscriptItem(id: "m25"), at: 0)
                        s.conversation.hasEarlierMessages = false
                        s.conversation.isLoadingEarlier = false
                    }
                    s.tapQuote("m25")
                    await waitForMove(s)
                    await inflight.value
                    print("probe quote loading", s.conversation.loads, s.conversation.moves)
                    s.cancelRowScroll()
                }
                // Bounded 5-page stop; must not match similar IDs (m230, m23-p) or text.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        let n = s.conversation.loads
                        let id = n == 1 ? "m230" : (n == 2 ? "m23-p" : "m\(400 - n)")
                        s.conversation.rows.insert(TranscriptItem(id: id), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    await s.edge.rowScroll?.value
                    print("probe quote cap", s.conversation.loads, s.conversation.moves, s.flashKey == nil, s.isFollowing)
                }
                // Deleted/missing quote stops when history ends.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        s.conversation.rows.insert(TranscriptItem(id: "m200"), at: 0)
                        s.conversation.hasEarlierMessages = false
                        return true
                    }
                    s.tapQuote("m23")
                    await s.edge.rowScroll?.value
                    print("probe quote exhausted", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
                // Unloaded non-stable IDs never page history.
                do {
                    let s = make(["m500"])
                    for id in ["i23", "ti23", "local-abc", "m0", "m-1", "m023", ""] {
                        s.tapQuote(id)
                        await s.edge.rowScroll?.value
                    }
                    print("probe quote unstable", s.conversation.loads, s.conversation.moves)
                }
                // Hidden page ignores quote clicks.
                do {
                    let s = make(["m500"])
                    s.hide()
                    s.tapQuote("m23")
                    await s.edge.rowScroll?.value
                    print("probe quote hidden", s.conversation.loads, s.conversation.moves)
                }
                // Parked / switched page mid-load cannot late-land even after reactivating.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        await withCheckedContinuation { s.conversation.firstLoad = $0 }
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.firstLoad == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    let pending = s.edge.rowScroll
                    s.hide()
                    s.show()
                    s.conversation.firstLoad?.resume()
                    s.conversation.firstLoad = nil
                    await pending?.value
                    print("probe quote park", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
                // User drag mid-load cancels quote jump even if loadEarlier finishes late.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        await withCheckedContinuation { s.conversation.firstLoad = $0 }
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.firstLoad == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    let pending = s.edge.rowScroll
                    s.scrollPhaseChanged(to: .interacting)
                    s.scrollPhaseChanged(to: .idle)
                    s.conversation.firstLoad?.resume()
                    s.conversation.firstLoad = nil
                    await pending?.value
                    print("probe quote drag", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
                // A newer jump supersedes an in-flight cross-page quote jump.
                do {
                    let s = make(["m500", "m501"])
                    s.conversation.onLoadEarlier = {
                        await withCheckedContinuation { s.conversation.firstLoad = $0 }
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.firstLoad == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    let oldPending = s.edge.rowScroll
                    s.tapQuote("m501")
                    await waitForMove(s)
                    s.conversation.firstLoad?.resume()
                    s.conversation.firstLoad = nil
                    await oldPending?.value
                    try? await Task.sleep(for: .milliseconds(200))
                    print("probe quote supersede", s.conversation.loads, s.conversation.moves)
                    s.cancelRowScroll()
                }
                // Target deleted during land settle must not scroll or flash.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.isFollowing, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    s.conversation.rows.removeAll { $0.id == "m23" }
                    await s.edge.rowScroll?.value
                    print("probe quote deleted", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
                // Session switch mid-load must not cross sessions.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        await withCheckedContinuation { s.conversation.firstLoad = $0 }
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.firstLoad == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    let pending = s.edge.rowScroll
                    s.conversation.sessionID = "other-session"
                    s.conversation.firstLoad?.resume()
                    s.conversation.firstLoad = nil
                    await pending?.value
                    print("probe quote session", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
                // Chat key switch mid-load must not cross chats.
                do {
                    let s = make(["m500"])
                    s.conversation.onLoadEarlier = {
                        await withCheckedContinuation { s.conversation.firstLoad = $0 }
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.firstLoad == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    let pending = s.edge.rowScroll
                    s.conversation.inboxKey = "other-chat"
                    s.conversation.firstLoad?.resume()
                    s.conversation.firstLoad = nil
                    await pending?.value
                    print("probe quote chat", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
                // Revoked access mid-load must not land.
                do {
                    let s = make(["m500"])
                    s.conversation.registered = true
                    s.edge.warmGeneration = s.conversation.activate("test")
                    s.conversation.onLoadEarlier = {
                        await withCheckedContinuation { s.conversation.firstLoad = $0 }
                        s.conversation.rows.insert(TranscriptItem(id: "m23"), at: 0)
                        return true
                    }
                    s.tapQuote("m23")
                    let deadline = ContinuousClock.now + .seconds(1)
                    while s.conversation.firstLoad == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                    let pending = s.edge.rowScroll
                    s.conversation.transcriptAccessGeneration = UUID()
                    s.conversation.firstLoad?.resume()
                    s.conversation.firstLoad = nil
                    await pending?.value
                    print("probe quote revoked", s.conversation.loads, s.conversation.moves, s.flashKey == nil)
                }
            }
            func runFoldedLanding(_ id: String, search: Bool) async {
                let unrelated = UUID()
                openCalls.insert(unrelated)
                conversation.rows = ["hidden", "last", "outside"].map { TranscriptItem(id: $0) }
                isFollowing = false
                edge.warmRestored = TranscriptWarmRestore(isFollowing: false)
                await openTranscript()
                if search {
                    conversation.searchFocus = SearchFocus(key: id)
                    edge.rowScroll = Task { await landOnSearchMatch() }
                } else {
                    requestLanding(on: conversation.rows.first { $0.id == id }!)
                }
                let deadline = ContinuousClock.now + .seconds(3)
                while conversation.moves.isEmpty, .now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
                print("probe folded", id, conversation.moves, openCalls.contains(TalkCenter.call), openCalls.contains(unrelated))
                cancelRowScroll()
            }
            func runRestoredSearch() async {
                // The reader left before the 450 ms fill delay expired. The restored
                // window is already visible and could fit more rows, but it won't fill.
                isFollowing = false
                isFillDue = true
                edge.warmRestored = TranscriptWarmRestore(isFollowing: false)
                await openTranscript()
                conversation.searchFocus = SearchFocus(key: "row")
                let search = Task { await landOnSearchMatch() }
                let limit = ContinuousClock.now + .seconds(1)
                while conversation.moves.isEmpty, .now < limit { try? await Task.sleep(for: .milliseconds(10)) }
                search.cancel()
                await search.value
                print("probe restored search", conversation.moves, isFollowing)
            }
            func runInterruptedFill() async {
                edge.warmRestored = TranscriptWarmRestore(isFollowing: true)
                isFillDue = true
                let opening = Task { await openTranscript() }
                let began = ContinuousClock.now + .seconds(1)
                while !edge.opened, .now < began { try? await Task.sleep(for: .milliseconds(5)) }
                precondition(edge.opened && !pageDue)
                isFollowing = false
                await opening.value
                jumpToEnd()
                conversation.searchFocus = SearchFocus(key: "row")
                let search = Task { await landOnSearchMatch() }
                let limit = ContinuousClock.now + .seconds(1)
                while !conversation.moves.contains("row"), .now < limit { try? await Task.sleep(for: .milliseconds(10)) }
                search.cancel()
                await search.value
                print("probe interrupted fill", conversation.moves, pageDue)
            }
            func runSignIn() async {
                conversation.rows = [TranscriptItem(id: "X"), TranscriptItem(id: "Y")]
                conversation.registered = true
                edge.opened = true
                edge.warmGeneration = conversation.activate("test")
                reveal("X")
                conversation.generation = nil
                // Even if access has returned by the time this old click wakes, it expired.
                await edge.rowScroll?.value
                TranscriptRefusal.blocked = true
                reveal("X")
                await edge.rowScroll?.value
                TranscriptRefusal.blocked = false
                // Same mounted page, with no activate call after access returns.
                reveal("Y")
                await edge.rowScroll?.value
                conversation.ownsChat = false
                reveal("X")
                await edge.rowScroll?.value
                print("probe sign-in", conversation.moves, conversation.drops, isCurrentWarmSession, isFollowing)
            }
            func runAccessChanges() async {
                conversation.registered = true
                edge.warmGeneration = conversation.activate("test")
                conversation.generation = nil
                // Another window updates the credentials twice without replacing this model.
                reveal("row")
                conversation.transcriptAccessGeneration = UUID()
                await edge.rowScroll?.value
                print("probe access before move", conversation.moves, conversation.drops)
                conversation.moves = []
                reveal("row")
                let limit = ContinuousClock.now + .seconds(1)
                while conversation.moves.isEmpty, .now < limit { try? await Task.sleep(for: .milliseconds(5)) }
                conversation.transcriptAccessGeneration = UUID()
                await edge.rowScroll?.value
                print("probe access after move", conversation.moves, conversation.drops)
                conversation.moves = []
                reveal("row")
                conversation.generation = 2
                edge.warmGeneration = 2
                await edge.rowScroll?.value
                print("probe remounted", conversation.moves, conversation.drops)
            }
            \#(try declaration("private func renderedDividerID("))
            func runCallDivider(expanded: Bool, seen: String) async {
                conversation.rows = ["A", "B", "C", "D"].map(TranscriptItem.init(id:))
                conversation.marked = true
                edge.opened = true
                edge.container = 400
                pageDue = true
                isFollowing = false
                conversation.seenID = seen
                conversation.noteOpening("test")
                edge.visibleKeys = ["D"]
                let call = UUID()
                let folds = CallFolding.Folds(rows: ["B": call, "C": call], cardAfter: ["C": call])
                if expanded { openCalls.insert(call) }
                resumeReading()
                let limit = ContinuousClock.now + .seconds(1)
                while edge.unreadLayout == nil, .now < limit { try? await Task.sleep(for: .milliseconds(5)) }
                precondition(edge.placingUnread && edge.unreadLayout != nil)
                sawRows(["D"])
                let before = conversation.seenID ?? "-"
                let rows = conversation.rows.map { (item: $0, key: conversation.displayID(for: $0)) }
                \#(try #require(source.split(separator: "\n").first { $0.contains("let dividerKey = ") }))
                // Only rows present in the native list have a frame. C hosts the folded call.
                let frames: [String: CGFloat] = expanded ? ["B": 450, "C": 800] : ["C": 600]
                let placement = edge.rowScroll
                if let key = dividerKey, let top = frames[key] { edge.dividerTop = top }
                let deadline = ContinuousClock.now + .seconds(1)
                while edge.placingUnread, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                let stuck = edge.placingUnread || edge.unreadLayout != nil
                if stuck { cancelRowScroll() }
                await placement?.value
                let after = conversation.seenID ?? "-"
                sawRows([expanded ? "B" : "C"])
                print("probe call", expanded, divider?.rowID ?? "-", dividerKey ?? "-", before, conversation.moves,
                      after, conversation.seenID ?? "-", stuck)
            }
            func runPagedCall(_ stage: String) async {
                let span = ["B"] + (1...Self.pageSize).map { "call-\($0)" }
                let card = span.last!
                let later = stage == "fits" ? [] : (1...35).map { "later-\($0)" }
                let ids = ["A"] + span + later
                conversation.rows = ids.map(TranscriptItem.init(id:))
                conversation.marked = true
                conversation.seenID = "A"
                conversation.noteOpening("test")
                let call = UUID()
                let folds = CallFolding.Folds(rows: Dictionary(uniqueKeysWithValues: span.map { ($0, call) }),
                                              cardAfter: [card: call])
                let scroll = TranscriptCollectionScroll(frame: .zero)
                defer { withExtendedLifetime(scroll) {} }
                edge.collection = scroll
                edge.opened = true
                edge.container = 400
                pageDue = true
                isFollowing = false
                resumeReading()
                let deadline = ContinuousClock.now + .seconds(1)
                while edge.unreadLayout == nil, .now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
                precondition(edge.unreadLayout != nil && renderedDividerID(in: folds) == card)
                precondition(lastShownKey == (later.isEmpty ? nil : card))
                // A single visible card and a short tail. In the second case the new model
                // has reached the end but AppKit hasn't delivered its new frames yet.
                edge.collectionFrames = [card: CGRect(x: 0, y: 600, width: 320, height: 200)]
                edge.tailEnd = 860
                edge.effectiveDistance = 0
                isAppending = stage == "prewarm"
                if stage != "prewarm" { lastShownKey = nil }
                edge.dividerTop = 600
                await edge.rowScroll?.value
                precondition(!edge.placingUnread && edge.unreadLayout == nil && openCalls.isEmpty)
                sawRows([card])
                // The delayed page finally arrives. A following reader would now be at its end.
                if let last = later.last {
                    isAppending = false
                    lastShownKey = nil
                    edge.collectionFrames[last] = CGRect(x: 0, y: 6000, width: 320, height: 200)
                    edge.tailEnd = 6200
                    edge.effectiveDistance = 5300
                }
                if isFollowing { markRead() }
                print("probe paged", stage, conversation.moves, isFollowing, conversation.seenID ?? "-", conversation.reads)
            }
            func runLateDivider() async {
                conversation.rows = ["A", "B", "C"].map(TranscriptItem.init(id:))
                conversation.marked = true
                edge.opened = true
                edge.container = 400
                pageDue = true
                isFollowing = false
                for action in ["place", "drag", "leave"] {
                    edge.dividerTop = nil
                    edge.visibleKeys = ["C"]
                    conversation.seenID = "A"
                    conversation.moves = []
                    conversation.noteOpening("test")
                    conversation.unreadEvents = []
                    resumeReading()
                    let limit = ContinuousClock.now + .seconds(1)
                    while conversation.unreadEvents.isEmpty, .now < limit { try? await Task.sleep(for: .milliseconds(5)) }
                    precondition(conversation.unreadEvents.first == "open-B")
                    try? await Task.sleep(for: .milliseconds(action == "place" ? 700 : 60))
                    let before = conversation.seenID ?? "-"
                    let pending = edge.rowScroll
                    if action == "drag" { scrollPhaseChanged(to: .interacting); scrollPhaseChanged(to: .idle) }
                    if action == "leave" { hide() }
                    if action != "place" {
                        // Cancellation must release the wait even if layout never arrives.
                        precondition(pending?.isCancelled == true && edge.unreadLayout == nil)
                        await pending?.value
                        precondition(!edge.placingUnread && conversation.seenID == "A")
                    }
                    edge.dividerTop = 600
                    // Finish this visit before reusing its callbacks and event log.
                    await pending?.value
                    let after = conversation.seenID ?? "-"
                    sawRows(["B"])
                    print("probe late", action, before, conversation.moves, after, conversation.seenID ?? "-", edge.placingUnread)
                }
            }
            func runIntents() async {
                let x = TranscriptItem(id: "X"), y = TranscriptItem(id: "Y")
                conversation.rows = [x, y]
                let stillHere = pageCheck()
                func wait(until done: () -> Bool) async {
                    let limit = ContinuousClock.now + .seconds(3)
                    while !done(), .now < limit { try? await Task.sleep(for: .milliseconds(10)) }
                }
                requestLanding(on: x)
                for _ in 0..<100 where isFollowing { await Task.yield() }
                precondition(!isFollowing)
                reveal(y.id)
                await wait { conversation.drops >= 2 }
                print("probe X-Y", conversation.moves, flashKey == nil, conversation.drops)
                conversation.moves = []
                reveal(y.id)
                requestLanding(on: x)
                await wait { conversation.moves.contains("X") }
                try? await Task.sleep(for: .milliseconds(400))
                print("probe Y-X", conversation.moves, flashKey ?? "-", conversation.drops)
                conversation.moves = []
                requestLanding(on: x)
                await Task.yield()
                scrollPhaseChanged(to: .interacting)
                scrollPhaseChanged(to: .idle)
                try? await Task.sleep(for: .milliseconds(200))
                print("probe hand", conversation.moves, flashKey == nil)
                conversation.moves = []
                requestLanding(on: x)
                requestLanding(on: x)
                scrollPhaseChanged(to: .animating)
                await wait { !conversation.moves.isEmpty }
                print("probe X-X", conversation.moves)
                conversation.moves = []
                reveal(x.id)
                reveal(y.id)
                scrollPhaseChanged(to: .decelerating)
                scrollPhaseChanged(to: .idle)
                try? await Task.sleep(for: .milliseconds(100))
                print("probe hand-reveal", conversation.moves)
                conversation.moves = []
                requestLanding(on: x)
                await Task.yield()
                reveal("missing")
                try? await Task.sleep(for: .milliseconds(240))
                precondition(conversation.follows == 1 && conversation.dragCount == 1 && conversation.dragEnds == 2)
                print("probe end", conversation.moves, isFollowing)
                conversation.moves = []
                requestLanding(on: y, scrolls: false)
                await wait { flashKey == "Y" }
                print("probe flash", conversation.moves, flashOn, stillHere())
                hide()
                show()
                edge.voiceOverOnLoading = true
                print("probe callback", stillHere(), voiceOverStillOnLoading)
                hide()
            }
            func run() async {
                let cue = Cue()
                cue.retry = Task { try? await Task.sleep(for: .milliseconds(500)) }
                voiceOverLanding = cue
                edge.voiceOverOnLoading = true
                edge.visibleKeys = ["original"]
                let pending = Task { await land(on: conversation.rows[0]) }
                for _ in 0..<100 where isFollowing { await Task.yield() }
                precondition(!isFollowing)
                reveal("row")
                readingRow = ScrollHold.ReadingRow(key: "original", generation: edge.warmGeneration, hold: hold)
                precondition(hold.reading != nil && readingRow != nil && hold.trackingTop != nil)
                hide()
                precondition(hold.reading == nil && readingRow == nil && hold.trackingTop == nil)
                // A callback can hold the old front-page value even after the host has parked it.
                sawRows(["row"])
                markRead()
                print("probe parked", conversation.reads, conversation.seen, edge.visibleKeys.first!, wantsFocus)
                print("probe focus", cue.retry?.isCancelled == true, voiceOverLanding == nil)
                conversation.rows.append(TranscriptItem(id: "new"))
                show()
                await pending.value
                try? await Task.sleep(for: .milliseconds(500))
                print("probe stale", conversation.scrolls, conversation.drops, flashKey == nil)
                sawRows(["new"])
                markRead()
                await land(on: conversation.rows[1])
                print("probe active", conversation.reads, conversation.seen, edge.visibleKeys.first!,
                      conversation.scrolls, conversation.drops, flashKey == nil)
            }
        }
        func exerciseHost() {
            var page = Screen()
            page.edge.distance = 0
            let host = NSHostingView(rootView: page)
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
            host.layoutSubtreeIfNeeded()
            func wait(until done: () -> Bool) {
                let limit = Date().addingTimeInterval(4)
                while !done(), Date() < limit {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                }
            }
            wait { page.edge.opened }
            // Switch in the delay between showing the chat and completing its first page.
            let before = page.conversation.sessionQueries
            page.isFrontPage = false
            for i in 1...10 {
                if (2...4).contains(i) { page.conversation.usesGateway.toggle() }
                page.revision = i
                host.rootView = page
                host.layoutSubtreeIfNeeded()
            }
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            print("probe asleep", page.conversation.sessionQueries - before, page.conversation.reads, page.pageDue, page.conversation.refreshes)
            page.isFrontPage = true
            host.rootView = page
            host.layoutSubtreeIfNeeded()
            wait { page.conversation.reads > 0 && page.pageDue }
            print("probe awake", page.conversation.openingCalls, page.conversation.reads, page.pageDue,
                  page.conversation.scrolls, page.conversation.refreshes)
            for active in [false, true] {
                page.isFrontPage = active
                host.rootView = page
                host.layoutSubtreeIfNeeded()
            }
            print("probe unchanged", page.conversation.openingCalls, page.conversation.refreshes)
        }
        func exerciseUnread() {
            var page = Screen()
            let model = page.conversation
            model.rows = ["A", "B", "C"].map(TranscriptItem.init(id:))
            page.edge.opened = true
            page.pageDue = true
            page.isFollowing = false
            page.edge.container = 400
            page.lastShownKey = "A"
            page.edge.dividerTop = 200
            let host = NSHostingView(rootView: page)
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
            host.layoutSubtreeIfNeeded()
            func show(_ active: Bool) {
                page.isFrontPage = active
                host.rootView = page
                host.layoutSubtreeIfNeeded()
            }
            show(false)
            // Same rows and mount. Selection captured A before the old viewport reports C.
            model.seenID = "A"
            model.marked = true
            model.noteOpening("test")
            page.edge.visibleKeys = ["C"]
            show(true)
            let limit = Date().addingTimeInterval(0.6)
            while model.moves.isEmpty, Date() < limit {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                if page.divider?.rowID == "B", page.lastShownKey == nil { page.edge.dividerTop = 600 }
            }
            print("probe marked", model.unreadEvents.first ?? "-", page.divider?.rowID ?? "-",
                  model.moves, model.openings.isEmpty, page.isFollowing)
            model.marked = false
            show(false)
            show(true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            print("probe once unread", model.moves, model.reads)
            show(false)
            // A second window already consumed the note, but the reminder still exists.
            model.seenID = "A"
            model.marked = true
            page.openChatsAt = .latest
            model.moves = []
            show(true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            print("probe marked latest", model.moves, page.isFollowing)
            show(false)
            model.registered = true
            page.openChatsAt = .firstUnread
            model.seenID = "A"
            model.noteOpening("test")
            model.moves = []
            page.edge.dividerTop = nil
            show(true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            model.generation = nil
            page.edge.dividerTop = 600
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            model.seenID = "A"
            page.sawRows(["B"])
            print("probe revoked unread", model.moves, model.seenID ?? "-")
        }
        func exerciseSearch() {
            var page = Screen()
            let model = page.conversation
            model.rows = [TranscriptItem(id: "X"), TranscriptItem(id: "Y")]
            page.edge.opened = true
            page.pageDue = true
            let host = NSHostingView(rootView: page)
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
            func flush(_ delay: TimeInterval = 0.04) {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(delay))
                host.layoutSubtreeIfNeeded()
            }
            func wait(until done: () -> Bool) {
                let limit = Date().addingTimeInterval(2)
                while !done(), Date() < limit { flush(0.01) }
            }
            func show(_ active: Bool) {
                page.isFrontPage = active
                host.rootView = page
                flush()
            }
            flush()
            show(false)
            model.usesGateway = true
            model.searchFocus = SearchFocus(key: "X")
            flush()
            model.searchFocus = SearchFocus(key: "Y")
            flush(0.22)
            print("probe hidden search", model.moves, model.refreshes)
            show(true)
            wait { !model.moves.isEmpty }
            print("probe latest", model.moves, model.refreshes)
            for _ in 0..<3 { show(false); show(true) }
            flush(0.25)
            print("probe once", model.moves, model.refreshes, model.searchFocus == nil)
            model.moves = []
            model.searchFocus = SearchFocus(key: "X")
            flush(0.03)
            page.reveal("Y")
            flush(0.55)
            print("probe search-Y", model.moves, page.flashKey == nil)
            model.moves = []
            model.hasEarlierMessages = true
            model.searchFocus = SearchFocus(key: "older")
            wait { model.firstLoad != nil }
            show(false)
            // Deliver the in-flight result only after parking, even if cancellation was ignored.
            model.firstLoad?.resume()
            model.firstLoad = nil
            flush()
            print("probe hidden loads", model.loads)
            model.searchFocus = SearchFocus(key: "X")
            flush()
            show(true)
            wait { !model.moves.isEmpty }
            print("probe replacement", model.moves)
            show(false)
            model.moves = []
            model.searchFocus = SearchFocus(key: "Y")
            flush()
            show(true)
            show(false)
            show(true)
            wait { !model.moves.isEmpty }
            print("probe interrupted", model.moves, model.refreshes)
            show(false)
            model.moves = []
            model.searchFocus = SearchFocus(key: "X")
            flush()
            model.searchFocus = nil
            flush()
            show(true)
            flush(0.25)
            print("probe withdrawn", model.moves, model.loads)
        }
        func exerciseCardFlash() {
            let page = Screen()
            let model = page.conversation
            let unrelated = UUID()
            model.rows = ["hidden", "last", "outside"].map(TranscriptItem.init(id:))
            model.displayIDs = ["last": "alias-last"]
            page.edge.opened = true
            page.pageDue = true
            page.isFollowing = false
            let host = NSHostingView(rootView: page)
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
            func flush(_ delay: TimeInterval = 0.04) {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(delay))
                host.layoutSubtreeIfNeeded()
            }
            func wait(until done: () -> Bool) {
                let limit = Date().addingTimeInterval(2)
                while !done(), Date() < limit { flush(0.01) }
            }
            flush()
            let lookupsBeforeScroll = TalkCenter.shared.lookups
            page.sawRows(["alias-last"])
            let scrollLookups = TalkCenter.shared.lookups - lookupsBeforeScroll
            func run(_ label: String, rowID: String, why: QuotedReply.Flash, visibleKeys: [String], expanded: Bool) {
                page.resetLanding()
                model.moves = []
                page.openCalls = expanded ? [unrelated, TalkCenter.call] : [unrelated]
                page.edge.visibleKeys = visibleKeys
                let visible = page.isRowVisible(rowID)
                let expectedKey = model.displayID(for: model.rows.first { $0.id == rowID }!)
                model.flash(rowID, why: why)
                wait { page.flashKey == expectedKey }
                print("probe card-flash", label, visible, model.moves,
                      page.openCalls.contains(TalkCenter.call), page.openCalls.contains(unrelated),
                      page.flashKey ?? "-")
                page.resetLanding()
            }
            print("probe card-scroll-lookups", scrollLookups)
            run("card-shown", rowID: "last", why: .shown, visibleKeys: ["alias-last"], expanded: false)
            run("card-quoted", rowID: "last", why: .quoted, visibleKeys: ["alias-last"], expanded: false)
            run("expanded-shown", rowID: "last", why: .shown, visibleKeys: ["alias-last"], expanded: true)
            run("outside-shown", rowID: "outside", why: .shown, visibleKeys: ["outside"], expanded: false)
        }
        exerciseHost()
        exerciseUnread()
        exerciseSearch()
        exerciseCardFlash()
        await Screen().runFoldedLanding("hidden", search: true)
        await Screen().runFoldedLanding("last", search: false)
        await Screen().runFoldedLanding("outside", search: false)
        await Screen().runQuoteJumps()
        await Screen().runRestoredSearch()
        await Screen().runSignIn()
        await Screen().runInterruptedFill()
        await Screen().runAccessChanges()
        await Screen().runCallDivider(expanded: false, seen: "A")
        await Screen().runCallDivider(expanded: true, seen: "A")
        await Screen().runCallDivider(expanded: false, seen: "B")
        for stage in ["prewarm", "layout", "fits"] { await Screen().runPagedCall(stage) }
        await Screen().runLateDivider()
        await Screen().runIntents()
        let screen = Screen()
        let opening = Task { await screen.start() }
        await Task.yield()
        screen.hide()
        opening.cancel()
        await opening.value
        print("probe cancelled", screen.pageDue, screen.conversation.scrolls)
        await Screen().run()
        """#)
        #expect(lines == ["probe asleep 0 0 false 0", "probe awake 1 1 true 0 1",
                          "probe unchanged 1 1", "probe marked open-B B [\"point-500\"] true false",
                          "probe once unread [\"point-500\"] 0", "probe marked latest [\"end\"] true",
                          "probe revoked unread [] B", "probe hidden search [] 0", "probe latest [\"Y\"] 1",
                          "probe once [\"Y\"] 1 true", "probe search-Y [\"Y\"] true", "probe hidden loads 1",
                          "probe replacement [\"X\"]", "probe interrupted [\"Y\"] 1", "probe withdrawn [] 1",
                          "probe card-scroll-lookups 0",
                          "probe card-flash card-shown false [\"alias-last\"] true true alias-last",
                          "probe card-flash card-quoted false [] false true alias-last",
                          "probe card-flash expanded-shown true [] true true alias-last",
                          "probe card-flash outside-shown true [] false true outside",
                          "probe folded hidden [\"hidden\"] true true",
                          "probe folded last [\"last\"] true true",
                          "probe folded outside [\"outside\"] false true",
                          "probe quote loaded 0 [\"m501\"] false",
                          "probe quote loaded-pos 0 [\"i0\"] false",
                          "probe quote earlier 1 [\"m23\"] false",
                          "probe quote folded 3 [\"tm23\"] true true",
                          "probe quote fetch 1 [\"m300\"] 1",
                          "probe quote loading 0 [\"m25\"]",
                          "probe quote cap 5 [] true true",
                          "probe quote exhausted 1 [] true",
                          "probe quote unstable 0 []",
                          "probe quote hidden 0 []",
                          "probe quote park 1 [] true",
                          "probe quote drag 1 [] true",
                          "probe quote supersede 1 [\"m501\"]",
                          "probe quote deleted 1 [] true",
                          "probe quote session 1 [] true",
                          "probe quote chat 1 [] true",
                          "probe quote revoked 1 [] true",
                          "probe restored search [\"row\"] false",
                          "probe sign-in [\"Y\"] 2 false false",
                          "probe interrupted fill [\"end\", \"row\"] false",
                          "probe access before move [] 0", "probe access after move [\"row\"] 0", "probe remounted [] 0",
                          "probe call false B C A [\"point-500\"] A C false",
                          "probe call true B B A [\"point-350\"] A B false",
                          "probe call false C C B [\"point-500\"] B C false",
                          "probe paged prewarm [\"point-500\"] false call-20 0",
                          "probe paged layout [\"point-500\"] false call-20 0",
                          "probe paged fits [\"point-500\", \"end\"] true call-20 1",
                          "probe late place A [\"point-500\"] A B false", "probe late drag A [] A B false",
                          "probe late leave A [] A A false",
                          "probe X-Y [\"Y\"] true 2", "probe Y-X [\"X\"] X 2", "probe hand [] true",
                          "probe X-X [\"X\"]", "probe hand-reveal []", "probe end [\"end\"] true",
                          "probe flash [] true true", "probe callback false true",
                          "probe cancelled false 0", "probe parked 0 0 original false",
                          "probe focus true true", "probe stale 0 0 true", "probe active 1 2 new 1 2 true"])
    }
}
#endif