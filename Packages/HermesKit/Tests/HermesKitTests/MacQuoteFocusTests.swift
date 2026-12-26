import Foundation
import Testing
@testable import HermesKit

@Suite("macOS quote comment focus coordination")
struct MacQuoteFocusTests {
    @Test func staleAsyncMakeFirstResponderIsDroppedWhenQuotePopoverOpens() {
        var gate = MacComposerFocusGate()

        // Streaming tick / selection drag runs updateNSView while isFocused is still true.
        let action = gate.planSync(
            isDismantled: false,
            isFocused: true,
            suppressesFocus: false,
            isFirstResponder: false,
            hasWindow: true,
            windowIsKey: true,
            hasTransientPresentation: false
        )
        guard case .requestFirstResponder(let staleGen) = action else {
            Issue.record("Expected requestFirstResponder, got \(action)")
            return
        }

        // Before the async block fires, quoteEdit opens -> suppressesFocus becomes true.
        let suppressAction = gate.planSync(
            isDismantled: false,
            isFocused: false,
            suppressesFocus: true,
            isFirstResponder: false,
            hasWindow: true,
            windowIsKey: true,
            hasTransientPresentation: true
        )
        #expect(suppressAction == .none)
        #expect(!gate.pendingFocusOnKey)

        // The stale async request wakes up: it must be rejected even if the main window is still key.
        let shouldRun = gate.shouldExecuteRequest(
            generation: staleGen,
            isDismantled: false,
            isFocused: false,
            suppressesFocus: true,
            isFirstResponder: false,
            sameWindow: true,
            windowIsKey: true,
            hasTransientPresentation: true
        )
        #expect(!shouldRun)
        #expect(!gate.pendingFocusOnKey)
    }

