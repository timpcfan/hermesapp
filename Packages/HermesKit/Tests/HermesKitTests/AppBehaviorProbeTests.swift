import Foundation
import Testing

/// Runs the app's actual state transitions in small standalone Swift probes, the same way the
/// mock's Python tests exercise app methods without building the app target.
private enum AppProbe {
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

    static func run(_ program: String, debugEnvironment: [String: String]? = nil) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "hermes-app-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "main.swift")
        try program.write(to: file, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", file.path]
        if let debugEnvironment {
            process.arguments = ["swift", "-DDEBUG", file.path]
            process.environment = ProcessInfo.processInfo.environment.merging(debugEnvironment) { _, value in value }
        }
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

@Suite("App behavior probes")
struct AppBehaviorProbeTests {
    @Test func videosFromFilesStayBinaryAndRespectTheReadLimit() throws {
        let upload = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Sending/FileUpload.swift")
        let file = try AppProbe.source("App/Model/FileAttachment.swift")
            .replacingOccurrences(of: "import HermesKit", with: "")
        let program = #"""
        \#(upload)
        \#(file)
        let url = FileManager.default.temporaryDirectory.appending(path: "clip-\(UUID()).MOV")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("synthetic".utf8).write(to: url)
        let video = try FileAttachment.load(url)
        try video.validate(usesGateway: true)
        do { try video.validate(usesGateway: false) }
        catch FileAttachment.LoadError.videoNeedsGateway { print("needs gateway") }
        let unknown = FileAttachment(name: "clip.tmp", data: video.data)
        do { try unknown.validate(usesGateway: true, fromPhotos: true) }
        catch FileAttachment.LoadError.unsupportedVideo { print("unsupported") }
        print(video.inlineText == nil, video.symbol)
        print(FileAttachment(name: "notes.txt", data: video.data).inlineText ?? "missing")
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(FileUpload.appLimit + 1))
        try handle.close()
        do { _ = try FileAttachment.load(url) }
        catch FileAttachment.LoadError.tooLarge { print("over limit") }
        let staged = try FileAttachment.copyVideoToTemporaryFile(url)
        defer { FileAttachment.removeTemporaryFile(staged.tempURL) }
        print("staged", staged.fileSize == Int64(FileUpload.appLimit + 1), FileManager.default.fileExists(atPath: staged.tempURL.path))
        FileAttachment.removeTemporaryFile(staged.tempURL)
        print("cleaned", !FileManager.default.fileExists(atPath: staged.tempURL.path))
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("needs gateway\nunsupported\ntrue video.fill\nsynthetic\nover limit\nstaged true true\ncleaned true"))
    }