    @Test func lateOnFocusChangeWritebackCannotReEnableComposerFocusWhileSuppressedOrStale() {
        var gate = MacComposerFocusGate()

        // Field became first responder -> scheduled async writeback for focused = true.
        let gen1 = gate.planFocusChangeWriteback(
            focused: true,
            currentBoundFocus: false,
            isDismantled: false,
            suppressesFocus: false
        )
        #expect(gen1 != nil)

        // Before async writeback lands, quote popover opens and field resigns.
        _ = gate.planSync(
            isDismantled: false,
            isFocused: false,
            suppressesFocus: true,
            isFirstResponder: true,
            hasWindow: true,
            windowIsKey: true,
            hasTransientPresentation: true
        )

        #expect(!gate.shouldCommitFocusChangeWriteback(
            generation: gen1!,
            focused: true,
            isDismantled: false,
            suppressesFocus: true,
            isCurrentlyFirstResponder: false,
            currentBoundFocus: false
        ))

        // Direct writeback planning while suppressed also refuses focused = true.
        let blocked = gate.planFocusChangeWriteback(
            focused: true,
            currentBoundFocus: false,
            isDismantled: false,
            suppressesFocus: true
        )
        #expect(blocked == nil)

        // Late focus=false writeback from an earlier resign must not clobber a newer focus=true.
        let resignGen = gate.planFocusChangeWriteback(
            focused: false,
            currentBoundFocus: true,
            isDismantled: false,
            suppressesFocus: false
        )
        #expect(resignGen != nil)
        let regainGen = gate.planFocusChangeWriteback(
            focused: true,
            currentBoundFocus: false,
            isDismantled: false,
            suppressesFocus: false
        )
        #expect(regainGen != nil)
        #expect(!gate.shouldCommitFocusChangeWriteback(
            generation: resignGen!,
            focused: false,
            isDismantled: false,
            suppressesFocus: false,
            isCurrentlyFirstResponder: true,
            currentBoundFocus: true
        ))
    }

    @Test func composerRestoresFocusWhenMainWindowBecomesKeyAfterPopoverCloses() {
        var gate = MacComposerFocusGate()

        // Popover just closed: QuoteEditorFocus sets isFocused = true, suppressesFocus = false,
        // while the popover window is still tearing down (main window not key yet).
        let deferred = gate.planSync(
            isDismantled: false,
            isFocused: true,
            suppressesFocus: false,
            isFirstResponder: false,
            hasWindow: true,
            windowIsKey: false,
            hasTransientPresentation: true
        )
        #expect(deferred == .deferUntilWindowKey)
        #expect(gate.pendingFocusOnKey)

        // Popover finishes closing and main window becomes key.
        let gen = gate.planWindowDidBecomeKey(
            isDismantled: false,
            isFocused: true,
            suppressesFocus: false,
            isFirstResponder: false,
            windowIsKey: true,
            hasTransientPresentation: false
        )
        #expect(gen != nil)
        #expect(!gate.pendingFocusOnKey)

        let runs = gate.shouldExecuteRequest(
            generation: gen!,
            isDismantled: false,
            isFocused: true,
            suppressesFocus: false,
            isFirstResponder: false,
            sameWindow: true,
            windowIsKey: true,
            hasTransientPresentation: false
        )
        #expect(runs)

        // Switching to another app/window later without pendingFocusOnKey must not auto-grab focus.
        let idleKey = gate.planWindowDidBecomeKey(
            isDismantled: false,
            isFocused: true,
            suppressesFocus: false,
            isFirstResponder: false,
            windowIsKey: true,
            hasTransientPresentation: false
        )
        #expect(idleKey == nil)
    }

    @Test func commentClaimGatePromotesFromKeyParentOnlyAndHandlesReuseAndIME() {
        var gate = QuoteCommentFocus.CommentClaimGate()
        let edit1 = "quote-1"
        let edit2 = "quote-2"

        // 1. Popover opens while its own parent window is still key -> promote popover to key & focus.
        let firstEditUpdate = gate.shouldClaimForEditUpdate(edit1)
        #expect(firstEditUpdate)
        let g1 = gate.beginClaim(editID: edit1)
        let r1 = gate.resolveClaim(
            generation: g1,
            activateFromParent: true,
            isAttachedToWindow: true,
            windowIsVisible: true,
            windowCanBecomeKey: true,
            windowIsKey: false,
            parentWindowIsKey: true,
            isAlreadyFirstResponder: false,
            hasMarkedText: false,
            editID: edit1
        )
        #expect(r1 == .init(action: .activateWindowAndFocus, shouldPositionCaret: true))
        gate.markCaretPositioned(editID: edit1)

        // Duplicate update for the same edit does not re-trigger claim or move the caret.
        let repeatEditUpdate = gate.shouldClaimForEditUpdate(edit1)
        #expect(!repeatEditUpdate)
        let g1Repeat = gate.beginClaim(editID: edit1)
        let r1Repeat = gate.resolveClaim(
            generation: g1Repeat,
            activateFromParent: false,
            isAttachedToWindow: true,
            windowIsVisible: true,
            windowCanBecomeKey: true,
            windowIsKey: true,
            parentWindowIsKey: false,
            isAlreadyFirstResponder: true,
            hasMarkedText: false,
            editID: edit1
        )
        #expect(r1Repeat == .init(action: .none, shouldPositionCaret: false))

        // 2. Another window or app is key (parentWindowIsKey == false) -> never steal focus.
        let gOther = gate.beginClaim(editID: edit2)
        let rOther = gate.resolveClaim(
            generation: gOther,
            activateFromParent: true,
            isAttachedToWindow: true,
            windowIsVisible: true,
            windowCanBecomeKey: true,
            windowIsKey: false,
            parentWindowIsKey: false,
            isAlreadyFirstResponder: false,
            hasMarkedText: false,
            editID: edit2
        )
        #expect(rOther == .init(action: .none, shouldPositionCaret: false))

        // 3. Reusing the same CommentTextView for a second edit / re-edit claims again and positions caret once.
        let g2 = gate.beginClaim(editID: edit2)
        let r2 = gate.resolveClaim(
            generation: g2,
            activateFromParent: true,
            isAttachedToWindow: true,
            windowIsVisible: true,
            windowCanBecomeKey: true,
            windowIsKey: true,
            parentWindowIsKey: false,
            isAlreadyFirstResponder: false,
            hasMarkedText: false,
            editID: edit2
        )
        #expect(r2 == .init(action: .focusOnly, shouldPositionCaret: true))

        // 4. Active IME marked text prevents caret reset.
        let gIME = gate.beginClaim(editID: edit2)
        let rIME = gate.resolveClaim(
            generation: gIME,
            activateFromParent: false,
            isAttachedToWindow: true,
            windowIsVisible: true,
            windowCanBecomeKey: true,
            windowIsKey: true,
            parentWindowIsKey: false,
            isAlreadyFirstResponder: true,
            hasMarkedText: true,
            editID: edit2
        )
        #expect(rIME == .init(action: .none, shouldPositionCaret: false))

        // 5. Detaching invalidates any in-flight claim generation.
        let gDetached = gate.beginClaim(editID: edit2)
        gate.noteDetached()
        let rDetached = gate.resolveClaim(
            generation: gDetached,
            activateFromParent: true,
            isAttachedToWindow: true,
            windowIsVisible: true,
            windowCanBecomeKey: true,
            windowIsKey: true,
            parentWindowIsKey: false,
            isAlreadyFirstResponder: false,
            hasMarkedText: false,
            editID: edit2
        )
        #expect(rDetached == .init(action: .none, shouldPositionCaret: false))
    }

    @Test func commandReturnSaveShortcutRespectsIMEAndDoesNotLeak() {
        #expect(QuoteCommentFocus.handlesSaveShortcut(isCommandOnly: true, isReturnOrEnter: true, hasMarkedText: false)
                == .init(handled: true, shouldSave: true))
        #expect(QuoteCommentFocus.handlesSaveShortcut(isCommandOnly: true, isReturnOrEnter: true, hasMarkedText: true)
                == .init(handled: true, shouldSave: false))
        #expect(QuoteCommentFocus.handlesSaveShortcut(isCommandOnly: false, isReturnOrEnter: true, hasMarkedText: false)
                == .init(handled: false, shouldSave: false))
        #expect(QuoteCommentFocus.handlesSaveShortcut(isCommandOnly: true, isReturnOrEnter: false, hasMarkedText: false)
                == .init(handled: false, shouldSave: false))
        #expect(!MacComposerFocusGate.allowsComposerFocusRequest(quoteEditActive: true))
        #expect(MacComposerFocusGate.allowsComposerFocusRequest(quoteEditActive: false))
        #expect(!MacComposerFocusGate.allowsFirstResponder(isDismantled: false, suppressesFocus: true, hasTransientPresentation: false))
        #expect(MacComposerFocusGate.allowsFirstResponder(isDismantled: false, suppressesFocus: false, hasTransientPresentation: false))
    }

    #if os(macOS)
    @Test func offscreenAppKitPlaybackOfProductionQuoteAndComposerFocus() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let inboxURL = root.appending(path: "App/Views/Inbox/InboxChatParts.swift")
        let pillURL = root.appending(path: "App/Views/Composer/PillTextView.swift")
        let interactionURL = root.appending(path: "Packages/HermesKit/Sources/HermesKit/Sending/ComposerInteraction.swift")
        guard FileManager.default.fileExists(atPath: inboxURL.path),
              FileManager.default.fileExists(atPath: pillURL.path),
              FileManager.default.fileExists(atPath: interactionURL.path) else {
            Issue.record("Expected production source files under \(root.path)")
            return
        }

        let inboxSrc = try String(contentsOf: inboxURL, encoding: .utf8)
        let pillSrc = try String(contentsOf: pillURL, encoding: .utf8)
        let interactionSrc = try String(contentsOf: interactionURL, encoding: .utf8)
            .replacingOccurrences(of: "import Foundation\n", with: "")

        let commentTV = try Self.extractBlock(in: inboxSrc, signature: "final class CommentTextView: NSTextView")
        let pillNSTV = try Self.extractBlock(in: pillSrc, signature: "final class PillNSTextView: NSTextView")
        let teardownObs = try Self.extractBlock(in: pillNSTV, signature: "func teardownWindowObservers()")
        let viewDidMove = try Self.extractBlock(in: pillNSTV, signature: "override func viewDidMoveToWindow()")
        let acceptsFR = try Self.extractBlock(in: pillNSTV, signature: "override var acceptsFirstResponder: Bool")
        let becomeFR = try Self.extractBlock(in: pillNSTV, signature: "override func becomeFirstResponder() -> Bool")
        let resignFR = try Self.extractBlock(in: pillNSTV, signature: "override func resignFirstResponder() -> Bool")

        let coordBlock = try Self.extractBlock(in: pillSrc, signature: "final class Coordinator: NSObject")
        let hasTransient = try Self.extractBlock(in: coordBlock, signature: "func hasTransientPresentation(in window: NSWindow) -> Bool")
        let syncFocus = try Self.extractBlock(in: coordBlock, signature: "func syncFocus()")
        let handleKey = try Self.extractBlock(in: coordBlock, signature: "func handleWindowDidBecomeKey()")
        let scheduleReq = try Self.extractBlock(in: coordBlock, signature: "private func scheduleFirstResponderRequest(")
            .replacingOccurrences(of: "textView: PillNSTextView", with: "textView: HarnessPillNSTextView")

        let macExtRange = try #require(pillSrc.range(of: "extension PillTextView: NSViewRepresentable"))
        let macExt = String(pillSrc[macExtRange.lowerBound...])
        let wireStart = try #require(macExt.range(of: "textView.allowsFirstResponder = "))
        let wireEnd = try #require(macExt.range(of: "let scrollView = PillScrollView()", range: wireStart.lowerBound..<macExt.endIndex))
        let focusWires = String(macExt[wireStart.lowerBound..<wireEnd.lowerBound])
        let updateNSView = try Self.extractBlock(in: macExt, signature: "func updateNSView(_ scrollView: NSScrollView, context: Context)")

        let program = #"""
        import AppKit
        import Foundation

        \#(interactionSrc)

        @MainActor
        \#(commentTV)

        @MainActor
        final class OffscreenWindow: NSWindow {
            var simulatedKey = false
            var simulatedVisible = true
            var simulatedParent: OffscreenWindow?
            var simulatedChildren: [NSWindow] = []
            var simulatedSheet: NSWindow?
            override var canBecomeKey: Bool { true }
            override var isKeyWindow: Bool { simulatedKey }
            override var isVisible: Bool { simulatedVisible }
            override var parent: NSWindow? {
                get { simulatedParent }
                set { simulatedParent = newValue as? OffscreenWindow }
            }
            override var childWindows: [NSWindow]? { simulatedChildren.isEmpty ? nil : simulatedChildren }
            override var attachedSheet: NSWindow? { simulatedSheet }
            override func makeKey() { OffscreenWindow.setKey(self) }
            static var all: [OffscreenWindow] = []
            static func setKey(_ target: OffscreenWindow?) {
                for w in all where w !== target && w.simulatedKey {
                    w.simulatedKey = false
                    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: w)
                }
                if let target, !target.simulatedKey {
                    target.simulatedKey = true
                    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: target)
                }
            }
        }

        @MainActor
        final class PopoverWindowStub: NSWindow {
            var simulatedKey = false
            var simulatedVisible = true
            var simulatedParent: OffscreenWindow?
            var makeKeyCount = 0
            override var canBecomeKey: Bool { true }
            override var isKeyWindow: Bool { simulatedKey }
            override var isVisible: Bool { simulatedVisible }
            override var parent: NSWindow? {
                get { simulatedParent }
                set { simulatedParent = newValue as? OffscreenWindow }
            }
            override func makeKey() {
                makeKeyCount += 1
                for w in OffscreenWindow.all where w.simulatedKey {
                    w.simulatedKey = false
                    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: w)
                }
                simulatedKey = true
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: self)
            }
        }

        @MainActor
        final class HarnessPillNSTextView: NSTextView {
            var onKey: ((Int) -> Bool)?
            var onFocusChange: ((Bool) -> Void)?
            var onMoveToWindow: (() -> Void)?
            var onTransientFocusLoss: (() -> Void)?
            var onWindowDidBecomeKey: (() -> Void)?
            var allowsFirstResponder: (() -> Bool)?
            private var windowKeyObserver: (any NSObjectProtocol)?

            \#(teardownObs)
            \#(viewDidMove)
            \#(acceptsFR)
            \#(becomeFR)
            \#(resignFR)
        }

        @MainActor final class Box<T> { var value: T; init(_ v: T) { value = v } }
        @MainActor final class HarnessController { weak var coordinator: HarnessPillView.Coordinator? }

        @MainActor
        struct HarnessPillView {
            var isFocusedBox: Box<Bool>
            var isFocused: Bool { get { isFocusedBox.value } nonmutating set { isFocusedBox.value = newValue } }
            var suppressesFocus = false
            var isEnabled = true
            var onKey: (Int) -> Bool = { _ in false }
            var onTransientFocusLoss: (() -> Void)? = nil
            var controller = HarnessController()
            var text = ""
            var references: [Int] = []
            var command: String? = nil
            struct Context { let coordinator: Coordinator }

            @MainActor
            final class Coordinator {
                var parent: HarnessPillView
                weak var textView: HarnessPillNSTextView?
                var isDismantled = false
                var focusGate = MacComposerFocusGate()
                init(parent: HarnessPillView) { self.parent = parent }
                func apply(text: String, references: [Int], command: String?) {}
                func updatePlaceholder() {}
                func updateCapsule() {}
                func updateGhostPreview(isFirstResponderOverride: Bool? = nil) {}
                func updateCursorSnapshot(deferPublish: Bool, isFirstResponderOverride: Bool? = nil) {}
                \#(hasTransient)
                \#(syncFocus)
                \#(handleKey)
                \#(scheduleReq)
                func teardown() {
                    isDismantled = true
                    focusGate.noteDismantled()
                    textView?.teardownWindowObservers()
                }
            }

            func wire(textView: HarnessPillNSTextView, coordinator: Coordinator) {
                coordinator.textView = textView
                controller.coordinator = coordinator
                \#(focusWires)
            }

            \#(updateNSView)
        }

        @MainActor
        func drain() {
            for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.015)) }
        }

        @MainActor
        func main() {
            NSApplication.shared.setActivationPolicy(.prohibited)

            // 1. Stale async updateNSView + late onFocusChange + stop fallback cannot steal during popover.
            let mainWin = OffscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
            let otherWin = OffscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
            OffscreenWindow.all = [mainWin, otherWin]
            OffscreenWindow.setKey(mainWin)

            let focusBox = Box(true)
            var view = HarnessPillView(isFocusedBox: focusBox, suppressesFocus: false)
            let coord = HarnessPillView.Coordinator(parent: view)
            let pill = HarnessPillNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
            scroll.documentView = pill
            mainWin.contentView?.addSubview(scroll)
            view.wire(textView: pill, coordinator: coord)

            // Enqueue async makeFirstResponder while mainWin is key and pill is not yet first responder.
            view.updateNSView(scroll, context: .init(coordinator: coord))

            // Open quote popover before async fires: suppressesFocus = true, popover parent is mainWin.
            focusBox.value = false
            view.suppressesFocus = true
            view.updateNSView(scroll, context: .init(coordinator: coord))

            let popoverWin = PopoverWindowStub(contentRect: NSRect(x: 0, y: 0, width: 380, height: 160), styleMask: [.borderless], backing: .buffered, defer: false)
            popoverWin.simulatedParent = mainWin
            popoverWin.simulatedVisible = true
            popoverWin.simulatedKey = false
            mainWin.simulatedChildren = [popoverWin]

            let comment = CommentTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 88))
            let edit1 = "quote-1"
            comment.syncEdit(id: edit1)
            var saveCount = 0
            comment.onSave = { saveCount += 1 }
            popoverWin.contentView?.addSubview(comment)
            drain()

            precondition(popoverWin.isKeyWindow, "popover must claim key from key parent")
            precondition(popoverWin.firstResponder === comment, "comment must be first responder")
            precondition(mainWin.firstResponder !== pill && !pill.acceptsFirstResponder && !focusBox.value, "pill must not steal")

            // Stop-output fallback attempt during open popover.
            _ = mainWin.makeFirstResponder(pill)
            drain()
            precondition(mainWin.firstResponder !== pill && popoverWin.firstResponder === comment && !focusBox.value, "fallback blocked")

            // ⌘Return during IME does not save; after committing IME it saves once.
            let cmdReturn = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: 0, windowNumber: popoverWin.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            )!
            comment.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            precondition(comment.performKeyEquivalent(with: cmdReturn) && saveCount == 0, "IME blocks save")
            comment.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
            precondition(comment.performKeyEquivalent(with: cmdReturn) && saveCount == 1, "cmd-return saves")

            // Close popover: QuoteEditorFocus sets isFocused = true 1 tick BEFORE mainWin becomes key.
            popoverWin.simulatedKey = false
            popoverWin.simulatedVisible = false
            mainWin.simulatedChildren = []
            focusBox.value = true
            view.suppressesFocus = false
            view.updateNSView(scroll, context: .init(coordinator: coord))
            drain()
            OffscreenWindow.setKey(mainWin)
            drain()
            precondition(mainWin.firstResponder === pill && focusBox.value, "composer restores on main key")

            // Re-open / re-edit on reused CommentTextView & popoverWin.
            let edit2 = "quote-2"
            popoverWin.simulatedVisible = true
            popoverWin.simulatedKey = false
            mainWin.simulatedChildren = [popoverWin]
            focusBox.value = false
            view.suppressesFocus = true
            view.updateNSView(scroll, context: .init(coordinator: coord))
            comment.string = "re-edit"
            comment.syncEdit(id: edit2)
            drain()
            precondition(popoverWin.isKeyWindow && popoverWin.firstResponder === comment && comment.selectedRange() == NSRange(location: 7, length: 0), "re-edit claims & places caret at end")

            // Another window is key -> popover never steals from it.
            OffscreenWindow.setKey(otherWin)
            let beforeMakeKey = popoverWin.makeKeyCount
            popoverWin.simulatedKey = false
            comment.syncEdit(id: "quote-3")
            drain()
            precondition(otherWin.isKeyWindow && !popoverWin.isKeyWindow && popoverWin.makeKeyCount == beforeMakeKey, "never steals other window")

            comment.teardown()
            coord.teardown()
            print("OFFSCREEN_APPKIT_QUOTE_FOCUS_OK")
        }

        main()
        """#

        let output = try Self.runSwift6Probe(program)
        #expect(output.contains("OFFSCREEN_APPKIT_QUOTE_FOCUS_OK"))
    }

    private static func extractBlock(in source: String, signature: String) throws -> String {
        let start = try #require(source.range(of: signature), "Missing signature: \(signature)").lowerBound
        let brace = try #require(source[start...].firstIndex(of: "{"), "Missing brace for: \(signature)")
        var depth = 1
        var idx = source.index(after: brace)
        while depth > 0 {
            guard idx < source.endIndex else { throw ProbeError("Unclosed block: \(signature)") }
            if source[idx] == "{" { depth += 1 }
            if source[idx] == "}" { depth -= 1 }
            idx = source.index(after: idx)
        }
        return String(source[start..<idx])
    }

    private static func runSwift6Probe(_ program: String) throws -> String {
        let base = FileManager.default.temporaryDirectory
            .appending(path: "hermes-mac-quote-focus-\(UUID().uuidString)", directoryHint: .isDirectory)
        let isoHome = base.appending(path: "home", directoryHint: .isDirectory)
        let isoTmp = base.appending(path: "tmp", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: isoHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isoTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let srcFile = base.appending(path: "main.swift")
        let binFile = base.appending(path: "probe")
        try program.write(to: srcFile, atomically: true, encoding: .utf8)

        var env = ProcessInfo.processInfo.environment
        env["HOME"] = isoHome.path
        env["CFFIXED_USER_HOME"] = isoHome.path
        env["TMPDIR"] = isoTmp.path

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["swiftc", "-swift-version", "6", "-framework", "AppKit", srcFile.path, "-o", binFile.path]
        compile.environment = env
        let compilePipe = Pipe()
        compile.standardOutput = compilePipe
        compile.standardError = compilePipe
        try compile.run()
        let compileOut = String(decoding: compilePipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        compile.waitUntilExit()
        guard compile.terminationStatus == 0 else {
            throw ProbeError("swiftc failed (\(compile.terminationStatus)):\n\(compileOut)")
        }

        let run = Process()
        run.executableURL = binFile
        run.environment = env
        let runPipe = Pipe()
        run.standardOutput = runPipe
        run.standardError = runPipe
        try run.run()
        let runOut = String(decoding: runPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        run.waitUntilExit()
        guard run.terminationStatus == 0 else {
            throw ProbeError("probe failed (\(run.terminationStatus)):\n\(runOut)")
        }
        return runOut
    }

    private struct ProbeError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
    #endif
}