    #if os(macOS)
    @Test func macResidentScrollYieldsToReversalAndJump() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        let entry = TranscriptCollection.Entry(id: .message("same"), content: AnyView(Text("body").frame(height: 1600)))
        var phases: [ScrollPhase] = []
        let data = TranscriptCollection(entries: [entry], column: 360, spacing: 8, topPadding: 4, bottomPadding: 4, runway: 0, following: { false }, attach: { _ in }, phase: { phases.append($0) }, changed: { _,_,_ in })
        scroll.update(data, environment: EnvironmentValues())
        scroll.move(to: .point(400))
        for _ in 0..<3 {
            scroll.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        let layer = scroll.documentView!.layer!
        let sentinel = CABasicAnimation(keyPath: "opacity")
        sentinel.fromValue = 1
        sentinel.toValue = 1
        sentinel.duration = 4
        layer.add(sentinel, forKey: "other")
        func wheel(_ pixels: Int32) {
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0)!
            scroll.scrollWheel(with: NSEvent(cgEvent: event)!)
        }
        func corrections() -> [CABasicAnimation] {
            (layer.animationKeys() ?? []).compactMap { layer.animation(forKey: $0) as? CABasicAnimation }.filter { $0.keyPath == "position.y" }
        }
        let initialTop = scroll.contentView.bounds.minY
        wheel(8)
        let delta = scroll.contentView.bounds.minY - initialTop
        let shifts = corrections()
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.isVoiceOverEnabled
        print("native", delta == -8, "shifts", shifts.count == (reduced ? 0 : 1))
        if let shift = shifts.first {
            print("bounded", shift.duration > 0 && shift.duration <= 2.5 / 60 && shift.isAdditive)
        } else { print("bounded", reduced) }
        let burstStart = scroll.contentView.bounds.minY
        for _ in 0..<12 { wheel(8) }
        let burstEnd = scroll.contentView.bounds.minY
        let pending = corrections()
        let bounded = pending.allSatisfy {
            $0.isAdditive && $0.duration <= 2.5 / 60 && ($0.fromValue as? NSNumber)?.doubleValue == -8
        }
        print("burst", burstEnd == burstStart - 96, bounded, reduced || !pending.isEmpty)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        let time = layer.convertTime(CACurrentMediaTime(), from: nil)
        let moving = corrections().contains { $0.beginTime + $0.duration > time }
        print("settled", !moving, scroll.contentView.bounds.minY == burstEnd)
        wheel(8)
        wheel(-8)
        let signs = corrections().compactMap { ($0.fromValue as? NSNumber)?.doubleValue }
        print("direction", reduced ? signs.isEmpty : signs == [8])
        scroll.move(to: .bottom)
        print("jump", corrections().count, layer.animation(forKey: "other") != nil)
        wheel(8)
        scroll.stop()
        print("stop", corrections().count, layer.animation(forKey: "other") != nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        print("balanced", phases.last == .idle, phases.filter { $0 == .idle }.count == phases.filter { $0 == .interacting }.count)
        """#)
        #expect(result.contains("native true shifts true"))
        #expect(result.contains("bounded true"))
        #expect(result.contains("burst true true true"))
        #expect(result.contains("settled true true"))
        #expect(result.contains("direction true"))
        #expect(result.contains("jump 0 true"))
        #expect(result.contains("stop 0 true"))
        #expect(result.contains("balanced true true"))
    }

    @Test func macResidentListenReadsWidgetWordsOnlyWhenNeeded() throws {
        let source = try AppProbe.source("App/Views/Chat/AssistantTurnView.swift")
        let start = try #require(source.range(of: "private var listenReading:"))
        let end = try #require(source.range(of: "private func replyText(", range: start.upperBound..<source.endIndex))
        let menu = try #require(source.range(of: "private var replyMenu:"))
        let beginActions = try #require(source.range(of: "#endif", range: menu.upperBound..<source.endIndex))
        let endActions = try #require(source.range(of: "ShareLink(item:", range: beginActions.upperBound..<source.endIndex))
        // Run both button builders with a counting store. Rendering a reply that starts with prose
        // should not observe the whole store. At activation, even a newer private revision must win.
        let program = #"""
        import Foundation
        enum WidgetSettings { static let rendersInlineBlocks = true }
        struct Words { let text: String; let isPrivate: Bool }
        final class Store {
            var calls = 0
            var value: Words?
            func payload(_ id: String) -> Words? { calls += 1; return value }
        }
        struct Host { let store: Store }
        enum SpokenWidgets {
            static func words(of text: String, inlineWidgets: Bool, stored: (String) -> Words?) -> Words {
                if text.hasPrefix("```") || text.hasPrefix("~~~") { return Words(text: "", isPrivate: true) }
                if text.contains("::widget{") { return stored("w_probe01") ?? Words(text: "", isPrivate: true) }
                return Words(text: text, isPrivate: false)
            }
        }
        @MainActor final class ListenPlayer {
            struct Reading { let id: String; let text: String; let context: String; let isPrivate: Bool }
            static let shared = ListenPlayer()
            var playing = false
            func isReading(_ id: String) -> Bool { playing }
            func stop() { print("stopped") }
            func play(_ value: Reading) { print(value.text, value.isPrivate) }
        }
        @MainActor struct Actions {
            final class Capture {
                var activate: (() -> Void)?
                var label = "-"
            }
            let capture = Capture()
            func Button(_ label: String, systemImage: String, action: @escaping () -> Void) {
                capture.label = label
                capture.activate = action
            }
            var footerAction: (@MainActor () -> ListenPlayer.Reading?)? { listen }
            struct Turn { let answer: String; let id = "t" }
            let turn: Turn, widgetHost: Host?, listenContext: String?
            init(_ text: String, _ store: Store, context: String? = "available") {
                turn = Turn(answer: text); widgetHost = Host(store: store); listenContext = context
            }
            func replyText(_ text: String) -> String { text }
            \#(source[start.lowerBound..<end.lowerBound])
            func show() { \#(source[beginActions.upperBound..<endActions.lowerBound]) }
            func check() {
                show()
                let footer = listen
                print(capture.label, footer != nil, widgetHost!.store.calls)
            }
        }
        @MainActor func run() {
            let directive = "::widget{id=\"w_probe01\"}"
            let text = "## 今日进展\n\n" + directive
            let store = Store(); store.value = Words(text: "before", isPrivate: false)
            let row = Actions(text, store)
            row.show()
            let footer = row.footerAction
            print(row.capture.label, footer != nil, store.calls)
            store.value = Words(text: "after", isPrivate: true)
            row.capture.activate?()
            if let latest = footer?() { print(latest.text, latest.isPrivate) }
            Actions(directive, Store()).check()
            Actions("  " + directive, Store()).check()
            Actions("```widget\ninvalid\n```", Store()).check()
            Actions("~~~widget\ninvalid\n~~~\n" + directive, Store()).check()
            Actions("", Store()).check()
            Actions(text, Store(), context: nil).check()
            let card = Store(); card.value = Words(text: "widget words", isPrivate: true)
            Actions(directive, card).check()
            let stop = Actions(text, Store()); ListenPlayer.shared.playing = true
            stop.show(); stop.capture.activate?()
        }
        await MainActor.run { run() }
        """#
        let output = try AppProbe.run(program)
        let expected = ["Listen true 0", "after true", "after true", "- false 2", "- false 2", "- false 0",
                        "- false 0", "- false 0", "- false 0", "Listen true 2", "stopped"]
        #expect(output.split(separator: "\n").map(String.init) == expected)
    }

    @Test func macResidentHistoryMeasuresOnItsReadingPage() throws {
        // Observe AppKit at the point the real renderer asks for a size. The first page and
        // the zero-height tail keep their existing sizing paths.
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift").replacingOccurrences(
            of: "private typealias Host = NSHostingView<TranscriptHostRoot>",
            with: #"""
            private final class Host: NSHostingView<TranscriptHostRoot> {
                override var fittingSize: NSSize {
                    let page = (window?.contentView as? NSScrollView)?.documentView
                    print("measure", page != nil && page === superview)
                    return super.fittingSize
                }
            }
            """#)
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        var geometry = TranscriptPlacement()
        func show(from first: Int) {
            let rows = (first..<12).map { i in
                TranscriptCollection.Entry(id: .message(String(i)), content: AnyView(Text(String(i)).frame(height: 64)))
            }
            let data = TranscriptCollection(entries: rows, column: 360, spacing: 8, topPadding: 4, bottomPadding: 4, runway: 0,
                following: { false }, attach: { _ in }, phase: { _ in }, changed: { frames, _, _ in geometry = frames })
            scroll.update(data, environment: EnvironmentValues())
            for _ in 0..<4 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.015))
            }
        }
        scroll.move(to: .point(180))
        show(from: 4)
        let original = scroll.documentView!.subviews
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 8, wheel2: 0, wheel3: 0)!
        scroll.scrollWheel(with: NSEvent(cgEvent: event)!)
        func anchor() -> CGFloat { geometry.frames["6"]!.minY - scroll.contentView.bounds.minY }
        let old = anchor()
        show(from: 0)
        print("stable", abs(anchor() - old) < 0.5, original.allSatisfy { $0.superview === scroll.documentView }, scroll.documentView!.subviews.count)
        scroll.stop()
        """#)
        let measurements = result.split(separator: "\n").filter { $0.hasPrefix("measure ") }
        #expect(measurements.count == 12)
        #expect(measurements.prefix(8).allSatisfy { $0 == "measure false" })
        #expect(measurements.suffix(4).allSatisfy { $0 == "measure true" })
        #expect(result.contains("stable true true 12"))
    }

    @Test func macResidentClipMovementLeavesDistantRowsAlone() throws {
        // Observe layouts from AppKit without changing what a row measures or draws.
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift").replacingOccurrences(
            of: "private typealias Host = NSHostingView<TranscriptHostRoot>",
            with: #"""
            private final class Host: NSHostingView<TranscriptHostRoot> {
                override func layout() {
                    if let clip = enclosingScrollView?.contentView.bounds,
                       !frame.intersects(clip.insetBy(dx: 0, dy: -clip.height)) {
                        Counter.distant += 1
                    }
                    super.layout()
                }
            }
            """#)
        let result = try AppProbe.run(#"""
        \#(renderer)
        @MainActor enum Counter { static var distant = 0 }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        var geometry = TranscriptPlacement()
        func settle() {
            scroll.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.012))
        }
        func show(firstHeight: CGFloat) {
            let entries = (0..<40).map { i in
                TranscriptCollection.Entry(id: .message(String(i)), content: AnyView(Text(String(i)).frame(height: i == 0 ? firstHeight : 64)))
            }
            scroll.update(TranscriptCollection(entries: entries, column: 360, spacing: 8, topPadding: 4, bottomPadding: 4, runway: 0,
                following: { false }, attach: { _ in }, phase: { _ in }, changed: { frames, _, _ in geometry = frames }), environment: EnvironmentValues())
            for _ in 0..<8 { settle() }
        }
        scroll.move(to: .row("20", 0))
        show(firstHeight: 64)
        let clip = scroll.contentView
        let top = clip.bounds.minY
        let original = scroll.documentView!.subviews
        print("measured", original.count, top > 1000, MainActor.assumeIsolated { Counter.distant > 0 })
        MainActor.assumeIsolated { Counter.distant = 0 }
        for _ in 0..<12 {
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 8))
            scroll.reflectScrolledClipView(clip)
            settle()
        }
        // Allow a single queued layout sweep, never a sweep for each tick.
        print("scrolled", top - clip.bounds.minY, "distant", MainActor.assumeIsolated { Counter.distant })
        func anchor() -> CGFloat { geometry.frames["20"]!.minY - clip.bounds.minY }
        let prior = anchor()
        show(firstHeight: 108)
        print("changed", geometry.frames["0"]!.height, abs(anchor() - prior) < 0.5, original.allSatisfy { $0.superview === scroll.documentView })
        scroll.stop()
        """#)
        #expect(result.contains("measured 40 true true"))
        #expect(result.contains("scrolled 96.0 distant "))
        let count = try #require(result.split(separator: "\n").first { $0.hasPrefix("scrolled ") }?.split(separator: " ").last.flatMap { Int($0) })
        #expect(count <= 40)
        #expect(result.contains("changed 108.0 true true"))
    }

    @Test func macResidentHoldsSelectedTextAsTheTailGrows() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 640))
        text.isEditable = false
        text.isSelectable = true
        text.isVerticallyResizable = false
        text.string = String(repeating: "A selectable line of text\n", count: 36)
        struct Answer: NSViewRepresentable {
            func makeNSView(context: Context) -> NSTextView { text }
            func updateNSView(_ view: NSTextView, context: Context) {}
        }
        func settle() {
            for _ in 0..<4 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
        }
        func render(_ h: CGFloat) {
            let row = TranscriptCollection.Entry(id: .message("reply"), content: AnyView(Answer().frame(height: 640)))
            let tail = TranscriptCollection.Entry(id: .tail, content: AnyView(Color.blue.frame(height: h)))
            let data = TranscriptCollection(entries: [row, tail], column: 380, spacing: 8, topPadding: 4, bottomPadding: 4,
                runway: 0, following: { true }, attach: { _ in }, phase: { _ in }, changed: { _, _, _ in })
            scroll.update(data, environment: EnvironmentValues())
            settle()
        }
        func atEnd() -> Bool { scroll.contentView.bounds.maxY == scroll.documentView!.frame.height }
        render(16)
        let ready = window.makeFirstResponder(text)
        let selected = NSRange(location: 610, length: 14)
        for tracking in [true, false] {
            text.setSelectedRanges([NSValue(range: selected)], affinity: .downstream, stillSelecting: tracking)
        }
        settle()
        let start = scroll.contentView.bounds.minY
        print("selected", ready, window.firstResponder === text, atEnd(), start > 0)
        var offsets: [CGFloat] = []
        for height in [22, 28, 34, 40] {
            render(CGFloat(height))
            offsets.append(scroll.contentView.bounds.minY - start)
        }
        window.setContentSize(NSSize(width: 520, height: 315))
        settle()
        offsets.append(scroll.contentView.bounds.minY - start)
        print("held", offsets.allSatisfy { abs($0) < 0.5 }, text.selectedRange() == selected, offsets)
        scroll.move(to: .bottom)
        settle()
        let jumped = atEnd()
        text.setSelectedRange(NSRange(location: 0, length: 0))
        render(54)
        print("resumed", jumped, atEnd())
        scroll.stop()
        """#)
        #expect(result.contains("selected true true true true"))
        #expect(result.contains("held true true"))
        #expect(result.contains("resumed true true"))
    }

    @Test func macResidentDrawsUnderTheComposerAndKeepsTheEndReadable() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 540), styleMask: [.borderless], backing: .buffered, defer: false)
        var view: TranscriptCollectionScroll!
        var logical = CGSize.zero
        var doc: CGFloat = 0
        var pt: CGFloat = 0
        var following = false
        var composerBox = CGRect.zero
        var chipBox = CGRect.zero
        var jumpBox = CGRect.zero
        struct Surface: View {
            let chip: Bool
            let composer: CGFloat
            var body: some View {
                ZStack {
                    Color.black.ignoresSafeArea()
                    ScrollView { Color.green.frame(height: 1800) }
                        .nativeTranscript(uniqueIDs: true) {
                            TranscriptCollection(entries: [.init(id: .message("body"), content: AnyView(Color.green.frame(height: 1800)))],
                                column: 720, spacing: 30, topPadding: 20, bottomPadding: 42, runway: 0, following: { following },
                                attach: { view = $0 }, phase: { _ in }, changed: { layout, top, size in
                                    logical = size
                                    doc = layout.height
                                    pt = top
                                 })
                        }
                        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                        .overlay(alignment: .bottom) {
                            Color.red.frame(width: 42, height: 42)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { jumpBox = $0 }
                                .padding(.bottom, 12)
                        }
                }
                .safeAreaBar(edge: .bottom) {
                    VStack(spacing: 10) {
                        if chip {
                            HStack { Spacer(); Color.orange.frame(width: 54, height: 35)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chipBox = $0 } }
                        }
                        Color.gray.frame(height: composer)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { composerBox = $0 }
                    }.padding(.bottom, 6)
                }
                .safeAreaBar(edge: .top) { Color.gray.frame(height: 44) }
            }
        }
        let root = NSHostingView(rootView: Surface(chip: true, composer: 100))
        root.sizingOptions = []
        window.contentView = root
        func settle() {
            for _ in 0..<6 {
                root.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
        }
        func sample(_ chip: Bool, _ composer: CGFloat) {
            root.rootView = Surface(chip: chip, composer: composer)
            settle()
            guard let scroll = view else { return }
            let clip = scroll.contentView
            let rect = clip.convert(clip.bounds, to: root)
            let bottom = root.isFlipped ? rect.maxY : root.bounds.height - rect.minY
            let bar = chip ? chipBox.minY : composerBox.minY
            let extends = abs(bottom - root.bounds.height) < 0.5 && bottom - scroll.contentInsets.bottom == bar
            let aligned = logical.height == bar - 44 && jumpBox.maxY == bar - 12
            let atEnd = pt + logical.height == doc && clip.bounds.minY == pt
            print("sample", extends, aligned, following ? atEnd : pt == 670, bottom, bar, pt)
        }
        settle()
        view.move(to: .point(670))
        settle()
        sample(true, 100)
        sample(false, 100)
        sample(true, 150)
        following = true
        view.move(to: .bottom)
        settle()
        sample(true, 150)
        sample(false, 100)
        sample(true, 100)
        view.stop()
        """#)
        let samples = result.split(separator: "\n").filter { $0.hasPrefix("sample ") }
        #expect(samples.count == 6)
        #expect(samples.allSatisfy { $0.hasPrefix("sample true true true ") })
    }

    @Test func macResidentRoutesVerticalWheelThroughWideTables() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 390), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        // A finished reply embeds wide Markdown blocks in a separate host in its NSTextView.
        let reply = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 1600))
        reply.isEditable = false
        reply.isVerticallyResizable = false
        reply.isHorizontallyResizable = false
        struct Reply: NSViewRepresentable {
            func makeNSView(context: Context) -> NSTextView { reply }
            func updateNSView(_ view: NSTextView, context: Context) {}
        }
        let table = NSHostingView(rootView: ScrollView(.horizontal, showsIndicators: false) {
            Text("Wide table").frame(width: 1200, height: 180)
        }.textSelection(.enabled))
        table.sizingOptions = []
        table.frame = NSRect(x: 0, y: 500, width: 500, height: 180)
        reply.addSubview(table)
        let row = TranscriptCollection.Entry(id: .message("answer"), content: AnyView(Reply().frame(height: 1600)))
        let data = TranscriptCollection(entries: [row], column: 500, spacing: 8, topPadding: 4, bottomPadding: 4,
            runway: 0, following: { false }, attach: { _ in }, phase: { _ in }, changed: { _, _, _ in })
        scroll.update(data, environment: EnvironmentValues())
        scroll.move(to: .point(400))
        func settle() {
            scroll.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        }
        settle()
        func wheel(at point: CGPoint, x: Int32, y: Int32) {
            let target = scroll.hitTest(table.convert(point, to: nil))!
            let inner = target.enclosingScrollView!
            let before = scroll.contentView.bounds.minY
            let left = inner.contentView.bounds.minX
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!
            let pointOnScreen = window.convertPoint(toScreen: table.convert(point, to: nil))
            cg.location = CGPoint(x: pointOnScreen.x, y: NSScreen.screens.first!.frame.height - pointOnScreen.y)
            // Unphased mouse wheel vertically, a trackpad gesture horizontally.
            for phase: Int64 in x == 0 ? [0] : [1, 2, 4] {
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                target.scrollWheel(with: NSEvent(cgEvent: cg)!)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
            settle()
            let dy = scroll.contentView.bounds.minY - before
            let dx = inner.contentView.bounds.minX - left
            let correct = x == 0 ? (dy == -CGFloat(y) && dx == 0) : (dy == 0 && dx > 0)
            print("route", inner !== scroll, correct, dx, dy)
        }
        wheel(at: CGPoint(x: 70, y: 90), x: -22, y: 0)
        wheel(at: CGPoint(x: 50, y: 14), x: 0, y: -18)
        wheel(at: CGPoint(x: 60, y: 90), x: 0, y: 18)
        wheel(at: CGPoint(x: 489, y: 170), x: 0, y: -18)
        scroll.stop()
        """#)
        let routes = result.split(separator: "\n").filter { $0.hasPrefix("route ") }
        #expect(routes.count == 4)
        #expect(routes.allSatisfy { $0.hasPrefix("route true true ") })
    }

    @Test func macResidentKeepsStreamingTextAtTheRowTopDuringResize() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        struct FirstLine: NSViewRepresentable {
            let marker: NSView
            func makeNSView(context: Context) -> NSView { marker }
            func updateNSView(_ view: NSView, context: Context) {}
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        let page = scroll.documentView!
        let marker = NSView()
        var previous: CGFloat = 0
        var shifts: [CGFloat] = []
        func show(_ lines: Int, following: Bool = false) {
            let text = Text(Array(repeating: "stream", count: lines).joined(separator: "\n"))
                .overlay(alignment: .topLeading) { FirstLine(marker: marker).frame(width: 1, height: 1) }
            let entry = TranscriptCollection.Entry(id: .message("answer"), content: AnyView(text))
            let data = TranscriptCollection(entries: [entry], column: 360, spacing: 8, topPadding: 4, bottomPadding: 4,
                runway: 0, following: { following }, attach: { _ in }, phase: { _ in }, changed: { layout, _, _ in
                    guard let frame = layout.frames["answer"], frame.height != previous else { return }
                    // Sample the first placement, before another layout can hide a jump within the row.
                    if previous > 0, marker.window === window {
                        shifts.append(marker.convert(marker.bounds, to: page).minY - frame.minY)
                    }
                    previous = frame.height
                })
            scroll.update(data, environment: EnvironmentValues())
            for _ in 0..<4 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
        }
        show(2)
        show(3)
        show(4)
        print("held", shifts.count == 2, scroll.contentView.bounds.minY == 0)
        show(24, following: true)
        show(25, following: true)
        print("following", shifts.count == 4, scroll.contentView.bounds.minY > 0, scroll.contentView.bounds.maxY == page.frame.height)
        show(3)
        print("stable", shifts.count == 5 && shifts.allSatisfy { abs($0) <= 0.5 }, shifts)
        scroll.stop()
        """#)
        #expect(result.contains("held true true"))
        #expect(result.contains("following true true true"))
        #expect(result.contains("stable true"))
    }

    @Test func macResidentTailCanReturnAfterItsHeightWasZero() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        func show(_ height: CGFloat) {
            let message = TranscriptCollection.Entry(id: .message("same"), content: AnyView(Text("body").frame(height: 400)))
            let tail = TranscriptCollection.Entry(id: .tail, content: AnyView(VStack {
                if height > 0 { Text("follow up").frame(height: height) }
            }))
            let data = TranscriptCollection(entries: [message, tail], column: 360, spacing: 8, topPadding: 4, bottomPadding: 4, runway: 0, following: { true }, attach: { _ in }, phase: { _ in }, changed: { _,_,_ in })
            scroll.update(data, environment: EnvironmentValues())
            for _ in 0..<4 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
            let page = scroll.documentView!
            print("tail", Int(height), page.subviews.count, Int(page.frame.height), Int(scroll.contentView.bounds.maxY))
        }
        show(0)
        show(64)
        show(0)
        show(112)
        scroll.stop()
        """#)
        #expect(result.components(separatedBy: "tail 0 1 408 408").count == 3)
        #expect(result.contains("tail 64 2 480 480"))
        #expect(result.contains("tail 112 2 528 528"))
    }

    @Test func macTranscriptReusesTheSelectionAndUpdatesStreamingText() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        struct SampleText: NSViewRepresentable {
            var string: String
            func makeNSView(context: Context) -> NSTextView {
                let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 48))
                view.isEditable = false
                view.isSelectable = true
                return view
            }
            func updateNSView(_ view: NSTextView, context: Context) {
                guard view.string != string else { return }
                let old = view.selectedRange()
                view.string = string
                if NSMaxRange(old) <= view.string.utf16.count { view.setSelectedRange(old) }
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        func show(_ string: String, height: CGFloat = 48, column: CGFloat = 360) {
            let message = SampleText(string: string).frame(maxWidth: .infinity).frame(height: height)
            let entry = TranscriptCollection.Entry(id: .message("same"), content: AnyView(message))
            let data = TranscriptCollection(entries: [entry], column: column, spacing: 8, topPadding: 4, bottomPadding: 4, runway: 0, following: {false}, attach: {_ in}, phase: {_ in}, changed: {_,_,_ in})
            scroll.update(data, environment: EnvironmentValues())
            for _ in 0..<4 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
        }
        func label(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            for subview in view.subviews { if let value = label(subview) { return value } }
            return nil
        }
        show("one")
        if let first = label(scroll.documentView!) {
            print("initial", first.string)
            first.setSelectedRange(NSRange(location: 0, length: 3))
            show("one more")
            print("stream", label(scroll.documentView!)?.string ?? "missing")
            show("one more line", height: 88)
            print("final", label(scroll.documentView!)?.string ?? "missing", label(scroll.documentView!) === first, first.selectedRange().length, Int(scroll.documentView!.subviews.first?.frame.height ?? 0))
            show("one more line", height: 88, column: 284)
            print("resize", label(scroll.documentView!) === first, Int(first.frame.width))
        } else { print("missing first view") }
        scroll.stop()
        """#)
        #expect(result.contains("initial one"))
        #expect(result.contains("stream one more"))
        #expect(result.contains("final one more line true 3 88"))
        #expect(result.contains("resize true 284"))
    }

    @Test func macResidentJumpAnimatesAndYieldsToAnotherMove() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        func settle() {
            for _ in 0..<3 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
        }
        func show(_ keys: [String]) {
            let rows: [TranscriptCollection.Entry] = keys.map { id in
                .init(id: .message(id), content: AnyView(Text(id).frame(height: id == "before" || id == "after" ? 600 : 80)))
            }
            let data = TranscriptCollection(entries: rows, column: 360, spacing: 0, topPadding: 0, bottomPadding: 0, runway: 0, following: { false }, attach: { _ in }, phase: { _ in }, changed: { _,_,_ in })
            scroll.update(data, environment: EnvironmentValues())
            settle()
        }
        show(["before", "quoted", "after"])
        let center = 640 - scroll.contentView.bounds.height / 2
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.isVoiceOverEnabled
        scroll.move(to: .row("quoted", 0.5, animated: true))
        settle()
        let mid = scroll.contentView.bounds.minY
        print("moving", reduced ? abs(mid - center) < 1 : mid > 0 && mid < center)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.38))
        print("landed", abs(scroll.contentView.bounds.minY - center) < 1)
        scroll.move(to: .row("after", 0.5, animated: true))
        settle()
        scroll.move(to: .point(90))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.38))
        print("override", abs(scroll.contentView.bounds.minY - 90) < 1)
        scroll.move(to: .point(0))
        settle()
        scroll.move(to: .row("quoted", 0.5, animated: true))
        let deadline = Date(timeIntervalSinceNow: 0.38)
        while scroll.contentView.bounds.minY < 1, Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: deadline)
        }
        let beforePrepend = scroll.contentView.bounds.minY
        print("before prepend", reduced ? abs(beforePrepend - center) < 1 : beforePrepend > 0 && beforePrepend < center)
        show(["history", "before", "quoted", "after"])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.38))
        print("prepended", abs(scroll.contentView.bounds.minY - center - 80) < 1)
        scroll.stop()
        """#)
        #expect(result.contains("moving true"))
        #expect(result.contains("landed true"))
        #expect(result.contains("override true"))
        #expect(result.contains("before prepend true"))
        #expect(result.contains("prepended true"))
    }

    @Test func macResidentJumpWaitsForTheRequestedRowInTheNextUpdate() throws {
        let renderer = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let result = try AppProbe.run(#"""
        \#(renderer)
        // These declarations share one probe file. Observe the actual pending request so
        // an overloaded run loop cannot spend its 500 ms lifetime waiting for three ticks.
        extension TranscriptCollectionScroll {
            func waitForDeferredRow(_ key: String) {
                let limit = ContinuousClock.now + .seconds(2)
                while deferredRow?.key != key, ContinuousClock.now < limit {
                    _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
                }
                print("deferred", key, deferredRow?.key == key)
            }
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 280), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll
        scroll.install()
        func settle() {
            for _ in 0..<3 {
                scroll.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            }
        }
        func show(_ key: String) {
            let rows: [TranscriptCollection.Entry] = ["before", key, "after"].map { id in
                .init(id: .message(id), content: AnyView(Text(id).frame(height: id == "before" || id == "after" ? 600 : 80)))
            }
            let data = TranscriptCollection(entries: rows, column: 360, spacing: 0, topPadding: 0, bottomPadding: 0, runway: 0, following: { false }, attach: { _ in }, phase: { _ in }, changed: { _,_,_ in })
            scroll.update(data, environment: EnvironmentValues())
            settle()
        }
        show("original")
        let center = 640 - scroll.contentView.bounds.height / 2
        scroll.move(to: .row("quoted", 0.5))
        scroll.waitForDeferredRow("quoted")
        show("quoted")
        print("delayed", abs(scroll.contentView.bounds.minY - center) < 1)
        scroll.move(to: .row("gone", 0.5))
        scroll.waitForDeferredRow("gone")
        scroll.move(to: .point(50))
        settle()
        show("gone")
        print("replaced", abs(scroll.contentView.bounds.minY - 50) < 1)
        scroll.move(to: .row("later", 0.5))
        scroll.waitForDeferredRow("later")
        show("unrelated")
        show("later")
        print("expired", abs(scroll.contentView.bounds.minY - 50) < 1)
        scroll.stop()
        """#)
        #expect(result.contains("deferred quoted true"))
        #expect(result.contains("deferred gone true"))
        #expect(result.contains("deferred later true"))
        #expect(result.contains("delayed true"))
        #expect(result.contains("replaced true"))
        #expect(result.contains("expired true"))
    }
    #endif

    @Test func collectionTracksOversizedRepliesAndTheVisibilityThreshold() throws {
        let source = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let placement = try AppProbe.declaration(in: source, signature: "struct TranscriptPlacement {")
        let output = try AppProbe.run(#"""
        import Foundation
        import CoreGraphics
        \#(placement)
        let page = TranscriptPlacement(keys: ["long", "next"], frames: [
            "long": CGRect(x: 0, y: 20, width: 400, height: 2000),
            "next": CGRect(x: 0, y: 2050, width: 400, height: 100)
        ], height: 2162)
        for top in [300, 1789, 1790] {
            print(page.visible(top: CGFloat(top), viewport: 300).joined(separator: ","))
        }
        """#)
        #expect(output.split(separator: "\n") == ["long", "long", "long,next"])
    }

    @Test func collectionOnlyFollowsLiveGrowthAtTheEnd() throws {
        let source = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let placement = try AppProbe.declaration(in: source, signature: "struct TranscriptPlacement {")
        let output = try AppProbe.run(#"""
        import Foundation
        import CoreGraphics
        \#(placement)
        let old = TranscriptPlacement(keys: ["live"], frames: ["live": CGRect(x: 0, y: 20, width: 200, height: 580)], height: 612)
        var growing = old
        growing.height += 400
        growing.frames["live"]?.size.height += 400
        print(growing.offset(from: old, top: 312, viewport: 300, following: true))
        print(growing.offset(from: old, top: 102, viewport: 300, following: false))
        print(growing.offset(from: old, top: 312, viewport: 200, following: true))
        print(old.offset(from: growing, top: 712, viewport: 800, following: false))
        """#)
        #expect(output.split(separator: "\n").compactMap { Double($0) } == [712, 102, 812, 0])
    }

    @Test func collectionKeepsTheReadingRowThroughAPrependAndReflow() throws {
        let source = try AppProbe.source("App/Views/Chat/TranscriptCollection.swift")
        let placement = try AppProbe.declaration(in: source, signature: "struct TranscriptPlacement {")
        let output = try AppProbe.run(#"""
        import Foundation
        import CoreGraphics
        \#(placement)
        func rows(_ firstTop: CGFloat, _ secondTop: CGFloat, _ height: CGFloat) -> TranscriptPlacement {
            .init(keys: ["above", "reading"], frames: [
                "above": CGRect(x: 0, y: firstTop, width: 400, height: secondTop - firstTop - 30),
                "reading": CGRect(x: 0, y: secondTop, width: 400, height: height - secondTop)
            ], height: height)
        }
        let before = rows(20, 200, 900)
        var after = rows(300, 680, 1700)
        after.keys.insert("page", at: 0)
        after.frames["page"] = CGRect(x: 0, y: 20, width: 400, height: 250)
        print(after.offset(from: before, top: 240, viewport: 300, following: false))
        print(before.offset(from: after, top: 720, viewport: 300, following: false))
        """#)
        #expect(output.split(separator: "\n").compactMap { Double($0) } == [720, 240])
    }

    @Test func liveActivityRetriesSameTaskAfterTokenRecovers() throws {
        let source = try AppProbe.source("Push/App/TurnActivityController.swift")
        let method = try AppProbe.declaration(in: source, signature: "private func pushState(_ state: TurnActivityState, to activity:")
        let program = #"""
        import Foundation
        typealias TurnActivityState = String
        struct TurnActivityAttributes {}
        struct Activity<T> { let id = "test" }
        @MainActor final class Controller {
            var lastPushedComparable: [String: String] = [:]
            static var token: String?
            static var writes: [Bool] = []
            static func comparable(_ value: String) -> String { value }
            static func staleDate(for value: String) -> Date { .now }
            static func update(_ id: String, to value: String, staleDate: Date?, token: String? = nil) async {
                writes.append((token ?? Self.token) != nil)
            }
            \#(method)
            func run() async {
                for value in [nil, "available", "available"] as [String?] {
                    Self.token = value
                    pushState("same", to: Activity())
                    try? await Task.sleep(for: .milliseconds(25))
                }
                print(Self.writes)
            }
        }
        await Controller().run()
        """#
        let output = try AppProbe.run(program)
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "[true]")
    }

    @Test func unknownProgressOutcomeDoesNotClaimSuccessOnLockScreenOrIsland() throws {
        let source = try AppProbe.source("Push/Widgets/HermesWidgets.swift")
        // The phase is done for failures, too. A signed done frame contains no success flag.
        let icon = try AppProbe.declaration(in: source, signature: "static func outcomeIcon(")
        #expect(icon.contains(#"if state.basicKind == .done { return "stop.circle" }"#))
        #expect(source.contains(#"if state.basicKind == .done { return label("Ended", "已结束") }"#))
        #expect(source.components(separatedBy: "Image(systemName: ActivityTone.outcomeIcon(state))").count == 4)
    }

    @Test func liveActivityClockSharesTheElapsedTextRun() throws {
        let source = try AppProbe.source("Push/Widgets/HermesWidgets.swift")
        let status = try AppProbe.declaration(in: source, signature: "struct HeaderTrailingStatus: View")
        // A trailing-aligned timer in a separate flexible frame leaves a gap after the clock.
        #expect(status.contains(#"Text(Image(systemName: "clock"))"#))
        #expect(status.contains(#"\(clock)\u{2009}\(elapsed)"#))
        #expect(status.contains("Text(timerInterval: started...Date.distantFuture, countsDown: false)"))
    }

    // The host composites wallpaper only with a clear tint and no full-size material.
    // Keep this guard alongside system Lock Screen A/B screenshots for rendering changes.
    @Test func turnActivityLeavesWallpaperToLockScreen() throws {
        let source = try AppProbe.source("Push/Widgets/HermesWidgets.swift")
        let configuration = try AppProbe.declaration(in: source, signature: "struct TurnActivityWidget: Widget")
        let card = try AppProbe.declaration(in: source, signature: "struct TurnActivityView: View")
        #expect(configuration.contains(".activityBackgroundTint(.clear)"))
        #expect(!card.contains(".background(.ultraThinMaterial"), "Full-card material rendered solid black on the Lock Screen")
    }

    @Test func phonePickerUsesOnlyThisChatsAvailableRoutesAndEfforts() throws {
        let picker = try AppProbe.source("App/Views/Chat/ModelPicker.swift")
        let models = "Packages/HermesKit/Sources/HermesKit/Models/"
        let program = #"""
        enum HermesError: Error { case invalidResponse(String) }
        \#(try AppProbe.source(models + "ServerModels.swift"))
        \#(try AppProbe.source(models + "ModelNames.swift"))
        \#(try AppProbe.source(models + "ComposerChipModel.swift"))
        \#(try AppProbe.declaration(in: picker, signature: "struct PhonePickerModel {"))
        \#(try AppProbe.declaration(in: picker, signature: "struct PhoneFavorite: Codable, Hashable {"))

        var options = try ModelOptions.read(Data("""
        {"providers":[
          {"slug":"one","aliases":["alias"],"models":["a","lab/b","one/c"],"capabilities":{
            "lab/b":{"can_disable_reasoning":false,"reasoning_efforts":["low","high"]},
            "one/c":{"reasoning":false}}},
          {"slug":"two","models":["a"]}]}
        """.utf8))
        func model(_ id: String, _ provider: String? = "one") -> PhonePickerModel {
            PhonePickerModel(.init(id: id, provider: provider, name: id), options: options)
        }
        let a = model("a", "alias"), b = model("lab/b", nil), c = model("one/c")
        precondition(a.route == "one/a" && b.route == "one/lab/b" && c.route == "one/c")
        precondition(model("a", nil).selection == nil)
        precondition(model("b", nil).selection == b.selection && model("b", nil).levels == b.levels)
        precondition(a.levels == ReasoningEffort.allCases && a.effort(nil) == nil)
        precondition(b.levels == [.low, .high] && b.effort(.off) == .low && b.effort(.medium) == .low)
        precondition(c.levels.isEmpty && c.effort(.max) == nil)

        let chat = UUID()
        let low = PhoneFavorite(model: b.selection!, effort: .low)
        let high = PhoneFavorite(model: b.selection!, effort: .high)
        let auto = PhoneFavorite(model: c.selection!, effort: nil)
        precondition(low.available(in: options) && high.available(in: options) && auto.available(in: options))
        precondition(!PhoneFavorite(model: b.selection!, effort: .off).available(in: options))
        precondition(!PhoneFavorite(model: c.selection!, effort: .high).available(in: options))
        precondition(!low.available(in: nil))
        let suite = chat.uuidString
        let store = UserDefaults(suiteName: suite)!
        let key = PhoneFavorite.key(bot: chat, profile: "work")
        PhoneFavorite.save([high, low, auto, high], key: key, defaults: store)
        precondition(PhoneFavorite.load(key, defaults: store) == [high, low, auto])
        precondition(PhoneFavorite.key(bot: chat, profile: "home") != key)
        precondition(PhoneFavorite.key(bot: UUID(), profile: "work") != key)
        store.removePersistentDomain(forName: suite)
        options.providers[0].unavailableModels = ["lab/b"]
        precondition(!low.available(in: options))
        options.providers[0].unavailableModels = []
        options.providers[0].authenticated = false
        precondition(!high.available(in: options))
        print("ok")
        """#
        #expect(try AppProbe.run(program) == "ok\n")
    }

    @Test func rosterResetsStateWhenSwitchingLinkOrReauthenticating() async throws {
        let roster = try AppProbe.source("App/Model/BotRoster.swift")
        let update = try AppProbe.declaration(in: roster, signature: "    func update(link: BackendLink, stopped: BotModeStop? = nil) {")
        let reconnectNow = try AppProbe.declaration(in: roster, signature: "    func reconnectNow(refreshCredential: Bool = false) async {")

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        enum BackendCredential { case sessionToken(String) }
        struct BackendLink: Equatable {
            enum SignIn: Equatable { case automatic, token, password }
            var url: URL
            var signIn: SignIn = .automatic
        }
        enum BotModeStop { case refused }
        struct BotProfile: Equatable {}
        final class BackendClient {
            func allowRequests() async {}
        }
        final class BotStore {}
        final class FacePhotoBook { func reset() {} }
        struct RosterLoad { mutating func reset() {} }
        struct BotTurnBook { init() {} }
        enum RosterCache { static func remove(_ id: UUID) {} }

        final class RosterProbe {
            enum State: Equatable {
                case idle
                case connecting
                case online(version: String?)
                case signInRequired(String?)
                case failed(String)

                var isOnline: Bool {
                    if case .online = self { true } else { false }
                }
                var isFailed: Bool {
                    if case .failed = self { true } else { false }
                }
            }
            var state: State = .idle
            var link: BackendLink
            var client = BackendClient()
            let botID = UUID()
            let store = BotStore()
            var profiles: [BotProfile] = [BotProfile()]
            var visibleBots: [BotProfile] = [BotProfile()]
            var hiddenBots: [BotProfile] = [BotProfile()]
            var index: [String: BotProfile] = ["a": BotProfile()]
            var photos: [String: String] = ["a": "b"]
            var photoBook = FacePhotoBook()
            var load = RosterLoad()
            var version: String? = "old"
            var versionEpoch: String? = "epoch"
            var cachedRows: [Int] = [1]
            var turnBook = BotTurnBook()
            var stop: BotModeStop? = .refused
            var reconnectAttempts = 2
            var connectTask: Task<Void, Never>?
            var connectIfNeededCalls = 0
            var disconnectCalls = 0
            var reconnectCalls = 0
            var stayStoppedCalls = 0

            init(link: BackendLink) { self.link = link }
            private static func makeClient(botID: UUID, link: BackendLink, credential: BackendCredential?, store: BotStore) -> BackendClient {
                BackendClient()
            }
            private func savedCredential() -> BackendCredential? { nil }
            private func disconnect() { disconnectCalls += 1 }
            private func connectIfNeeded() { connectIfNeededCalls += 1 }
            private func stayStopped(_ stop: BotModeStop) { stayStoppedCalls += 1 }
            private func startConnect() { reconnectCalls += 1 }

        \#(update)
        \#(reconnectNow)
        }

        let probe = RosterProbe(link: BackendLink(url: URL(string: "http://old.test:9119")!))
        probe.state = .online(version: "old")
        probe.update(link: BackendLink(url: URL(string: "http://new.test:9119")!))
        precondition(probe.state == .idle, "update left stale state \(probe.state)")
        precondition(probe.connectIfNeededCalls == 1, "update didn't connect")

        probe.state = .online(version: "old")
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            await probe.reconnectNow(refreshCredential: true)
            semaphore.signal()
        }
        semaphore.wait()
        precondition(probe.state == .idle, "reconnectNow left stale state \(probe.state)")
        precondition(probe.reconnectCalls == 1, "reconnectNow didn't connect")
        print("roster state reset")
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("roster state reset"))
    }

    @Test func workspaceIgnoresOnlineRosterStateWithoutSocket() async throws {
        let workspace = try AppProbe.source("App/Model/BotWorkspace.swift")
        let rosterStateChanged = try AppProbe.declaration(in: workspace, signature: "    func rosterStateChanged(_ state: BotRoster.State) {")

        let program = #"""
        import Foundation

        enum HermesError: Error, Equatable {
            case invalidResponse(String)
            case keychainUnavailable
            case server(status: Int, code: String?, message: String)
            case unreachable(host: String, reason: Reason)

            enum Reason: Equatable { case cannotConnect }

            var errorDescription: String { "error" }
        }
        struct BackendLink: Equatable { var url: URL }
        struct BotConfiguration {
            var backend: BackendLink?
            var name: String = "Mac"
            var profileName: String? = "default"
            var displayAddress: String = "mac.local"
        }
        final class BotStore {
            func isVerified(_ bot: BotConfiguration) -> Bool { true }
        }
        final class BotRoster {
            enum State: Equatable {
                case idle
                case connecting
                case online(version: String?)
                case signInRequired(String?)
                case failed(String)
            }
            var isConnected = false
            var isPaused = false
        }
        struct BusySignal { mutating func reset() {} }
        enum LaunchTrace { static func mark(_ title: String) {} }

        final class WorkspaceProbe {
            enum TranscriptSocketState { case disconnected, online, interrupted }
            struct Refusal { var sawDisconnect = false }
            var transcriptSocket = TranscriptSocketState.disconnected
            var transcriptRefusal: Refusal?
            var hasBackendSession: Bool { roster?.isConnected == true }
            struct History { func clear() {} }
            let promptHistory = History()
            enum Connection: Equatable {
                case idle
                case connecting
                case online(version: String?)
                case failed(HermesError)

                var isOnline: Bool {
                    if case .online = self { true } else { false }
                }
                var isFailed: Bool {
                    if case .failed = self { true } else { false }
                }
            }
            var bot = BotConfiguration(backend: BackendLink(url: URL(string: "http://example.test")!))
            var connection: Connection = .idle
            var roster: BotRoster?
            var store = BotStore()
            var busySignal = BusySignal()
            var initialLoads = 0

            func updateBusy(_ change: (inout BusySignal) -> Void) { change(&busySignal) }
            func loadInitialBackendData() async { initialLoads += 1 }
            private func shareSnapshotChanged() {}

        \#(rosterStateChanged)
        }

        let probe = WorkspaceProbe()
        let roster = BotRoster()
        roster.isConnected = false
        probe.roster = roster
        probe.connection = .idle
        probe.rosterStateChanged(.online(version: "1"))
        precondition(probe.connection == .idle, "stale online state became \(probe.connection)")

        roster.isConnected = true
        probe.connection = .idle
        probe.rosterStateChanged(.online(version: "1"))
        precondition(probe.connection == .online(version: "1"), "connected roster wasn't projected online")
        print("workspace online projection")
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("workspace online projection"))
    }

    private static func modelOptionsProgram(methods: String, main: String) -> String {
        #"""
        import Foundation
        import Dispatch
        import OSLog

        enum JSONValue: Codable, Equatable {
            case string(String)
            case bool(Bool)
            case array([JSONValue])
            case object([String: JSONValue])
            case null

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if container.decodeNil() {
                    self = .null
                } else if let string = try? container.decode(String.self) {
                    self = .string(string)
                } else if let bool = try? container.decode(Bool.self) {
                    self = .bool(bool)
                } else if let array = try? container.decode([JSONValue].self) {
                    self = .array(array)
                } else {
                    self = .object(try container.decode([String: JSONValue].self))
                }
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .string(let string): try container.encode(string)
                case .bool(let bool): try container.encode(bool)
                case .array(let array): try container.encode(array)
                case .object(let object): try container.encode(object)
                case .null: try container.encodeNil()
                }
            }
        }

        struct ProbeError: Error, LocalizedError {
            var message: String
            init(_ message: String) { self.message = message }
            var errorDescription: String? { message }
        }

        struct ModelOptions: Equatable {
            var models: [String]
            static func read(_ data: Data) throws -> ModelOptions {
                let value = try JSONDecoder().decode(JSONValue.self, from: data)
                guard case .object(let fields) = value,
                      case .array(let items)? = fields["models"] else {
                    throw ProbeError("bad model options")
                }
                return ModelOptions(models: items.compactMap {
                    if case .string(let name) = $0 { return name }
                    return nil
                })
            }
        }

        enum ProfileRows {
            static func isHome(_ profile: String, home: String?) -> Bool {
                profile == (home ?? "")
            }
        }

        enum BackendDomain { case models, skills }

        enum BackendCapabilities {
            enum Failure {
                case needsSignIn(domain: BackendDomain)
                case backendUpgradeRequired(domain: BackendDomain, detail: String?)

                var localizedDescription: String {
                    switch self {
                    case .needsSignIn: "Sign in required"
                    case .backendUpgradeRequired: "Upgrade required"
                    }
                }
            }
        }

        struct BotConfigurationProbe {
            var name: String = "Mac"
            var profileName: String? = "default"
        }

        final class RosterProbe {
            var isConnected = true
            var isSignInRequired = false
            var handler: ((String, [String: JSONValue], Duration) async throws -> JSONValue)?

            func request(_ method: String, _ params: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
                guard let handler else { throw ProbeError("no handler") }
                return try await handler(method, params, timeout)
            }
        }

        final class Gate {
            private let lock = NSLock()
            private var waiters: [CheckedContinuation<Void, Never>] = []
            private var opened = false

            func wait() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    if opened {
                        lock.unlock()
                        continuation.resume()
                    } else {
                        waiters.append(continuation)
                        lock.unlock()
                    }
                }
            }

            func open() {
                lock.lock()
                opened = true
                let resuming = waiters
                waiters = []
                lock.unlock()
                resuming.forEach { $0.resume() }
            }
        }

        final class Counter {
            private let lock = NSLock()
            private var storage = 0
            func increment() {
                lock.lock()
                storage += 1
                lock.unlock()
            }
            var value: Int {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            func wait(until target: Int) async -> Bool {
                for _ in 0..<200 {
                    if value >= target { return true }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return value >= target
            }
        }

        final class ModelOptionsProbe {
            var profileModelOptions: [String: ModelOptions] = [:]
            var profileModelOptionsError: [String: String] = [:]
            var profileModelLoads: [String: Task<Void, Never>] = [:]
            var profileModelLoadTokens: [String: UUID] = [:]
            var modelOptions: ModelOptions?
            var modelOptionsError: String?
            var bot = BotConfigurationProbe()
            var roster: RosterProbe?
            var homeLoadCalls = 0

            func loadModelOptions(refresh: Bool = false) async { homeLoadCalls += 1 }

        \#(methods)
        }

        \#(main)
        """#
    }

    @Test func foreignModelOptionsFailureRefreshAndStaleLoad() async throws {
        let workspace = try AppProbe.source("App/Model/BotWorkspace.swift")
        let load = try AppProbe.declaration(in: workspace, signature: "    func loadModelOptions(for profile: String?, refresh: Bool = false) async {")
        let isForeign = try AppProbe.declaration(in: workspace, signature: "    private func isForeign(_ profile: String?) -> Bool {")
        let modelOptions = try AppProbe.declaration(in: workspace, signature: "    func modelOptions(for profile: String?) -> ModelOptions? {")

        let main = #"""
        let failureProbe = ModelOptionsProbe()
        let failureRoster = RosterProbe()
        failureRoster.isConnected = true
        failureRoster.handler = { _, _, _ in throw ProbeError("gateway offline") }
        failureProbe.roster = failureRoster
        let failureSemaphore = DispatchSemaphore(value: 0)
        Task {
            await failureProbe.loadModelOptions(for: "alt")
            failureSemaphore.signal()
        }
        failureSemaphore.wait()
        precondition(failureProbe.profileModelOptions["alt"] == nil)
        precondition(
            failureProbe.profileModelOptionsError["alt"] == "gateway offline",
            "foreign failure had no error: \(String(describing: failureProbe.profileModelOptionsError))"
        )

        let offlineProbe = ModelOptionsProbe()
        let offlineRoster = RosterProbe()
        offlineRoster.isConnected = false
        offlineProbe.roster = offlineRoster
        let offlineSemaphore = DispatchSemaphore(value: 0)
        Task {
            await offlineProbe.loadModelOptions(for: "alt")
            offlineSemaphore.signal()
        }
        offlineSemaphore.wait()
        precondition(
            offlineProbe.profileModelOptionsError["alt"] == "Mac isn't connected.",
            "offline foreign profile showed wrong error: \(String(describing: offlineProbe.profileModelOptionsError))"
        )

        let signInProbe = ModelOptionsProbe()
        let signInRoster = RosterProbe()
        signInRoster.isConnected = false
        signInRoster.isSignInRequired = true
        signInProbe.roster = signInRoster
        let signInSemaphore = DispatchSemaphore(value: 0)
        Task {
            await signInProbe.loadModelOptions(for: "alt")
            signInSemaphore.signal()
        }
        signInSemaphore.wait()
        precondition(
            signInProbe.profileModelOptionsError["alt"] == "Sign in required",
            "sign-in-required foreign profile showed wrong error: \(String(describing: signInProbe.profileModelOptionsError))"
        )

        let raceProbe = ModelOptionsProbe()
        let raceRoster = RosterProbe()
        raceProbe.roster = raceRoster
        let gateA = Gate()
        let gateB = Gate()
        let nonRefreshRequests = Counter()
        let refreshRequests = Counter()
        raceRoster.handler = { _, params, _ in
            let isRefresh = params["refresh"] == .bool(true)
            if isRefresh {
                refreshRequests.increment()
                await gateB.wait()
                return .object(["models": .array([.string("refreshed")])])
            } else {
                nonRefreshRequests.increment()
                await gateA.wait()
                return .object(["models": .array([.string("stale")])])
            }
        }
        let raceSemaphore = DispatchSemaphore(value: 0)
        Task {
            let first = Task { await raceProbe.loadModelOptions(for: "alt") }
            let firstStarted = await nonRefreshRequests.wait(until: 1)
            precondition(firstStarted, "first model load did not start")
            let second = Task { await raceProbe.loadModelOptions(for: "alt", refresh: true) }
            let sawRefresh = await refreshRequests.wait(until: 1)
            precondition(sawRefresh && refreshRequests.value == 1, "refresh was swallowed by the in-flight load")
            gateA.open()
            await first.value
            precondition(
                raceProbe.profileModelOptions["alt"] == nil,
                "stale load wrote cache: \(String(describing: raceProbe.profileModelOptions))"
            )
            precondition(
                raceProbe.profileModelLoads["alt"] != nil,
                "stale load cleared the newer task slot"
            )
            gateB.open()
            await second.value
            precondition(
                raceProbe.profileModelOptions["alt"] == ModelOptions(models: ["refreshed"]),
                "refreshed options were not kept"
            )
            precondition(
                raceProbe.profileModelLoads["alt"] == nil,
                "task slot not cleaned after the latest load"
            )
            raceSemaphore.signal()
        }
        raceSemaphore.wait()
        print("model options behavior ok")
        """#

        let output = try AppProbe.run(
            Self.modelOptionsProgram(
                methods: [load, isForeign, modelOptions].joined(separator: "\n\n"),
                main: main
            )
        )
        #expect(output.contains("model options behavior ok"))
    }

    @Test func foreignModelOptionsErrorIsExposedPerProfile() async throws {
        let workspace = try AppProbe.source("App/Model/BotWorkspace.swift")
        let isForeign = try AppProbe.declaration(in: workspace, signature: "    private func isForeign(_ profile: String?) -> Bool {")
        let errorAccessor = try AppProbe.declaration(in: workspace, signature: "    func modelOptionsError(for profile: String?) -> String? {")

        let main = #"""
        let probe = ModelOptionsProbe()
        probe.profileModelOptionsError["alt"] = "offline"
        probe.modelOptionsError = "home error"
        precondition(probe.modelOptionsError(for: "alt") == "offline")
        precondition(probe.modelOptionsError(for: "default") == "home error")
        precondition(probe.modelOptionsError(for: nil) == "home error")
        print("model options error accessor ok")
        """#
        let output = try AppProbe.run(
            Self.modelOptionsProgram(
                methods: [isForeign, errorAccessor].joined(separator: "\n\n"),
                main: main
            )
        )
        #expect(output.contains("model options error accessor ok"))
    }

    #if os(macOS)
    @Test func macTranscriptBuildsTheWholeEarlierPageInBatches() throws {
        let source = try AppProbe.source("App/Views/Chat/TranscriptView.swift")
        let program = #"""
        import SwiftUI
        typealias TranscriptItem = String
        \#(try AppProbe.declaration(in: AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/Transcript.swift"),
                                    signature: "public enum TranscriptWindow"))
        enum MarkdownCache { static func prewarm(_ answers: [String]) async {} }
        @MainActor enum NextFrame { static func run(_ action: () -> Void) { action() } }
        final class ConversationModel {
            var rows = (0...14).map(String.init)
            var hasEarlierMessages = false, isLoadingEarlier = false
            var searchFocus: String?, findText: String?
            func displayID(for item: String) -> String { item }
            static func answers(in items: ArraySlice<String>) -> [String] { Array(items) }
            func loadEarlier() async -> Bool { false }
        }
        @propertyWrapper final class Box<T> {
            var wrappedValue: T
            init(wrappedValue: T) { self.wrappedValue = wrappedValue }
        }
        @MainActor struct Transcript {
            struct TranscriptWarmRestore {}
            enum TranscriptCollection { enum Destination {} }
            final class TranscriptCollectionScroll { func move(to destination: TranscriptCollection.Destination) {} }
            \#(try AppProbe.declaration(in: AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/Transcript.swift"),
                                        signature: "public struct TranscriptDisclosureFollow"))
            \#(try AppProbe.declaration(in: source, signature: "final class EdgeTracker"))
            \#(try AppProbe.declaration(in: source, signature: "private func showEarlier()"))
            static let logsScroll = false, loadingRoom: CGFloat = 50
            let edge = EdgeTracker(), conversation = ConversationModel()
            let residentScroll = TranscriptCollectionScroll()
            let hold = Hold()
            struct Hold { var view: Hold? { self }; var window: Int? { 1 } }
            var voiceOver = false, redirect = false, settled = true, isFollowing = false, isGliding = false
            var keepsTop = false, isScrolledByHand = true, flashKey: String?
            var send = false, reload = false, catchUp = false
            @Box var isPrepending = false
            var isAppending = false
            @Box var aboveRoom: CGFloat = 0
            @Box var heldKey: String? = nil
            @Box var start: String? = "10"
            @Box var inserted: [String] = []
            var firstShownKey: String? {
                get { start }
                nonmutating set {
                    inserted.append((newValue ?? "-") + "@" + (heldKey ?? "-"))
                    start = newValue
                    if inserted.count == 1 {
                        conversation.rows.insert("older", at: 0)
                        if redirect { start = "1" }
                        if send { edge.landing = true }
                        if reload { conversation.rows.remove(at: 6) }
                        if catchUp { edge.visibleTop = 55 }
                    }
                }
            }
            func firstShownIndex(in all: [String]) -> Int { all.firstIndex(of: start!)! }
            func pageStart(in all: [String], above: Int) -> Int { 3 }
            func bringBackAbove() {}
            func dropBelow() {}
            func landVoiceOver() {}
            func showEarlierIfNearTop() {}
            func run() async {
                if ProcessInfo.processInfo.environment["ATTACHED"] == "1" { edge.collection = residentScroll }
                edge.container = 800
                edge.visibleTop = 900
                edge.fillsScreen = true
                showEarlier()
                for _ in 0..<200 where isPrepending { try? await Task.sleep(for: .milliseconds(10)) }
                print(inserted.joined(separator: ","), start ?? "-", heldKey == nil && !isPrepending)
            }
        }
        await Transcript().run()
        await Transcript(voiceOver: true).run()
        await Transcript(redirect: true).run()
        await Transcript(isFollowing: true).run()
        await Transcript(send: true).run()
        await Transcript(reload: true).run()
        await Transcript(catchUp: true).run()
        """#
        let resident = try AppProbe.run(program, debugEnvironment: ["ATTACHED": "1"])
        let expected = ["8@10,6@10,4@10,3@10 3 true", "3@10 3 true", "8@10 1 true",
                        "3@10 3 true", "8@10 8 true", "8@10 8 true", "8@10,3@10 3 true"]
        #expect(resident.split(separator: "\n").map(String.init) == expected)
        let fallback = try AppProbe.run(program, debugEnvironment: ["ATTACHED": "0"])
        let baseline = ["3@10 3 true", "3@10 3 true", "3@10 1 true"] + Array(repeating: "3@10 3 true", count: 4)
        #expect(fallback.split(separator: "\n").map(String.init) == baseline)
    }
    #endif

    @Test func skillsLoadsIgnoreStaleTasks() async throws {
        let workspace = try AppProbe.source("App/Model/BotWorkspace.swift")
        let loadSkills = try AppProbe.declaration(in: workspace, signature: "    func loadSkills(for profile: String? = nil, force: Bool = false) async {")
        let loadLegacy = try AppProbe.declaration(in: workspace, signature: "    private func loadSkillsFromLegacy(_ client: HermesClient, address: URL, profile: String) async {")
        let resolved = try AppProbe.declaration(in: workspace, signature: "    private func resolvedSkillsProfile(_ profile: String?) -> String {")
        let normalized = try AppProbe.declaration(in: workspace, signature: "    private static func normalizedProfileName(_ profile: String?) -> String? {")

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        struct ProbeError: Error, LocalizedError {
            var message: String
            init(_ message: String) { self.message = message }
            var errorDescription: String? { message }
        }

        enum HermesError: Error, LocalizedError, Equatable {
            case invalidResponse(String)
            var errorDescription: String? {
                switch self {
                case .invalidResponse(let message): message
                }
            }
        }

        struct Skill: Equatable {
            var name: String
            var enabled = true
        }

        struct SkillCatalog: Equatable {
            var skills: [Skill] = []
            var failure: HermesError?
            var source: URL?
            var isStale = false

            init() {}

            func needsLoad(from address: URL, isOnline: Bool) -> Bool {
                isOnline && (source != address || failure != nil || isStale)
            }

            mutating func received(_ skills: [Skill], from address: URL) {
                self.skills = skills
                failure = nil
                source = address
                isStale = false
            }

            mutating func markStale() {
                isStale = true
            }

            mutating func failed(_ error: HermesError, from address: URL) {
                if source != address { skills = [] }
                failure = error
                source = address
            }
        }

        enum BackendDomain { case skills }

        enum BackendRouteDecision { case backend, legacy, missing, needsSignIn }

        enum BackendCapabilities {
            enum Failure {
                case backendUpgradeRequired(domain: BackendDomain, detail: String?)
                case needsSignIn(domain: BackendDomain)

                var localizedDescription: String {
                    switch self {
                    case .backendUpgradeRequired: "Upgrade required"
                    case .needsSignIn: "Sign in required"
                    }
                }
            }
        }

        enum ConnectionProbe {
            case idle
            case online
            var isOnline: Bool { self == .online }
        }

        struct BotProbe {
            var primaryURL: URL?
        }

        final class BackendClient {
            var handler: ((String?) async throws -> [Skill])?
            func skills(profile: String?) async throws -> [Skill] {
                guard let handler else { throw ProbeError("no backend handler") }
                return try await handler(profile)
            }
        }

        final class HermesClient {
            var handler: (() async throws -> [Skill])?
            func skills() async throws -> [Skill] {
                guard let handler else { throw ProbeError("no legacy handler") }
                return try await handler()
            }
        }

        final class RosterProbe {
            let backendClient: BackendClient
            init(backendClient: BackendClient) { self.backendClient = backendClient }
        }

        final class Gate {
            private let lock = NSLock()
            private var waiters: [CheckedContinuation<Void, Never>] = []
            private var opened = false

            func wait() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    lock.lock()
                    if opened {
                        lock.unlock()
                        continuation.resume()
                    } else {
                        waiters.append(continuation)
                        lock.unlock()
                    }
                }
            }

            func open() {
                lock.lock()
                opened = true
                let resuming = waiters
                waiters = []
                lock.unlock()
                resuming.forEach { $0.resume() }
            }
        }

        final class Counter {
            private let lock = NSLock()
            private var storage = 0
            func incrementAndGet() -> Int {
                lock.lock()
                storage += 1
                let value = storage
                lock.unlock()
                return value
            }
            var value: Int {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            func wait(until target: Int) async -> Bool {
                for _ in 0..<200 {
                    if value >= target { return true }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return value >= target
            }
        }

        final class SkillsProbe {
            var skillCatalogsByProfile: [String: SkillCatalog] = [:]
            var loadingSkillsProfiles: Set<String> = []
            var skillLoadTokens: [String: UUID] = [:]
            var skillsGeneration = 0
            var selectedProfile = "selected"
            var connection = ConnectionProbe.idle
            var hasBackendSession = true
            var bot = BotProbe(primaryURL: URL(string: "http://test:9119")!)
            var routeResult: BackendRouteDecision = .backend
            var roster: RosterProbe?
            var client: HermesClient?
            var hasLegacyAPIKey = false
            var recordSuccessCalls = 0
            var recordFailureCalls = 0
            var recordFailureDecision: BackendRouteDecision = .backend
            var skillsAddress: URL { bot.primaryURL ?? URL(string: "hermes://test")! }

            func route(_ domain: BackendDomain) -> BackendRouteDecision { routeResult }
            func recordBackendSuccess(for domain: BackendDomain) { recordSuccessCalls += 1 }
            func recordBackendFailure(_ error: any Error, for domain: BackendDomain) -> BackendRouteDecision {
                recordFailureCalls += 1
                return recordFailureDecision
            }
            func missingDetail(for domain: BackendDomain) -> String? { nil }

        \#(loadSkills)
        \#(loadLegacy)
        \#(resolved)
        \#(normalized)
        }

        let backendProbe = SkillsProbe()
        let backend = BackendClient()
        let backendCalls = Counter()
        let backendGateA = Gate()
        let backendGateB = Gate()
        backend.handler = { _ in
            let call = backendCalls.incrementAndGet()
            if call == 1 {
                await backendGateA.wait()
                return [Skill(name: "old")]
            }
            await backendGateB.wait()
            return [Skill(name: "new")]
        }
        backendProbe.roster = RosterProbe(backendClient: backend)
        let backendSemaphore = DispatchSemaphore(value: 0)
        Task {
            let first = Task { await backendProbe.loadSkills(for: "home") }
            let firstStarted = await backendCalls.wait(until: 1)
            precondition(firstStarted, "first backend skills load did not start")
            precondition(backendProbe.loadingSkillsProfiles.contains("home"))
            backendProbe.skillCatalogsByProfile = [:]
            backendProbe.loadingSkillsProfiles = []
            backendProbe.skillLoadTokens = [:]
            let second = Task { await backendProbe.loadSkills(for: "home") }
            let secondStarted = await backendCalls.wait(until: 2)
            precondition(secondStarted, "second backend skills load did not start")
            precondition(backendProbe.loadingSkillsProfiles.contains("home"))
            backendGateA.open()
            await first.value
            precondition(
                backendProbe.skillCatalogsByProfile["home"] == nil,
                "stale backend load wrote cache: \(String(describing: backendProbe.skillCatalogsByProfile))"
            )
            precondition(
                backendProbe.loadingSkillsProfiles.contains("home"),
                "stale backend load cleared the newer loading flag"
            )
            backendGateB.open()
            await second.value
            precondition(
                backendProbe.skillCatalogsByProfile["home"]?.skills == [Skill(name: "new")],
                "new backend skills were not kept"
            )
            precondition(!backendProbe.loadingSkillsProfiles.contains("home"))
            backendSemaphore.signal()
        }
        backendSemaphore.wait()

        let legacyProbe = SkillsProbe()
        legacyProbe.routeResult = .legacy
        let legacy = HermesClient()
        let legacyCalls = Counter()
        let legacyGateA = Gate()
        let legacyGateB = Gate()
        legacy.handler = {
            let call = legacyCalls.incrementAndGet()
            if call == 1 {
                await legacyGateA.wait()
                return [Skill(name: "legacy-old")]
            }
            await legacyGateB.wait()
            return [Skill(name: "legacy-new")]
        }
        legacyProbe.client = legacy
        let legacySemaphore = DispatchSemaphore(value: 0)
        Task {
            let first = Task { await legacyProbe.loadSkills(for: "legacy") }
            let firstStarted = await legacyCalls.wait(until: 1)
            precondition(firstStarted, "first legacy skills load did not start")
            precondition(legacyProbe.loadingSkillsProfiles.contains("legacy"))
            legacyProbe.skillCatalogsByProfile = [:]
            legacyProbe.loadingSkillsProfiles = []
            legacyProbe.skillLoadTokens = [:]
            let second = Task { await legacyProbe.loadSkills(for: "legacy") }
            let secondStarted = await legacyCalls.wait(until: 2)
            precondition(secondStarted, "second legacy skills load did not start")
            precondition(legacyProbe.loadingSkillsProfiles.contains("legacy"))
            legacyGateA.open()
            await first.value
            precondition(
                legacyProbe.skillCatalogsByProfile["legacy"] == nil,
                "stale legacy load wrote cache: \(String(describing: legacyProbe.skillCatalogsByProfile))"
            )
            precondition(
                legacyProbe.loadingSkillsProfiles.contains("legacy"),
                "stale legacy load cleared the newer loading flag"
            )
            legacyGateB.open()
            await second.value
            precondition(
                legacyProbe.skillCatalogsByProfile["legacy"]?.skills == [Skill(name: "legacy-new")],
                "new legacy skills were not kept"
            )
            precondition(!legacyProbe.loadingSkillsProfiles.contains("legacy"))
            legacySemaphore.signal()
        }
        legacySemaphore.wait()
        print("skills load identity ok")
        """#

        let output = try AppProbe.run(program)
        #expect(output.contains("skills load identity ok"))
    }

    @Test func connectDoesNotStartHooksAfterSocketClosesDuringRefresh() async throws {
        let roster = try AppProbe.source("App/Model/BotRoster.swift")
        let connect = try AppProbe.declaration(in: roster, signature: "    private func connect(generation: Int, quietly: Bool) async {")

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog
        import os

        enum BackendCredential: Equatable {
            case sessionToken(String)
        }

        struct BackendLink: Equatable {
            enum SignIn: Equatable { case automatic, token, password }
            var url: URL?
            var signIn: SignIn = .automatic
            init(url: URL? = nil, signIn: SignIn = .automatic) {
                self.url = url
                self.signIn = signIn
            }
        }

        enum HermesError: Error {
            case keychainUnavailable
            var errorDescription: String? { "keychain unavailable" }
        }

        enum CredentialKind { case backendCredential }

        struct Bot {
            var backend: BackendLink?
        }

        final class BotStore {
            func foundNone(_ kind: CredentialKind, for bot: Bot) -> Bool { true }
        }

        final class GatewaySocket {
            var replayEpoch: String? {
                get async { "epoch" }
            }
            func close() async {}
            func keepOpenWhile(_ check: @escaping () async -> Bool) async {
                _ = await check()
            }
        }

        struct BackendCheck {}

        enum BotModeStop: Equatable {
            case refused
            static func after(_ check: BackendCheck, signInRefused: Bool, tokenNotFound: Bool) -> BotModeStop? {
                nil
            }
        }

        actor BackendClient {
            enum Failure: Error, Equatable {
                case signInRequired
                case tokenNotFound
                case other
            }

            var credential: BackendCredential?
            var isRefused = false
            private let socket: GatewaySocket

            init(credential: BackendCredential?, socket: GatewaySocket) {
                self.credential = credential
                self.socket = socket
            }

            func discoverSessionToken() async throws -> String { "token" }
            func connectGatewaySocket() async throws -> GatewaySocket { socket }
            func check() async throws -> BackendCheck { BackendCheck() }
        }

        final class Activity {
            func rosterConnected() {}
        }

        final class Hook {
            var connectedCalls = 0
            func connected() { connectedCalls += 1 }
        }

        final class WidgetsHook {
            var socketConnectedCalls = 0
            func socketConnected() { socketConnectedCalls += 1 }
        }

        final class GroupRooms {
            var connectedCalls = 0
            func connected() { connectedCalls += 1 }
        }

        final class ConversationModel {
            func botChatReconnected() {}
            func reconnectedOutOfSight() {}
        }

        struct WorkspaceConnection {
            var isFailed = false
        }

        final class Workspace {
            var bot = Bot(backend: BackendLink(url: URL(string: "http://workspace.test")!))
            let activity = Activity()
            let projects = Hook()
            let unread = Hook()
            let plugins = Hook()
            let setup = Hook()
            let widgets = WidgetsHook()
            var connection = WorkspaceConnection()
            var currentConversation: ConversationModel?

            func gatewayAnswers() async -> Bool { false }
            func transcriptSocketInstalled() {}
            func refreshSessions() async {}
            func connect(quietly: Bool) async {}
        }

        enum ConnectionLog {
            static let logger = Logger(subsystem: "probe", category: "probe")
        }

        enum LaunchTrace {
            static func mark(_ title: String) {}
        }

        final class RosterProbe {
            var promptHistoryEpoch: UInt64 = 0
            enum State: Equatable {
                case idle
                case connecting
                case online(version: String?)
                case signInRequired(String?)
                case failed(String)

                var isOnline: Bool {
                    if case .online = self { true } else { false }
                }
                var isFailed: Bool {
                    if case .failed = self { true } else { false }
                }
            }

            var state: State = .idle
            var link = BackendLink()
            var client: BackendClient
            let botID = UUID()
            let store = BotStore()
            var workspace: Workspace?
            var socket: GatewaySocket?
            var connectGeneration = 1
            var isTornDown = false
            var isInBackground = false
            var isPaused = false
            var version: String?
            var versionEpoch: String?
            var connectStartedAt: Date?
            var connectedAt: Date?
            var droppedAt: Date?
            var reconnectTask: Task<Void, Never>?
            var allConversations: [ConversationModel] = []
            let groupRooms = GroupRooms()
            var pollStarted = 0
            var refreshCalls = 0
            var refreshAction: (() async -> Void)?

            init(client: BackendClient) {
                self.client = client
            }

            private func savedCredential() -> BackendCredential? { nil }
            private static func makeClient(botID: UUID, link: BackendLink, credential: BackendCredential, store: BotStore) -> BackendClient {
                fatalError("unused")
            }
            private func watchForStartingHermes(generation: Int) {}
            private func endStartingWatch() {}
            private func socketStalled(_ socket: GatewaySocket) async {}
            private func readVersion(generation: Int, epoch: String?) {}
            private func resumeConnectedWaiters() {}
            private func endPause() {}
            private func startPump(_ socket: GatewaySocket) {}
            private func startPolling() { pollStarted += 1 }
            private func stopTrying(_ stop: BotModeStop) {}
            private func backendAsksForSignIn() async -> Bool { false }
            private func handleConnectFailure(_ error: any Error) {}
            private static func mayNeedPassword(_ error: any Error) -> Bool { false }
            private static func mayBeWrongServer(_ error: any Error) -> Bool { false }
            private func refresh() async {
                refreshCalls += 1
                await refreshAction?()
            }

        \#(connect)
            func runConnect(generation: Int) async {
                await connect(generation: generation, quietly: false)
            }
        }

        let socket = GatewaySocket()
        let client = BackendClient(credential: .sessionToken("token"), socket: socket)
        let probe = RosterProbe(client: client)
        let workspace = Workspace()
        probe.workspace = workspace
        probe.refreshAction = {
            probe.socket = nil
            probe.state = .connecting
        }
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            await probe.runConnect(generation: 1)
            semaphore.signal()
        }
        semaphore.wait()
        precondition(probe.refreshCalls == 1)
        precondition(probe.pollStarted == 0, "polling started after the socket closed")
        precondition(workspace.projects.connectedCalls == 0, "projects hook ran after the socket closed")
        precondition(workspace.unread.connectedCalls == 0, "unread hook ran after the socket closed")
        precondition(workspace.plugins.connectedCalls == 0, "plugins hook ran after the socket closed")
        precondition(workspace.setup.connectedCalls == 0, "setup hook ran after the socket closed")
        precondition(workspace.widgets.socketConnectedCalls == 0, "widgets hook ran after the socket closed")
        precondition(probe.groupRooms.connectedCalls == 0, "group rooms hook ran after the socket closed")
        print("connect socket identity ok")
        """#

        let output = try AppProbe.run(program)
        #expect(output.contains("connect socket identity ok"))
    }

    @Test func phoneQuickPickDoesNotCollapseComposerOrLoopKeyboardOnTransientKeyboardHide() throws {
        let chat = try AppProbe.source("App/Views/Chat/ChatScreen.swift")
        let transcript = try AppProbe.source("App/Views/Chat/TranscriptView.swift")
        let modelPicker = try AppProbe.source("App/Views/Chat/ModelPicker.swift")
        let collapse = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/ComposerCollapse.swift")

        // Production collapse state machine must gate active composer interactions and govern
        // keyboard/focus/explicit-dismiss/renewed-scroll lifecycle.
        #expect(collapse.contains("public var isInteracting: Bool"))
        #expect(collapse.contains("public struct Expansion: Equatable, Sendable"))
        #expect(collapse.contains("!state.isInteracting"))

        // ChatScreen must route CollapseKeyboardBehaviour through ComposerCollapse.Expansion
        // rather than unconditionally clearing userExpanded when focus drops / keyboard hides.
        let behaviour = try AppProbe.declaration(in: chat, signature: "private struct CollapseKeyboardBehaviour: ViewModifier")
        #expect(!behaviour.contains("if !composerFocused { userExpandedComposer = false }"))
        #expect(!behaviour.contains("if !focused, !keyboardVisible, userExpandedComposer { userExpandedComposer = false }"))
        #expect(behaviour.contains("keyboardWillShow()"))
        #expect(behaviour.contains("keyboardDidHide()"))
        #expect(chat.contains("collapseExpansion.explicitDismiss()"))
        #expect(chat.contains("collapseExpansion.renewedScroll()"))

        // TranscriptView must forward isInteracting into ComposerCollapse.State and report
        // renewed scrolling / bottom return so userExpanded never gets stuck.
        #expect(transcript.contains("isInteracting: collapseContext.isInteracting"))
        #expect(transcript.contains("onRenewedScroll"))

        // PhoneModelPickerAnchor must report active interaction across Quick Pick, Search/Favorites
        // handoffs, and pending refocus before dropping keyboard focus, and guard host teardown.
        let anchor = try AppProbe.declaration(in: modelPicker, signature: "struct PhoneModelPickerAnchor: ViewModifier")
        #expect(anchor.contains("onInteractionChange"))
        #expect(anchor.contains("picker.isInteracting || refocus"))
        #expect(anchor.contains("isAnchorMounted"))
    }

    @Test func phoneSplitMediaPickersSurviveTransientKeyboardHideAndImportOnce() throws {
        let composer = try AppProbe.source("App/Views/Composer/ComposerView.swift")
        let followUp = try AppProbe.source("App/Views/Composer/FollowUpComposer.swift")
        let collapse = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/ComposerCollapse.swift")

        // Keep split Photos (.images) and Videos (.videos) presenters from f6c2243f/6debfc5c.
        let libraryPickers = try AppProbe.declaration(in: composer, signature: "private var libraryPickers: some View")
        #expect(libraryPickers.contains("matching: .images"))
        #expect(libraryPickers.contains("matching: .videos"))
        #expect(libraryPickers.contains("maxSelectionCount: 4"))
        #expect(libraryPickers.contains("preferredItemEncoding: .current"))

        // Picker sessions must protect late selection delivery, import at most once, and isolate
        // conversations across Photos, Videos, Files, and Camera.
        #expect(collapse.contains("public struct PickerSession: Equatable, Sendable"))
        #expect(composer.contains("photoPickerSession"))
        #expect(composer.contains("videoPickerSession"))
        #expect(composer.contains("fileImporterSession"))
        #expect(composer.contains("cameraSession"))
        #expect(composer.contains("hasActivePresentation"))
        #expect(composer.contains("onInteractionChange"))

        // Follow-up mode chip must mark its menu active before releasing keyboard focus.
        let modeChip = try AppProbe.declaration(in: followUp, signature: "struct FollowUpModeChip: View")
        let showIdx = try #require(modeChip.range(of: "conversation.showsFollowUpMenu = true")?.lowerBound)
        let focusIdx = try #require(modeChip.range(of: "focused.wrappedValue = false")?.lowerBound)
        #expect(showIdx < focusIdx)
    }

    @Test func macMainWindowClaimsDeepLinksWhileInspectorWindowsStayIndependent() throws {
        let app = try AppProbe.source("App/HermesApp.swift")
        let body = try AppProbe.declaration(in: app, signature: "var body: some Scene")
        let mainWindow = try AppProbe.declaration(in: body, signature: "WindowGroup(id: Self.mainWindow)")
        let inspectorTab = try AppProbe.declaration(in: body, signature: "WindowGroup(\"Inspector\", for: InspectorWindowRef.self)")
        let inspectorPanel = try AppProbe.declaration(in: body, signature: "WindowGroup(\"Inspector\", for: InspectorPanelWindowRef.self)")

        // Main window is first (so SwiftUI opens one when no chats window is open) and claims
        // external links on macOS so an open chats window is reused.
        let mainIdx = try #require(body.range(of: "WindowGroup(id: Self.mainWindow)")?.lowerBound)
        let tabIdx = try #require(body.range(of: "WindowGroup(\"Inspector\", for: InspectorWindowRef.self)")?.lowerBound)
        let panelIdx = try #require(body.range(of: "WindowGroup(\"Inspector\", for: InspectorPanelWindowRef.self)")?.lowerBound)
        #expect(mainIdx < tabIdx)
        #expect(mainIdx < panelIdx)
        #expect(mainWindow.contains(".handlesExternalEvents(preferring: [\"*\"], allowing: [\"*\"])"))

        // Detached Inspector tab and panel windows stay independent and never claim deep links.
        #expect(!inspectorTab.contains(".handlesExternalEvents("))
        #expect(!inspectorPanel.contains(".handlesExternalEvents("))
    }

    /// P1-4, P1-5, P2-1: Runs the real `ConversationModel` draft-stash, failure-restore,
    /// edit-switch, and command-entry methods extracted from `ConversationModel.swift`.
    @Test func realConversationDraftRestoreEditSwitchAndCommandPathsPreserveUserDrafts() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let composerDraftSource = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Composer/ComposerDraft.swift")
        let editQueued = try AppProbe.declaration(in: model, signature: "func editQueued(_ item: QueuedFollowUp)")
        let cancelEditingQueued = try AppProbe.declaration(in: model, signature: "func cancelEditingQueued()")
        let restoreStashedDraft = try AppProbe.declaration(in: model, signature: "private func restoreStashedDraft()")
        let composerDraftProp = try AppProbe.declaration(in: model, signature: "private var composerDraft: ComposerDraft<ImageAttachment, FileAttachment>")
        let restoreDraft = try AppProbe.declaration(in: model, signature: "private func restoreDraft(text: String, images: [ImageAttachment], files: [FileAttachment], error: any Error)")
        let retryRefused = try AppProbe.declaration(in: model, signature: "func retryRefused()")
        let restoreUnsent = try AppProbe.declaration(in: model, signature: "private func restoreUnsent(_ text: String, passages: [QuotedReply.Passage] = [])")
        let beginEditing = try AppProbe.declaration(in: model, signature: "func beginEditing(_ entry: UserEntry)")
        let beginCommand = try AppProbe.declaration(in: model, signature: "func beginCommand(_ name: String) -> Bool")
        let finishQueuedEditForCommand = try AppProbe.declaration(in: model, signature: "private func finishQueuedEditForCommand(prefillsComposer: Bool) -> Bool")
        let composerView = try AppProbe.source("App/Views/Composer/ComposerView.swift")
        let choose = try AppProbe.declaration(in: composerView, signature: "private func choose(_ choice: SlashChoice)")
        #expect(choose.contains("conversation.beginCommand(info.name)"))
        let runCommandSrc = try AppProbe.declaration(in: model, signature: "func runCommand(_ rawName: String, argument rawArgument: String?)")
        #expect(runCommandSrc.contains("finishQueuedEditForCommand(prefillsComposer: prefillsComposer)"))

        let program = #"""
        import Foundation
        public struct MessageReference: Equatable, Sendable {
            public enum Kind: Equatable, Sendable { case bot, file }
            public var kind: Kind
            public var value: String
            public var location: Int
        }
        public enum MessageParts {
            public static func valid(_ refs: [MessageReference], in text: String) -> [MessageReference] { refs }
            public struct Container: Equatable {
                public var references: [MessageReference] = []
                public var hasStructure: Bool { !references.isEmpty }
            }
        }
        public enum QuotedReply {
            public struct Passage: Hashable, Sendable, Identifiable {
                public let id: String
                public var author: String
                public var quote: String
                public var comment: String
                public var rowID: String
                public init(author: String, quote: String, rowID: String, comment: String = "", id: String = UUID().uuidString) {
                    self.id = id; self.author = author; self.quote = quote; self.rowID = rowID; self.comment = comment
                }
            }
            public struct Parsed { public var quotes: [String]; public var comments: [String] }
            public static func parse(_ text: String) -> Parsed? { nil }
            public struct Draft: Equatable, Sendable {
                public var passages: [Passage]
                public init(_ passages: [Passage] = []) { self.passages = passages }
                public var isEmpty: Bool { passages.isEmpty }
                public mutating func removeAll() { passages = [] }
                public func merging(_ other: Draft) -> Draft {
                    var out = passages
                    for p in other.passages where !out.contains(where: { $0.id == p.id && $0 == p }) { out.append(p) }
                    return Draft(out)
                }
            }
        }
        \#(composerDraftSource.replacingOccurrences(of: "import Foundation", with: ""))
        struct ImageAttachment: Equatable { var id: String }
        struct FileAttachment: Equatable { var id: String }
        struct QueuedFollowUp: Equatable {
            var id = UUID()
            var text: String
            var parts: MessageParts.Container? = nil
            var skills: [String] = []
            var images: [ImageAttachment] = []
            var files: [FileAttachment] = []
            var isHeld = false
        }
        struct EditingQueued { var original: QueuedFollowUp; var index: Int }
        struct UserEntry: Equatable { var id: String; var text: String; var parts: MessageParts.Container? = nil }
        struct QuoteEdit {}
        enum QuoteMemory { static func bind(message: String, passages: [QuotedReply.Passage], localRowID: String, chat: String?) {} }
        enum HermesError: Error, Equatable {
            case refusal(String), invalidResponse(String)
            var isRefusal: Bool { if case .refusal = self { return true }; return false }
            var errorDescription: String? { switch self { case .refusal(let s), .invalidResponse(let s): return s } }
            var refusalOffersRetry: Bool { true }
        }
        struct RefusedNotice { var line: String; var heldItemID: UUID?; var offersRetry: Bool }
        struct ReferenceVocabulary { func references(in text: String) -> [MessageReference] { [] } }

        final class Probe {
            var draft = ""
            var draftReferences: [MessageReference] = []
            var draftCommand: String? = nil
            var replyingTo = QuotedReply.Draft()
            var attachments: [ImageAttachment] = []
            var files: [FileAttachment] = []
            var skills: [String] = []
            var queue: [QueuedFollowUp] = []
            var editingQueued: EditingQueued? = nil
            var editing: UserEntry? = nil
            var quoteEdit: QuoteEdit? = nil
            var stashedDraft: ComposerDraft<ImageAttachment, FileAttachment>? = nil
            var attachmentSteers: [UUID: Int] = [:]
            var pendingUser: String? = nil
            var live: String? = nil
            var isStopping = false
            var isWorking = false
            var isFinishing = false
            var isBotTurnOpen = false
            var turnParts: MessageParts.Container? = nil
            var turnSkills: [String] = []
            var refusedNotice: RefusedNotice? = nil
            var banner: HermesError? = nil
            var inboxKey: String? = "chat-1"
            var referenceVocabulary = ReferenceVocabulary()
            var receipts: [String] = []
            var sentCalls = 0
            var sentQueuedIDs: [UUID] = []

            func discardHandTypedPrompt(submissionID: String) {}
            func openQuoted(_ text: String, localRowID: String? = nil) -> (draft: QuotedReply.Draft, message: String) { (QuotedReply.Draft(), text) }
            func endDelivery() {}
            func resetReadingContinuity() {}
            func sentItem(text: String, images: [ImageAttachment], files: [FileAttachment]) -> QueuedFollowUp {
                QueuedFollowUp(text: text, parts: turnParts, skills: turnSkills, images: images, files: files)
            }
            func animateRows(_ body: () -> Void) { body() }
            func addReceipt(_ text: String, symbol: String) { receipts.append(text) }
            func send() { sentCalls += 1 }
            func sendQueued(_ item: QueuedFollowUp) { sentQueuedIDs.append(item.id) }

            \#(editQueued)
            \#(cancelEditingQueued)
            \#(restoreStashedDraft)
            \#(composerDraftProp)
            \#(restoreDraft)
            \#(retryRefused)
            \#(restoreUnsent)
            \#(beginEditing)
            \#(beginCommand)
            \#(finishQueuedEditForCommand)

            func invokeFinishQueuedEditForCommand(prefillsComposer: Bool) -> Bool {
                finishQueuedEditForCommand(prefillsComposer: prefillsComposer)
            }

            func invokeRestoreDraft(text: String, images: [ImageAttachment] = [], files: [FileAttachment] = [], error: any Error) {
                restoreDraft(text: text, images: images, files: files, error: error)
            }
            func invokeRestoreUnsent(_ text: String, passages: [QuotedReply.Passage] = []) {
                restoreUnsent(text, passages: passages)
            }
        }

        // P1-4a: Restored pure command draft must not be polluted by restoreDraft, and retryRefused must retry held item (not call send() on the command).
        do {
            let p = Probe()
            p.draftCommand = "goal"
            p.turnSkills = ["deploy"]
            p.invokeRestoreDraft(text: "failed msg", error: HermesError.refusal("busy"))
            precondition(p.draftCommand == "goal" && p.draft.isEmpty, "pure command draft polluted: draft='\(p.draft)' cmd=\(String(describing: p.draftCommand))")
            precondition(p.queue.count == 1 && p.queue[0].isHeld && p.queue[0].text == "failed msg" && p.queue[0].skills == ["deploy"], "failed msg not held in queue")
            p.retryRefused()
            precondition(p.sentCalls == 0 && p.sentQueuedIDs == [p.queue[0].id], "retryRefused executed restored command instead of held item")
        }

        // P1-4b: Restored pure skills draft must not be overwritten by restoreDraft.
        do {
            let p = Probe()
            p.skills = ["research"]
            p.turnSkills = ["other"]
            p.invokeRestoreDraft(text: "failed msg", error: HermesError.invalidResponse("err"))
            precondition(p.skills == ["research"] && p.draft.isEmpty, "pure skills draft overwritten: skills=\(p.skills) draft='\(p.draft)'")
            precondition(p.queue.count == 1 && p.queue[0].isHeld && p.queue[0].skills == ["other"], "failed msg not held")
        }

        // P1-4c: Ask Aside / Background failure (`restoreUnsent`) must not pollute pure image/file/skill/command drafts.
        for label in ["image", "file", "skill", "command"] {
            let p = Probe()
            switch label {
            case "image": p.attachments = [ImageAttachment(id: "img1")]
            case "file": p.files = [FileAttachment(id: "clip.mp4")]
            case "skill": p.skills = ["research"]
            case "command": p.draftCommand = "goal"
            default: break
            }
            let comment = QuotedReply.Passage(author: "Hermes", quote: "Q", rowID: "r1", comment: "note")
            p.invokeRestoreUnsent("failed aside", passages: [comment])
            precondition(p.draft.isEmpty, "restoreUnsent polluted \(label) draft")
            precondition(p.queue.count == 1 && p.queue[0].isHeld && p.queue[0].text == "failed aside", "restoreUnsent did not hold failed aside for \(label)")
        }

        // P1-5: Switching from queue edit to history edit (and vice versa) is blocked without losing stashed draft.
        do {
            let p = Probe()
            p.draft = "my draft"
            p.draftCommand = "goal"
            p.attachments = [ImageAttachment(id: "p1")]
            p.skills = ["research"]
            let q = QueuedFollowUp(text: "queued item")
            p.queue = [q]
            p.editQueued(q)
            p.beginEditing(UserEntry(id: "u1", text: "history item"))
            precondition(p.editing == nil && p.editingQueued != nil, "history edit overwrote active queue edit")
            p.cancelEditingQueued()
            precondition(p.draft == "my draft" && p.draftCommand == "goal" && p.attachments == [ImageAttachment(id: "p1")] && p.skills == ["research"],
                         "stashed draft lost after blocked history edit switch")

            // Reverse direction: active history edit blocks starting a queue edit.
            p.draftCommand = nil
            p.beginEditing(UserEntry(id: "u1", text: "history item"))
            precondition(p.editing?.id == "u1")
            p.editQueued(q)
            precondition(p.editingQueued == nil && p.editing?.id == "u1" && p.queue == [q], "queue edit clobbered history edit")
        }

        // P2-1: Command menu / option pick / prefill / command-mode entry during queued edit.
        do {
            let p = Probe()
            let comment1 = QuotedReply.Passage(author: "Hermes", quote: "Ship it", rowID: "r1", comment: "c1")
            let comment2 = QuotedReply.Passage(author: "Hermes", quote: "Ship it", rowID: "r1", comment: "c2")
            p.replyingTo = QuotedReply.Draft([comment1, comment2])
            p.attachments = [ImageAttachment(id: "img1")]
            p.files = [FileAttachment(id: "clip.mp4")]
            p.skills = ["release"]
            let q = QueuedFollowUp(text: "queued item")
            p.queue = [q]
            p.editQueued(q)

            // Entering argument-waiting command mode while editing a queued item is blocked cleanly.
            precondition(!p.beginCommand("goal"), "beginCommand should block during queued edit")
            precondition(p.draftCommand == nil && p.editingQueued != nil, "blocked beginCommand mutated state")

            // A command that would prefill the composer (missing arg for /model) is blocked cleanly.
            precondition(!p.invokeFinishQueuedEditForCommand(prefillsComposer: true), "prefill command should block during queued edit")
            precondition(p.editingQueued != nil && p.stashedDraft != nil, "blocked prefill command dropped edit/stash")

            // Executing a direct menu command (/status) or option pick (/model sonnet) returns the
            // queued item to its slot and restores the full stashed draft (including multi-comments).
            precondition(p.invokeFinishQueuedEditForCommand(prefillsComposer: false))
            precondition(p.editingQueued == nil && p.stashedDraft == nil, "command did not finish queued edit")
            precondition(p.queue == [q], "command dropped queued item instead of returning it")
            precondition(p.attachments == [ImageAttachment(id: "img1")] && p.files == [FileAttachment(id: "clip.mp4")] && p.skills == ["release"] && p.replyingTo.passages == [comment1, comment2],
                         "command failed to restore full stashed draft")
        }

        print("draft probe passed")
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("draft probe passed"))
    }

    /// P1-6 & P2-2: Verifies on the real `BotRoster.refresh()`, `ConversationModel.cancelAll()`,
    /// `botRosterChanged()`, `reloadBotChat()`, and `readForSync()` implementations that:
    /// 1. A late `profiles.list` response arriving after `tearDown()` neither applies/saves cache
    ///    nor wakes a torn-down conversation's placeholder into reloading.
    /// 2. `readForSync()` keeps `attaching: false` across cold-start retries, never calls
    ///    `attachGatewayChat()` or `drainQueueIfIdle`, and awaits follow-up retries before returning.
    @Test func realBotRosterTeardownAndReadForSyncKeepIsolationAndReadOnlySemantics() throws {
        let rosterSource = try AppProbe.source("App/Model/BotRoster.swift")
        let modelSource = try AppProbe.source("App/Model/ConversationModel.swift")
        let coldStartSource = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/BotMode/BotChatColdStart.swift")

        let refresh = try AppProbe.declaration(in: rosterSource, signature: "func refresh() async")
        let apply = try AppProbe.declaration(in: rosterSource, signature: "private func apply(_ fresh: [BotProfile], fromGateway: Bool = true)")
        let loadWaiter = try AppProbe.declaration(in: modelSource, signature: "private final class LoadWaiter")
        let readForSync = try AppProbe.declaration(in: modelSource, signature: "func readForSync() async")
        let reloadBotChat = try AppProbe.declaration(in: modelSource, signature: "fileprivate func reloadBotChat(attaching: Bool = true)")
        let botRosterChanged = try AppProbe.declaration(in: modelSource, signature: "func botRosterChanged(_ bot: BotProfile, previous: BotProfile?)")

        let program = #"""
        import Foundation
        \#(coldStartSource.replacingOccurrences(of: "import Foundation", with: ""))

        enum JSONValue: Equatable {
            case array([JSONValue]), object([String: JSONValue]), string(String), null
            subscript(key: String) -> JSONValue? {
                if case .object(let d) = self { return d[key] }
                return nil
            }
        }
        struct BotSession: Equatable { var id: String; var resolvedID: String { id }; var lastActive: Date? = nil }
        struct BotProfile: Equatable {
            var name: String
            var canonicalSession: BotSession? = nil
            var activitySession: BotSession? = nil
            init(json: JSONValue) { self.name = (json["name"].flatMap { if case .string(let s) = $0 { return s } else { return nil } }) ?? "" }
            init(name: String, canonicalSession: BotSession? = nil) { self.name = name; self.canonicalSession = canonicalSession }
        }
        struct BotChatMark: Equatable { init(_ s: BotSession) {} }
        enum LoadState: Equatable { case idle, loading, loaded, failed(String) }
        struct SessionTranscript { var sessionID: String; var messages: [String] = []; var reachedHeld = true }
        extension SessionTranscript { struct CatchUpIncomplete: Error {} }
        struct KeptCopy { var sessionID: String?; var messages: [String] = [] }
        enum HermesError: Error { static func botMode(_ e: any Error) -> String { "\(e)" } }
        enum LoadTrace { static func begin(_ a: String, _ b: String) {}; static func mark(_ a: String?, _ b: String) {} }
        enum LaunchTrace { static func mark(_ a: String, id: String) {} }
        struct BusyTicket {}
        struct BusySignal {
            mutating func began() -> BusyTicket { BusyTicket() }
            mutating func ended(_ t: BusyTicket) {}
            mutating func answered(_ t: BusyTicket) {}
            mutating func timedOut(_ t: BusyTicket) {}
        }
        struct BackendClient { static func isSlowAnswer(_ e: any Error) -> Bool { false } }
        struct LinkStub { let url = URL(string: "http://127.0.0.1:19119")! }
        final class GroupRoomsStub { var refreshed = 0; func refresh() async { refreshed += 1 } }
        enum RosterCache {
            nonisolated(unsafe) static var saves = 0
            static func save(_ id: UUID, rows: [JSONValue]) { saves += 1 }
        }
        enum RosterState { case offline, failed(String) }
        struct ProbeError: Error {}

        @MainActor
        final class RosterProbe {
            var isTornDown = false
            var socket: Int? = 1
            var isConnected = false
            var connectGeneration = 0
            var busySignal = BusySignal()
            var isBusy = false
            var busySince: Date? = nil
            var hasLoaded = false
            var state: RosterState = .offline
            var cachedRows: [JSONValue] = []
            var botID = UUID()
            var link = LinkStub()
            var groupRooms = GroupRoomsStub()
            var appliedCount = 0
            var retryNowCalls = 0
            var resolveCalls = 0
            var bots: [String: BotProfile] = [:]
            var onRequest: (() async throws -> JSONValue)?
            var onResolve: (() async throws -> String?)?
            var onApply: (([BotProfile]) -> Void)?

            static func describe(_ e: any Error, host: String?) -> String { "\(e)" }
            func updateBusy(_ body: (inout BusySignal) -> Void) { body(&busySignal) }
            func request(_ method: String, _ params: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
                try await onRequest!()
            }
            func apply(_ profiles: [BotProfile]) {
                appliedCount += 1
                onApply?(profiles)
            }
            func retryNow() { retryNowCalls += 1 }
            func bot(named name: String) -> BotProfile? { bots[name] }
            func resolveBotChat(_ name: String) async throws -> String? {
                resolveCalls += 1
                return try await onResolve!()
            }

            \#(refresh)
        }

        @MainActor
        final class ConversationProbe {
            var roster: RosterProbe?
            var botName: String? = "alpha"
            var stableKey: String? = "k"
            var isBotChat = true
            var isTornDown = false
            var sessionID: String? = nil
            var runtimeSessionID: String? = nil
            var loadState: LoadState = .loading
            var loadTask: Task<Void, Never>? = nil
            var fetchToken: UUID? = nil
            var fetchIsAttaching = true
            var backgroundSyncRetryDelays: [Duration] = [.milliseconds(20), .milliseconds(20)]
            var remainingBackgroundSyncAttempts: Int? = nil
            var backgroundSyncChainID: UUID? = nil
            var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
            var isFetching: Bool { fetchToken != nil }
            var fetchAgain = false
            var quietRetry: Task<Void, Never>? = nil
            var quietRetries = 0
            var reconnectGeneration = 0
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var items: [String] = []
            var isWorking = false
            var isFinishing = false
            var live: String? = nil
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil
            var latestFetchedSessionID: String? = nil
            var rowsSessionID: String? = nil
            var switchingToSessionID: String? = nil
            var rawMessages: [String] = []
            var needsReconcile = false
            var checksQueueAfterLoad = false
            var banner: String? = nil
            var reloadAttachingArgs: [Bool] = []
            var attachCalls = 0
            var drainCalls = 0
            var onFetchLatest: ((String) async throws -> SessionTranscript)?

            func reload(attaching: Bool = true) {
                reloadAttachingArgs.append(attaching)
                reloadBotChat(attaching: attaching)
            }
            func keptTranscript() async -> KeptCopy? { nil }
            func showKept(_ k: KeptCopy?) async -> Bool { false }
            func fetchLatest(_ id: String, holding: [String]? = nil) async throws -> SessionTranscript {
                try await onFetchLatest!(id)
            }
            func latest(_ p: SessionTranscript, overKept: KeptCopy?, id: String) async throws -> SessionTranscript { p }
            func showHistoryUnderTurn(_ t: SessionTranscript, read: Int) async {}
            func applyLoaded(_ t: SessionTranscript, startedAt: Int, read: Int, canCommit: (() -> Bool)? = nil) async -> Bool {
                guard canCommit?() ?? true else { return false }
                items = t.messages
                return true
            }
            func settleOutbox() {}
            func settleLostTurn() {}
            func settleUncertainTurn() {}
            func attachGatewayChat() async -> Bool? { attachCalls += 1; return false }
            func drainQueueIfIdle(afterLoad: Bool) { drainCalls += 1 }
            func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool { false }
            func isQuietlyRetryable(_ error: any Error) -> Bool { false }
            var keptFromBefore: [String] = []

            \#(loadWaiter)
            \#(readForSync)
            \#(reloadBotChat.replacingOccurrences(of: "fileprivate ", with: ""))
            \#(botRosterChanged)
        }

        Task { @MainActor in
            // P1-6: Late profiles.list response after tearDown() must NOT apply, save cache, or restart a torn-down conversation.
            do {
                RosterCache.saves = 0
                let roster = RosterProbe()
                let conv = ConversationProbe()
                conv.roster = roster
                conv.loadState = .loading
                roster.onApply = { profiles in
                    if let first = profiles.first {
                        conv.botRosterChanged(first, previous: nil)
                    }
                }
                var resumeRequest: CheckedContinuation<JSONValue, Never>?
                roster.onRequest = {
                    await withCheckedContinuation { cont in resumeRequest = cont }
                }
                let refreshTask = Task { await roster.refresh() }
                while resumeRequest == nil { await Task.yield() }

                // Teardown occurs while profiles.list is in flight.
                roster.isTornDown = true
                roster.connectGeneration += 1
                roster.socket = nil
                conv.isTornDown = true
                conv.loadTask?.cancel()
                conv.fetchToken = nil
                conv.quietRetry = nil

                resumeRequest?.resume(returning: .object(["profiles": .array([.object(["name": .string("alpha")])])]))
                await refreshTask.value

                precondition(roster.appliedCount == 0, "P1-6: late refresh applied after tearDown")
                precondition(RosterCache.saves == 0, "P1-6: late refresh saved RosterCache after tearDown")
                precondition(conv.reloadAttachingArgs.isEmpty, "P1-6: torn-down conversation reloaded")

                // Even if botRosterChanged is invoked directly on a torn-down conversation, it must not reload.
                conv.botRosterChanged(BotProfile(name: "alpha", canonicalSession: BotSession(id: "s1")), previous: nil)
                precondition(conv.reloadAttachingArgs.isEmpty, "P1-6: direct botRosterChanged woke torn-down placeholder")
            }

            // P2-2: readForSync() keeps attaching == false across cold-start failure + reconnect retry,
            // never calls attachGatewayChat or drainQueueIfIdle, and waits until the retry completes.
            do {
                let roster = RosterProbe()
                roster.isConnected = false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s1"))
                let conv = ConversationProbe()
                conv.roster = roster
                conv.sessionID = "s1"
                conv.loadState = .idle
                var attempt = 0
                roster.onResolve = { "s1" }
                conv.onFetchLatest = { id in
                    attempt += 1
                    if attempt == 1 {
                        // Reconnect happens while first readForSync fetch is in flight, then attempt 1 fails.
                        roster.isConnected = true
                        conv.reconnectGeneration += 1
                        throw ProbeError()
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                    return SessionTranscript(sessionID: id, messages: ["synced"])
                }
                await conv.readForSync()
                precondition(attempt == 2, "P2-2: readForSync returned before retry completed (attempt=\(attempt))")
                precondition(conv.items == ["synced"], "P2-2: readForSync did not apply synced messages")
                precondition(conv.reloadAttachingArgs == [false, false], "P2-2: retry upgraded attaching: \(conv.reloadAttachingArgs)")
                precondition(conv.attachCalls == 0, "P2-2: readForSync called attachGatewayChat")
                precondition(conv.drainCalls == 0, "P2-2: readForSync drained queue")
                precondition(roster.retryNowCalls == 0, "P2-2: background readForSync woke socket via retryNow")
            }

            print("coldstart teardown+sync probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("coldstart teardown+sync probe passed"))
        #expect(apply.contains("guard !isTornDown else { return }"))
    }

    /// P1-1, P1-3 (static 353-row + mid-prepare cancel + UI auto-continue), P1-A, P1-B:
    /// Compiles and executes the REAL `SessionTranscript`, `SessionBranch`, and `ConversationModel`
    /// methods (`loadEarlier`, `loadAllEarlier`, `fetchLatest`, `reload`, `reloadBotChat`,
    /// `settleOutbox`, `applyLoaded`, `retriesQuietly`) end-to-end.
    @Test func realConversationPagingAndFetchLatestPreserveBoundariesCancelAndOutbox() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let transcriptView = try AppProbe.source("App/Views/Chat/TranscriptView.swift")
        let sessionModels = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift")
        let sessionBranch = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/SessionBranch.swift")
        let submitCheck = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/SubmitCheck.swift")
        let coldStart = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/BotMode/BotChatColdStart.swift")

        let sessionTranscriptDecl = try AppProbe.declaration(in: sessionModels, signature: "public struct SessionTranscript: Sendable")
        let loadEarlier = try AppProbe.declaration(in: model, signature: "func loadEarlier() async -> Bool")
        let startsWhere = try AppProbe.declaration(in: model, signature: "private func startsWhere(_ rows: [SessionMessage]) -> Bool")
        let loadAllEarlier = try AppProbe.declaration(in: model, signature: "private func loadAllEarlier() async -> Bool")
        let fetchLatest = try AppProbe.declaration(in: model, signature: "private func fetchLatest(_ id: String, holding kept: [SessionMessage]? = nil) async throws -> SessionTranscript")
        let reload = try AppProbe.declaration(in: model, signature: "func reload(attaching: Bool)")
        let reloadBotChat = try AppProbe.declaration(in: model, signature: "fileprivate func reloadBotChat(attaching: Bool = true)")
        let isQuietlyRetryable = try AppProbe.declaration(in: model, signature: "private func isQuietlyRetryable(_ error: any Error) -> Bool")
        let retriesQuietly = try AppProbe.declaration(in: model, signature: "private func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool")
        let fold = try AppProbe.declaration(in: model, signature: "private func fold(_ transcript: SessionTranscript) -> FoldedPage")
        let commitPage = try AppProbe.declaration(in: model, signature: "private func commitPage(_ transcript: SessionTranscript, _ page: FoldedPage,")
        let merge = try AppProbe.declaration(in: model, signature: "private func merge(_ transcript: SessionTranscript) -> [SessionMessage]?")
        let applyLoaded = try AppProbe.declaration(in: model, signature: "private func applyLoaded(")
        let botRosterChanged = try AppProbe.declaration(in: model, signature: "func botRosterChanged(_ bot: BotProfile, previous: BotProfile?)")
        let settleOutbox = try AppProbe.declaration(in: model, signature: "private func settleOutbox()")
        let showEarlier = try AppProbe.declaration(in: transcriptView, signature: "private func showEarlier()")

        // UI auto-continue condition: TranscriptView.showEarlier() must ONLY auto-reenter when
        // `loadEarlier()` reported progress, preventing infinite request loops while allowing
        // subsequent manual retries.
        #expect(showEarlier.contains("let progressed = await conversation.loadEarlier()"))
        #expect(showEarlier.contains("if progressed { showEarlier() }"))
        #expect(showEarlier.contains("if progressed { showEarlierIfNearTop() }"))
        let cancelAllSrc = try AppProbe.declaration(in: model, signature: "func cancelAll()")
        #expect(cancelAllSrc.contains("loadEarlierTask?.cancel()"))
        let fetchPageSrc = try AppProbe.declaration(in: model, signature: "private func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript")
        #expect(fetchPageSrc.contains("guard !isTornDown, !Task.isCancelled else { throw CancellationError() }"))

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        public enum JSONValue: Equatable, Sendable { case string(String), number(Double), bool(Bool), null }
        public struct ToolCall: Equatable, Sendable { public var id: String; public var name: String; public var arguments: String }
        public enum MessageContent: Equatable, Sendable {
            case text(String)
            public var text: String { switch self { case .text(let s): return s } }
        }
        public struct SessionMessage: Equatable, Sendable {
            public var id: Int?
            public var role: String
            public var content: MessageContent
            public var toolCalls: [ToolCall] = []
            public var toolCallID: String? = nil
            public var timestamp: Date? = nil
            public var displayKind: String? = nil
            public var isWaitingInQueue: Bool = false

            public func isSameMessage(as other: SessionMessage) -> Bool {
                if let a = id, let b = other.id, a == b { return true }
                guard let a = timestamp, let b = other.timestamp,
                      abs(a.timeIntervalSince(b)) < 0.001,
                      role == other.role,
                      content == other.content,
                      toolCallID == other.toolCallID,
                      toolCalls.map(\.id) == other.toolCalls.map(\.id) else { return false }
                return true
            }
        }
        public enum TranscriptBuilder {
            public static func messageID(_ id: Int) -> String { "m\(id)" }
            public static func turnID(_ id: Int) -> String { "tm\(id)" }
            public static func rowID(_ message: SessionMessage) -> String? {
                guard let id = message.id else { return nil }
                return message.role == "user" ? "m\(id)" : "tm\(id)"
            }
        }
        \#(sessionTranscriptDecl)
        \#(sessionBranch.replacingOccurrences(of: "import Foundation", with: ""))
        \#(coldStart.replacingOccurrences(of: "import Foundation", with: ""))

        enum LoadState: Equatable { case idle, loading, loaded, failed(HermesError) }
        enum HermesError: Error, Equatable {
            case notFound(message: String?)
            case invalidResponse(String)
            static func botMode(_ e: any Error) -> HermesError { .invalidResponse("\(e)") }
        }
        enum BackendClient {
            enum Failure: Error { case http(Int, String?) }
            static func isSlowAnswer(_ e: any Error) -> Bool { false }
            static func isUnroutedPath(_ s: String) -> Bool { false }
        }
        enum LoadTrace { static func begin(_ a: String, _ b: String) {}; static func mark(_ a: String?, _ b: String) {} }
        enum ConnectionLog {
            static let logger = Logger(subsystem: "probe", category: "test")
        }
        enum TranscriptCache { struct Entry { var sessionID: String; var messages: [SessionMessage] } }
        struct QueuedFollowUp: Equatable {
            enum Note { case mayHaveArrived }
            var text: String
            var isHeld = false
            var note: Note? = nil
        }
        struct KeptOutboxItem { var message: QueuedFollowUp; var sentAt: Date; var knownNewestID: Int? }
        \#(submitCheck.replacingOccurrences(of: "import Foundation", with: ""))
        struct BotSession: Equatable { var id: String; var resolvedID: String { id }; var lastActive: Date? = nil }
        struct BotProfile: Equatable { var name: String; var canonicalSession: BotSession? = nil; var activitySession: BotSession? = nil }
        struct BotChatMark: Equatable { init(_ s: BotSession) {} }
        struct WorkspaceStub { var client: Int? = 1 }

        final class RosterStub: @unchecked Sendable {
            var isConnected = true
            var bots: [String: BotProfile] = [:]
            var onResolve: (() async throws -> String?)?
            func bot(named name: String) -> BotProfile? { bots[name] }
            func retryNow() {}
            func resolveBotChat(_ name: String) async throws -> String? {
                if let onResolve { return try await onResolve() }
                return bots[name]?.canonicalSession?.resolvedID
            }
        }

        @MainActor
        final class Probe {
            private struct FoldedPage {
                var messages: [SessionMessage]
                var hasEarlier: Bool
                var changed: Bool
            }

            var isTornDown = false
            var isBotChat = false
            var botName: String? = nil
            var roster: RosterStub? = nil
            var workspace: WorkspaceStub? = WorkspaceStub()
            var canUseBackend = false
            var canLoadTranscript = true
            var usesGateway = false
            var stableKey: String? = "k"
            var sessionID: String? = "s1"
            var runtimeSessionID: String? = nil
            var rawMessages: [SessionMessage] = []
            var items: [String] = []
            var turnReceipts: [String] = []
            var hasEarlierMessages = false
            var isLoadingEarlier = false
            var isWorking = false
            var isFinishing = false
            var live: String? = nil
            var loadState: LoadState = .idle
            var banner: HermesError? = nil
            var lastFetchedAt: Date? = nil
            var latestFetchedSessionID: String? = nil
            var rowsSessionID: String? = nil
            var switchingToSessionID: String? = nil
            var isSwitchingBotSession: Bool {
                guard isBotChat, let botName else { return false }
                let loadedID = sessionID ?? rowsSessionID
                if let pending = switchingToSessionID, pending != loadedID { return true }
                guard let canonical = roster?.bot(named: botName)?.canonicalSession?.resolvedID else { return false }
                return loadedID != nil && loadedID != canonical
            }
            var needsReconcile = false
            var sendOnLoad: String? = nil
            var draft = ""
            var waitingChat: String? = nil
            var checksQueueAfterLoad = false
            var quietRetries = 0
            var quietRetry: Task<Void, Never>? = nil
            var loadTask: Task<Void, Never>? = nil
            var loadEarlierTask: Task<Bool, Never>? = nil
            var fetchToken: UUID? = nil
            var fetchIsAttaching = true
            var backgroundSyncRetryDelays: [Duration] = [.milliseconds(20), .milliseconds(20)]
            var remainingBackgroundSyncAttempts: Int? = nil
            var backgroundSyncChainID: UUID? = nil
            var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
            var fetchAgain = false
            var reconnectGeneration = 0
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil
            var keptFromBefore: [KeptOutboxItem] = []
            var queue: [QueuedFollowUp] = []
            var isFetching: Bool { fetchToken != nil }

            var saveCacheCalls = 0
            var rebuildCalls = 0
            var settleOutboxCalls = 0
            var attachCalls = 0
            var attachedSessionIDs: [String?] = []
            var onFetchPage: ((String, Int, Int) async throws -> SessionTranscript)?
            nonisolated(unsafe) static var onPrepare: (([SessionMessage]) async -> [String])? = nil

            func keptTranscript() async -> TranscriptCache.Entry? { nil }
            func showKept(_ kept: TranscriptCache.Entry?) async -> Bool { false }
            func latest(_ page: SessionTranscript, overKept kept: TranscriptCache.Entry?, id: String) async throws -> SessionTranscript { page }
            func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
                try await onFetchPage!(id, limit, offset)
            }
            static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [String] {
                if let onPrepare { return await onPrepare(messages) }
                return messages.map(\.content.text)
            }
            func preloadImages(for built: [String]) async {}
            func rebuild(from messages: [SessionMessage], built: [String]? = nil) {
                rebuildCalls += 1
                rawMessages = messages
                items = built ?? messages.map(\.content.text)
                rowsGeneration += 1
            }
            func saveCache() { saveCacheCalls += 1 }
            func showHistoryUnderTurn(_ t: SessionTranscript, read: Int) async {}
            func send() {}
            func settleLostTurn() {}
            func settleUncertainTurn() {}
            func attachGatewayChat() async -> Bool? { attachCalls += 1; attachedSessionIDs.append(sessionID); return true }
            func askUnheardRun() async {}
            func drainQueueIfIdle(afterLoad: Bool) {}
            func animateRows(_ body: () -> Void) { body() }
            func saveOutbox() { settleOutboxCalls += 1 }
            func reload() { reload(attaching: true) }

            \#(loadEarlier)
            \#(startsWhere)
            \#(loadAllEarlier)
            \#(fetchLatest)
            \#(reload)
            \#(reloadBotChat)
            \#(isQuietlyRetryable)
            \#(retriesQuietly)
            \#(fold)
            \#(commitPage)
            \#(merge)
            \#(applyLoaded)
            \#(settleOutbox)
            \#(botRosterChanged)

            func invokeLoadAllEarlier() async -> Bool { await loadAllEarlier() }
            func invokeFetchLatest(_ id: String) async throws -> SessionTranscript { try await fetchLatest(id) }
            func invokeApplyLoaded(_ transcript: SessionTranscript, startedAt fetchGeneration: Int? = nil) async {
                _ = await applyLoaded(transcript, startedAt: fetchGeneration, read: beginHistoryRead())
            }
        }

        let sameTime = Date(timeIntervalSince1970: 1_790_000_555)
        func row(_ id: Int, _ text: String, at time: Date? = nil) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: time ?? Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        actor SyncGate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false

            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }
            func enterAndSuspend() async {
                didEnter = true
                entered?.resume()
                entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }
            func resumeSuspended() {
                didRelease = true
                release?.resume()
                release = nil
            }
        }

        Task { @MainActor in
            // 1. P1-1: Real ConversationModel.loadEarlier() + loadAllEarlier() on [153,154,155,4]
            // where independent rows 3 (compacted to 155) and 4 share identical role/time/text.
            // Must preserve all 3 rows above 4 with unique IDs, exact order, and legacy count 3.
            do {
                let p = Probe()
                p.rawMessages = [row(4, "same", at: sameTime)] + (5...152).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.hasEarlierMessages = true
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(
                        sessionID: id,
                        messages: [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime), row(4, "same", at: sameTime)],
                        hasEarlier: false
                    )
                }
                let loadedAll = await p.invokeLoadAllEarlier()
                precondition(loadedAll, "P1-1: loadAllEarlier failed")
                precondition(!p.hasEarlierMessages, "P1-1: hasEarlierMessages stayed true")
                let expectedIDs = [153, 154, 155] + Array(4...152)
                precondition(p.rawMessages.compactMap(\.id) == expectedIDs,
                             "P1-1: unexpected row order/IDs: \(p.rawMessages.prefix(4).compactMap(\.id))")
                precondition(Set(p.rawMessages.compactMap(\.id)).count == p.rawMessages.count,
                             "P1-1: duplicate IDs in combined transcript")
                let branch = SessionBranch.decide(at: .before("m4"), in: p.rawMessages, authority: false, loadedAll: loadedAll)
                precondition(branch == .legacy(count: 3), "P1-1: expected legacy count 3, got \(branch)")
            }

            // 2. P1-3: Mid-prepare cancellation in real ConversationModel.loadEarlier() (using
            // explicit continuation handshake) must NOT mutate hasEarlierMessages, rebuild, or saveCache.
            do {
                let p = Probe()
                p.rawMessages = (4...153).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.hasEarlierMessages = true
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: [row(1, "m1"), row(2, "m2"), row(3, "m3"), row(4, "m4")], hasEarlier: false)
                }
                let gate = SyncGate()
                Probe.onPrepare = { msgs in
                    await gate.enterAndSuspend()
                    return msgs.map(\.content.text)
                }
                let task = Task { await p.loadEarlier() }
                await gate.waitUntilEntered()
                task.cancel()
                await gate.resumeSuspended()
                let progressed = await task.value
                Probe.onPrepare = nil
                precondition(!progressed, "P1-3 cancel: mid-prepare cancel reported progress")
                precondition(p.hasEarlierMessages, "P1-3 cancel: mid-prepare cancel cleared hasEarlierMessages")
                precondition(p.rebuildCalls == 0, "P1-3 cancel: mid-prepare cancel rebuilt transcript")
                precondition(p.saveCacheCalls == 0, "P1-3 cancel: mid-prepare cancel saved cache")
            }

            // 3. P1-3 UI auto-continue + manual retry: .incomplete returns false (stopping auto
            // re-entry), keeps hasEarlierMessages == true, and a subsequent manual call succeeds.
            do {
                let p = Probe()
                p.rawMessages = (251...400).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.hasEarlierMessages = true
                var stuck = true
                var fetchCount = 0
                p.onFetchPage = { id, _, _ in
                    fetchCount += 1
                    if stuck {
                        return SessionTranscript(sessionID: id, messages: (251...450).map { row($0, "m\($0)") }, hasEarlier: true)
                    }
                    return SessionTranscript(sessionID: id, messages: (1...250).map { row($0, "m\($0)") }, hasEarlier: false)
                }
                // Simulate TranscriptView.showEarlier() auto-continue loop with real `loadEarlier()`.
                var autoLoopRuns = 0
                while autoLoopRuns < 5 {
                    autoLoopRuns += 1
                    let progressed = await p.loadEarlier()
                    if !progressed { break }
                }
                precondition(autoLoopRuns == 1, "P1-3 UI: auto-continue loop did not stop on non-progress (\(autoLoopRuns))")
                precondition(p.hasEarlierMessages, "P1-3 UI: hasEarlierMessages falsely cleared on incomplete")
                // Manual retry later succeeds once server settles.
                stuck = false
                let retried = await p.loadEarlier()
                precondition(retried && !p.hasEarlierMessages && p.rawMessages.count == 400, "P1-3 UI: manual retry failed")
            }

            // 4. P1-B: Persistent drift exhaustion in real fetchLatest -> reload(attaching: true)
            // must throw CatchUpIncomplete, preserve existing rows & outbox, NOT mark .loaded,
            // NOT update lastFetchedAt, NOT clear needsReconcile, NOT flash error banner.
            do {
                let p = Probe()
                p.sessionID = "s1"
                p.rawMessages = (251...400).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.loadState = .idle
                p.needsReconcile = true
                p.lastFetchedAt = nil
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "already arrived"), sentAt: Date(), knownNewestID: 400)]
                var nextBase = 450
                p.onFetchPage = { id, limit, offset in
                    let start = max(1, nextBase - offset - limit + 1)
                    let end = max(0, nextBase - offset)
                    nextBase += 250 // continuous drift on every fetch
                    let msgs = start <= end ? (start...end).map { row($0, "m\($0)") } : []
                    return SessionTranscript(sessionID: id, messages: msgs, hasEarlier: start > 1)
                }
                // Direct fetchLatest throws CatchUpIncomplete.
                var caughtIncomplete = false
                do {
                    _ = try await p.invokeFetchLatest("s1")
                } catch is SessionTranscript.CatchUpIncomplete {
                    caughtIncomplete = true
                } catch {
                    preconditionFailure("P1-B: unexpected error \(error)")
                }
                precondition(caughtIncomplete, "P1-B: fetchLatest returned stale rows instead of throwing CatchUpIncomplete")

                // Real reload(attaching: true) preserves everything and never runs settleOutbox.
                p.reload(attaching: true)
                await p.loadTask?.value
                p.quietRetry?.cancel()
                precondition(p.lastFetchedAt == nil, "P1-B: drift exhaustion updated lastFetchedAt")
                precondition(p.loadState == .idle, "P1-B: drift exhaustion changed loadState to \(p.loadState)")
                precondition(p.needsReconcile, "P1-B: drift exhaustion cleared needsReconcile")
                precondition(p.banner == nil, "P1-B: drift exhaustion flashed error banner")
                precondition(p.keptFromBefore.count == 1 && p.queue.isEmpty && p.settleOutboxCalls == 0,
                             "P1-B: drift exhaustion settled/re-queued outbox against stale rows")
                precondition(p.rawMessages.count == 150, "P1-B: existing rows were lost")
                precondition(p.quietRetries == 1, "P1-B: foreground drift exhaustion did not schedule quiet retry")
            }

            // 5. P1-B BotChat drift exhaustion + mid-load session switch:
            // (a) BotChat reload whose fetchLatest exhausts drift budget must NOT mark .loaded,
            //     update seenChat/seenActivity, clear needsReconcile, or settle outbox.
            // (b) If sessionID switches to "sess-B" while "sess-A"'s fetchLatest is in flight and
            //     drifts out, "sess-A" must NOT stamp itself back over "sess-B".
            do {
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A", lastActive: Date()))
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = "sess-A"
                p.rawMessages = (251...400).map { row($0, "old-A-\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.loadState = .idle
                p.needsReconcile = true
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "pending"), sentAt: Date(), knownNewestID: 400)]
                var nextBase = 450
                p.onFetchPage = { id, limit, offset in
                    let start = max(1, nextBase - offset - limit + 1)
                    let end = max(0, nextBase - offset)
                    nextBase += 250
                    let msgs = start <= end ? (start...end).map { row($0, "A-\($0)") } : []
                    return SessionTranscript(sessionID: id, messages: msgs, hasEarlier: start > 1)
                }
                p.reload(attaching: true)
                await p.loadTask?.value
                p.quietRetry?.cancel()
                precondition(p.sessionID == "sess-A", "P1-B BotChat: sessionID changed unexpectedly")
                precondition(p.loadState == .idle, "P1-B BotChat: marked loaded on drift exhaustion")
                precondition(p.needsReconcile, "P1-B BotChat: cleared needsReconcile")
                precondition(p.seenChat == nil && p.seenActivity == nil, "P1-B BotChat: updated seen marks on incomplete fetch")
                precondition(p.keptFromBefore.count == 1 && p.queue.isEmpty, "P1-B BotChat: settled outbox on incomplete fetch")

                // (b) Mid-load session switch: session switches from sess-A to sess-B while sess-A's
                // fetchLatest is drifting; sess-A must never stamp itself back over sess-B.
                let p2 = Probe()
                p2.sessionID = "sess-A"
                p2.rawMessages = (251...400).map { row($0, "A-\($0)") }
                p2.items = p2.rawMessages.map(\.content.text)
                p2.loadState = .idle
                p2.needsReconcile = true
                var base2 = 450
                var calls2 = 0
                p2.onFetchPage = { id, limit, offset in
                    calls2 += 1
                    if calls2 == 2 { p2.sessionID = "sess-B" }
                    let start = max(1, base2 - offset - limit + 1)
                    let end = max(0, base2 - offset)
                    base2 += 250
                    let msgs = start <= end ? (start...end).map { row($0, "A-\($0)") } : []
                    return SessionTranscript(sessionID: id, messages: msgs, hasEarlier: start > 1)
                }
                p2.reload(attaching: true)
                await p2.loadTask?.value
                p2.quietRetry?.cancel()
                precondition(p2.sessionID == "sess-B", "P1-B switch: drifted sess-A stamped itself back over sess-B (\(String(describing: p2.sessionID)))")
                precondition(p2.loadState == .idle && p2.needsReconcile, "P1-B switch: drifted load marked loaded")
            }

            // 6. P1-A through real applyLoaded(): held is 1...150 where independent 149 & 150 share
            // role/time/text; late page ending at 149 arriving after rowsGeneration changed is dropped.
            do {
                let p = Probe()
                p.sessionID = "s1"
                let held = (1...148).map { row($0, "m\($0)") } + [row(149, "same", at: sameTime), row(150, "same", at: sameTime)]
                p.rawMessages = held
                p.items = held.map(\.content.text)
                p.rowsGeneration = 5
                let latePage = SessionTranscript(sessionID: "s1", messages: Array(held.prefix(149)), hasEarlier: false)
                await p.invokeApplyLoaded(latePage, startedAt: 4)
                precondition(p.rawMessages.count == 150 && p.rawMessages.last?.id == 150,
                             "P1-A applyLoaded: late page ending at 149 rolled back row 150")
            }

            // 7. P1-B cancellation: cancelling fetchLatest mid-flight (via deterministic gate)
            // throws CancellationError rather than returning stale held rows.
            do {
                let p = Probe()
                p.sessionID = "s1"
                p.rawMessages = (251...400).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.loadState = .idle
                p.needsReconcile = true
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "pending"), sentAt: Date(), knownNewestID: 400)]
                let gate = SyncGate()
                p.onFetchPage = { id, _, _ in
                    await gate.enterAndSuspend()
                    return SessionTranscript(sessionID: id, messages: (421...450).map { row($0, "m\($0)") }, hasEarlier: true)
                }
                let directTask = Task { try await p.invokeFetchLatest("s1") }
                await gate.waitUntilEntered()
                directTask.cancel()
                await gate.resumeSuspended()
                var caughtCancel = false
                do {
                    _ = try await directTask.value
                } catch is CancellationError {
                    caughtCancel = true
                } catch {
                    preconditionFailure("P1-B cancel: unexpected error \(error)")
                }
                precondition(caughtCancel, "P1-B cancel: cancelled fetchLatest returned stale rows instead of throwing CancellationError")
                precondition(p.loadState == .idle && p.needsReconcile && p.keptFromBefore.count == 1 && p.queue.isEmpty,
                             "P1-B cancel: state mutated on cancelled fetch")
            }

            // 8. B2: Partial-overlap stall (+20, +179, then static) and ultra-long static gap on
            // BOTH normal chat and BotChat must never falsely re-queue row 401's outbox item!
            for isBot in [false, true] {
                // 8a. +20, +179, then static: restarts on partial-overlap round exhaustion,
                // connects back to row 400 (bringing row 401), and settles outbox as arrived (not re-queued).
                let p = Probe()
                if isBot {
                    let roster = RosterStub()
                    roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s1", lastActive: Date()))
                    p.isBotChat = true; p.botName = "alpha"; p.roster = roster
                }
                p.sessionID = "s1"
                p.rawMessages = (251...400).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                let row401Time = Date(timeIntervalSince1970: 1_790_000_401)
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "m401"), sentAt: row401Time, knownNewestID: 400)]
                var serverCount = 625
                var calls = 0
                p.onFetchPage = { id, limit, offset in
                    calls += 1
                    let end = max(0, serverCount - offset)
                    let start = max(1, end - limit + 1)
                    let msgs = start <= end ? (start...end).map { row($0, "m\($0)") } : []
                    let res = SessionTranscript(sessionID: id, messages: msgs, hasEarlier: start > 1)
                    if calls == 1 { serverCount += 20 }
                    else if calls == 2 { serverCount += 179 }
                    return res
                }
                p.reload(attaching: true)
                await p.loadTask?.value
                precondition(p.loadState == .loaded && !p.needsReconcile, "B2 (+20/+179, bot=\(isBot)): did not recover cleanly")
                precondition(p.rawMessages.contains { $0.id == 401 }, "B2 (+20/+179, bot=\(isBot)): missing row 401")
                precondition(p.keptFromBefore.isEmpty && p.queue.isEmpty, "B2 (+20/+179, bot=\(isBot)): falsely re-queued arrived row 401!")

                // 8b. Ultra-long static gap (3000 rows, zero overlap): displays newest rows
                // without infinite retry AND skips settleOutbox so row 401 in unread gap is NOT re-queued!
                let p2 = Probe()
                if isBot {
                    let roster = RosterStub()
                    roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s1", lastActive: Date()))
                    p2.isBotChat = true; p2.botName = "alpha"; p2.roster = roster
                }
                p2.sessionID = "s1"
                p2.rawMessages = (1...150).map { row($0, "m\($0)") }
                p2.items = p2.rawMessages.map(\.content.text)
                p2.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "m401"), sentAt: row401Time, knownNewestID: 150)]
                p2.onFetchPage = { id, limit, offset in
                    let end = max(0, 3000 - offset)
                    let start = max(1, end - limit + 1)
                    let msgs = start <= end ? (start...end).map { row($0, "m\($0)") } : []
                    return SessionTranscript(sessionID: id, messages: msgs, hasEarlier: start > 1)
                }
                p2.reload(attaching: true)
                await p2.loadTask?.value
                precondition(p2.loadState == .loaded && p2.rawMessages.last?.id == 3000, "B2 (static 3000, bot=\(isBot)): did not show newest rows")
                precondition(p2.needsReconcile, "B2 (static 3000, bot=\(isBot)): cleared needsReconcile despite unread gap")
                precondition(p2.keptFromBefore.count == 1 && p2.queue.isEmpty, "B2 (static 3000, bot=\(isBot)): falsely settled outbox against unread gap!")

                // R4 Finding 3: A SECOND reload only needs 24 rows to match 977...3000, so
                // reachedHeld becomes true, yet row 401 is STILL behind the unread gap (977 > 151)!
                // Must NOT re-queue row 401 or drop keptFromBefore!
                p2.reload(attaching: true)
                await p2.loadTask?.value
                precondition(p2.keptFromBefore.count == 1 && p2.queue.isEmpty,
                             "R4 Finding 3 (second reload, bot=\(isBot)): falsely settled/re-queued row 401 across unread gap! queue=\(p2.queue.count)")
                precondition(p2.needsReconcile,
                             "R4 Finding 3 (second reload, bot=\(isBot)): cleared needsReconcile while outbox still behind unread gap")

                // Once user scrolls up far enough to load row 401, loadEarlier() settles outbox as ARRIVED!
                while p2.hasEarlierMessages && !p2.rawMessages.contains(where: { $0.id == 401 }) {
                    let progressed = await p2.loadEarlier()
                    if !progressed { break }
                }
                precondition(p2.rawMessages.contains { $0.id == 401 }, "R4 Finding 3: could not scroll up to row 401")
                precondition(p2.keptFromBefore.isEmpty && p2.queue.isEmpty,
                             "R4 Finding 3: scrolling up past row 401 did not settle it as arrived!")
            }

            // 9. R4 Finding 4: Cold start (no cache) resolves session A, passes pre-apply canonical
            // check, then suspends inside real `applyLoaded`'s `Self.prepare(...)`. While suspended,
            // roster updates canonical A -> B and fires `botRosterChanged`. When `prepare` resumes,
            // A MUST NOT be committed, B MUST NOT be recorded as `seenChat` with A's rows, A MUST
            // NOT be attached, and B MUST load cleanly instead.
            do {
                let p = Probe()
                let roster = RosterStub()
                let botA = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A", lastActive: Date()))
                let botB = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B", lastActive: Date().addingTimeInterval(5)))
                roster.bots["alpha"] = botA
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = nil
                p.rawMessages = []
                p.items = []
                p.loadState = .idle
                let prepareGate = SyncGate()
                var prepareCalls = 0
                Probe.onPrepare = { msgs in
                    prepareCalls += 1
                    if prepareCalls == 1 {
                        await prepareGate.enterAndSuspend()
                    }
                    return msgs.map(\.content.text)
                }
                p.onFetchPage = { id, _, _ in
                    if id == "sess-A" {
                        return SessionTranscript(sessionID: "sess-A", messages: [row(1, "stale-A")], hasEarlier: false)
                    }
                    return SessionTranscript(sessionID: "sess-B", messages: [row(10, "fresh-B")], hasEarlier: false)
                }
                p.reload(attaching: true)
                await prepareGate.waitUntilEntered()
                // Canonical moves A -> B while applyLoaded is suspended inside Self.prepare!
                roster.bots["alpha"] = botB
                p.botRosterChanged(botB, previous: botA)
                await prepareGate.resumeSuspended()
                await p.loadTask?.value
                await p.loadTask?.value
                Probe.onPrepare = nil
                precondition(p.sessionID == "sess-B", "R4 Finding 4: committed stale sess-A after prepare (\(String(describing: p.sessionID)))")
                precondition(p.items == ["fresh-B"], "R4 Finding 4: displayed stale sess-A rows (\(p.items))")
                precondition(!p.attachedSessionIDs.contains("sess-A"), "R4 Finding 4: attached stale sess-A (\(p.attachedSessionIDs))")
                precondition(p.attachedSessionIDs == ["sess-B"], "R4 Finding 4: did not attach sess-B (\(p.attachedSessionIDs))")
            }

            // 10. R4 Finding 6: Multi-page `loadEarlier()` suspended in Fetch #1; `isTornDown` /
            // teardown fires while Fetch #1 is in flight; Fetch #1 returns late without crossing
            // anchor (`hasEarlier == true`, empty prefix). Must NOT issue Fetch #2!
            do {
                let p = Probe()
                p.sessionID = "s-td"
                p.rawMessages = (4...153).map { row($0, "m\($0)") }
                p.items = p.rawMessages.map(\.content.text)
                p.hasEarlierMessages = true
                let fetchGate = SyncGate()
                var fetchCalls = 0
                p.onFetchPage = { id, _, offset in
                    fetchCalls += 1
                    if fetchCalls == 1 {
                        await fetchGate.enterAndSuspend()
                        // Return page ending at anchor 4 -> rows = [], hasEarlier = true -> would trigger Fetch #2!
                        return SessionTranscript(sessionID: id, messages: (4...203).map { row($0, "m\($0)") }, hasEarlier: true)
                    }
                    return SessionTranscript(sessionID: id, messages: [row(353, "m1"), row(354, "m2"), row(355, "m3")], hasEarlier: false)
                }
                let task = Task { await p.loadEarlier() }
                await fetchGate.waitUntilEntered()
                // Simulate teardown (cancelAll) while Fetch #1 is in flight — WITHOUT cancelling `task`
                // directly, matching TranscriptView's untracked Task { await conversation.loadEarlier() }!
                p.isTornDown = true
                await fetchGate.resumeSuspended()
                let progressed = await task.value
                precondition(!progressed, "R4 Finding 6: torn-down loadEarlier reported progress")
                precondition(fetchCalls == 1, "R4 Finding 6: multi-page loadEarlier fired Fetch #\(fetchCalls) after tearDown!")
                precondition(p.rebuildCalls == 0 && p.saveCacheCalls == 0, "R4 Finding 6: mutated state after tearDown")
            }

            print("r2 paging+fetchLatest probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r2 paging+fetchLatest probe passed"))
    }

    /// P2-1: Runs the real `ConversationModel` command-entry and async directive methods
    /// (`runCommand`, `executeOnGateway`, `apply(directive:to:commandLine:)`, `finishCommand`,
    /// `finishQueuedEditForCommand`, `editQueued`, `restoreStashedDraft`, `composerDraft`) to
    /// prove `/undo` during queued edit is blocked cleanly, late `prefill` and `alias` responses
    /// never overwrite restored/typed/non-text drafts or active edits, and normal commands work.
    @Test func realCommandDirectivesProtectRestoredAndTypedDrafts() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let composerDraftSource = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Composer/ComposerDraft.swift")
        let editQueued = try AppProbe.declaration(in: model, signature: "func editQueued(_ item: QueuedFollowUp)")
        let cancelEditingQueued = try AppProbe.declaration(in: model, signature: "func cancelEditingQueued()")
        let restoreStashedDraft = try AppProbe.declaration(in: model, signature: "private func restoreStashedDraft()")
        let composerDraftProp = try AppProbe.declaration(in: model, signature: "private var composerDraft: ComposerDraft<ImageAttachment, FileAttachment>")
        let finishQueuedEditForCommand = try AppProbe.declaration(in: model, signature: "private func finishQueuedEditForCommand(prefillsComposer: Bool) -> Bool")
        let runCommandSrc = try AppProbe.declaration(in: model, signature: "func runCommand(_ rawName: String, argument rawArgument: String?)")
        let dispatchCommandSrc = try AppProbe.declaration(in: model, signature: "private func dispatchCommand(_ rawName: String, argument rawArgument: String?, fromComposer: Bool)")
        let executeOnGateway = try AppProbe.declaration(in: model, signature: "private func executeOnGateway(_ entry: CommandEntry, roster: BotRoster) async")
        let applyDirective = try AppProbe.declaration(in: model, signature: "private func apply(directive: JSONValue, to entry: CommandEntry, commandLine: String)")
        let finishCommand = try AppProbe.declaration(in: model, signature: "private func finishCommand(_ entry: CommandEntry, output: String?, warning: String?)")

        let program = #"""
        import Foundation
        import Dispatch

        public struct MessageReference: Equatable, Sendable {
            public enum Kind: Equatable, Sendable { case bot, file }
            public var kind: Kind; public var value: String; public var location: Int
        }
        public enum MessageParts {
            public static func valid(_ refs: [MessageReference], in text: String) -> [MessageReference] { refs }
            public struct Container: Equatable {
                public var references: [MessageReference] = []
                public var hasStructure: Bool { !references.isEmpty }
            }
        }
        public enum QuotedReply {
            public struct Passage: Hashable, Sendable, Identifiable {
                public let id: String; public var author: String; public var quote: String; public var comment: String; public var rowID: String
                public init(author: String, quote: String, rowID: String, comment: String = "", id: String = UUID().uuidString) {
                    self.id = id; self.author = author; self.quote = quote; self.rowID = rowID; self.comment = comment
                }
            }
            public struct Draft: Equatable, Sendable {
                public var passages: [Passage]
                public init(_ passages: [Passage] = []) { self.passages = passages }
                public var isEmpty: Bool { passages.isEmpty }
                public mutating func removeAll() { passages = [] }
                public func merging(_ other: Draft) -> Draft {
                    var out = passages
                    for p in other.passages where !out.contains(where: { $0.id == p.id && $0 == p }) { out.append(p) }
                    return Draft(out)
                }
            }
        }
        \#(composerDraftSource.replacingOccurrences(of: "import Foundation", with: ""))

        enum JSONValue: Equatable {
            case string(String), object([String: JSONValue]), null
            var stringValue: String? { if case .string(let s) = self { return s }; return nil }
            subscript(key: String) -> JSONValue? { if case .object(let d) = self { return d[key] }; return nil }
        }
        struct ImageAttachment: Equatable { var id: String }
        struct FileAttachment: Equatable { var id: String }
        struct QueuedFollowUp: Equatable {
            var id = UUID(); var text: String; var parts: MessageParts.Container? = nil
            var skills: [String] = []; var images: [ImageAttachment] = []; var files: [FileAttachment] = []
        }
        struct EditingQueued { var original: QueuedFollowUp; var index: Int }
        struct UserEntry: Equatable { var id: String; var text: String }
        struct QuoteEdit {}
        struct ModelSelection { var model: String }
        enum ModelNames { static func display(_ m: String) -> String { m } }
        enum ReasoningEffort: String, CaseIterable { case off, low, high }
        enum ReasoningNames { static func title(for e: ReasoningEffort) -> String { e.rawValue } }
        enum SlashCommands {
            static func canonical(_ raw: String) -> String { raw.lowercased() }
            static func known(_ name: String) -> String? { ["status", "undo", "model", "reasoning", "title", "goal"].contains(name) ? name : nil }
            static func parse(_ text: String) -> (name: String, argument: String?)? {
                guard text.hasPrefix("/") else { return nil }
                let body = String(text.dropFirst())
                let parts = body.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard let first = parts.first else { return nil }
                return (String(first), parts.count > 1 ? String(parts[1]) : nil)
            }
            static func leadingSkills(in text: String, skills: Set<String>) -> (skills: [String], body: String) { ([], text) }
        }
        struct SlashCatalog { var isLoaded = true; var skillNames: Set<String> = [] }
        struct CommandEntry: Equatable {
            enum Outcome: Equatable {
                case running(String?), note(String), failed(String), output(String)
            }
            var id = UUID().uuidString
            var name: String
            var argument: String?
            var outcome: Outcome
            static func outcome(fromOutput text: String) -> Outcome { .output(text) }
        }
        enum TranscriptItem: Equatable { case command(CommandEntry) }
        struct GatewayRPCError: Error { var message: String }
        enum HermesError: Error {
            case notFound(message: String?)
            var errorDescription: String? { "err" }
            static func botMode(_ e: any Error) -> HermesError { .notFound(message: "\(e)") }
        }
        struct SetupCenter {
            static let needsBotModeToUpdate = "update"
            static let needsBotModeToRestart = "restart"
            func updateHermes() -> String? { nil }
            func restartGateway() -> String? { nil }
        }
        struct WorkspaceStub {
            var setup = SetupCenter()
            func startNewChat(title: String?) {}
            func session(forKey: String) -> String? { nil }
            func rename(_ s: String, to: String) async throws {}
        }
        @MainActor final class BotRoster {
            var requests: [(String, [String: JSONValue])] = []
            var onRequest: (@MainActor (String, [String: JSONValue]) async throws -> JSONValue)?
            func request(_ method: String, _ params: [String: JSONValue], timeout: Duration = .seconds(10)) async throws -> JSONValue {
                requests.append((method, params))
                if let onRequest { return try await onRequest(method, params) }
                return .object(["output": .string("ok")])
            }
        }

        @MainActor final class Probe {
            var isTornDown = false
            var isBotChat = false
            var isWorking = false
            var isFinishing = false
            var isBotTurnOpen = false
            var usesGateway = true
            var gatewayRoster: BotRoster? = BotRoster()
            var gatewayProfile: String? = "default"
            var workspace: WorkspaceStub? = WorkspaceStub()
            var stableKey: String? = "k1"
            var slashCatalog: SlashCatalog? = SlashCatalog()
            var draft = ""
            var draftReferences: [MessageReference] = []
            var draftCommand: String? = nil
            var replyingTo = QuotedReply.Draft()
            var attachments: [ImageAttachment] = []
            var files: [FileAttachment] = []
            var skills: [String] = []
            var queue: [QueuedFollowUp] = []
            var editingQueued: EditingQueued? = nil
            var editing: UserEntry? = nil
            var quoteEdit: QuoteEdit? = nil
            var stashedDraft: ComposerDraft<ImageAttachment, FileAttachment>? = nil
            var attachmentSteers: [UUID: Int] = [:]
            var goal: String? = nil
            var commandJobs: [String: String] = [:]
            var localCommands: [CommandEntry] = []
            var receipts: [String] = []
            var startedTexts: [String] = []
            var pickedModel: String? = nil

            func discardHandTypedPrompt(submissionID: String) {}
            func openQuoted(_ text: String, localRowID: String? = nil) -> (draft: QuotedReply.Draft, message: String) { (QuotedReply.Draft(), text) }
            func addReceipt(_ text: String, symbol: String) { receipts.append(text) }
            func start(text: String, images: [ImageAttachment], files: [FileAttachment], skills: [String] = [], prompt: String? = nil) { startedTexts.append(text) }
            func retryLastMessage() {}
            func stop() {}
            func branch() {}
            func steer(_ text: String) {}
            func askAside(_ text: String) {}
            func runInBackground(_ text: String) {}
            func modelSelection(for arg: String) -> ModelSelection? { arg == "sonnet" ? ModelSelection(model: "sonnet") : nil }
            func pickModel(_ s: ModelSelection) { pickedModel = s.model }
            func pickEffort(_ e: ReasoningEffort?) {}
            func ensureRuntime() async throws -> String { "rt-1" }
            func appendLocal(_ item: TranscriptItem) { if case .command(let c) = item { localCommands.append(c) } }
            func removeLocal(_ id: String) { localCommands.removeAll { $0.id == id } }
            func updateCommand(_ id: String, _ change: (inout CommandEntry) -> Void) {
                guard let idx = localCommands.firstIndex(where: { $0.id == id }) else { return }
                change(&localCommands[idx])
            }
            private static func leadingTokens(_ text: String) -> [String] { [] }

            \#(editQueued)
            \#(cancelEditingQueued)
            \#(restoreStashedDraft)
            \#(composerDraftProp)
            \#(finishQueuedEditForCommand)
            \#(runCommandSrc)
            \#(dispatchCommandSrc)
            \#(executeOnGateway)
            \#(applyDirective)
            \#(finishCommand)

            func invokeApply(directive: JSONValue, to entry: CommandEntry, commandLine: String) {
                apply(directive: directive, to: entry, commandLine: commandLine)
            }
            func invokeExecute(_ entry: CommandEntry, roster: BotRoster) async {
                await executeOnGateway(entry, roster: roster)
            }
        }

        Task { @MainActor in
            // 1. /undo during active editingQueued must be rejected cleanly without losing edit or stashed draft.
            do {
                let p = Probe()
                let comment1 = QuotedReply.Passage(author: "Hermes", quote: "Q", rowID: "r1", comment: "c1")
                let comment2 = QuotedReply.Passage(author: "Hermes", quote: "Q", rowID: "r1", comment: "c2")
                p.draft = "my draft"
                p.attachments = [ImageAttachment(id: "img1")]
                p.replyingTo = QuotedReply.Draft([comment1, comment2])
                let q = QueuedFollowUp(text: "queued item")
                p.queue = [q]
                p.editQueued(q)

                p.runCommand("undo", argument: nil)
                precondition(p.editingQueued != nil, "P2-1: /undo tore down active editingQueued")
                precondition(p.stashedDraft != nil, "P2-1: /undo dropped stashedDraft")
                precondition(p.gatewayRoster?.requests.isEmpty == true, "P2-1: /undo sent gateway RPC during queued edit")
                precondition(!p.receipts.isEmpty, "P2-1: /undo gave no user receipt")
            }

            // 2. Late /undo prefill arriving while composer holds a restored draft (text, pure command,
            // pure image/file/skill, or multi-comments) or active edit MUST NOT overwrite composer.
            for label in ["text", "command", "image", "file", "skill", "quotes", "editingQueued", "editing"] {
                let p = Probe()
                let c1 = QuotedReply.Passage(author: "Hermes", quote: "Q", rowID: "r1", comment: "c1")
                switch label {
                case "text": p.draft = "typed meanwhile"
                case "command": p.draftCommand = "goal"
                case "image": p.attachments = [ImageAttachment(id: "img1")]
                case "file": p.files = [FileAttachment(id: "f1")]
                case "skill": p.skills = ["deploy"]
                case "quotes": p.replyingTo = QuotedReply.Draft([c1])
                case "editingQueued":
                    let q = QueuedFollowUp(text: "editing q")
                    p.queue = [q]
                    p.editQueued(q)
                case "editing":
                    p.editing = UserEntry(id: "u1", text: "editing hist")
                    p.draft = "editing hist"
                default: break
                }
                let entry = CommandEntry(name: "undo", argument: nil, outcome: .running(nil))
                p.appendLocal(.command(entry))
                p.invokeApply(directive: .object(["type": .string("prefill"), "message": .string("undone prompt")]), to: entry, commandLine: "undo")
                precondition(p.draft != "undone prompt", "P2-1 prefill overwrote \(label) draft!")
                if label == "command" { precondition(p.draftCommand == "goal" && p.draft.isEmpty, "P2-1 prefill polluted pure command draft") }
                if label == "editingQueued" { precondition(p.editingQueued != nil && p.draft == "editing q", "P2-1 prefill clobbered editingQueued") }
                precondition(p.localCommands.first(where: { $0.id == entry.id })?.outcome == .output("undone prompt"),
                             "P2-1 prefill did not preserve undone text in command card for \(label)")
            }

            // 3. Late `alias` directive after queued edit restored stashedDraft (pure command + quotes)
            // MUST NOT wipe draftCommand/draft, even when aliasing to /status, /model (argless), or /undo!
            do {
                let p = Probe()
                let c1 = QuotedReply.Passage(author: "Hermes", quote: "Q", rowID: "r1", comment: "c1")
                let c2 = QuotedReply.Passage(author: "Hermes", quote: "Q", rowID: "r1", comment: "c2")
                p.draftCommand = "goal"
                p.draft = "ship"
                p.replyingTo = QuotedReply.Draft([c1, c2])
                p.attachments = [ImageAttachment(id: "img1")]
                let q = QueuedFollowUp(text: "queued item")
                p.queue = [q]
                p.editQueued(q)

                // User runs custom gateway alias /u while editing queued -> returns q and restores stashedDraft.
                p.gatewayRoster?.onRequest = { method, params in
                    if params["command"]?.stringValue == "u" {
                        return .object(["type": .string("alias"), "target": .string("/status")])
                    }
                    return .object(["output": .string("status ok")])
                }
                p.runCommand("u", argument: nil)
                precondition(p.queue == [q] && p.editingQueued == nil, "P2-1 alias: queued item not returned")
                precondition(p.draftCommand == "goal" && p.draft == "ship" && p.replyingTo.passages == [c1, c2],
                             "P2-1 alias: stashed draft not restored")
                // Execute the in-flight gateway command synchronously via invokeExecute for determinism.
                let entry = p.localCommands.last!
                await p.invokeExecute(entry, roster: p.gatewayRoster!)
                precondition(p.draftCommand == "goal" && p.draft == "ship" && p.replyingTo.passages == [c1, c2] && p.attachments == [ImageAttachment(id: "img1")],
                             "P2-1 alias -> /status wiped restored draftCommand/draft! cmd=\(String(describing: p.draftCommand)) draft='\(p.draft)'")

                // Alias to argless /model must also NOT overwrite occupied composer!
                let mEntry = CommandEntry(name: "m", argument: nil, outcome: .running(nil))
                p.appendLocal(.command(mEntry))
                p.invokeApply(directive: .object(["type": .string("alias"), "target": .string("/model")]), to: mEntry, commandLine: "m")
                precondition(p.draftCommand == "goal" && p.draft == "ship",
                             "P2-1 alias -> /model overwrote restored draft! draft='\(p.draft)'")

                // Alias -> /undo -> late prefill over restored draft: preserves restored draft and
                // records the undone prompt in the command card instead of overwriting composer!
                let u2Entry = CommandEntry(name: "u2", argument: nil, outcome: .running(nil))
                p.appendLocal(.command(u2Entry))
                p.gatewayRoster?.onRequest = { _, params in
                    if params["command"]?.stringValue == "undo" {
                        return .object(["type": .string("prefill"), "message": .string("undone via alias")])
                    }
                    return .object(["output": .string("ok")])
                }
                p.invokeApply(directive: .object(["type": .string("alias"), "target": .string("/undo")]), to: u2Entry, commandLine: "u2")
                let undoEntry = p.localCommands.last!
                precondition(undoEntry.name == "undo", "P2-1 alias -> /undo did not dispatch undo")
                await p.invokeExecute(undoEntry, roster: p.gatewayRoster!)
                precondition(p.draftCommand == "goal" && p.draft == "ship" && p.replyingTo.passages == [c1, c2],
                             "P2-1 alias -> /undo -> prefill overwrote restored draft!")
                precondition(p.localCommands.first(where: { $0.id == undoEntry.id })?.outcome == .output("undone via alias"),
                             "P2-1 alias -> /undo -> prefill lost returned prompt")
            }

            // 6. Late gateway response arriving after tearDown is ignored cleanly.
            do {
                let p = Probe()
                let entry = CommandEntry(name: "undo", argument: nil, outcome: .running(nil))
                p.appendLocal(.command(entry))
                p.gatewayRoster?.onRequest = { _, _ in
                    p.isTornDown = true
                    return .object(["type": .string("prefill"), "message": .string("late after teardown")])
                }
                await p.invokeExecute(entry, roster: p.gatewayRoster!)
                precondition(p.draft.isEmpty, "P2-1 teardown: late prefill wrote into torn-down conversation")
            }

            // 4. Normal /undo on empty composer STILL prefills draft and removes command card.
            do {
                let p = Probe()
                let entry = CommandEntry(name: "undo", argument: nil, outcome: .running(nil))
                p.appendLocal(.command(entry))
                p.invokeApply(directive: .object(["type": .string("prefill"), "message": .string("previous prompt")]), to: entry, commandLine: "undo")
                precondition(p.draft == "previous prompt" && p.localCommands.isEmpty,
                             "P2-1 normal /undo failed to prefill empty composer")
            }

            // 5. Normal /model sonnet during queued edit still returns queued item and restores draft.
            do {
                let p = Probe()
                p.draft = "keep me"
                let q = QueuedFollowUp(text: "queued")
                p.queue = [q]
                p.editQueued(q)
                p.runCommand("model", argument: "sonnet")
                precondition(p.pickedModel == "sonnet" && p.queue == [q] && p.draft == "keep me" && p.editingQueued == nil,
                             "P2-1 normal /model sonnet during queued edit regressed")
            }

            print("r2 p2-1 command directives probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r2 p2-1 command directives probe passed"))
    }

    /// P2-2: Runs the real `ConversationModel` `readForSync()`, `reload(attaching:)`,
    /// `reloadBotChat(attaching:)`, and `retriesQuietly(after:attaching:)` methods to prove:
    /// 1. 503 -> bounded delay -> success waits until retry finishes and applies synced rows.
    /// 2. Persistent 503 over budget stops cleanly with zero detached `quietRetry` timers and
    ///    without setting `.loaded`, `.failed`, or foreground `banner`.
    /// 3. Cancelling `readForSync()` mid-backoff cancels its background retry immediately without
    ///    leaking timers or cancelling an unrelated foreground load.
    /// 4. Paused socket (`isPaused == true`, `isConnected == true`) with missing `canonicalSession`
    ///    never calls `resolveBotChat`, `retryNow`, `attachGatewayChat`, `drainQueueIfIdle`, or `sendOnLoad`.
    @Test func realReadForSyncBoundedRetryAndPausedSocketIsolation() throws {
        let modelSource = try AppProbe.source("App/Model/ConversationModel.swift")
        let coldStartSource = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/BotMode/BotChatColdStart.swift")

        let loadWaiter = try AppProbe.declaration(in: modelSource, signature: "private final class LoadWaiter")
        let readForSync = try AppProbe.declaration(in: modelSource, signature: "func readForSync() async")
        let reload = try AppProbe.declaration(in: modelSource, signature: "func reload(attaching: Bool)")
        let reloadBotChat = try AppProbe.declaration(in: modelSource, signature: "fileprivate func reloadBotChat(attaching: Bool = true)")
        let retriesQuietly = try AppProbe.declaration(in: modelSource, signature: "private func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool")

        let program = #"""
        import Foundation
        import Dispatch
        \#(coldStartSource.replacingOccurrences(of: "import Foundation", with: ""))

        enum LoadState: Equatable { case idle, loading, loaded, failed(HermesError) }
        struct SessionTranscript { var sessionID: String; var messages: [String] = []; var reachedHeld = true }
        extension SessionTranscript { struct CatchUpIncomplete: Error, Equatable {} }
        struct KeptCopy { var sessionID: String?; var messages: [String] = [] }
        enum HermesError: Error, Equatable {
            case notFound(message: String?)
            case invalidResponse(String)
            static func botMode(_ e: any Error) -> HermesError { .invalidResponse("\(e)") }
        }
        enum BackendClient {
            enum Failure: Error { case http(Int, String?) }
            static func isSlowAnswer(_ error: any Error) -> Bool {
                if case Failure.http(let status, _) = error { return [502, 503, 504].contains(status) }
                return false
            }
            static func isUnroutedPath(_ s: String) -> Bool { false }
        }
        struct BotSession: Equatable { var id: String; var resolvedID: String { id }; var lastActive: Date? = nil }
        struct BotProfile: Equatable { var name: String; var canonicalSession: BotSession? = nil; var activitySession: BotSession? = nil }
        struct BotChatMark: Equatable { init(_ s: BotSession) {} }
        enum LoadTrace { static func begin(_ a: String, _ b: String) {}; static func mark(_ a: String?, _ b: String) {} }
        struct WorkspaceStub { var client: Int? = 1 }

        final class RosterProbe: @unchecked Sendable {
            var isPaused = false
            var socket: Int? = nil
            var isOnline = true
            // Mirrors real BotRoster.isConnected: `(socket != nil || isPaused) && state.isOnline`
            var isConnected: Bool { (socket != nil || isPaused) && isOnline }
            var bots: [String: BotProfile] = [:]
            var retryNowCalls = 0
            var resolveCalls = 0
            var socketWakeups = 0
            func bot(named name: String) -> BotProfile? { bots[name] }
            func retryNow() { retryNowCalls += 1; socketWakeups += 1 }
            func resolveBotChat(_ name: String) async throws -> String? {
                resolveCalls += 1
                if let canonical = bots[name]?.canonicalSession { return canonical.resolvedID }
                // Mirrors real BotRoster.resolveBotChat -> request("session.list") -> liveSocket -> waitForSocket
                if socket == nil, isPaused { socketWakeups += 1 }
                return nil
            }
        }

        actor SyncGate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false
            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }
            func enterAndSuspend() async {
                didEnter = true
                entered?.resume(); entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }
            func resumeSuspended() {
                didRelease = true
                release?.resume(); release = nil
            }
        }

        @MainActor
        final class Probe {
            var isTornDown = false
            var isWorking = false
            var isFinishing = false
            var live: String? = nil
            var isBotChat = true
            var botName: String? = "alpha"
            var roster: RosterProbe? = nil
            var workspace: WorkspaceStub? = WorkspaceStub()
            var canUseBackend = true
            var canLoadTranscript = true
            var usesGateway = true
            var stableKey: String? = "bot-alpha"
            var sessionID: String? = nil
            var runtimeSessionID: String? = nil
            var items: [String] = []
            var loadState: LoadState = .idle
            var banner: HermesError? = nil
            var fetchToken: UUID? = nil
            var fetchIsAttaching = true
            var loadTask: Task<Void, Never>? = nil
            var fetchAgain = false
            var reconnectGeneration = 0
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil
            var quietRetries = 0
            var quietRetry: Task<Void, Never>? = nil
            var needsReconcile = true
            var sendOnLoad: String? = nil
            var draft = ""
            var waitingChat: String? = nil
            var checksQueueAfterLoad = false
            var backgroundSyncRetryDelays: [Duration] = [.milliseconds(20), .milliseconds(20)]
            var remainingBackgroundSyncAttempts: Int? = nil
            var backgroundSyncChainID: UUID? = nil
            var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
            var isFetching: Bool { fetchToken != nil }

            var attachCalls = 0
            var drainCalls = 0
            var sendCalls = 0
            var keptResult: KeptCopy? = nil
            var latestFetchedSessionID: String? = nil
            var rowsSessionID: String? = nil
            var switchingToSessionID: String? = nil
            var rawMessages: [String] = []
            var onFetchLatest: ((String) async throws -> SessionTranscript)?

            func keptTranscript() async -> KeptCopy? { keptResult }
            func showKept(_ kept: KeptCopy?) async -> Bool { false }
            func fetchLatest(_ id: String, holding: [String]? = nil) async throws -> SessionTranscript {
                try await onFetchLatest!(id)
            }
            func latest(_ page: SessionTranscript, overKept: KeptCopy?, id: String) async throws -> SessionTranscript { page }
            func showHistoryUnderTurn(_ t: SessionTranscript, read: Int) async {}
            func applyLoaded(_ t: SessionTranscript, startedAt: Int, read: Int, canCommit: (() -> Bool)? = nil) async -> Bool {
                guard canCommit?() ?? true else { return false }
                items = t.messages
                return true
            }
            func settleOutbox() {}
            func settleLostTurn() {}
            func settleUncertainTurn() {}
            func attachGatewayChat() async -> Bool? { attachCalls += 1; return true }
            func askUnheardRun() async {}
            func drainQueueIfIdle(afterLoad: Bool) { drainCalls += 1 }
            func send() { sendCalls += 1 }
            var keptFromBefore: [String] = []
            private func isQuietlyRetryable(_ error: any Error) -> Bool {
                BackendClient.isSlowAnswer(error) || error is SessionTranscript.CatchUpIncomplete
            }

            \#(loadWaiter)
            \#(readForSync)
            \#(reload)
            \#(reloadBotChat)
            \#(retriesQuietly)
        }

        Task { @MainActor in
            // 1. Paused socket (isPaused == true -> isConnected == true, socket == nil) + missing
            // canonicalSession: readForSync must NOT call resolveBotChat or wake the socket.
            do {
                let roster = RosterProbe()
                roster.isPaused = true
                roster.socket = nil
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: nil)
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = nil
                p.keptResult = nil
                await p.readForSync()
                precondition(roster.resolveCalls == 0, "P2-2 paused: readForSync called resolveBotChat (\(roster.resolveCalls))")
                precondition(roster.socketWakeups == 0, "P2-2 paused: readForSync woke paused socket (\(roster.socketWakeups))")
                precondition(p.attachCalls == 0 && p.drainCalls == 0 && p.sendCalls == 0, "P2-2 paused: side effects occurred")
                precondition(p.loadState == .idle, "P2-2 paused: left loadState stuck at \(p.loadState)")
            }

            // 2. 503 -> delayed retry -> success: readForSync waits until retry succeeds and applies
            // synced rows, with zero detached quietRetry timers and zero socket wakeups.
            do {
                let roster = RosterProbe()
                roster.isPaused = true
                roster.socket = nil
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s1"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                var attempts = 0
                p.onFetchLatest = { id in
                    attempts += 1
                    if attempts == 1 { throw BackendClient.Failure.http(503, "busy") }
                    return SessionTranscript(sessionID: id, messages: ["synced-after-503"])
                }
                await p.readForSync()
                precondition(attempts == 2, "P2-2 503->ok: expected 2 attempts before readForSync returned, got \(attempts)")
                precondition(p.items == ["synced-after-503"], "P2-2 503->ok: synced rows not applied (\(p.items))")
                precondition(p.loadState == .loaded, "P2-2 503->ok: loadState not loaded")
                precondition(p.quietRetry == nil, "P2-2 503->ok: left detached quietRetry task")
                precondition(roster.resolveCalls == 0 && roster.socketWakeups == 0, "P2-2 503->ok: touched socket")
                precondition(p.attachCalls == 0 && p.drainCalls == 0 && p.sendCalls == 0, "P2-2 503->ok: side effects")
            }

            // 3. Persistent 503 over budget (both BotChat and normal chat): bounded attempts, zero
            // detached quietRetry, no .loaded / .failed / banner mutation, no sendOnLoad sent.
            for isBot in [true, false] {
                let roster = RosterProbe()
                roster.isPaused = true
                roster.socket = nil
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s1"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = isBot
                p.sessionID = "s1"
                p.sendOnLoad = "must not send in background"
                var attempts = 0
                p.onFetchLatest = { _ in
                    attempts += 1
                    throw BackendClient.Failure.http(503, "still busy")
                }
                await p.readForSync()
                precondition(attempts == 3, "P2-2 over-budget (bot=\(isBot)): expected 3 bounded attempts, got \(attempts)")
                precondition(p.quietRetry == nil, "P2-2 over-budget (bot=\(isBot)): left detached quietRetry")
                precondition(p.loadState == .idle && p.banner == nil, "P2-2 over-budget (bot=\(isBot)): mutated foreground error/loadState")
                precondition(p.sendCalls == 0 && p.sendOnLoad == "must not send in background", "P2-2 over-budget: sent message in background")
            }

            // 4. Normal chat readForSync success must NOT send `sendOnLoad`!
            do {
                let p = Probe()
                p.isBotChat = false
                p.sessionID = "s-norm"
                p.sendOnLoad = "queued foreground send"
                p.onFetchLatest = { id in SessionTranscript(sessionID: id, messages: ["fresh"]) }
                await p.readForSync()
                precondition(p.items == ["fresh"], "P2-2 normal sync: did not apply rows")
                precondition(p.sendCalls == 0 && p.sendOnLoad == "queued foreground send", "P2-2 normal sync: fired sendOnLoad in background!")
                precondition(p.attachCalls == 0 && p.drainCalls == 0, "P2-2 normal sync: attached or drained queue")
            }

            // 5. Cancelling readForSync during retry delay cancels background retry immediately,
            // leaving zero dangling attempts, AND cancelling readForSync while a foreground load is
            // active must NOT cancel the foreground load.
            do {
                let p = Probe()
                p.isBotChat = false
                p.sessionID = "s-cancel"
                p.backgroundSyncRetryDelays = [.seconds(30)]
                let gate = SyncGate()
                var attempts = 0
                p.onFetchLatest = { _ in
                    attempts += 1
                    await gate.enterAndSuspend()
                    throw BackendClient.Failure.http(503, "busy")
                }
                let syncTask = Task { await p.readForSync() }
                await gate.waitUntilEntered()
                await gate.resumeSuspended()
                // Let loadTask enter the 30s backoff sleep, then cancel readForSync and assert fast exit.
                await Task.yield()
                await Task.yield()
                let cancelStarted = Date()
                syncTask.cancel()
                await syncTask.value
                precondition(Date().timeIntervalSince(cancelStarted) < 2.0, "P2-2 cancel: did not cancel 30s backoff sleep promptly")
                precondition(attempts == 1, "P2-2 cancel: made extra attempt after cancellation")
                precondition(p.quietRetry == nil, "P2-2 cancel: detached quietRetry leaked")

                // Foreground load isolation: cancelling readForSync while foreground reload(attaching: true)
                // is running must NOT cancel the foreground load.
                let fg = Probe()
                fg.isBotChat = false
                fg.sessionID = "s-fg"
                let fgGate = SyncGate()
                fg.onFetchLatest = { id in
                    await fgGate.enterAndSuspend()
                    return SessionTranscript(sessionID: id, messages: ["fg-rows"])
                }
                fg.reload(attaching: true)
                await fgGate.waitUntilEntered()
                let bgTask = Task { await fg.readForSync() }
                await Task.yield()
                let fgCancelStarted = Date()
                bgTask.cancel()
                await bgTask.value
                precondition(Date().timeIntervalSince(fgCancelStarted) < 2.0,
                             "P2-2 fg isolation: cancelled readForSync hung waiting on foreground loadTask!")
                await fgGate.resumeSuspended()
                await fg.loadTask?.value
                precondition(fg.items == ["fg-rows"] && fg.loadState == .loaded,
                             "P2-2 fg isolation: cancelling readForSync cancelled foreground load!")
            }

            // 6. R3-1a: Offline cold-start non-503 failure must NOT infinitely respawn reload(attaching: false).
            do {
                let roster = RosterProbe()
                roster.isPaused = false
                roster.socket = nil
                roster.isOnline = false // offline: isConnected == false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s-off"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = "s-off"
                var attempts = 0
                struct OfflineFailure: Error {}
                p.onFetchLatest = { _ in
                    attempts += 1
                    if attempts > 10 { preconditionFailure("R3-1a: infinite offline cold-start reload loop (attempts=\(attempts))") }
                    throw OfflineFailure()
                }
                await p.readForSync()
                // Wait briefly to prove no orphaned background loadTask keeps firing after readForSync returned.
                try? await Task.sleep(for: .milliseconds(60))
                precondition(attempts == 1, "R3-1a: offline non-503 failure retried/respawned unexpectedly (attempts=\(attempts))")
                precondition(p.fetchToken == nil && p.quietRetry == nil, "R3-1a: left active task/retry after offline failure")
            }

            // 7. R3-1b: Offline cold-start persistent 503 must stop at the single 3-attempt budget
            // without spawning a new loadTask that resets attempt = 0.
            do {
                let roster = RosterProbe()
                roster.isPaused = false
                roster.socket = nil
                roster.isOnline = false // offline: isConnected == false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s-off-503"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = "s-off-503"
                p.backgroundSyncRetryDelays = [.milliseconds(5), .milliseconds(5)]
                var attempts = 0
                p.onFetchLatest = { _ in
                    attempts += 1
                    if attempts > 10 { preconditionFailure("R3-1b: offline 503 reset retry budget into loop (attempts=\(attempts))") }
                    throw BackendClient.Failure.http(503, "offline 503")
                }
                await p.readForSync()
                try? await Task.sleep(for: .milliseconds(60))
                precondition(attempts == 3, "R3-1b: expected exactly 3 bounded attempts, got \(attempts)")
                precondition(p.fetchToken == nil && p.quietRetry == nil, "R3-1b: orphaned task after 503 budget exhaustion")
            }

            // 8. R3-1c: Even when reconnects happen repeatedly across failures, total attempts across
            // the entire readForSync() call chain never exceed the shared 3-attempt budget.
            do {
                let roster = RosterProbe()
                roster.isPaused = false
                roster.socket = nil
                roster.isOnline = false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s-chain"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = "s-chain"
                p.backgroundSyncRetryDelays = [.milliseconds(5), .milliseconds(5)]
                var attempts = 0
                struct TransientFailure: Error {}
                p.onFetchLatest = { _ in
                    attempts += 1
                    roster.isOnline = true
                    roster.socket = 1
                    p.reconnectGeneration += 1
                    p.fetchAgain = true
                    if attempts == 1 { throw TransientFailure() }
                    throw BackendClient.Failure.http(503, "busy")
                }
                await p.readForSync()
                try? await Task.sleep(for: .milliseconds(60))
                precondition(attempts == 3, "R3-1c: call-chain follow-up reset retry budget (attempts=\(attempts))")
                precondition(p.fetchToken == nil && p.quietRetry == nil, "R3-1c: orphaned task after chain budget")
            }

            // 9. R3-1d: Cancelling readForSync during a follow-up reload cancels the active child
            // loadTask immediately and stops any further attempts.
            do {
                let roster = RosterProbe()
                roster.isOnline = false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s-chain-cancel"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = "s-chain-cancel"
                let gate = SyncGate()
                var attempts = 0
                struct FirstFail: Error {}
                p.onFetchLatest = { id in
                    attempts += 1
                    if attempts == 1 {
                        roster.isOnline = true
                        roster.socket = 1
                        p.reconnectGeneration += 1
                        throw FirstFail()
                    }
                    await gate.enterAndSuspend()
                    return SessionTranscript(sessionID: id, messages: ["too-late"])
                }
                let syncTask = Task { await p.readForSync() }
                await gate.waitUntilEntered()
                syncTask.cancel()
                await syncTask.value
                await gate.resumeSuspended()
                try? await Task.sleep(for: .milliseconds(30))
                precondition(attempts == 2, "R3-1d: unexpected attempts \(attempts)")
                precondition(p.items.isEmpty, "R3-1d: cancelled follow-up reload wrote rows")
                precondition(p.fetchToken == nil, "R3-1d: cancelled follow-up left fetchToken set")
            }

            // 10. B3 extra: truly offline + canonical + no cache + immediate 404 -> exactly 1 attempt, 0 follow-ups.
            do {
                let roster = RosterProbe()
                roster.isPaused = false
                roster.socket = nil
                roster.isOnline = false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "s-404"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = nil
                p.keptResult = nil
                var attempts = 0
                p.onFetchLatest = { _ in
                    attempts += 1
                    throw BackendClient.Failure.http(404, "not found")
                }
                await p.readForSync()
                try? await Task.sleep(for: .milliseconds(40))
                precondition(attempts == 1, "B3 404: expected 1 attempt, got \(attempts)")
                precondition(p.fetchToken == nil && p.quietRetry == nil, "B3 404: leaked task")
            }

            // 11. B4: Two concurrent readForSync() callers share one delayed background HTTP read.
            // Cancelling waiter 1 must exit waiter 1 promptly WITHOUT cancelling waiter 2's shared read!
            do {
                let p = Probe()
                p.isBotChat = false
                p.sessionID = "s-shared"
                let gate = SyncGate()
                var fetchCalls = 0
                p.onFetchLatest = { id in
                    fetchCalls += 1
                    await gate.enterAndSuspend()
                    return SessionTranscript(sessionID: id, messages: ["shared-synced"])
                }
                let sync1 = Task { @MainActor in await p.readForSync() }
                await gate.waitUntilEntered()
                let sync2 = Task { @MainActor in await p.readForSync() }
                await Task.yield()
                await Task.yield()
                let cancelAt = Date()
                sync1.cancel()
                await sync1.value
                precondition(Date().timeIntervalSince(cancelAt) < 2.0, "B4: cancelled waiter 1 did not exit promptly")
                // Shared read must still be alive for waiter 2!
                await gate.resumeSuspended()
                await sync2.value
                precondition(fetchCalls == 1, "B4: expected 1 shared fetch, got \(fetchCalls)")
                precondition(p.items == ["shared-synced"] && p.loadState == .loaded,
                             "B4: cancelling waiter 1 killed waiter 2's shared read! items=\(p.items)")

                // B4-b: Cancelling an already-finished waiter 1 must never disturb a newer generation readForSync #2.
                let gate2 = SyncGate()
                p.onFetchLatest = { id in
                    await gate2.enterAndSuspend()
                    return SessionTranscript(sessionID: id, messages: ["gen2-synced"])
                }
                let syncGen2 = Task { @MainActor in await p.readForSync() }
                await gate2.waitUntilEntered()
                sync2.cancel() // late cancel on old generation
                await gate2.resumeSuspended()
                await syncGen2.value
                precondition(p.items == ["gen2-synced"], "B4-b: late cancel on old waiter disturbed gen2 read")
            }

            // 12. B6: Cold start resolves session A (no chat cache, same fetchToken throughout).
            // While A's HTTP fetch is suspended, live roster moves canonical to B. When A's HTTP
            // returns successfully with sessionID == "sess-A", it MUST be discarded (never displayed,
            // never settling outbox, never attaching to A), and the chat must reload B cleanly.
            do {
                let roster = RosterProbe()
                roster.isOnline = true
                roster.socket = 1
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                let p = Probe()
                p.roster = roster
                p.isBotChat = true
                p.sessionID = nil
                p.keptResult = nil
                let gateA = SyncGate()
                var fetchedIDs: [String] = []
                p.onFetchLatest = { id in
                    fetchedIDs.append(id)
                    if id == "sess-A" {
                        await gateA.enterAndSuspend()
                        return SessionTranscript(sessionID: "sess-A", messages: ["stale-A"])
                    }
                    return SessionTranscript(sessionID: "sess-B", messages: ["fresh-B"])
                }
                p.reload(attaching: true)
                await gateA.waitUntilEntered()
                let tokenBefore = p.fetchToken
                // Live roster updates canonical to sess-B while sess-A's load keeps the SAME token!
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                precondition(p.fetchToken == tokenBefore, "B6 setup: token unexpectedly changed")
                await gateA.resumeSuspended()
                // Await initial loadTask (which discards A and starts reload for B) then B's loadTask.
                await p.loadTask?.value
                await p.loadTask?.value
                precondition(p.sessionID == "sess-B", "B6: adopted stale session A (\(String(describing: p.sessionID)))")
                precondition(p.items == ["fresh-B"], "B6: displayed stale session A rows (\(p.items))")
                precondition(p.attachCalls == 1, "B6: attached to stale session A (attachCalls=\(p.attachCalls))")
                precondition(fetchedIDs == ["sess-A", "sess-B"], "B6: unexpected fetch order \(fetchedIDs)")

                // B6-b: Confirmed server compression redirect (resolved A, server returns transcript
                // with sessionID == "sess-B", roster also at "sess-B") IS accepted without extra reload.
                let roster2 = RosterProbe()
                roster2.isOnline = true
                roster2.socket = 1
                roster2.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                let p2 = Probe()
                p2.roster = roster2
                p2.isBotChat = true
                let gateComp = SyncGate()
                var compFetches = 0
                p2.onFetchLatest = { _ in
                    compFetches += 1
                    await gateComp.enterAndSuspend()
                    return SessionTranscript(sessionID: "sess-B", messages: ["compressed-B"])
                }
                p2.reload(attaching: true)
                await gateComp.waitUntilEntered()
                roster2.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                await gateComp.resumeSuspended()
                await p2.loadTask?.value
                precondition(compFetches == 1 && p2.sessionID == "sess-B" && p2.items == ["compressed-B"],
                             "B6-b: rejected confirmed compression redirect!")
            }

            print("r2 p2-2 readForSync probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r2 p2-2 readForSync probe passed"))
    }

    /// R3-2: Runs the REAL `TranscriptView.landOnSearchMatch()` together with the REAL
    /// `ConversationModel.loadEarlier()` to prove:
    /// 1. When cached rows render before `sessionID` resolves (`loadState == .loaded`, `sessionID == nil`),
    ///    search waits cleanly (no busy loop, 0 chances burned) until `sessionID` is ready, then
    ///    loads earlier pages and lands on the match.
    /// 2. Cancelling while waiting for `sessionID` exits promptly without calling `loadEarlier()`
    ///    or clearing a newer `searchFocus`.
    /// 3. Concurrent `isLoadingEarlier == true` does not burn a search page chance.
    /// 4. Non-progress (`loadEarlier() == false` with `sessionID != nil`) breaks cleanly instead
    ///    of hammering 5 consecutive failing fetches.
    @Test func realSearchFocusWaitsForSessionIDWithoutBurningBudgetOrBusyLooping() throws {
        let transcriptView = try AppProbe.source("App/Views/Chat/TranscriptView.swift")
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let sessionModels = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift")

        let sessionTranscriptDecl = try AppProbe.declaration(in: sessionModels, signature: "public struct SessionTranscript: Sendable")
        let landOnSearchMatch = try AppProbe.declaration(in: transcriptView, signature: "private func landOnSearchMatch() async")
        let loadWaiter = try AppProbe.declaration(in: model, signature: "private final class LoadWaiter")
        let waitForCurrentFetch = try AppProbe.declaration(in: model, signature: "func waitForCurrentFetch() async")
        let loadEarlier = try AppProbe.declaration(in: model, signature: "func loadEarlier() async -> Bool")
        let startsWhere = try AppProbe.declaration(in: model, signature: "private func startsWhere(_ rows: [SessionMessage]) -> Bool")

        let program = #"""
        import Foundation
        import Dispatch

        public struct ToolCall: Equatable, Sendable { public var id: String; public var name: String; public var arguments: String }
        public enum MessageContent: Equatable, Sendable {
            case text(String)
            public var text: String { switch self { case .text(let s): return s } }
        }
        public struct SessionMessage: Equatable, Sendable {
            public var id: Int?
            public var role: String
            public var content: MessageContent
            public var toolCalls: [ToolCall] = []
            public var toolCallID: String? = nil
            public var timestamp: Date? = nil
            public var displayKind: String? = nil
            public var isWaitingInQueue: Bool = false

            public func isSameMessage(as other: SessionMessage) -> Bool {
                if let a = id, let b = other.id, a == b { return true }
                guard let a = timestamp, let b = other.timestamp,
                      abs(a.timeIntervalSince(b)) < 0.001,
                      role == other.role,
                      content == other.content,
                      toolCallID == other.toolCallID,
                      toolCalls.map(\.id) == other.toolCalls.map(\.id) else { return false }
                return true
            }
        }
        \#(sessionTranscriptDecl)

        enum LoadState: Equatable { case idle, loading, loaded }
        enum LoadTrace { static func mark(_ a: String?, _ b: String) {} }
        struct TranscriptItem: Equatable { var id: String; var text: String }
        struct SearchFocus {
            var id = UUID()
            var needle: String
            func match(in rows: [TranscriptItem]) -> TranscriptItem? { rows.first { $0.text.contains(needle) } }
            func target(in rows: [TranscriptItem]) -> TranscriptItem? { match(in: rows) }
        }

        @MainActor
        final class ConversationStub {
            var stableKey: String? = "k"
            var isTornDown = false
            var isFinishing = false
            var botName: String? = "alpha"
            var sessionID: String? = nil
            var rowsSessionID: String? = nil
            var isSwitchingBotSession = false
            var loadState: LoadState = .loaded
            var hasEarlierMessages = true
            var isLoadingEarlier = false
            var rawMessages: [SessionMessage] = []
            var items: [TranscriptItem] = []
            var rows: [TranscriptItem] { items }
            var searchFocus: SearchFocus? = nil
            var loadTask: Task<Void, Never>? = nil
            var loadEarlierTask: Task<Bool, Never>? = nil
            var fetchToken: UUID? = nil
            var isFetchingTranscript: Bool { fetchToken != nil || loadTask != nil }
            var fetchCalls = 0
            var onFetchPage: ((String, Int, Int) async throws -> SessionTranscript)?

            func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
                fetchCalls += 1
                return try await onFetchPage!(id, limit, offset)
            }
            static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [TranscriptItem] {
                messages.map { TranscriptItem(id: "m\($0.id ?? 0)", text: $0.content.text) }
            }
            func preloadImages(for built: [TranscriptItem]) async {}
            func rebuild(from messages: [SessionMessage], built: [TranscriptItem]? = nil) {
                rawMessages = messages
                items = built ?? messages.map { TranscriptItem(id: "m\($0.id ?? 0)", text: $0.content.text) }
            }
            func settleOutbox() {}
            func saveCache() {}

            \#(loadWaiter)
            \#(waitForCurrentFetch)
            \#(loadEarlier)
            \#(startsWhere)
        }

        @MainActor
        final class ViewProbe {
            var conversation: ConversationStub
            var settled = true
            var pageDue = true
            var isPrepending = false
            var isFillDue = false
            var landedOn: TranscriptItem? = nil
            struct Restore { let isFollowing: Bool }
            struct Edge {
                var searchID: UUID?, warmRestored: Restore?
                var skippedWarmFill = false
            }
            var edge = Edge()
            var isFollowing = true, isCurrentWarmSession = true
            func pageCheck() -> @MainActor () -> Bool { { !Task.isCancelled } }
            \#(try AppProbe.declaration(in: transcriptView, signature: "private func rowScrollCheck()"))

            init(_ conversation: ConversationStub) { self.conversation = conversation }
            func land(on target: TranscriptItem) async { landedOn = target }

            \#(landOnSearchMatch)

            func invokeLandOnSearchMatch() async { await landOnSearchMatch() }
        }

        func row(_ id: Int, _ text: String) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        Task { @MainActor in
            // 1. Cache displayed first (`loadState == .loaded`, `sessionID == nil`), target sits
            // 3 earlier pages back; `sessionID` becomes ready after 60ms.
            do {
                let conv = ConversationStub()
                conv.rawMessages = (601...750).map { row($0, "msg-\($0)") }
                conv.items = conv.rawMessages.map { TranscriptItem(id: "m\($0.id!)", text: $0.content.text) }
                conv.sessionID = nil // cache displayed before live sessionID resolved!
                conv.loadState = .loaded
                conv.hasEarlierMessages = true
                conv.searchFocus = SearchFocus(needle: "TARGET-142")

                let allRows = (1...750).map { id in row(id, id == 142 ? "found TARGET-142 here" : "msg-\(id)") }
                conv.onFetchPage = { id, limit, offset in
                    let slice = Array(allRows.dropLast(offset).suffix(limit))
                    return SessionTranscript(sessionID: id, messages: slice, hasEarlier: offset + slice.count < allRows.count)
                }

                let view = ViewProbe(conv)
                let searchTask = Task { @MainActor in await view.invokeLandOnSearchMatch() }
                // Simulate live BotChat resolution arriving after 60ms while cache is already shown.
                try? await Task.sleep(for: .milliseconds(60))
                conv.sessionID = "sess-live-1"
                await searchTask.value

                precondition(view.landedOn?.id == "m142",
                             "R3-2: search burned budget before sessionID was ready! landed=\(String(describing: view.landedOn)) fetchCalls=\(conv.fetchCalls)")
                precondition(conv.fetchCalls == 3, "R3-2: expected 3 page fetches to reach row 142, got \(conv.fetchCalls)")
                precondition(conv.searchFocus == nil, "R3-2: searchFocus was not cleared after landing")
            }

            // 2. Cancelling while waiting for `sessionID` exits promptly with 0 fetches and
            // does NOT clear a newer searchFocus.
            do {
                let conv = ConversationStub()
                conv.rawMessages = (601...750).map { row($0, "msg-\($0)") }
                conv.items = conv.rawMessages.map { TranscriptItem(id: "m\($0.id!)", text: $0.content.text) }
                conv.sessionID = nil
                conv.loadState = .loaded
                conv.hasEarlierMessages = true
                let focus1 = SearchFocus(needle: "MISSING")
                conv.searchFocus = focus1
                let view = ViewProbe(conv)
                let task = Task { @MainActor in await view.invokeLandOnSearchMatch() }
                try? await Task.sleep(for: .milliseconds(50))
                let started = Date()
                task.cancel()
                await task.value
                precondition(Date().timeIntervalSince(started) < 1.0, "R3-2 cancel: did not exit promptly")
                precondition(conv.fetchCalls == 0, "R3-2 cancel: fetched despite nil sessionID")
                precondition(conv.searchFocus?.id == focus1.id, "R3-2 cancel: cleared searchFocus on cancellation")
            }

            // 3. Concurrent `isLoadingEarlier == true` waits cleanly without burning a search chance.
            do {
                let conv = ConversationStub()
                conv.rawMessages = (201...350).map { row($0, "msg-\($0)") }
                conv.items = conv.rawMessages.map { TranscriptItem(id: "m\($0.id!)", text: $0.content.text) }
                conv.sessionID = "sess-2"
                conv.loadState = .loaded
                conv.hasEarlierMessages = true
                conv.isLoadingEarlier = true
                conv.searchFocus = SearchFocus(needle: "CONCURRENT-99")
                let view = ViewProbe(conv)
                let task = Task { @MainActor in await view.invokeLandOnSearchMatch() }
                try? await Task.sleep(for: .milliseconds(50))
                // Concurrent earlier page finishes and delivers row 99.
                let delivered = (1...200).map { id in row(id, id == 99 ? "CONCURRENT-99" : "msg-\(id)") } + conv.rawMessages
                conv.rebuild(from: delivered)
                conv.hasEarlierMessages = false
                conv.isLoadingEarlier = false
                await task.value
                precondition(view.landedOn?.id == "m99", "R3-2 concurrent: did not land on match delivered by in-flight page")
                precondition(conv.fetchCalls == 0, "R3-2 concurrent: made redundant fetch")
            }

            // 4. Genuine non-progress (stuck .incomplete with sessionID != nil) stops after 1 attempt
            // instead of hammering 5 consecutive failing fetches.
            do {
                let conv = ConversationStub()
                conv.rawMessages = (251...400).map { row($0, "msg-\($0)") }
                conv.items = conv.rawMessages.map { TranscriptItem(id: "m\($0.id!)", text: $0.content.text) }
                conv.sessionID = "sess-stuck"
                conv.loadState = .loaded
                conv.hasEarlierMessages = true
                conv.searchFocus = SearchFocus(needle: "NEVER-FOUND")
                conv.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: (251...450).map { row($0, "msg-\($0)") }, hasEarlier: true)
                }
                let view = ViewProbe(conv)
                await view.invokeLandOnSearchMatch()
                precondition(conv.fetchCalls == 2, "R3-2 non-progress: hammered repeated failing loads (fetchCalls=\(conv.fetchCalls))")
                precondition(conv.hasEarlierMessages, "R3-2 non-progress: cleared hasEarlierMessages")
            }

            // 5. R4 Finding 5: Complete old cache (`hasEarlierMessages == false`) displays first
            // (`loadState == .loaded`) while initial network fetch is STILL in flight. New search
            // match arrives from server after 80ms -> search MUST wait for the initial fetch
            // instead of skipping the loop and clearing searchFocus!
            do {
                let conv = ConversationStub()
                conv.rawMessages = (1...50).map { row($0, "old-\($0)") }
                conv.items = conv.rawMessages.map { TranscriptItem(id: "m\($0.id!)", text: $0.content.text) }
                conv.sessionID = "sess-complete-cache"
                conv.loadState = .loaded
                conv.hasEarlierMessages = false // complete old cache!
                conv.searchFocus = SearchFocus(needle: "BRAND-NEW-51")
                let view = ViewProbe(conv)
                let networkFetch = Task { @MainActor in
                    defer { conv.loadTask = nil }
                    try? await Task.sleep(for: .milliseconds(80))
                    let updated = conv.rawMessages + [row(51, "BRAND-NEW-51 arrived from server")]
                    conv.rebuild(from: updated)
                }
                conv.loadTask = networkFetch
                await view.invokeLandOnSearchMatch()
                precondition(view.landedOn?.id == "m51",
                             "R4 Finding 5: complete old cache missed newly arrived search match! landed=\(String(describing: view.landedOn))")
                precondition(conv.searchFocus == nil, "R4 Finding 5: searchFocus not cleared after landing")
            }

            // 6. R4 Finding 5 cancel: cancelling search while waiting on a slow initial network fetch
            // exits promptly WITHOUT cancelling the conversation's network fetch itself!
            do {
                let conv = ConversationStub()
                conv.rawMessages = (1...50).map { row($0, "old-\($0)") }
                conv.items = conv.rawMessages.map { TranscriptItem(id: "m\($0.id!)", text: $0.content.text) }
                conv.sessionID = "sess-slow-cancel"
                conv.loadState = .loaded
                conv.hasEarlierMessages = false
                let focus = SearchFocus(needle: "SLOW-51")
                conv.searchFocus = focus
                let view = ViewProbe(conv)
                var networkCompleted = false
                let slowFetch = Task { @MainActor in
                    defer { conv.loadTask = nil }
                    try? await Task.sleep(for: .milliseconds(120))
                    networkCompleted = !Task.isCancelled
                }
                conv.loadTask = slowFetch
                let searchTask = Task { @MainActor in await view.invokeLandOnSearchMatch() }
                try? await Task.sleep(for: .milliseconds(30))
                let cancelAt = Date()
                searchTask.cancel()
                await searchTask.value
                precondition(Date().timeIntervalSince(cancelAt) < 0.08, "R4 Finding 5 cancel: did not exit promptly")
                precondition(conv.searchFocus?.id == focus.id, "R4 Finding 5 cancel: cleared searchFocus on cancel")
                await slowFetch.value
                precondition(networkCompleted, "R4 Finding 5 cancel: cancelling search killed the underlying network fetch!")
            }

            // A skipped warm fill must not bypass a real prepend or a cold opening.
            for restored in [false, true] {
                let conv = ConversationStub()
                conv.items = [TranscriptItem(id: "cached", text: "match")]
                conv.searchFocus = SearchFocus(needle: "match")
                let view = ViewProbe(conv)
                view.pageDue = false
                if restored {
                    view.edge.warmRestored = .init(isFollowing: false)
                    view.isFollowing = false
                    view.isPrepending = true
                }
                let search = Task { @MainActor in await view.invokeLandOnSearchMatch() }
                try? await Task.sleep(for: .milliseconds(80))
                precondition(view.landedOn == nil)
                if restored { view.isPrepending = false } else { view.pageDue = true }
                await search.value
                precondition(view.landedOn?.id == "cached" && conv.fetchCalls == 0)
            }
            print("r3-2 search focus probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r3-2 search focus probe passed"))
    }

    /// R5 P1-2 & P1-3: Exercises the real `ConversationModel` cached-scroll-up + outbox settlement
    /// path and Bot Chat canonical-switch + `ensureRuntime` + `reloadBotChat` path:
    /// 1. Scrolling up on a cached transcript (`251...400` -> `52...400`) before the slow initial
    ///    `reload()` has applied a fresh latest page must NEVER settle/re-queue `keptFromBefore`
    ///    item 401 into Up Next; once the fresh latest page arrives with row 401, it settles as
    ///    arrived; and if the fresh latest page confirms row 401 never arrived, it settles as held.
    /// 2. When a connected Bot Chat's canonical switches `A -> B` and `reloadBotChat` suspends in
    ///    async `prepare`, the old runtime A must ALREADY be invalidated before `prepare`, a user
    ///    send started during `prepare` via real `ensureRuntime()` must attach and target `sess-B`
    ///    (never reusing `rt-A` or resuming `sess-A`), and when `applyLoaded` returns `false` due
    ///    to the active turn, `reloadBotChat` must NOT prematurely mark `seenChat = B` or run
    ///    `settleOutbox()`.
    @Test func realCachedScrollUpAndCanonicalSendGuards() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let sessionModels = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift")
        let coldStart = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/BotMode/BotChatColdStart.swift")
        let submitCheck = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/SubmitCheck.swift")
        let sessionTranscriptDecl = try AppProbe.declaration(in: sessionModels, signature: "public struct SessionTranscript: Sendable")
        let loadEarlier = try AppProbe.declaration(in: model, signature: "func loadEarlier() async -> Bool")
        let startsWhere = try AppProbe.declaration(in: model, signature: "private func startsWhere(_ rows: [SessionMessage]) -> Bool")
        let fetchLatest = try AppProbe.declaration(in: model, signature: "private func fetchLatest(_ id: String, holding kept: [SessionMessage]? = nil) async throws -> SessionTranscript")
        let reload = try AppProbe.declaration(in: model, signature: "func reload(attaching: Bool)")
        let reloadBotChat = try AppProbe.declaration(in: model, signature: "fileprivate func reloadBotChat(attaching: Bool = true)")
        let isQuietlyRetryable = try AppProbe.declaration(in: model, signature: "private func isQuietlyRetryable(_ error: any Error) -> Bool")
        let retriesQuietly = try AppProbe.declaration(in: model, signature: "private func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool")
        let fold = try AppProbe.declaration(in: model, signature: "private func fold(_ transcript: SessionTranscript) -> FoldedPage")
        let commitPage = try AppProbe.declaration(in: model, signature: "private func commitPage(_ transcript: SessionTranscript, _ page: FoldedPage,")
        let merge = try AppProbe.declaration(in: model, signature: "private func merge(_ transcript: SessionTranscript) -> [SessionMessage]?")
        let applyLoaded = try AppProbe.declaration(in: model, signature: "private func applyLoaded(")
        let showKept = try AppProbe.declaration(in: model, signature: "private func showKept(_ cached: TranscriptCache.Entry?) async -> Bool")
        let settleOutbox = try AppProbe.declaration(in: model, signature: "private func settleOutbox(")
        let botRosterChanged = try AppProbe.declaration(in: model, signature: "func botRosterChanged(_ bot: BotProfile, previous: BotProfile?)")
        let isSwitchingBotSession = try AppProbe.declaration(in: model, signature: "private var isSwitchingBotSession: Bool")
        let ensureRuntime = try AppProbe.declaration(in: model, signature: "private func ensureRuntime() async throws -> String")
        let attachForSendSrc = try AppProbe.declaration(in: model, signature: "private func attachForSend() async throws -> String")
        let attachGatewayChatSrc = try AppProbe.declaration(in: model, signature: "fileprivate func attachGatewayChat(patient: Bool = false) async -> Bool?")
        let runGatewayTurnSrc = try AppProbe.declaration(in: model, signature: "fileprivate func runGatewayTurn(text: String, images: [ImageAttachment], files: [FileAttachment], messageID: UUID) async")
        let sendSrc = try AppProbe.declaration(in: model, signature: "func send()")
        #expect(attachForSendSrc.contains("if isSwitchingBotSession"))
        #expect(attachForSendSrc.contains("throw BotSessionSwitchRequired()"))
        #expect(attachGatewayChatSrc.contains("guard !isTornDown, !isSwitchingBotSession, sessionID == stored else { return nil }"))
        #expect(attachGatewayChatSrc.contains("canonical != stored"))
        #expect(runGatewayTurnSrc.contains("if !isBotRuntimeStillValid(runtime, boundSessionID: boundSessionID) {\n                    throw BotSessionSwitchRequired()"))
        #expect(runGatewayTurnSrc.contains("if error is BotSessionSwitchRequired"))
        #expect(runGatewayTurnSrc.contains("await takeBack(staged, runtime: stagedOn, roster: roster)"))
        #expect(runGatewayTurnSrc.contains("restoreDraft("))
        #expect(sendSrc.contains("if isSwitchingBotSession"))

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        public enum JSONValue: Equatable, Sendable {
            case string(String), number(Double), bool(Bool), null
            var stringValue: String? { if case .string(let s) = self { return s }; return nil }
        }
        public struct ToolCall: Equatable, Sendable { public var id: String; public var name: String; public var arguments: String }
        public enum MessageContent: Equatable, Sendable {
            case text(String)
            public var text: String { switch self { case .text(let s): return s } }
        }
        public struct SessionMessage: Equatable, Sendable {
            public var id: Int?
            public var role: String
            public var content: MessageContent
            public var toolCalls: [ToolCall] = []
            public var toolCallID: String? = nil
            public var timestamp: Date? = nil
            public var displayKind: String? = nil
            public var isWaitingInQueue: Bool = false

            public func isSameMessage(as other: SessionMessage) -> Bool {
                if let a = id, let b = other.id, a == b { return true }
                guard let a = timestamp, let b = other.timestamp,
                      abs(a.timeIntervalSince(b)) < 0.001,
                      role == other.role,
                      content == other.content,
                      toolCallID == other.toolCallID,
                      toolCalls.map(\.id) == other.toolCalls.map(\.id) else { return false }
                return true
            }
        }
        \#(sessionTranscriptDecl)
        \#(coldStart.replacingOccurrences(of: "import Foundation", with: ""))
        \#(submitCheck.replacingOccurrences(of: "import Foundation", with: ""))

        enum LoadState: Equatable { case idle, loading, loaded, failed(HermesError) }
        enum HermesError: Error, Equatable {
            case notFound(message: String?)
            case invalidResponse(String)
            static func botMode(_ e: any Error) -> HermesError { .invalidResponse("\(e)") }
        }
        enum GatewaySocket { enum Failure: Error { case notConnected } }
        struct GatewayRPCError: Error { var code: Int }
        enum BackendClient {
            enum Failure: Error { case http(Int, String?) }
            static func isSlowAnswer(_ e: any Error) -> Bool { false }
            static func isUnroutedPath(_ s: String) -> Bool { false }
        }
        enum LoadTrace { static func begin(_ a: String, _ b: String) {}; static func mark(_ a: String?, _ b: String) {} }
        enum ConnectionLog { static let logger = Logger(subsystem: "probe", category: "test") }
        enum TranscriptCache { struct Entry { var sessionID: String; var messages: [SessionMessage]; var hasEarlier: Bool } }
        struct QueuedFollowUp: Equatable {
            enum Note { case mayHaveArrived }
            var text: String
            var isHeld = false
            var note: Note? = nil
        }
        struct KeptOutboxItem { var message: QueuedFollowUp; var sentAt: Date; var knownNewestID: Int? }
        struct BotSession: Equatable { var id: String; var resolvedID: String { id }; var lastActive: Date? = nil; var messageCount: Int? = nil; var preview: String? = nil }
        struct BotProfile: Equatable { var name: String; var canonicalSession: BotSession? = nil; var activitySession: BotSession? = nil }
        struct BotChatMark: Equatable {
            var count: Int?; var preview: String?
            init(_ s: BotSession) { count = s.messageCount; preview = s.preview }
        }
        struct ReplayCursor {}
        struct SessionCall { var method: String; var params: [String: JSONValue] }
        enum SessionWire { static func createBotChat(profile: String, sessionAuthority: Bool) -> [String: JSONValue] { [:] } }
        struct WorkspaceStub { var client: Int? = 1 }
        enum TurnEvent { case sessionChanged(String) }

        final class RosterStub: @unchecked Sendable {
            var isConnected = true
            var bots: [String: BotProfile] = [:]
            var resolveCalls = 0
            func bot(named name: String) -> BotProfile? { bots[name] }
            func retryNow() {}
            func resolveBotChat(_ name: String) async throws -> String? {
                resolveCalls += 1
                return bots[name]?.canonicalSession?.resolvedID
            }
            func request(_ builder: (Bool) -> SessionCall) async throws -> [String: JSONValue] {
                ["session_id": .string("rt-created"), "stored_session_id": .string("sess-created")]
            }
            func request(_ method: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue] { [:] }
        }

        @MainActor
        final class Probe {
            private struct FoldedPage {
                var messages: [SessionMessage]
                var hasEarlier: Bool
                var changed: Bool
            }

            var isTornDown = false
            var isBotChat = false
            var botName: String? = nil
            var botChatTitle = "Bot"
            var roster: RosterStub? = nil
            var workspace: WorkspaceStub? = WorkspaceStub()
            var canUseBackend = false
            var canLoadTranscript = true
            var usesGateway = false
            var stableKey: String? = "k"
            var sessionID: String? = "s1"
            var rowsSessionID: String? = nil
            var switchingToSessionID: String? = nil
            var runtimeSessionID: String? = nil
            private struct BotSessionSwitchRequired: Error {}
            var replayCursor = ReplayCursor()
            var rawMessages: [SessionMessage] = []
            var items: [String] = []
            var turnReceipts: [String] = []
            var hasEarlierMessages = false
            var isLoadingEarlier = false
            var isWorking = false
            var isFinishing = false
            var live: String? = nil
            var pendingUser: String? = nil
            var inFlightTurnKey: String? { pendingUser ?? live }
            var turnInFlight: Bool { pendingUser != nil || live != nil }
            var loadState: LoadState = .idle
            var banner: HermesError? = nil
            var lastFetchedAt: Date? = nil
            var latestFetchedSessionID: String? = nil
            var needsReconcile = false
            var sendOnLoad: String? = nil
            var draft = ""
            var waitingChat: String? = nil
            var checksQueueAfterLoad = false
            var quietRetries = 0
            var quietRetry: Task<Void, Never>? = nil
            var loadTask: Task<Void, Never>? = nil
            var loadEarlierTask: Task<Bool, Never>? = nil
            var fetchToken: UUID? = nil
            var fetchIsAttaching = true
            var backgroundSyncRetryDelays: [Duration] = [.milliseconds(20)]
            var remainingBackgroundSyncAttempts: Int? = nil
            var backgroundSyncChainID: UUID? = nil
            var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
            var fetchAgain = false
            var reconnectGeneration = 0
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil
            var keptFromBefore: [KeptOutboxItem] = []
            var queue: [QueuedFollowUp] = []
            var isFetching: Bool { fetchToken != nil }

            var cachedEntry: TranscriptCache.Entry? = nil
            var attachedForSendSessions: [String?] = []
            var attachedGatewaySessions: [String?] = []
            var saveOutboxCalls = 0
            var onFetchPage: ((String, Int, Int) async throws -> SessionTranscript)?
            nonisolated(unsafe) static var onPrepare: (([SessionMessage]) async -> [String])? = nil

            func keptTranscript() async -> TranscriptCache.Entry? { cachedEntry }
            func historyUnderTurn(_ messages: [SessionMessage]) -> [SessionMessage] { messages }
            func latest(_ page: SessionTranscript, overKept kept: TranscriptCache.Entry?, id: String) async throws -> SessionTranscript { page }
            func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
                try await onFetchPage!(id, limit, offset)
            }
            static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [String] {
                if let onPrepare { return await onPrepare(messages) }
                return messages.map(\.content.text)
            }
            func preloadImages(for built: [String]) async {}
            func rebuild(from messages: [SessionMessage], built: [String]? = nil) {
                rawMessages = messages
                items = built ?? messages.map(\.content.text)
                rowsGeneration += 1
            }
            func saveCache() {}
            func showHistoryUnderTurn(_ t: SessionTranscript, read: Int) async {}
            func send() {}
            func apply(_ event: TurnEvent) {}
            func settleLostTurn() {}
            func settleUncertainTurn() {}
            func attachGatewayChat() async -> Bool? {
                attachedGatewaySessions.append(sessionID)
                runtimeSessionID = sessionID.map { "rt-\($0)" }
                return true
            }
            func attachForSend() async throws -> String {
                attachedForSendSessions.append(sessionID)
                let rt = "rt-\(sessionID ?? "nil")"
                runtimeSessionID = rt
                return rt
            }
            func ensureChatRuntime() async throws -> String { "rt-chat" }
            func askUnheardRun() async {}
            func drainQueueIfIdle(afterLoad: Bool) {}
            func animateRows(_ body: () -> Void) { body() }
            func saveOutbox() { saveOutboxCalls += 1 }
            func reload() { reload(attaching: true) }

            \#(loadEarlier)
            \#(startsWhere)
            \#(fetchLatest)
            \#(reload)
            \#(reloadBotChat)
            \#(isQuietlyRetryable)
            \#(retriesQuietly)
            \#(fold)
            \#(commitPage)
            \#(merge)
            \#(applyLoaded)
            \#(showKept)
            \#(settleOutbox)
            \#(botRosterChanged)
            \#(isSwitchingBotSession)
            \#(ensureRuntime)

            var switchingFlag: Bool { isSwitchingBotSession }
            func invokeEnsureRuntime() async throws -> String { try await ensureRuntime() }
        }

        func row(_ id: Int, _ text: String) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        actor SyncGate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false
            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }
            func enterAndSuspend() async {
                didEnter = true
                entered?.resume()
                entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }
            func resumeSuspended() {
                didRelease = true
                release?.resume()
                release = nil
            }
        }

        Task { @MainActor in
            // 1. R5 P1-2: Normal chat relaunches with cached 251...400; outbox item was already stored
            // as row 401 on the server. Initial reload's fetchLatest is slow; user scrolls up first
            // (`52...251` -> `52...400`). Must NOT prematurely settle/re-queue 401 into Up Next!
            do {
                let p = Probe()
                p.sessionID = "s1"
                p.loadState = .idle
                let cachedRows = (251...400).map { row($0, "m\($0)") }
                p.cachedEntry = TranscriptCache.Entry(sessionID: "s1", messages: cachedRows, hasEarlier: true)
                let row401Time = Date(timeIntervalSince1970: 1_790_000_401)
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "m401"), sentAt: row401Time, knownNewestID: 400)]

                let latestGate = SyncGate()
                p.onFetchPage = { id, limit, offset in
                    if offset == 0 {
                        await latestGate.enterAndSuspend()
                        let slice = (378...401).map { row($0, "m\($0)") }
                        return SessionTranscript(sessionID: id, messages: slice, hasEarlier: true)
                    }
                    // loadEarlier() at offset == 150 returns 52...251
                    let slice = (52...251).map { row($0, "m\($0)") }
                    return SessionTranscript(sessionID: id, messages: slice, hasEarlier: true)
                }

                p.reload(attaching: true)
                await latestGate.waitUntilEntered()
                // Wait for showKept to display cached 251...400 while fetchLatest is still suspended.
                while p.rawMessages.isEmpty { await Task.yield() }
                precondition(p.rawMessages.first?.id == 251 && p.rawMessages.last?.id == 400, "P1-2 setup: cache did not show")

                // User scrolls up BEFORE the fresh latest page arrives!
                let progressed = await p.loadEarlier()
                precondition(progressed && p.rawMessages.first?.id == 52 && p.rawMessages.last?.id == 400,
                             "P1-2 setup: cached scroll-up did not prepend 52...251")
                precondition(p.keptFromBefore.count == 1 && p.queue.isEmpty,
                             "R5 P1-2: cached scroll-up prematurely settled/re-queued row 401 before fresh latest page arrived! kept=\(p.keptFromBefore.count) queue=\(p.queue.count)")

                // Now the slow latest page returns with row 401 -> must settle as ARRIVED (no duplicate in Up Next)!
                await latestGate.resumeSuspended()
                await p.loadTask?.value
                precondition(p.rawMessages.last?.id == 401, "R5 P1-2: latest page did not merge row 401")
                precondition(p.keptFromBefore.isEmpty && p.queue.isEmpty,
                             "R5 P1-2: fresh latest page with row 401 did not settle outbox cleanly! kept=\(p.keptFromBefore.count) queue=\(p.queue.count)")
            }

            // 1b. R5 P1-2 negative check: once a fresh latest page genuinely confirms row 401 never
            // arrived (server still ends at 400) and history covers 400, outbox DOES move to Up Next.
            do {
                let p = Probe()
                p.sessionID = "s1"
                p.loadState = .idle
                let cachedRows = (251...400).map { row($0, "m\($0)") }
                p.cachedEntry = TranscriptCache.Entry(sessionID: "s1", messages: cachedRows, hasEarlier: true)
                let row401Time = Date(timeIntervalSince1970: 1_790_000_401)
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "m401"), sentAt: row401Time, knownNewestID: 400)]
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: (377...400).map { row($0, "m\($0)") }, hasEarlier: true)
                }
                p.reload(attaching: true)
                await p.loadTask?.value
                precondition(p.keptFromBefore.isEmpty && p.queue.count == 1 && p.queue[0].isHeld,
                             "R5 P1-2 negative: fresh latest page without row 401 should hold item in Up Next")
            }

            // 2. R5 P1-3: Connected to A (`sessionID="sess-A"`, `runtimeSessionID="rt-A"`).
            // Canonical switches A -> B; B's transcript returns and suspends in `prepare`.
            // Before `prepare` completes:
            //   (a) old runtime A must already be invalidated (`runtimeSessionID == nil`),
            //   (b) a send started during `prepare` via real `ensureRuntime()` must attach `sess-B`
            //       and return `"rt-sess-B"` (NEVER `"rt-A"` or `"sess-A"`),
            //   (c) when `prepare` finishes and `applyLoaded` returns `false` because a turn is now
            //       in flight, `reloadBotChat` must NOT mark `seenChat = BotChatMark(B)` or settle outbox!
            do {
                let p = Probe()
                let roster = RosterStub()
                let botA = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A", lastActive: Date(), messageCount: 1, preview: "from-A"))
                let botB = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B", lastActive: Date().addingTimeInterval(5), messageCount: 2, preview: "from-B"))
                roster.bots["alpha"] = botA
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(1, "from-A")]
                p.items = ["from-A"]
                p.loadState = .loaded
                p.seenChat = BotChatMark(botA.canonicalSession!)
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "pending"), sentAt: Date(), knownNewestID: 1)]

                let prepareGate = SyncGate()
                Probe.onPrepare = { msgs in
                    await prepareGate.enterAndSuspend()
                    return msgs.map(\.content.text)
                }
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: [row(10, "from-B")], hasEarlier: false)
                }

                // Canonical moves A -> B and reloadBotChat fetches B, suspending in prepare.
                roster.bots["alpha"] = botB
                p.reload(attaching: true)
                await prepareGate.waitUntilEntered()

                // (a) Old runtime A must ALREADY be invalidated before async prepare, and sessionID
                // must remain sess-A (never relabelling A's rows as B before prepare commits)!
                precondition(p.runtimeSessionID == nil,
                             "R5 P1-3: old runtime A survived into async prepare (\(String(describing: p.runtimeSessionID)))")
                precondition(p.sessionID == "sess-A",
                             "R6 single-identity: relabelled A's rows during prepare (\(String(describing: p.sessionID)))")

                // (b) Send attempt during prepare MUST fail closed (never reuse rt-A, never silently
                // mutate sessionID to sess-B behind rawMessages' back)!
                p.isWorking = true
                p.live = "user-turn"
                var blocked = false
                do {
                    let rt = try await p.invokeEnsureRuntime()
                    fatalError("R5/R6 P1-3: ensureRuntime returned \(rt) during canonical switch!")
                } catch {
                    blocked = true
                }
                precondition(blocked && p.attachedForSendSessions.isEmpty && p.sessionID == "sess-A",
                             "R5/R6 P1-3: send during prepare was not safely blocked (attached=\(p.attachedForSendSessions), sessionID=\(String(describing: p.sessionID)))")

                // (c) Resume prepare -> applyLoaded returns false due to active turn -> must NOT mark seenChat=B or settle outbox!
                await prepareGate.resumeSuspended()
                await p.loadTask?.value
                Probe.onPrepare = nil
                precondition(p.seenChat != BotChatMark(botB.canonicalSession!),
                             "R5 P1-3: reloadBotChat prematurely recorded seenChat=B even though applyLoaded returned false!")
                precondition(p.keptFromBefore.count == 1 && p.queue.isEmpty,
                             "R5 P1-3: reloadBotChat prematurely settled outbox even though applyLoaded returned false!")
            }

            // 2b. R5 P1-3: Even if `botRosterChanged` fires before reload starts, old runtime A is
            // invalidated immediately; and even if roster's `canonicalSession` is nil during `prepare`,
            // clearing stale `sessionID` before `prepare` forces `ensureRuntime()` to resolve B via
            // `resolveBotChat` instead of re-attaching stale `sess-A`!
            do {
                let p = Probe()
                let roster = RosterStub()
                let sessionA = BotSession(id: "sess-A", lastActive: Date(), messageCount: 1, preview: "A")
                let sessionB = BotSession(id: "sess-B", lastActive: Date().addingTimeInterval(5), messageCount: 2, preview: "B")
                let botA = BotProfile(name: "alpha", canonicalSession: sessionA, activitySession: sessionA)
                let botB = BotProfile(name: "alpha", canonicalSession: sessionB, activitySession: sessionB)
                roster.bots["alpha"] = botA
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.loadState = .loaded
                p.seenChat = BotChatMark(sessionA)
                p.seenActivity = sessionA.lastActive
                // First verify botRosterChanged immediately drops stale rt-A even before fetch completes.
                roster.bots["alpha"] = botB
                let fetchGate = SyncGate()
                p.onFetchPage = { id, _, _ in
                    await fetchGate.enterAndSuspend()
                    return SessionTranscript(sessionID: id, messages: [row(10, "B")], hasEarlier: false)
                }
                p.botRosterChanged(botB, previous: botA)
                precondition(p.runtimeSessionID == nil, "R5 P1-3: botRosterChanged did not immediately clear stale rt-A")
                await fetchGate.waitUntilEntered()
                p.isTornDown = true
                await fetchGate.resumeSuspended()
                await p.loadTask?.value
            }

            // 2c. R5/R6 P1-3: Marking switchingToSessionID + clearing runtimeSessionID before async
            // prepare blocks sends to stale A during prepare, and once prepare commits B, sends
            // cleanly attach sess-B!
            do {
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                let prepareGate = SyncGate()
                Probe.onPrepare = { msgs in
                    await prepareGate.enterAndSuspend()
                    return msgs.map(\.content.text)
                }
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = "sess-A"
                p.rowsSessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(1, "from-A")]
                p.items = ["from-A"]
                p.loadState = .loaded
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: [row(10, "from-B")], hasEarlier: false)
                }
                p.reload(attaching: true)
                await prepareGate.waitUntilEntered()
                precondition(p.runtimeSessionID == nil && p.switchingToSessionID == "sess-B" && p.sessionID == "sess-A",
                             "R5/R6 P1-3 (2c): wrong pre-prepare switch state!")
                var blocked = false
                do {
                    _ = try await p.invokeEnsureRuntime()
                } catch {
                    blocked = true
                }
                precondition(blocked && p.attachedForSendSessions.isEmpty, "R5/R6 P1-3 (2c): send during prepare was not blocked")
                await prepareGate.resumeSuspended()
                await p.loadTask?.value
                Probe.onPrepare = nil
                let runtime: String
                do {
                    runtime = try await p.invokeEnsureRuntime()
                } catch {
                    fatalError("R5/R6 P1-3 (2c): post-commit ensureRuntime threw \(error)")
                }
                precondition(runtime == "rt-sess-B" && p.attachedGatewaySessions == ["sess-B"],
                             "R5/R6 P1-3 (2c): failed to attach sess-B after prepare committed (\(runtime), \(p.attachedGatewaySessions))")
            }

            print("r5 cached-scroll-up + canonical-send probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r5 cached-scroll-up + canonical-send probe passed"))
    }

    /// R6: Reproduces and verifies all three single-identity consistency and compressed-outbox
    /// regressions using real `ConversationModel` methods:
    /// 1. P1 (Cross-session splice): Sending during `prepare(B)` must NOT mutate `sessionID` to B
    ///    while `rawMessages` still belong to A, and `loadEarlier()` / `saveCache()` must never
    ///    splice B's history onto A or cache A's rows under B.
    /// 2. P1 (Turn completion reverting to A & pre-submit switch): Finishing a `LiveTurn` whose
    ///    `sessionID` is stale A must NEVER revert `self.sessionID` from B back to A or fetch A;
    ///    and a canonical switch during a send before submit must pause cleanly, preserve the
    ///    retryable draft, and trigger canonical reload instead of silently redirecting behind
    ///    `LiveTurn`'s back.
    /// 3. P2 (Compressed normal-chat redirect outbox settlement): When a normal chat's `reload`
    ///    adopts a server-redirected `transcript.sessionID` (e.g. compaction rotation), freshness
    ///    (`latestFetchedSessionID`) must bind to the committed `self.sessionID` so `settleOutbox()`
    ///    settles missing and arrived items instead of silently skipping them.
    @Test func realSingleIdentityConsistencyAndCompressedOutboxSettlement() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let sessionModels = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift")
        let coldStart = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/BotMode/BotChatColdStart.swift")
        let submitCheck = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/SubmitCheck.swift")
        let sessionTranscriptDecl = try AppProbe.declaration(in: sessionModels, signature: "public struct SessionTranscript: Sendable")
        let loadEarlier = try AppProbe.declaration(in: model, signature: "func loadEarlier() async -> Bool")
        let startsWhere = try AppProbe.declaration(in: model, signature: "private func startsWhere(_ rows: [SessionMessage]) -> Bool")
        let fetchLatest = try AppProbe.declaration(in: model, signature: "private func fetchLatest(_ id: String, holding kept: [SessionMessage]? = nil) async throws -> SessionTranscript")
        let reload = try AppProbe.declaration(in: model, signature: "func reload(attaching: Bool)")
        let reloadBotChat = try AppProbe.declaration(in: model, signature: "fileprivate func reloadBotChat(attaching: Bool = true)")
        let isQuietlyRetryable = try AppProbe.declaration(in: model, signature: "private func isQuietlyRetryable(_ error: any Error) -> Bool")
        let retriesQuietly = try AppProbe.declaration(in: model, signature: "private func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool")
        let fold = try AppProbe.declaration(in: model, signature: "private func fold(_ transcript: SessionTranscript) -> FoldedPage")
        let commitPage = try AppProbe.declaration(in: model, signature: "private func commitPage(_ transcript: SessionTranscript, _ page: FoldedPage,")
        let merge = try AppProbe.declaration(in: model, signature: "private func merge(_ transcript: SessionTranscript) -> [SessionMessage]?")
        let applyLoaded = try AppProbe.declaration(in: model, signature: "private func applyLoaded(")
        let showKept = try AppProbe.declaration(in: model, signature: "private func showKept(_ cached: TranscriptCache.Entry?) async -> Bool")
        let saveCache = try AppProbe.declaration(in: model, signature: "private func saveCache()")
        let settleOutbox = try AppProbe.declaration(in: model, signature: "private func settleOutbox()")
        let botRosterChanged = try AppProbe.declaration(in: model, signature: "func botRosterChanged(_ bot: BotProfile, previous: BotProfile?)")
        let isSwitchingBotSession = try AppProbe.declaration(in: model, signature: "private var isSwitchingBotSession: Bool")
        let ensureRuntime = try AppProbe.declaration(in: model, signature: "private func ensureRuntime() async throws -> String")
        let resolveFinishedTurnSession = try AppProbe.declaration(in: model, signature: "private func resolveFinishedTurnSession(_ finished: LiveTurn) -> (fetchID: String?, reloadCanonical: Bool)")
        let finishTurnSrc = try AppProbe.declaration(in: model, signature: "private func finishTurn(fetch: @escaping (String) async throws -> SessionTranscript) async")

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        public enum JSONValue: Equatable, Sendable {
            case string(String), number(Double), bool(Bool), null
            var stringValue: String? { if case .string(let s) = self { return s }; return nil }
        }
        public struct ToolCall: Equatable, Sendable { public var id: String; public var name: String; public var arguments: String }
        public enum MessageContent: Equatable, Sendable {
            case text(String)
            public var text: String { switch self { case .text(let s): return s } }
        }
        public struct SessionMessage: Equatable, Sendable {
            public var id: Int?
            public var role: String
            public var content: MessageContent
            public var toolCalls: [ToolCall] = []
            public var toolCallID: String? = nil
            public var timestamp: Date? = nil
            public var displayKind: String? = nil
            public var isWaitingInQueue: Bool = false

            public func isSameMessage(as other: SessionMessage) -> Bool {
                if let a = id, let b = other.id, a == b { return true }
                guard let a = timestamp, let b = other.timestamp,
                      abs(a.timeIntervalSince(b)) < 0.001,
                      role == other.role,
                      content == other.content,
                      toolCallID == other.toolCallID,
                      toolCalls.map(\.id) == other.toolCalls.map(\.id) else { return false }
                return true
            }
        }
        \#(sessionTranscriptDecl)
        \#(coldStart.replacingOccurrences(of: "import Foundation", with: ""))
        \#(submitCheck.replacingOccurrences(of: "import Foundation", with: ""))

        enum LoadState: Equatable { case idle, loading, loaded, failed(HermesError) }
        enum HermesError: Error, Equatable {
            case notFound(message: String?)
            case invalidResponse(String)
            static func botMode(_ e: any Error) -> HermesError { .invalidResponse("\(e)") }
        }
        enum GatewaySocket { enum Failure: Error { case notConnected } }
        struct GatewayRPCError: Error { var code: Int }
        enum BackendClient {
            enum Failure: Error { case http(Int, String?) }
            static func isSlowAnswer(_ e: any Error) -> Bool { false }
            static func isUnroutedPath(_ s: String) -> Bool { false }
        }
        enum LoadTrace { static func begin(_ a: String, _ b: String) {}; static func mark(_ a: String?, _ b: String) {} }
        enum ConnectionLog { static let logger = Logger(subsystem: "probe", category: "test") }
        enum TranscriptCache {
            struct Entry { var sessionID: String; var messages: [SessionMessage]; var hasEarlier: Bool }
            nonisolated(unsafe) static var saved: [(sessionID: String, messageIDs: [Int])] = []
            static func save(_ key: String, gateway: UUID, sessionID: String, messages: [SessionMessage], hasEarlier: Bool) {
                saved.append((sessionID, messages.compactMap(\.id)))
            }
        }
        struct QueuedFollowUp: Equatable {
            enum Note { case mayHaveArrived }
            var text: String
            var isHeld = false
            var note: Note? = nil
        }
        struct KeptOutboxItem { var message: QueuedFollowUp; var sentAt: Date; var knownNewestID: Int? }
        struct BotSession: Equatable { var id: String; var resolvedID: String { id }; var lastActive: Date? = nil; var messageCount: Int? = nil; var preview: String? = nil }
        struct BotProfile: Equatable { var name: String; var canonicalSession: BotSession? = nil; var activitySession: BotSession? = nil }
        struct BotChatMark: Equatable {
            var count: Int?; var preview: String?
            init(_ s: BotSession) { count = s.messageCount; preview = s.preview }
        }
        struct ReplayCursor {}
        struct SessionCall { var method: String; var params: [String: JSONValue] }
        enum SessionWire { static func createBotChat(profile: String, sessionAuthority: Bool) -> [String: JSONValue] { [:] } }
        struct WidgetsStub { var gatewayID = UUID() }
        struct WorkspaceStub { var client: Int? = 1; var widgets = WidgetsStub() }
        enum TurnEvent { case sessionChanged(String) }
        struct LiveTurn {
            var sessionID: String?
            var didChangeSession = false
        }

        final class RosterStub: @unchecked Sendable {
            var botID = UUID()
            var isConnected = true
            var bots: [String: BotProfile] = [:]
            func bot(named name: String) -> BotProfile? { bots[name] }
            func retryNow() {}
            func resolveBotChat(_ name: String) async throws -> String? {
                bots[name]?.canonicalSession?.resolvedID
            }
            func request(_ builder: (Bool) -> SessionCall) async throws -> [String: JSONValue] {
                ["session_id": .string("rt-created"), "stored_session_id": .string("sess-created")]
            }
            func request(_ method: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue] { [:] }
        }

        @MainActor
        final class Probe {
            private struct FoldedPage {
                var messages: [SessionMessage]
                var hasEarlier: Bool
                var changed: Bool
            }

            var isTornDown = false
            var isBotChat = false
            var botName: String? = nil
            var botChatTitle = "Bot"
            var roster: RosterStub? = nil
            var workspace: WorkspaceStub? = WorkspaceStub()
            var canUseBackend = false
            var canLoadTranscript = true
            var usesGateway = false
            var stableKey: String? = "k"
            var cacheKey: String? = "cache-k"
            var sessionID: String? = "s1"
            var rowsSessionID: String? = nil
            var switchingToSessionID: String? = nil
            var runtimeSessionID: String? = nil
            private struct BotSessionSwitchRequired: Error {}
            var replayCursor = ReplayCursor()
            var rawMessages: [SessionMessage] = []
            var items: [String] = []
            var turnReceipts: [String] = []
            var hasEarlierMessages = false
            var isLoadingEarlier = false
            var isWorking = false
            var isFinishing = false
            var live: String? = nil
            var pendingUser: String? = nil
            var inFlightTurnKey: String? { pendingUser ?? live }
            var turnInFlight: Bool { pendingUser != nil || live != nil }
            var loadState: LoadState = .idle
            var banner: HermesError? = nil
            var lastFetchedAt: Date? = nil
            var latestFetchedSessionID: String? = nil
            var needsReconcile = false
            var sendOnLoad: String? = nil
            var draft = ""
            var waitingChat: String? = nil
            var checksQueueAfterLoad = false
            var quietRetries = 0
            var quietRetry: Task<Void, Never>? = nil
            var loadTask: Task<Void, Never>? = nil
            var loadEarlierTask: Task<Bool, Never>? = nil
            var fetchToken: UUID? = nil
            var fetchIsAttaching = true
            var backgroundSyncRetryDelays: [Duration] = [.milliseconds(20)]
            var remainingBackgroundSyncAttempts: Int? = nil
            var backgroundSyncChainID: UUID? = nil
            var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
            var fetchAgain = false
            var reconnectGeneration = 0
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil
            var keptFromBefore: [KeptOutboxItem] = []
            var queue: [QueuedFollowUp] = []
            var isFetching: Bool { fetchToken != nil }

            var cachedEntry: TranscriptCache.Entry? = nil
            var attachedForSendSessions: [String?] = []
            var fetchedPageSessions: [String] = []
            var onFetchPage: ((String, Int, Int) async throws -> SessionTranscript)?
            nonisolated(unsafe) static var onPrepare: (([SessionMessage]) async -> [String])? = nil

            func keptTranscript() async -> TranscriptCache.Entry? { cachedEntry }
            func historyUnderTurn(_ messages: [SessionMessage]) -> [SessionMessage] { messages }
            func latest(_ page: SessionTranscript, overKept kept: TranscriptCache.Entry?, id: String) async throws -> SessionTranscript { page }
            func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
                fetchedPageSessions.append(id)
                return try await onFetchPage!(id, limit, offset)
            }
            static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [String] {
                if let onPrepare { return await onPrepare(messages) }
                return messages.map(\.content.text)
            }
            func preloadImages(for built: [String]) async {}
            func rebuild(from messages: [SessionMessage], built: [String]? = nil) {
                rawMessages = messages
                items = built ?? messages.map(\.content.text)
                rowsGeneration += 1
            }
            func showHistoryUnderTurn(_ t: SessionTranscript, read: Int) async {}
            func send() {}
            func apply(_ event: TurnEvent) {}
            func settleLostTurn() {}
            func settleUncertainTurn() {}
            func attachGatewayChat() async -> Bool? {
                runtimeSessionID = sessionID.map { "rt-\($0)" }
                return true
            }
            func attachForSend() async throws -> String {
                attachedForSendSessions.append(sessionID)
                let rt = "rt-\(sessionID ?? "nil")"
                runtimeSessionID = rt
                return rt
            }
            func ensureChatRuntime() async throws -> String { "rt-chat" }
            func askUnheardRun() async {}
            func drainQueueIfIdle(afterLoad: Bool) {}
            func animateRows(_ body: () -> Void) { body() }
            func saveOutbox() {}
            func reload() { reload(attaching: true) }

            \#(loadEarlier)
            \#(startsWhere)
            \#(fetchLatest)
            \#(reload)
            \#(reloadBotChat)
            \#(isQuietlyRetryable)
            \#(retriesQuietly)
            \#(fold)
            \#(commitPage)
            \#(merge)
            \#(applyLoaded)
            \#(showKept)
            \#(saveCache)
            \#(settleOutbox)
            \#(botRosterChanged)
            \#(isSwitchingBotSession)
            \#(ensureRuntime)
            \#(resolveFinishedTurnSession)

            var switchingFlag: Bool { isSwitchingBotSession }
            func invokeEnsureRuntime() async throws -> String { try await ensureRuntime() }
            func invokeResolveFinishedTurnSession(_ finished: LiveTurn) -> (fetchID: String?, reloadCanonical: Bool) {
                resolveFinishedTurnSession(finished)
            }
        }

        func row(_ id: Int, _ text: String) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        actor SyncGate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false
            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }
            func enterAndSuspend() async {
                didEnter = true
                entered?.resume()
                entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }
            func resumeSuspended() {
                didRelease = true
                release?.resume()
                release = nil
            }
        }

        Task { @MainActor in
            // 1. R6 P2: Normal chat compaction redirect adopts server's new `transcript.sessionID`.
            // Freshness (`latestFetchedSessionID`) MUST bind to the committed `self.sessionID`
            // ("rotated-s2"), NOT the shadowed local old ID ("old-s1"), so `settleOutbox()` settles!
            do {
                let p = Probe()
                p.sessionID = "old-s1"
                p.rowsSessionID = "old-s1"
                p.loadState = .idle
                let oldRows = (1...150).map { row($0, "m\($0)") }
                p.cachedEntry = TranscriptCache.Entry(sessionID: "old-s1", messages: oldRows, hasEarlier: false)
                let sentAt = Date(timeIntervalSince1970: 1_790_000_151)
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "missing-151"), sentAt: sentAt, knownNewestID: 150)]
                p.onFetchPage = { _, _, _ in
                    // Server compacted and returned rotated session ID "rotated-s2" without row 151.
                    SessionTranscript(sessionID: "rotated-s2", messages: oldRows, hasEarlier: false)
                }
                p.reload(attaching: true)
                await p.loadTask?.value
                precondition(p.sessionID == "rotated-s2", "R6 P2 setup: did not adopt rotated session ID")
                precondition(p.latestFetchedSessionID == "rotated-s2",
                             "R6 P2: latestFetchedSessionID bound to old ID (\(String(describing: p.latestFetchedSessionID))) instead of rotated-s2!")
                precondition(p.keptFromBefore.isEmpty && p.queue.count == 1 && p.queue[0].isHeld,
                             "R6 P2: settleOutbox silently skipped after normal-chat compaction redirect! kept=\(p.keptFromBefore.count) queue=\(p.queue.count)")
            }

            // 1b. R6 P2 arrived case: rotated session ID contains row 151 -> settles as ARRIVED!
            do {
                let p = Probe()
                p.sessionID = "old-s1"
                p.rowsSessionID = "old-s1"
                p.loadState = .idle
                let oldRows = (1...150).map { row($0, "m\($0)") }
                p.cachedEntry = TranscriptCache.Entry(sessionID: "old-s1", messages: oldRows, hasEarlier: false)
                let sentAt = Date(timeIntervalSince1970: 1_790_000_151)
                p.keptFromBefore = [KeptOutboxItem(message: QueuedFollowUp(text: "arrived-151"), sentAt: sentAt, knownNewestID: 150)]
                p.onFetchPage = { _, _, _ in
                    SessionTranscript(sessionID: "rotated-s2", messages: oldRows + [row(151, "arrived-151")], hasEarlier: false)
                }
                p.reload(attaching: true)
                await p.loadTask?.value
                precondition(p.sessionID == "rotated-s2" && p.latestFetchedSessionID == "rotated-s2", "R6 P2 arrived: wrong session/freshness")
                precondition(p.keptFromBefore.isEmpty && p.queue.isEmpty,
                             "R6 P2 arrived: arrived send was not settled cleanly! kept=\(p.keptFromBefore.count) queue=\(p.queue.count)")
            }

            // 2. R6 P1-1: Cross-session splice & cache poisoning during `prepare(B)`.
            // Connected to A (`rawMessages = [row(100, "A-100")]`, `hasEarlierMessages = true`).
            // Canonical moves A -> B, `reloadBotChat` suspends in `prepare(B)`.
            // Attempting to send (`ensureRuntime`) + scroll up (`loadEarlier`) during `prepare(B)`
            // must NEVER relabel A's rows as B, NEVER splice B's earlier pages onto A, and NEVER
            // write A's rows into TranscriptCache under `sessionID = "sess-B"`.
            do {
                TranscriptCache.saved = []
                let p = Probe()
                let roster = RosterStub()
                let sessionA = BotSession(id: "sess-A", lastActive: Date(), messageCount: 1, preview: "A-100")
                let sessionB = BotSession(id: "sess-B", lastActive: Date().addingTimeInterval(5), messageCount: 2, preview: "B-200")
                let botA = BotProfile(name: "alpha", canonicalSession: sessionA, activitySession: sessionA)
                let botB = BotProfile(name: "alpha", canonicalSession: sessionB, activitySession: sessionB)
                roster.bots["alpha"] = botA
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = "sess-A"
                p.rowsSessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(100, "A-100")]
                p.items = ["A-100"]
                p.hasEarlierMessages = true
                p.loadState = .loaded
                p.seenChat = BotChatMark(sessionA)

                let prepareGate = SyncGate()
                Probe.onPrepare = { msgs in
                    await prepareGate.enterAndSuspend()
                    return msgs.map(\.content.text)
                }
                p.onFetchPage = { id, _, offset in
                    if offset > 0 {
                        // Earlier page of B!
                        return SessionTranscript(sessionID: id, messages: [row(1, "B-1")], hasEarlier: false)
                    }
                    return SessionTranscript(sessionID: id, messages: [row(200, "B-200")], hasEarlier: true)
                }

                roster.bots["alpha"] = botB
                p.reload(attaching: true)
                await prepareGate.waitUntilEntered()

                // Old runtime A must be invalidated before prepare, and sessionID must NOT have been
                // flipped to sess-B while rawMessages still belong to sess-A!
                precondition(p.runtimeSessionID == nil, "R6 P1-1: stale rt-A survived into prepare(B)")
                precondition(p.sessionID != "sess-B", "R6 P1-1: relabelled A's rows as sess-B before prepare committed!")

                // Calling ensureRuntime() during switch MUST fail closed instead of mutating sessionID
                // to sess-B behind rawMessages' back (or reusing stale rt-A)!
                var sendBlocked = false
                do {
                    let rt = try await p.invokeEnsureRuntime()
                    fatalError("R6 P1-1: ensureRuntime unexpectedly returned \(rt) while switching A -> B (sessionID=\(String(describing: p.sessionID)))!")
                } catch {
                    sendBlocked = true
                }
                precondition(sendBlocked, "R6 P1-1: send was not blocked during A -> B switch")
                precondition(p.sessionID != "sess-B", "R6 P1-1: ensureRuntime mutated sessionID to sess-B while rawMessages still hold A!")

                // Scrolling up during the switch must NOT splice B's rows onto A or cache A as B!
                let progressed = await p.loadEarlier()
                precondition(!progressed, "R6 P1-1: loadEarlier progressed across A -> B switch!")
                precondition(p.rawMessages.map(\.content.text) == ["A-100"],
                             "R6 P1-1: cross-session splice occurred! rows=\(p.rawMessages.map(\.content.text))")
                precondition(!TranscriptCache.saved.contains { $0.sessionID == "sess-B" && $0.messageIDs.contains(100) },
                             "R6 P1-1: poisoned TranscriptCache for sess-B with A's rows! saved=\(TranscriptCache.saved)")

                // Resume prepare(B): B commits cleanly with ONLY B's rows, and then ensureRuntime works!
                await prepareGate.resumeSuspended()
                await p.loadTask?.value
                Probe.onPrepare = nil
                precondition(p.sessionID == "sess-B" && p.rowsSessionID == "sess-B", "R6 P1-1: B did not commit cleanly")
                precondition(p.rawMessages.map(\.content.text) == ["B-200"],
                             "R6 P1-1: B rows contaminated by A! rows=\(p.rawMessages.map(\.content.text))")
                do {
                    let rtB = try await p.invokeEnsureRuntime()
                    precondition(rtB == "rt-sess-B", "R6 P1-1: post-commit send did not attach sess-B (\(rtB))")
                } catch {
                    fatalError("R6 P1-1: post-commit ensureRuntime threw \(error)")
                }
            }

            // 3. R6 P1-2: Real `resolveFinishedTurnSession(_:)` prevents original turn completion
            // from reverting a newer canonical/session identity back to A or fetching A.
            do {
                // 3a. Session already moved to B, finishing turn still holds initial A (didChangeSession == false):
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                p.isBotChat = true
                p.botName = "alpha"
                p.roster = roster
                p.sessionID = "sess-B"
                p.rowsSessionID = "sess-B"
                let staleTurn = LiveTurn(sessionID: "sess-A", didChangeSession: false)
                let res = p.invokeResolveFinishedTurnSession(staleTurn)
                precondition(p.sessionID == "sess-B", "R6 P1-2 (3a): finishTurn reverted sessionID back to \(String(describing: p.sessionID))!")
                precondition(res.fetchID == nil && res.reloadCanonical,
                             "R6 P1-2 (3a): finishTurn tried to fetch stale session (\(String(describing: res.fetchID)))!")

                // 3b. Turn submitted on A finishes after canonical switched to B (self.sessionID still A):
                let p2 = Probe()
                p2.isBotChat = true
                p2.botName = "alpha"
                p2.roster = roster
                p2.sessionID = "sess-A"
                p2.rowsSessionID = "sess-A"
                p2.runtimeSessionID = "rt-A"
                let res2 = p2.invokeResolveFinishedTurnSession(LiveTurn(sessionID: "sess-A", didChangeSession: false))
                precondition(res2.fetchID == nil && res2.reloadCanonical && p2.runtimeSessionID == nil,
                             "R6 P1-2 (3b): stale Bot turn completion did not clear rt-A and defer to canonical reload!")

                // 3c. Normal chat genuine mid-turn compression rotation (didChangeSession == true):
                let p3 = Probe()
                p3.isBotChat = false
                p3.sessionID = "s-1"
                p3.rowsSessionID = "s-1"
                let res3 = p3.invokeResolveFinishedTurnSession(LiveTurn(sessionID: "s-2", didChangeSession: true))
                precondition(p3.sessionID == "s-2" && p3.rowsSessionID == "s-2" && res3.fetchID == "s-2" && !res3.reloadCanonical,
                             "R6 P1-2 (3c): normal chat mid-turn rotation did not adopt s-2!")
            }

            print("r6 single-identity + compressed-outbox probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r6 single-identity + compressed-outbox probe passed"))
        #expect(finishTurnSrc.contains("let turnSession = resolveFinishedTurnSession(finished)"))
        #expect(finishTurnSrc.contains("shouldReloadCanonical = turnSession.reloadCanonical"))
        #expect(finishTurnSrc.contains("if completedOwnership {\n                    if shouldReloadCanonical {\n                        nextTurn = NextTurnHold()\n                        pendingRemoteTurn = nil"))
    }

    /// R7: Reproduces and verifies all four review blockers using real `ConversationModel` methods:
    /// 1. P2 (Same-session cached send): Cold start displays cached A (`rowsSessionID == "sess-A"`,
    ///    `sessionID == nil`); while fresh page of A is in `prepare(A)`, `isSwitchingBotSession`
    ///    must stay `false` and sending via `ensureRuntime()` must succeed normally.
    /// 2. P1 (Mid-upload canonical switch A -> B): Uncached send acquires runtime A bound to A;
    ///    canonical moves A -> B during upload and `showHistoryUnderTurn(B)` runs — must NOT
    ///    overwrite A's in-flight turn session to B, and bound-runtime validation must reject
    ///    submitting to stale local runtime A while preserving the message.
    /// 3. P1 (Mid-finishTurn await canonical switch A -> B) &
    /// 4. P1 (Stale `nextTurn` / `pendingRemoteTurn` leak into B): Canonical moves A -> B while
    ///    `finishTurn` awaits `fetch("sess-A")` or `Self.prepare(...)` and `nextTurn` holds old A
    ///    replay events — `finishTurn` must NOT commit/rebuild/cache stale A, must clear `nextTurn`
    ///    and `pendingRemoteTurn` so B never replays A's events, and must reload canonical B.
    @Test func realR7SwitchBoundariesFinishTurnNextTurnAndSameSessionCache() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let sessionModels = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift")
        let coldStart = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/BotMode/BotChatColdStart.swift")
        let submitCheck = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/SubmitCheck.swift")
        let nextTurnHold = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/NextTurnHold.swift")
        let sessionTranscriptDecl = try AppProbe.declaration(in: sessionModels, signature: "public struct SessionTranscript: Sendable")
        let isSwitchingBotSession = try AppProbe.declaration(in: model, signature: "private var isSwitchingBotSession: Bool")
        let isBotRuntimeStillValid = try AppProbe.declaration(in: model, signature: "private func isBotRuntimeStillValid(_ runtime: String, boundSessionID: String?) -> Bool")
        let fetchLatest = try AppProbe.declaration(in: model, signature: "private func fetchLatest(_ id: String, holding kept: [SessionMessage]? = nil) async throws -> SessionTranscript")
        let reloadBotChat = try AppProbe.declaration(in: model, signature: "fileprivate func reloadBotChat(attaching: Bool = true)")
        let fold = try AppProbe.declaration(in: model, signature: "private func fold(_ transcript: SessionTranscript) -> FoldedPage")
        let commitPage = try AppProbe.declaration(in: model, signature: "private func commitPage(_ transcript: SessionTranscript, _ page: FoldedPage,")
        let merge = try AppProbe.declaration(in: model, signature: "private func merge(_ transcript: SessionTranscript) -> [SessionMessage]?")
        let applyLoaded = try AppProbe.declaration(in: model, signature: "private func applyLoaded(")
        let showKept = try AppProbe.declaration(in: model, signature: "private func showKept(_ cached: TranscriptCache.Entry?) async -> Bool")
        let showHistoryUnderTurn = try AppProbe.declaration(in: model, signature: "private func showHistoryUnderTurn(_ transcript: SessionTranscript,")
        let saveCache = try AppProbe.declaration(in: model, signature: "private func saveCache()")
        let ensureRuntime = try AppProbe.declaration(in: model, signature: "private func ensureRuntime() async throws -> String")
        let resolveFinishedTurnSession = try AppProbe.declaration(in: model, signature: "private func resolveFinishedTurnSession(_ finished: LiveTurn) -> (fetchID: String?, reloadCanonical: Bool)")
        let isFinishedTurnSuperseded = try AppProbe.declaration(in: model, signature: "private func isFinishedTurnSuperseded(_ finished: LiveTurn, fetchID: String) -> Bool")
        let finishTurn = try AppProbe.declaration(in: model, signature: "private func finishTurn(fetch: @escaping (String) async throws -> SessionTranscript) async")

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        public enum JSONValue: Equatable, Sendable {
            case string(String), number(Double), bool(Bool), null
            var stringValue: String? { if case .string(let s) = self { return s }; return nil }
        }
        public struct ToolCall: Equatable, Sendable { public var id: String; public var name: String; public var arguments: String }
        public enum MessageContent: Equatable, Sendable {
            case text(String)
            public var text: String { switch self { case .text(let s): return s } }
        }
        public struct SessionMessage: Equatable, Sendable {
            public var id: Int?
            public var role: String
            public var content: MessageContent
            public var toolCalls: [ToolCall] = []
            public var toolCallID: String? = nil
            public var timestamp: Date? = nil
            public var displayKind: String? = nil
            public var isWaitingInQueue: Bool = false

            public func isSameMessage(as other: SessionMessage) -> Bool {
                if let a = id, let b = other.id, a == b { return true }
                guard let a = timestamp, let b = other.timestamp,
                      abs(a.timeIntervalSince(b)) < 0.001,
                      role == other.role,
                      content == other.content,
                      toolCallID == other.toolCallID,
                      toolCalls.map(\.id) == other.toolCalls.map(\.id) else { return false }
                return true
            }
        }
        \#(sessionTranscriptDecl)
        \#(coldStart.replacingOccurrences(of: "import Foundation", with: ""))
        \#(submitCheck.replacingOccurrences(of: "import Foundation", with: ""))
        \#(nextTurnHold.replacingOccurrences(of: "import Foundation", with: ""))

        enum LoadState: Equatable { case idle, loading, loaded, failed(HermesError) }
        enum HermesError: Error, Equatable {
            case notFound(message: String?)
            case invalidResponse(String)
            static func botMode(_ e: any Error) -> HermesError { .invalidResponse("\(e)") }
        }
        enum GatewaySocket { enum Failure: Error { case notConnected } }
        struct GatewayRPCError: Error { var code: Int }
        enum BackendClient {
            enum Failure: Error { case http(Int, String?) }
            static func isSlowAnswer(_ e: any Error) -> Bool { false }
            static func isUnroutedPath(_ s: String) -> Bool { false }
        }
        enum LoadTrace { static func begin(_ a: String, _ b: String) {}; static func mark(_ a: String?, _ b: String) {} }
        enum ConnectionLog { static let logger = Logger(subsystem: "probe", category: "test") }
        enum TranscriptCache {
            struct Entry { var sessionID: String; var messages: [SessionMessage]; var hasEarlier: Bool }
            nonisolated(unsafe) static var saved: [(sessionID: String, messageIDs: [Int])] = []
            static func save(_ key: String, gateway: UUID, sessionID: String, messages: [SessionMessage], hasEarlier: Bool) {
                saved.append((sessionID, messages.compactMap(\.id)))
            }
        }
        struct BotSession: Equatable { var id: String; var resolvedID: String { id }; var lastActive: Date? = nil; var messageCount: Int? = nil; var preview: String? = nil }
        struct BotProfile: Equatable { var name: String; var canonicalSession: BotSession? = nil; var activitySession: BotSession? = nil }
        struct BotChatMark: Equatable {
            var count: Int?; var preview: String?
            init(_ s: BotSession) { count = s.messageCount; preview = s.preview }
        }
        struct ReplayCursor {}
        struct SessionCall { var method: String; var params: [String: JSONValue] }
        enum SessionWire { static func createBotChat(profile: String, sessionAuthority: Bool) -> [String: JSONValue] { [:] } }
        struct WidgetsStub { var gatewayID = UUID() }
        struct WorkspaceStub {
            var client: Int? = 1
            var widgets = WidgetsStub()
            var currentConversation: AnyObject? = nil
            func skillsChanged() {}
            func turnFinished(in _: AnyObject) {}
        }
        enum TurnEvent { case sessionChanged(String) }
        enum TurnState: Equatable { case streaming, finished, stopped, failed(String) }
        struct SteerNote {}
        struct AssistantTurn {
            var id: String
            var state: TurnState = .finished
            var createdSkills: [String] = []
            var providerProblem: String? = nil
            var endedEmpty = false
            var steers: [SteerNote] = []
            var finishedAt: Date? = .now
        }
        struct PersistedTurn {
            var userRowID: Int? = nil
            func isStored(in messages: [SessionMessage]) -> Bool { !messages.isEmpty }
        }
        struct LiveTurn {
            var turn: AssistantTurn
            var sessionID: String?
            var didChangeSession = false
            var persisted: PersistedTurn? = PersistedTurn()
            var endedUnheard = false
            var cutOff: Set<String> = []
            var heldTurn: AssistantTurn { turn }
            init(id: String, sessionID: String?, didChangeSession: Bool = false) {
                self.turn = AssistantTurn(id: id)
                self.sessionID = sessionID
                self.didChangeSession = didChangeSession
            }
        }
        struct UserEntry { var id: String = "u1"; var text: String }
        enum TranscriptItem {
            case user(UserEntry)
            case assistant(AssistantTurn)
            case text(String)
            var id: String {
                switch self {
                case .user(let u): return u.id
                case .assistant(let t): return t.id
                case .text(let s): return s
                }
            }
        }
        struct TurnFailure { var message: String; var canRetry: Bool; var provider: String? }
        struct HeldTurn { var shown: [TranscriptItem]; var after: Int?; var before: Set<String>?; var persisted: PersistedTurn?; var endUnheard: Bool; var cutOff: Set<String> }
        enum TurnRecovery {
            enum Look: Equatable { case unreachable, partway }
            static func timeout(elapsed: TimeInterval) -> TimeInterval { 10 }
            static func look(after _: any Error) -> Look { .unreachable }
        }
        enum TranscriptBuilder {
            static func holdsTurn(_ messages: [SessionMessage], after: Int?, persisted: PersistedTurn? = nil, stopped: Bool = false) -> Bool {
                persisted?.isStored(in: messages) ?? !messages.isEmpty
            }
        }
        enum TurnPlacement {
            static func place(_ held: [TranscriptItem], userRowID: Int?, after: Int?, in items: [TranscriptItem], messages: [SessionMessage]) -> [TranscriptItem] { items + held }
        }
        enum QuoteMemory { static func bind(message: String, passages: [String], rowID: Int?, chat: String?) {} }
        enum ChatSounds { enum Sound { case received }; static func play(_: Sound) {} }
        struct RunQuestionsStub { func endAll() -> [String] { [] } }
        struct RunApprovalsStub { func endAll() {} }
        enum RunQuestionAction { case drop(id: String) }
        struct QueuedFollowUp {}
        struct NextTurnItem: Sendable { var label: String }

        final class RosterStub: @unchecked Sendable {
            var botID = UUID()
            var isConnected = true
            var bots: [String: BotProfile] = [:]
            func bot(named name: String) -> BotProfile? { bots[name] }
            func retryNow() {}
            func turnFinished(in _: String) {}
            func resolveBotChat(_ name: String) async throws -> String? {
                bots[name]?.canonicalSession?.resolvedID
            }
            func request(_ builder: (Bool) -> SessionCall) async throws -> [String: JSONValue] {
                ["session_id": .string("rt-created"), "stored_session_id": .string("sess-created")]
            }
            func request(_ method: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue] { [:] }
        }

        @MainActor
        final class Probe {
            private struct FoldedPage {
                var messages: [SessionMessage]
                var hasEarlier: Bool
                var changed: Bool
            }
            private struct BotSessionSwitchRequired: Error {}

            var isTornDown = false
            var isBotChat = true
            var botName: String? = "alpha"
            var botChatTitle = "Bot"
            var roster: RosterStub? = nil
            var workspace: WorkspaceStub? = WorkspaceStub()
            var canLoadTranscript = true
            var stableKey: String? = "k"
            var cacheKey: String? = "cache-k"
            var inboxKey: String? = "inbox-k"
            var sessionID: String? = nil
            var rowsSessionID: String? = nil
            var switchingToSessionID: String? = nil
            var runtimeSessionID: String? = nil
            var replayCursor = ReplayCursor()
            var rawMessages: [SessionMessage] = []
            var items: [TranscriptItem] = []
            var turnReceipts: [TranscriptItem] = []
            var heldReceipts: [TranscriptItem] = []
            var hasEarlierMessages = false
            var isWorking = false
            var isFinishing = false
            var isStopping = false
            var isRemoteTurn = false
            var live: LiveTurn? = nil
            var pendingUser: UserEntry? = nil
            var inFlightTurnKey: String? { pendingUser?.id ?? live?.turn.id }
            var shownPendingUser: UserEntry? { pendingUser }
            var redirectedParts: [TranscriptItem] = []
            var turnInFlight: Bool { pendingUser != nil || live != nil }
            var turnQuote: (text: String, passages: [String])? = nil
            var turnBaseline: (turnID: String, newest: Int?, rows: Set<String>)? = nil
            var newestBeforeTurn: Int? = nil
            var turnError: TurnFailure? = nil
            var failureIsRetryable = true
            var heldOver: HeldTurn? = nil
            var settlesLostTurn = false
            var storedReplyWait: Task<Void, Never>? = nil
            var settleFallback: Task<Void, Never>? = nil
            var connectionNote: String? = nil
            var finishingTurn: UUID? = nil
            var runQuestions = RunQuestionsStub()
            var runApprovals = RunApprovalsStub()
            var nextTurn = NextTurnHold<NextTurnItem>()
            var pendingRemoteTurn: (startedAt: Date?, continuingStored: Bool)? = nil
            var completedTurns = 0
            var queue: [QueuedFollowUp] = []
            var queuePaused = false
            var sendsAfterStop = false
            var loadState: LoadState = .idle
            var banner: HermesError? = nil
            var lastFetchedAt: Date? = nil
            var latestFetchedSessionID: String? = nil
            var needsReconcile = false
            var checksQueueAfterLoad = false
            var quietRetries = 0
            var quietRetry: Task<Void, Never>? = nil
            var loadTask: Task<Void, Never>? = nil
            var fetchToken: UUID? = nil
            var fetchIsAttaching = true
            var backgroundSyncRetryDelays: [Duration] = [.milliseconds(20)]
            var remainingBackgroundSyncAttempts: Int? = nil
            var backgroundSyncChainID: UUID? = nil
            var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
            var fetchAgain = false
            var reconnectGeneration = 0
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil
            var keptFromBefore: [String] = []
            var isFetching: Bool { fetchToken != nil }

            var cachedEntry: TranscriptCache.Entry? = nil
            var reloadAttachingCalls: [Bool] = []
            var releaseNextTurnCalls = 0
            var beginPendingRemoteTurnCalls = 0
            var rebuildCount = 0
            var onFetchPage: ((String, Int, Int) async throws -> SessionTranscript)?
            nonisolated(unsafe) static var onPrepare: (([SessionMessage]) async -> [TranscriptItem])? = nil

            func keptTranscript() async -> TranscriptCache.Entry? { cachedEntry }
            func historyUnderTurn(_ messages: [SessionMessage]) -> [SessionMessage] { messages }
            func latest(_ page: SessionTranscript, overKept kept: TranscriptCache.Entry?, id: String) async throws -> SessionTranscript { page }
            func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
                try await onFetchPage!(id, limit, offset)
            }
            static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [TranscriptItem] {
                if let onPrepare { return await onPrepare(messages) }
                return messages.map { .text($0.content.text) }
            }
            func preloadImages(for built: [TranscriptItem]) async {}
            func rebuild(from messages: [SessionMessage], built: [TranscriptItem]? = nil) {
                rebuildCount += 1
                rawMessages = messages
                items = built ?? messages.map { .text($0.content.text) }
                rowsGeneration += 1
            }
            func apply(_ event: TurnEvent) {
                if case .sessionChanged(let id) = event {
                    if live?.sessionID != id { live?.didChangeSession = true }
                    live?.sessionID = id
                }
            }
            func applyRunQuestion(_ action: RunQuestionAction) {}
            func releaseNextTurn() { releaseNextTurnCalls += 1 }
            func beginPendingRemoteTurn() { beginPendingRemoteTurnCalls += 1 }
            func handOverIdentity(shown: [TranscriptItem], existing: Set<String>, before: Set<String>?, persisted: PersistedTurn? = nil) {}
            func carryOverExtras(from turn: AssistantTurn, persisted: PersistedTurn?, stopped: Bool) {}
            func settleSteers(stopped: Bool, after: Int?, readLive: [SteerNote]) {}
            func keepStoppedMark(_ state: TurnState, rows: [SessionMessage]) {}
            func announceSettledTurn() {}
            func recoverHeldTurn(after: TurnRecovery.Look, since: Date) {}
            func awaitStoredReply() {}
            func displayID(for item: TranscriptItem) -> String { item.id }
            func settleOutbox() {}
            func settleLostTurn() {}
            func settleUncertainTurn() {}
            func attachGatewayChat() async -> Bool? {
                runtimeSessionID = sessionID.map { "rt-\($0)" }
                return true
            }
            func attachForSend() async throws -> String {
                let rt = "rt-\(sessionID ?? "nil")"
                runtimeSessionID = rt
                return rt
            }
            func ensureChatRuntime() async throws -> String { "rt-chat" }
            func drainQueueIfIdle(afterLoad: Bool = false) {}
            func animateRows(_ body: () -> Void) { body() }
            func isQuietlyRetryable(_ error: any Error) -> Bool { false }
            func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool { false }
            func fetchLatest(_ id: String, within limit: TimeInterval?) async throws -> SessionTranscript {
                try await fetchLatest(id)
            }
            func reload(attaching: Bool = true) {
                reloadAttachingCalls.append(attaching)
                reloadBotChat(attaching: attaching)
            }

            \#(isSwitchingBotSession)
            \#(isBotRuntimeStillValid)
            \#(fetchLatest)
            \#(reloadBotChat)
            \#(fold)
            \#(commitPage)
            \#(merge)
            \#(applyLoaded)
            \#(showKept)
            \#(showHistoryUnderTurn)
            \#(saveCache)
            \#(ensureRuntime)
            \#(resolveFinishedTurnSession)
            \#(isFinishedTurnSuperseded)
            \#(finishTurn)

            var switchingFlag: Bool { isSwitchingBotSession }
            func checkBotRuntimeValid(_ runtime: String, boundSessionID: String?) -> Bool {
                isBotRuntimeStillValid(runtime, boundSessionID: boundSessionID)
            }
            func invokeEnsureRuntime() async throws -> String { try await ensureRuntime() }
            func invokeShowHistoryUnderTurn(_ t: SessionTranscript) async { await showHistoryUnderTurn(t, read: beginHistoryRead()) }
            func invokeFinishTurn(fetch: @escaping (String) async throws -> SessionTranscript) async {
                await finishTurn(fetch: fetch)
            }
        }

        func row(_ id: Int, _ text: String) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        actor SyncGate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false
            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }
            func enterAndSuspend() async {
                didEnter = true
                entered?.resume()
                entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }
            func resumeSuspended() {
                didRelease = true
                release?.resume()
                release = nil
            }
        }

        Task { @MainActor in
            // 1. R7 P2: Cold start shows cached A (`rowsSessionID == "sess-A"`, `sessionID == nil`);
            // fresh page of A has a new row and suspends in `prepare(A)`. Same-session send MUST NOT
            // be blocked!
            do {
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                p.roster = roster
                p.sessionID = nil
                p.cachedEntry = TranscriptCache.Entry(sessionID: "sess-A", messages: [row(1, "A1")], hasEarlier: false)
                let prepareGate = SyncGate()
                var prepareCalls = 0
                Probe.onPrepare = { msgs in
                    prepareCalls += 1
                    // Call 1 is showKept(cache), Call 2 is applyLoaded(fresh A)
                    if prepareCalls == 2 {
                        await prepareGate.enterAndSuspend()
                    }
                    return msgs.map { .text($0.content.text) }
                }
                p.onFetchPage = { _, _, _ in
                    SessionTranscript(sessionID: "sess-A", messages: [row(1, "A1"), row(2, "A2")], hasEarlier: false)
                }
                p.reload(attaching: true)
                await prepareGate.waitUntilEntered()
                precondition(p.rowsSessionID == "sess-A" && p.sessionID == nil,
                             "R7 P2 setup: expected cached A shown before commit (rowsSessionID=\(String(describing: p.rowsSessionID)), sessionID=\(String(describing: p.sessionID)))")
                precondition(!p.switchingFlag,
                             "R7 P2: same-session cold-start cache A + prepare(A) falsely flagged isSwitchingBotSession!")
                do {
                    let rt = try await p.invokeEnsureRuntime()
                    precondition(rt == "rt-sess-A", "R7 P2: wrong runtime \(rt)")
                } catch {
                    fatalError("R7 P2: same-session send during prepare(A) was falsely blocked: \(error)")
                }
                await prepareGate.resumeSuspended()
                await p.loadTask?.value
                Probe.onPrepare = nil
            }

            // 2. R7 P1 (mid-upload canonical switch + showHistoryUnderTurn): Uncached cold start,
            // send resolves A and gets runtime A; canonical moves A -> B during upload and
            // showHistoryUnderTurn(B) arrives -> must NOT overwrite sessionID to B under A's turn!
            do {
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                p.roster = roster
                p.sessionID = nil
                p.items = []
                p.pendingUser = UserEntry(text: "photo-msg")
                p.live = LiveTurn(id: "live-1", sessionID: nil)
                let rtA: String
                do {
                    rtA = try await p.invokeEnsureRuntime()
                } catch {
                    fatalError("R7 P1-upload setup failed: \(error)")
                }
                precondition(rtA == "rt-sess-A" && p.sessionID == "sess-A" && p.live?.sessionID == "sess-A",
                             "R7 P1-upload setup: expected rt-sess-A bound to sess-A")
                // Canonical moves A -> B while upload is in flight, and B's history arrives under turn!
                let boundSessionID = p.sessionID
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                let transcriptB = SessionTranscript(sessionID: "sess-B", messages: [row(10, "B-old")], hasEarlier: false)
                await p.invokeShowHistoryUnderTurn(transcriptB)
                precondition(p.sessionID == "sess-A" && p.rowsSessionID != "sess-B",
                             "R7 P1-upload: showHistoryUnderTurn(B) prematurely overwrote A's in-flight turn sessionID to \(String(describing: p.sessionID))!")
                // Bound-runtime final check MUST reject stale local runtime A even if sessionID were
                // externally switched to B!
                precondition(!p.checkBotRuntimeValid(rtA, boundSessionID: boundSessionID),
                             "R7 P1-upload: isBotRuntimeStillValid accepted stale runtime A after canonical moved to B!")
                p.sessionID = "sess-B"
                p.rowsSessionID = "sess-B"
                precondition(!p.checkBotRuntimeValid(rtA, boundSessionID: boundSessionID),
                             "R7 P1-upload: isBotRuntimeStillValid accepted stale local runtime A even when self.sessionID == canonical B!")
            }

            // 3. R7 P1 (finishTurn mid-await canonical switch + stale nextTurn leak):
            // A's turn finishes -> enters finishTurn while canonical is A -> suspends in fetch("sess-A") ->
            // canonical moves A -> B while nextTurn holds buffered events from A -> fetch returns A ->
            // must NOT merge/rebuild/cache A, must clear nextTurn & pendingRemoteTurn, and must reload B!
            do {
                TranscriptCache.saved = []
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                p.roster = roster
                p.sessionID = "sess-A"
                p.rowsSessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(1, "A1")]
                p.items = [.text("A1")]
                p.live = LiveTurn(id: "t-A", sessionID: "sess-A")
                // Simulate reconnect replay buffering a next-turn event from A while A finishes!
                _ = p.nextTurn.holds(NextTurnItem(label: "stale-A-next-turn"), startsTurn: true, turnEnded: true)
                p.pendingRemoteTurn = (startedAt: Date(), continuingStored: false)
                precondition(p.nextTurn.isHolding, "R7 P1-finish setup: nextTurn not holding")

                let fetchGate = SyncGate()
                let finishTask = Task { @MainActor in
                    await p.invokeFinishTurn { id in
                        await fetchGate.enterAndSuspend()
                        return SessionTranscript(sessionID: id, messages: [row(1, "A1"), row(2, "A2-stale")], hasEarlier: false)
                    }
                }
                await fetchGate.waitUntilEntered()
                // Canonical switches A -> B while finishTurn is awaiting fetch("sess-A")!
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: [row(20, "B-fresh")], hasEarlier: false)
                }
                await fetchGate.resumeSuspended()
                await finishTask.value
                await p.loadTask?.value

                precondition(!p.nextTurn.isHolding && p.pendingRemoteTurn == nil,
                             "R7 P1-nextTurn: stale nextTurn/pendingRemoteTurn from A survived canonical switch into B!")
                precondition(!TranscriptCache.saved.contains { $0.sessionID == "sess-A" && $0.messageIDs.contains(2) },
                             "R7 P1-finish: finishTurn cached stale A2 after canonical switched to B! saved=\(TranscriptCache.saved)")
                precondition(p.reloadAttachingCalls == [true],
                             "R7 P1-finish: finishTurn did not trigger canonical reload for B! calls=\(p.reloadAttachingCalls)")
                precondition(p.sessionID == "sess-B" && p.rawMessages.map(\.content.text) == ["B-fresh"],
                             "R7 P1-finish: chat did not switch cleanly to B! session=\(String(describing: p.sessionID)) rows=\(p.rawMessages.map(\.content.text))")
            }

            // 3b. R7 P1 (finishTurn mid-prepare canonical switch A -> B):
            // fetch("sess-A") finishes while canonical is still A, then canonical switches A -> B
            // while finishTurn is awaiting `Self.prepare(...)`! Must NOT commit/rebuild/cache A,
            // must clear nextTurn, and must reload canonical B.
            do {
                TranscriptCache.saved = []
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                p.roster = roster
                p.sessionID = "sess-A"
                p.rowsSessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(1, "A1")]
                p.items = [.text("A1")]
                p.live = LiveTurn(id: "t-A2", sessionID: "sess-A")
                _ = p.nextTurn.holds(NextTurnItem(label: "stale-A-event-2"), startsTurn: true, turnEnded: true)

                let prepareGate = SyncGate()
                var prepareCount = 0
                Probe.onPrepare = { msgs in
                    prepareCount += 1
                    if prepareCount == 1 {
                        await prepareGate.enterAndSuspend()
                    }
                    return msgs.map { .text($0.content.text) }
                }
                p.onFetchPage = { id, _, _ in
                    SessionTranscript(sessionID: id, messages: [row(30, "B-after-prepare")], hasEarlier: false)
                }
                let finishTask = Task { @MainActor in
                    await p.invokeFinishTurn { id in
                        SessionTranscript(sessionID: id, messages: [row(1, "A1"), row(3, "A3-stale")], hasEarlier: false)
                    }
                }
                await prepareGate.waitUntilEntered()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                await prepareGate.resumeSuspended()
                await finishTask.value
                await p.loadTask?.value
                Probe.onPrepare = nil

                precondition(!p.nextTurn.isHolding, "R7 P1-finish (3b): stale nextTurn survived mid-prepare canonical switch!")
                precondition(!TranscriptCache.saved.contains { $0.sessionID == "sess-A" && $0.messageIDs.contains(3) },
                             "R7 P1-finish (3b): cached stale A3 after mid-prepare switch! saved=\(TranscriptCache.saved)")
                precondition(p.sessionID == "sess-B" && p.rawMessages.map(\.content.text) == ["B-after-prepare"],
                             "R7 P1-finish (3b): did not switch cleanly to B! session=\(String(describing: p.sessionID))")
            }

            print("r7 switch-boundaries probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r7 switch-boundaries probe passed"))
    }

    /// R8 P1: A stale `finishTurn` whose turn was already released by `settleStuckTurn` (followed
    /// by switching to canonical B) must verify turn ownership (`finishingTurn == finishing &&
    /// live?.turn.id == finished.turn.id`) BEFORE any write (including `runtimeSessionID = nil` and
    /// `defer`'s `nextTurn` / `pendingRemoteTurn` / `reload` cleanup) — protecting B both while B
    /// is actively working and while B is idle, across late fetch return, late fetch error, and
    /// late `Self.prepare` completion, while preserving the normal owned `finishTurn` path.
    @Test func realStaleFinishTurnNeverResetsWorkingOrIdleNewSession() throws {
        let model = try AppProbe.source("App/Model/ConversationModel.swift")
        let sessionModels = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Models/SessionModels.swift")
        let nextTurnHold = try AppProbe.source("Packages/HermesKit/Sources/HermesKit/Transcript/NextTurnHold.swift")
        let sessionTranscriptDecl = try AppProbe.declaration(in: sessionModels, signature: "public struct SessionTranscript: Sendable")
        let fold = try AppProbe.declaration(in: model, signature: "private func fold(_ transcript: SessionTranscript) -> FoldedPage")
        let commitPage = try AppProbe.declaration(in: model, signature: "private func commitPage(_ transcript: SessionTranscript, _ page: FoldedPage,")
        let saveCache = try AppProbe.declaration(in: model, signature: "private func saveCache()")
        let resolveFinishedTurnSession = try AppProbe.declaration(in: model, signature: "private func resolveFinishedTurnSession(_ finished: LiveTurn) -> (fetchID: String?, reloadCanonical: Bool)")
        let isFinishedTurnSuperseded = try AppProbe.declaration(in: model, signature: "private func isFinishedTurnSuperseded(_ finished: LiveTurn, fetchID: String) -> Bool")
        let finishTurn = try AppProbe.declaration(in: model, signature: "private func finishTurn(fetch: @escaping (String) async throws -> SessionTranscript) async")

        let program = #"""
        import Foundation
        import Dispatch
        import OSLog

        public enum JSONValue: Equatable, Sendable { case string(String), number(Double), bool(Bool), null }
        public struct ToolCall: Equatable, Sendable { public var id: String; public var name: String; public var arguments: String }
        public enum MessageContent: Equatable, Sendable {
            case text(String)
            public var text: String { switch self { case .text(let s): return s } }
        }
        public struct SessionMessage: Equatable, Sendable {
            public var id: Int?
            public var role: String
            public var content: MessageContent
            public var toolCalls: [ToolCall] = []
            public var toolCallID: String? = nil
            public var timestamp: Date? = nil
            public var displayKind: String? = nil
            public var isWaitingInQueue: Bool = false

            public func isSameMessage(as other: SessionMessage) -> Bool {
                if let a = id, let b = other.id, a == b { return true }
                guard let a = timestamp, let b = other.timestamp,
                      abs(a.timeIntervalSince(b)) < 0.001,
                      role == other.role,
                      content == other.content,
                      toolCallID == other.toolCallID,
                      toolCalls.map(\.id) == other.toolCalls.map(\.id) else { return false }
                return true
            }
        }
        \#(sessionTranscriptDecl)
        \#(nextTurnHold.replacingOccurrences(of: "import Foundation", with: ""))

        enum LoadState: Equatable { case idle, loading, loaded }
        enum LoadTrace { static func mark(_ a: String?, _ b: String) {} }
        enum TranscriptCache {
            nonisolated(unsafe) static var saved: [(sessionID: String, messageIDs: [Int])] = []
            static func save(_ key: String, gateway: UUID, sessionID: String, messages: [SessionMessage], hasEarlier: Bool) {
                saved.append((sessionID, messages.compactMap(\.id)))
            }
        }
        struct BotSession: Equatable { var id: String; var resolvedID: String { id } }
        struct BotProfile: Equatable { var name: String; var canonicalSession: BotSession? = nil }
        struct BotChatMark: Equatable {}
        struct WidgetsStub { var gatewayID = UUID() }
        struct WorkspaceStub {
            var widgets = WidgetsStub()
            var currentConversation: AnyObject? = nil
            func skillsChanged() {}
            func turnFinished(in _: AnyObject) {}
        }
        enum TurnState: Equatable { case streaming, finished, stopped, failed(String) }
        struct SteerNote {}
        struct AssistantTurn {
            var id: String
            var state: TurnState = .finished
            var createdSkills: [String] = []
            var providerProblem: String? = nil
            var endedEmpty = false
            var steers: [SteerNote] = []
            var finishedAt: Date? = .now
        }
        struct PersistedTurn {
            var userRowID: Int? = nil
            func isStored(in messages: [SessionMessage]) -> Bool { !messages.isEmpty }
        }
        struct LiveTurn {
            var turn: AssistantTurn
            var sessionID: String?
            var didChangeSession = false
            var persisted: PersistedTurn? = PersistedTurn()
            var endedUnheard = false
            var cutOff: Set<String> = []
            var heldTurn: AssistantTurn { turn }
            init(id: String, sessionID: String?, didChangeSession: Bool = false) {
                self.turn = AssistantTurn(id: id)
                self.sessionID = sessionID
                self.didChangeSession = didChangeSession
            }
        }
        struct UserEntry { var id: String = "u1"; var text: String }
        enum TranscriptItem {
            case user(UserEntry)
            case assistant(AssistantTurn)
            case text(String)
            var id: String {
                switch self {
                case .user(let u): return u.id
                case .assistant(let t): return t.id
                case .text(let s): return s
                }
            }
        }
        struct TurnFailure { var message: String; var canRetry: Bool; var provider: String? }
        struct HeldTurn { var shown: [TranscriptItem]; var after: Int?; var before: Set<String>?; var persisted: PersistedTurn?; var endUnheard: Bool; var cutOff: Set<String> }
        enum TurnRecovery {
            enum Look: Equatable { case unreachable, partway }
            static func timeout(elapsed: TimeInterval) -> TimeInterval { 10 }
            static func look(after _: any Error) -> Look { .unreachable }
        }
        enum TranscriptBuilder {
            static func holdsTurn(_ messages: [SessionMessage], after: Int?, persisted: PersistedTurn? = nil, stopped: Bool = false) -> Bool {
                persisted?.isStored(in: messages) ?? !messages.isEmpty
            }
        }
        enum TurnPlacement {
            static func place(_ held: [TranscriptItem], userRowID: Int?, after: Int?, in items: [TranscriptItem], messages: [SessionMessage]) -> [TranscriptItem] { items + held }
        }
        enum QuoteMemory { static func bind(message: String, passages: [String], rowID: Int?, chat: String?) {} }
        enum ChatSounds { enum Sound { case received }; static func play(_: Sound) {} }
        struct RunQuestionsStub { func endAll() -> [String] { [] } }
        struct RunApprovalsStub { func endAll() {} }
        enum RunQuestionAction { case drop(id: String) }
        struct QueuedFollowUp {}
        struct NextTurnItem: Sendable { var label: String }

        final class RosterStub: @unchecked Sendable {
            var botID = UUID()
            var bots: [String: BotProfile] = [:]
            func bot(named name: String) -> BotProfile? { bots[name] }
            func turnFinished(in _: String) {}
        }

        @MainActor
        final class Probe {
            private struct FoldedPage {
                var messages: [SessionMessage]
                var hasEarlier: Bool
                var changed: Bool
            }
            var isTornDown = false
            var isBotChat = true
            var botName: String? = "alpha"
            var roster: RosterStub? = nil
            var workspace: WorkspaceStub? = WorkspaceStub()
            var stableKey: String? = "k"
            var cacheKey: String? = "cache-k"
            var inboxKey: String? = "inbox-k"
            var sessionID: String? = "sess-A"
            var rowsSessionID: String? = "sess-A"
            var runtimeSessionID: String? = "rt-A"
            var rawMessages: [SessionMessage] = []
            var items: [TranscriptItem] = []
            var turnReceipts: [TranscriptItem] = []
            var heldReceipts: [TranscriptItem] = []
            var hasEarlierMessages = false
            var isFinishing = false
            var isStopping = false
            var isRemoteTurn = false
            var live: LiveTurn? = nil
            var pendingUser: UserEntry? = nil
            var inFlightTurnKey: String? { pendingUser?.id ?? live?.turn.id }
            var shownPendingUser: UserEntry? { pendingUser }
            var redirectedParts: [TranscriptItem] = []
            var turnQuote: (text: String, passages: [String])? = nil
            var turnBaseline: (turnID: String, newest: Int?, rows: Set<String>)? = nil
            var newestBeforeTurn: Int? = nil
            var turnError: TurnFailure? = nil
            var failureIsRetryable = true
            var heldOver: HeldTurn? = nil
            var settlesLostTurn = false
            var storedReplyWait: Task<Void, Never>? = nil
            var settleFallback: Task<Void, Never>? = nil
            var connectionNote: String? = nil
            var finishingTurn: UUID? = nil
            var runQuestions = RunQuestionsStub()
            var runApprovals = RunApprovalsStub()
            var nextTurn = NextTurnHold<NextTurnItem>()
            var pendingRemoteTurn: (startedAt: Date?, continuingStored: Bool)? = nil
            var completedTurns = 0
            var queue: [QueuedFollowUp] = []
            var queuePaused = false
            var sendsAfterStop = false
            var loadState: LoadState = .loaded
            var lastFetchedAt: Date? = nil
            var needsReconcile = false
            var rowsGeneration = 0
            var historyRead = 0, acceptedHistoryRead = 0
            func beginHistoryRead() -> Int { historyRead += 1; return historyRead }
            var seenActivity: Date? = nil
            var seenChat: BotChatMark? = nil

            var reloadAttachingCalls: [Bool] = []
            var releaseNextTurnCalls = 0
            var beginPendingRemoteTurnCalls = 0
            nonisolated(unsafe) static var onPrepare: (([SessionMessage]) async -> [TranscriptItem])? = nil

            static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [TranscriptItem] {
                if let onPrepare { return await onPrepare(messages) }
                return messages.map { .text($0.content.text) }
            }
            func preloadImages(for built: [TranscriptItem]) async {}
            func rebuild(from messages: [SessionMessage], built: [TranscriptItem]? = nil) {
                rawMessages = messages
                items = built ?? messages.map { .text($0.content.text) }
                rowsGeneration += 1
            }
            func applyRunQuestion(_ action: RunQuestionAction) {}
            func releaseNextTurn() { releaseNextTurnCalls += 1 }
            func beginPendingRemoteTurn() { beginPendingRemoteTurnCalls += 1 }
            func handOverIdentity(shown: [TranscriptItem], existing: Set<String>, before: Set<String>?, persisted: PersistedTurn? = nil) {}
            func carryOverExtras(from turn: AssistantTurn, persisted: PersistedTurn?, stopped: Bool) {}
            func settleSteers(stopped: Bool, after: Int?, readLive: [SteerNote]) {}
            func keepStoppedMark(_ state: TurnState, rows: [SessionMessage]) {}
            func announceSettledTurn() {}
            func recoverHeldTurn(after: TurnRecovery.Look, since: Date) {}
            func awaitStoredReply() {}
            func displayID(for item: TranscriptItem) -> String { item.id }
            func drainQueueIfIdle(afterLoad: Bool = false) {}
            func animateRows(_ body: () -> Void) { body() }
            func fetchLatest(_ id: String, within limit: TimeInterval?) async throws -> SessionTranscript {
                SessionTranscript(sessionID: id, messages: [], hasEarlier: false)
            }
            func reload(attaching: Bool = true) { reloadAttachingCalls.append(attaching) }

            \#(fold)
            \#(commitPage)
            \#(saveCache)
            \#(resolveFinishedTurnSession)
            \#(isFinishedTurnSuperseded)
            \#(finishTurn)

            func invokeFinishTurn(fetch: @escaping (String) async throws -> SessionTranscript) async {
                await finishTurn(fetch: fetch)
            }
        }

        func row(_ id: Int, _ text: String) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        actor SyncGate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false
            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }
            func enterAndSuspend() async {
                didEnter = true
                entered?.resume()
                entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }
            func resumeSuspended() {
                didRelease = true
                release?.resume()
                release = nil
            }
        }

        Task { @MainActor in
            // 1. R8 P1 (B is WORKING): A's finishTurn hangs in fetch("sess-A") -> settleStuckTurn
            // releases finishingTurn/isFinishing/live, switches to canonical B, and B starts replying
            // (`live = t-B`, `runtimeSessionID = "rt-B"`, `nextTurn` & `pendingRemoteTurn` active on B).
            // When A's slow fetch finally returns, B's runtime, live turn, nextTurn, pendingRemoteTurn
            // must ALL remain untouched and NO reload may be triggered!
            do {
                TranscriptCache.saved = []
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                p.roster = roster
                p.sessionID = "sess-A"
                p.rowsSessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(1, "A1")]
                p.items = [.text("A1")]
                p.live = LiveTurn(id: "t-A", sessionID: "sess-A")

                let fetchGate = SyncGate()
                let staleFinish = Task { @MainActor in
                    await p.invokeFinishTurn { id in
                        await fetchGate.enterAndSuspend()
                        return SessionTranscript(sessionID: id, messages: [row(1, "A1"), row(2, "A2-late")], hasEarlier: false)
                    }
                }
                await fetchGate.waitUntilEntered()

                // Simulate settleStuckTurn releasing A + switching to canonical B + B actively working!
                p.live = nil
                p.finishingTurn = nil
                p.isFinishing = false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                p.sessionID = "sess-B"
                p.rowsSessionID = "sess-B"
                p.runtimeSessionID = "rt-B"
                p.rawMessages = [row(10, "B1")]
                p.items = [.text("B1")]
                p.live = LiveTurn(id: "t-B", sessionID: "sess-B")
                _ = p.nextTurn.holds(NextTurnItem(label: "B-queued-event"), startsTurn: true, turnEnded: true)
                p.pendingRemoteTurn = (startedAt: Date(), continuingStored: false)

                await fetchGate.resumeSuspended()
                await staleFinish.value

                precondition(p.runtimeSessionID == "rt-B",
                             "R8 P1 (B working): stale A finishTurn wiped B's runtimeSessionID (\(String(describing: p.runtimeSessionID)))!")
                precondition(p.live?.turn.id == "t-B",
                             "R8 P1 (B working): stale A finishTurn clobbered B's live turn!")
                precondition(p.nextTurn.isHolding,
                             "R8 P1 (B working): stale A finishTurn defer wiped B's nextTurn!")
                precondition(p.pendingRemoteTurn != nil,
                             "R8 P1 (B working): stale A finishTurn defer wiped B's pendingRemoteTurn!")
                precondition(p.reloadAttachingCalls.isEmpty,
                             "R8 P1 (B working): stale A finishTurn triggered spurious reload (\(p.reloadAttachingCalls))!")
                precondition(p.releaseNextTurnCalls == 0 && p.beginPendingRemoteTurnCalls == 0,
                             "R8 P1 (B working): stale A finishTurn ran releaseNextTurn/beginPendingRemoteTurn!")
                precondition(p.sessionID == "sess-B" && p.rawMessages.map(\.content.text) == ["B1"] && TranscriptCache.saved.isEmpty,
                             "R8 P1 (B working): stale A finishTurn mutated B's session/rows/cache!")
            }

            // 2. R8 P1 (B is IDLE — late fetch return, late fetch error, and late prepare return):
            for mode in ["fetch-return", "fetch-error", "prepare-return"] {
                TranscriptCache.saved = []
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-A"))
                p.roster = roster
                p.sessionID = "sess-A"
                p.rowsSessionID = "sess-A"
                p.runtimeSessionID = "rt-A"
                p.rawMessages = [row(1, "A1")]
                p.items = [.text("A1")]
                p.live = LiveTurn(id: "t-A-\(mode)", sessionID: "sess-A")

                let gate = SyncGate()
                if mode == "prepare-return" {
                    Probe.onPrepare = { msgs in
                        await gate.enterAndSuspend()
                        return msgs.map { .text($0.content.text) }
                    }
                } else {
                    Probe.onPrepare = nil
                }

                let staleFinish = Task { @MainActor in
                    await p.invokeFinishTurn { id in
                        if mode == "fetch-return" {
                            await gate.enterAndSuspend()
                            return SessionTranscript(sessionID: id, messages: [row(1, "A1"), row(2, "A2-late")], hasEarlier: false)
                        } else if mode == "fetch-error" {
                            await gate.enterAndSuspend()
                            throw URLError(.timedOut)
                        } else {
                            return SessionTranscript(sessionID: id, messages: [row(1, "A1"), row(2, "A2-late")], hasEarlier: false)
                        }
                    }
                }
                await gate.waitUntilEntered()

                // settleStuckTurn releases A and reloads canonical B, which is now IDLE (`live == nil`).
                p.live = nil
                p.finishingTurn = nil
                p.isFinishing = false
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                p.sessionID = "sess-B"
                p.rowsSessionID = "sess-B"
                p.runtimeSessionID = "rt-B"
                p.rawMessages = [row(10, "B1")]
                p.items = [.text("B1")]
                _ = p.nextTurn.holds(NextTurnItem(label: "B-idle-held"), startsTurn: true, turnEnded: true)
                p.pendingRemoteTurn = (startedAt: Date(), continuingStored: false)

                await gate.resumeSuspended()
                await staleFinish.value
                Probe.onPrepare = nil

                precondition(p.runtimeSessionID == "rt-B",
                             "R8 P1 (B idle, \(mode)): stale A finishTurn wiped idle B's runtimeSessionID (\(String(describing: p.runtimeSessionID)))!")
                precondition(p.nextTurn.isHolding && p.pendingRemoteTurn != nil,
                             "R8 P1 (B idle, \(mode)): stale A finishTurn defer wiped idle B's nextTurn/pendingRemoteTurn!")
                precondition(p.reloadAttachingCalls.isEmpty && p.releaseNextTurnCalls == 0 && p.beginPendingRemoteTurnCalls == 0,
                             "R8 P1 (B idle, \(mode)): stale A finishTurn triggered defer side effects!")
                precondition(p.sessionID == "sess-B" && p.rawMessages.map(\.content.text) == ["B1"] && TranscriptCache.saved.isEmpty,
                             "R8 P1 (B idle, \(mode)): stale A finishTurn corrupted idle B!")
            }

            // 3. Normal owned finishTurn path remains completely intact:
            do {
                TranscriptCache.saved = []
                let p = Probe()
                let roster = RosterStub()
                roster.bots["alpha"] = BotProfile(name: "alpha", canonicalSession: BotSession(id: "sess-B"))
                p.roster = roster
                p.sessionID = "sess-B"
                p.rowsSessionID = "sess-B"
                p.runtimeSessionID = "rt-B"
                p.rawMessages = [row(10, "B1")]
                p.items = [.text("B1")]
                p.live = LiveTurn(id: "t-B-ok", sessionID: "sess-B")
                await p.invokeFinishTurn { id in
                    SessionTranscript(sessionID: id, messages: [row(10, "B1"), row(11, "B2")], hasEarlier: false)
                }
                precondition(p.finishingTurn == nil && !p.isFinishing && p.live == nil,
                             "R8 happy path: finishTurn did not clean up finishing state")
                precondition(p.runtimeSessionID == "rt-B" && p.sessionID == "sess-B",
                             "R8 happy path: mutated runtime/session unexpectedly")
                precondition(p.rawMessages.map(\.content.text) == ["B1", "B2"],
                             "R8 happy path: did not rebuild B2")
                precondition(p.releaseNextTurnCalls == 1 && p.beginPendingRemoteTurnCalls == 1 && p.reloadAttachingCalls.isEmpty,
                             "R8 happy path: did not run releaseNextTurn/beginPendingRemoteTurn")
                precondition(TranscriptCache.saved.contains { $0.sessionID == "sess-B" && $0.messageIDs == [10, 11] },
                             "R8 happy path: did not cache B")
            }

            print("r8 stale-finishTurn ownership probe passed")
            exit(0)
        }
        dispatchMain()
        """#
        let output = try AppProbe.run(program)
        #expect(output.contains("r8 stale-finishTurn ownership probe passed"))
    }
}
@Test func macRailSeparatesSelectionFromReordering() throws {
    let source = try AppProbe.source("App/Views/Sidebar/ProfileRailView.swift")
    let row = try AppProbe.declaration(in: source, signature: "private struct ProfileRailRow: View")
    let gate = try AppProbe.declaration(in: row, signature: "if allowsReordering")
    #expect(gate.contains(".draggable(profile)"))
    #expect(gate.contains(".dropDestination("))
    #expect(!row.replacingOccurrences(of: gate, with: "").contains(".draggable("))
    #expect(row.contains("#if os(macOS)\n        return isManagingPositions"))
    #expect(source.contains("Button(\"Manage Positions\""))
    #expect(source.contains("if isManagingPositions {\n                itemLabel"))
}