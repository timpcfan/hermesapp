import Foundation
import Testing
@testable import HermesKit

@Suite("Mac warm conversation switching")
struct TranscriptWarmSwitchTests {
    private static func makeSnapshot(
        conversationID: UUID = UUID(),
        sessionID: String? = "s1",
        stableKey: String? = "s1",
        isFollowing: Bool = false,
        rows: [String] = (0..<60).map { "m\($0)" },
        firstIndex: Int = 20,
        endIndex: Int = 40,
        topOffset: Double = 3217.5,
        anchorKey: String? = "m24",
        aboveRoom: Double = 2400,
        droppedAbove: [TranscriptWarmDroppedBatch] = [.init(key: "m10", height: 1200), .init(key: "m15", height: 1200)],
        droppedAboveWidth: Double? = 760,
        columnWidth: Double = 760,
        containerHeight: Double = 640,
        isScrolledPastTop: Bool = true,
        pageDue: Bool = true,
        openCalls: Set<UUID> = [],
        completedTurns: Int = 30,
        disclosureRevision: UInt64 = 0
    ) -> TranscriptWarmSnapshot {
        let slice = rows[firstIndex..<endIndex]
        return TranscriptWarmSnapshot(
            conversationID: conversationID,
            sessionID: sessionID,
            stableKey: stableKey,
            isFollowing: isFollowing,
            firstShownKey: rows[firstIndex],
            lastShownKey: endIndex < rows.count ? rows[endIndex - 1] : nil,
            topOffset: topOffset,
            anchorKey: anchorKey,
            visibleKeys: anchorKey.map { [$0] } ?? [],
            aboveRoom: aboveRoom,
            droppedAbove: droppedAbove,
            droppedAboveWidth: droppedAboveWidth,
            columnWidth: columnWidth,
            containerHeight: containerHeight,
            isScrolledPastTop: isScrolledPastTop,
            pageDue: pageDue,
            openCalls: openCalls,
            rowCount: rows.count,
            firstRowID: rows.first,
            lastRowID: rows.last,
            windowFirstIndex: firstIndex,
            windowEndIndex: endIndex,
            windowKeysDigest: TranscriptWarmSnapshot.digest(of: slice),
            completedTurns: completedTurns,
            disclosureRevision: disclosureRevision
        )
    }

    private static func makeProbe(
        key: TranscriptWarmKey,
        conversationID: UUID,
        sessionID: String? = "s1",
        stableKey: String? = "s1",
        isLoaded: Bool = true,
        rows: [String] = (0..<60).map { "m\($0)" },
        completedTurns: Int = 30,
        disclosureRevision: UInt64 = 0,
        currentColumnWidth: Double? = 760,
        hasPendingUnread: Bool = false,
        hasSearchFocus: Bool = false,
        hasPendingSend: Bool = false
    ) -> TranscriptWarmProbe {
        TranscriptWarmProbe(
            key: key,
            conversationID: conversationID,
            sessionID: sessionID,
            stableKey: stableKey,
            isLoaded: isLoaded,
            rowKeys: rows,
            completedTurns: completedTurns,
            disclosureRevision: disclosureRevision,
            currentColumnWidth: currentColumnWidth,
            hasPendingUnread: hasPendingUnread,
            hasSearchFocus: hasSearchFocus,
            hasPendingSend: hasPendingSend
        )
    }

    @Test("LRU capacity caps Mac warm entries at 5 including the active conversation")
    func boundedCapacityIncludingActive() {
        var cache = TranscriptWarmCache(capacity: TranscriptWarmCache.defaultCapacity)
        #expect(cache.capacity == 5)
        let windowID = UUID()
        let workspaceID = UUID()
        let rows = (0..<30).map { "m\($0)" }

        var keys: [TranscriptWarmKey] = []
        var ids: [UUID] = []
        for i in 1...6 {
            let key = TranscriptWarmKey(windowID: windowID, workspaceID: workspaceID, conversationKey: "chat-\(i)")
            let id = UUID()
            keys.append(key)
            ids.append(id)
        }

        // Fill slots 1..5 (including active 5).
        for i in 0..<5 {
            let gen = cache.activate(keys[i])
            let saved = cache.save(
                Self.makeSnapshot(conversationID: ids[i], sessionID: "s\(i)", stableKey: "s\(i)", rows: rows, firstIndex: 5, endIndex: 25, anchorKey: "m10", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil),
                for: keys[i],
                generation: gen
            )
            #expect(saved)
            #expect(cache.occupiedSlots == i + 1)
        }
        #expect(cache.count == 5)
        #expect(cache.occupiedSlots == 5)

        // Activating chat-6 before it even saves must evict LRU chat-1 so total slots stay <= 5.
        let gen6 = cache.activate(keys[5])
        #expect(cache.occupiedSlots == 5)
        #expect(cache.count == 4)
        #expect(cache.lookup(Self.makeProbe(key: keys[0], conversationID: ids[0], sessionID: "s0", stableKey: "s0", rows: rows)) == .miss(.notCached))

        // Saving chat-6 fills the 5th slot; chats 2..6 all hit.
        let saved6 = cache.save(
            Self.makeSnapshot(conversationID: ids[5], sessionID: "s5", stableKey: "s5", rows: rows, firstIndex: 5, endIndex: 25, anchorKey: "m10", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil),
            for: keys[5],
            generation: gen6
        )
        #expect(saved6)
        #expect(cache.count == 5)
        for i in 1..<6 {
            let decision = cache.lookup(Self.makeProbe(key: keys[i], conversationID: ids[i], sessionID: "s\(i)", stableKey: "s\(i)", rows: rows))
            #expect(decision.restore != nil)
        }

        // Touch chat-2, then activate chat-7 -> chat-3 (LRU) is evicted, chat-2 survives.
        _ = cache.activate(keys[1])
        let key7 = TranscriptWarmKey(windowID: windowID, workspaceID: workspaceID, conversationKey: "chat-7")
        _ = cache.activate(key7)
        #expect(cache.occupiedSlots == 5)
        #expect(cache.lookup(Self.makeProbe(key: keys[1], conversationID: ids[1], sessionID: "s1", stableKey: "s1", rows: rows)).restore != nil)
        #expect(cache.lookup(Self.makeProbe(key: keys[2], conversationID: ids[2], sessionID: "s2", stableKey: "s2", rows: rows)) == .miss(.notCached))
    }

    @Test("Rapid switches before layout discard unsaved generations")
    func unsavedGenerationsExpire() {
        var cache = TranscriptWarmCache()
        let window = UUID(), workspace = UUID()
        let keys = (0..<100).map { TranscriptWarmKey(windowID: window, workspaceID: workspace, conversationKey: String($0)) }
        let first = cache.activate(keys[0])
        for key in keys.dropFirst() { cache.activate(key) }
        #expect(!cache.isCurrent(generation: first, for: keys[0]))
        #expect(cache.occupiedSlots == 1)
    }

    @Test("A read divider above the parked row must not move it on warm return")
    func dividerOffset() {
        #expect(TranscriptWarmSnapshot.readingOffset(top: 1805, dividerTop: 150, dividerHeight: 42, spacing: 30) == 1733)
        #expect(TranscriptWarmSnapshot.readingOffset(top: 100, dividerTop: 150, dividerHeight: 42, spacing: 30) == 100)
        #expect(TranscriptWarmSnapshot.readingOffset(top: 170, dividerTop: 150, dividerHeight: 42, spacing: 30) == 150)
        #expect(TranscriptWarmSnapshot.readingOffset(top: 1805, dividerTop: nil, dividerHeight: 42, spacing: 30) == 1805)
    }

    @Test("Entries are isolated by window, workspace and conversation")
    func windowWorkspaceIsolation() {
        var cache = TranscriptWarmCache()
        let win1 = UUID(), win2 = UUID()
        let ws1 = UUID(), ws2 = UUID()
        let convID = UUID()
        let rows = (0..<40).map { "m\($0)" }

        let k1 = TranscriptWarmKey(windowID: win1, workspaceID: ws1, conversationKey: "long_history")
        let k2 = TranscriptWarmKey(windowID: win2, workspaceID: ws1, conversationKey: "long_history")
        let k3 = TranscriptWarmKey(windowID: win1, workspaceID: ws2, conversationKey: "long_history")

        let g1 = cache.activate(k1)
        let saved1 = cache.save(Self.makeSnapshot(conversationID: convID, rows: rows, firstIndex: 10, endIndex: 30, topOffset: 1111, anchorKey: "m14", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil, columnWidth: 760), for: k1, generation: g1)
        #expect(saved1)

        let g2 = cache.activate(k2)
        let saved2 = cache.save(Self.makeSnapshot(conversationID: convID, rows: rows, firstIndex: 15, endIndex: 35, topOffset: 2222, anchorKey: "m20", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil, columnWidth: 540), for: k2, generation: g2)
        #expect(saved2)

        let g3 = cache.activate(k3)
        let saved3 = cache.save(Self.makeSnapshot(conversationID: convID, rows: rows, firstIndex: 0, endIndex: 20, topOffset: 333, anchorKey: "m2", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil, columnWidth: 760), for: k3, generation: g3)
        #expect(saved3)

        #expect(cache.lookup(Self.makeProbe(key: k1, conversationID: convID, rows: rows, currentColumnWidth: 760)).restore?.scrollTarget == .offset(1111))
        #expect(cache.lookup(Self.makeProbe(key: k2, conversationID: convID, rows: rows, currentColumnWidth: 540)).restore?.scrollTarget == .offset(2222))
        #expect(cache.lookup(Self.makeProbe(key: k3, conversationID: convID, rows: rows, currentColumnWidth: 760)).restore?.scrollTarget == .offset(333))

        // Invalidating window 2 leaves window 1 and workspace 2 intact.
        cache.invalidate(windowID: win2)
        #expect(cache.lookup(Self.makeProbe(key: k2, conversationID: convID, rows: rows, currentColumnWidth: 540)) == .miss(.notCached))
        #expect(cache.lookup(Self.makeProbe(key: k1, conversationID: convID, rows: rows, currentColumnWidth: 760)).restore?.scrollTarget == .offset(1111))
        #expect(cache.lookup(Self.makeProbe(key: k3, conversationID: convID, rows: rows, currentColumnWidth: 760)).restore?.scrollTarget == .offset(333))

        // Invalidating workspace 1 leaves workspace 2 intact.
        cache.invalidate(workspaceID: ws1)
        #expect(cache.lookup(Self.makeProbe(key: k1, conversationID: convID, rows: rows, currentColumnWidth: 760)) == .miss(.notCached))
        #expect(cache.lookup(Self.makeProbe(key: k3, conversationID: convID, rows: rows, currentColumnWidth: 760)).restore?.scrollTarget == .offset(333))
    }

    @Test("Parked long_history 317pt up restores exact offset and window while unsafe changes fall back")
    func parkedRestoreAndFallbackGuards() {
        var cache = TranscriptWarmCache()
        let key = TranscriptWarmKey(windowID: UUID(), workspaceID: UUID(), conversationKey: "long_history")
        let convID = UUID()
        var rows = (0..<40).map { "m\(2000 + $0)" }
        rows.append("tm2043")
        rows.append("m2072")

        let gen = cache.activate(key)
        let callID = UUID()
        let snap = Self.makeSnapshot(
            conversationID: convID,
            sessionID: "long_history",
            stableKey: "long_history",
            isFollowing: false,
            rows: rows,
            firstIndex: 22,
            endIndex: rows.count,
            topOffset: 4183.0,
            anchorKey: "tm2043",
            aboveRoom: 0,
            droppedAbove: [],
            droppedAboveWidth: nil,
            columnWidth: 760,
            containerHeight: 620,
            isScrolledPastTop: true,
            pageDue: true,
            openCalls: [callID],
            completedTurns: 60,
            disclosureRevision: 3
        )
        let savedSnap = cache.save(snap, for: key, generation: gen)
        #expect(savedSnap)

        // Exact warm hit restores offset, anchor, window, title-bar state and open calls.
        let hit = cache.lookup(Self.makeProbe(
            key: key,
            conversationID: convID,
            sessionID: "long_history",
            stableKey: "long_history",
            rows: rows,
            completedTurns: 60,
            disclosureRevision: 3,
            currentColumnWidth: 760.2
        ))
        let restored = hit.restore
        #expect(restored?.isFollowing == false)
        #expect(restored?.scrollTarget == .offset(4183.0))
        #expect(restored?.anchorKey == "tm2043")
        #expect(restored?.firstShownKey == rows[22])
        #expect(restored?.lastShownKey == nil)
        #expect(restored?.isScrolledPastTop == true)
        #expect(restored?.openCalls == [callID])

        // Width change while parked falls back to cold openWhereLeft.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 3, currentColumnWidth: 560)) == .miss(.widthChanged))
        // Unread opening falls back to New Messages divider path.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 3, hasPendingUnread: true)) == .miss(.unreadOpening))
        // Search focus falls back to search landing.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 3, hasSearchFocus: true)) == .miss(.searchFocus))
        // Pending send falls back to send glide.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 3, hasPendingSend: true)) == .miss(.pendingSend))
        // Disclosure toggled elsewhere invalidates parked pixel offset.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 4)) == .miss(.contentChanged))
        // New message appended inside tail window changes digest.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", rows: rows + ["m2073"], completedTurns: 60, disclosureRevision: 3)) == .miss(.contentChanged))
        // Replaced conversation model UUID or session ID misses cleanly.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: UUID(), sessionID: "long_history", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 3)) == .miss(.identityChanged))
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "other_session", stableKey: "long_history", rows: rows, completedTurns: 60, disclosureRevision: 3)) == .miss(.identityChanged))
        // Unloaded model misses cleanly.
        #expect(cache.lookup(Self.makeProbe(key: key, conversationID: convID, sessionID: "long_history", stableKey: "long_history", isLoaded: false, rows: rows, completedTurns: 60, disclosureRevision: 3)) == .miss(.notLoaded))
    }

    @Test("Tail-following warm hit stays at bottom across width changes and appended tail rows")
    func tailFollowingWarmHit() {
        var cache = TranscriptWarmCache()
        let key = TranscriptWarmKey(windowID: UUID(), workspaceID: UUID(), conversationKey: "chat-b")
        let convID = UUID()
        let rows = (0..<25).map { "b\($0)" }

        let gen = cache.activate(key)
        let savedTail = cache.save(Self.makeSnapshot(
            conversationID: convID,
            sessionID: "b",
            stableKey: "b",
            isFollowing: true,
            rows: rows,
            firstIndex: 5,
            endIndex: rows.count,
            topOffset: 2400,
            anchorKey: nil,
            aboveRoom: 0,
            droppedAbove: [],
            droppedAboveWidth: nil,
            columnWidth: 760
        ), for: key, generation: gen)
        #expect(savedTail)

        // Width resized and two new messages arrived at tail with no unread divider.
        let grown = rows + ["b25", "b26"]
        let hit = cache.lookup(Self.makeProbe(
            key: key,
            conversationID: convID,
            sessionID: "b",
            stableKey: "b",
            rows: grown,
            currentColumnWidth: 520
        ))
        #expect(hit.restore?.isFollowing == true)
        #expect(hit.restore?.scrollTarget == .bottom)
        #expect(hit.restore?.firstShownKey == "b5")
        #expect(hit.restore?.lastShownKey == nil)
    }

    @Test("Stale generations from fast switches cannot overwrite newer state and memory pressure evicts")
    func staleGenerationAndMemoryPressure() {
        var cache = TranscriptWarmCache()
        let win = UUID(), ws = UUID()
        let keyA = TranscriptWarmKey(windowID: win, workspaceID: ws, conversationKey: "A")
        let keyB = TranscriptWarmKey(windowID: win, workspaceID: ws, conversationKey: "B")
        let idA = UUID(), idB = UUID()
        let rows = (0..<30).map { "r\($0)" }

        let genA1 = cache.activate(keyA)
        let savedA1 = cache.save(Self.makeSnapshot(conversationID: idA, rows: rows, firstIndex: 5, endIndex: 25, topOffset: 1500, anchorKey: "r10", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil), for: keyA, generation: genA1)
        #expect(savedA1)

        let genB1 = cache.activate(keyB)
        let savedB1 = cache.save(Self.makeSnapshot(conversationID: idB, rows: rows, firstIndex: 5, endIndex: 25, topOffset: 900, anchorKey: "r8", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil), for: keyB, generation: genB1)
        #expect(savedB1)

        // Fast return to A allocates genA2; stale genA1 and genB1 cannot claim active or overwrite A.
        let genA2 = cache.activate(keyA)
        #expect(cache.isActive(generation: genA2))
        #expect(!cache.isActive(generation: genA1))
        #expect(!cache.isActive(generation: genB1))
        #expect(!cache.isCurrent(generation: genA1, for: keyA))
        #expect(cache.isCurrent(generation: genA2, for: keyA))

        let staleWrite = cache.save(
            Self.makeSnapshot(conversationID: idA, rows: rows, firstIndex: 5, endIndex: 25, topOffset: 42, anchorKey: "r6", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil),
            for: keyA,
            generation: genA1
        )
        #expect(!staleWrite)
        #expect(cache.lookup(Self.makeProbe(key: keyA, conversationID: idA, rows: rows)).restore?.scrollTarget == .offset(1500))

        // Warning pressure evicts inactive B while keeping active A; critical clears all stored entries.
        cache.evictForMemoryPressure(keepingActive: true)
        #expect(cache.count == 1)
        #expect(cache.lookup(Self.makeProbe(key: keyB, conversationID: idB, rows: rows)) == .miss(.notCached))
        #expect(cache.lookup(Self.makeProbe(key: keyA, conversationID: idA, rows: rows)).restore?.scrollTarget == .offset(1500))

        cache.evictForMemoryPressure(keepingActive: false)
        #expect(cache.count == 0)
        #expect(cache.isCurrent(generation: genA2, for: keyA))

        // Deletion invalidates both stored entry and its generation.
        let savedA2 = cache.save(Self.makeSnapshot(conversationID: idA, rows: rows, firstIndex: 5, endIndex: 25, topOffset: 1500, anchorKey: "r10", aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil), for: keyA, generation: genA2)
        #expect(savedA2)
        cache.invalidate(workspaceID: ws, conversationKey: "A")
        #expect(cache.count == 0)
        #expect(!cache.isCurrent(generation: genA2, for: keyA))
    }

    #if os(macOS)
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func readRepoFile(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appending(path: path), encoding: .utf8)
    }

    /// Compiles and runs a standalone macOS SwiftUI/AppKit offscreen probe with `swiftc` so async
    /// tasks and AppKit windows run without JIT symbol issues.
    private static func runCompiledProbe(
        _ program: String,
        defines: [String] = [],
        environment: [String: String] = [:]
    ) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "hermes-warm-probe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appending(path: "main.swift")
        let bin = dir.appending(path: "probe")
        try program.write(to: src, atomically: true, encoding: .utf8)

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = ["--sdk", "macosx", "swiftc", "-swift-version", "6", "-default-isolation", "MainActor"] + defines.map { "-D\($0)" } + [src.path, "-o", bin.path]
        let compilePipe = Pipe()
        compile.standardOutput = compilePipe
        compile.standardError = compilePipe
        try compile.run()
        let compileOut = compilePipe.fileHandleForReading.readDataToEndOfFile()
        compile.waitUntilExit()
        guard compile.terminationStatus == 0 else {
            throw ProbeError(message: "Compile failed (\(compile.terminationStatus)):\n\(String(decoding: compileOut, as: UTF8.self))")
        }

        let run = Process()
        run.executableURL = bin
        if !environment.isEmpty {
            run.environment = ProcessInfo.processInfo.environment.merging(environment) { _, v in v }
        }
        let runPipe = Pipe()
        run.standardOutput = runPipe
        run.standardError = runPipe
        try run.run()
        let runOut = runPipe.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        let text = String(decoding: runOut, as: UTF8.self)
        guard run.terminationStatus == 0 else {
            throw ProbeError(message: "Probe failed (\(run.terminationStatus)):\n\(text)")
        }
        return text
    }

    private struct ProbeError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private static func extractDeclaration(in source: String, signature: String) throws -> String {
        guard let start = source.range(of: signature) else {
            throw ProbeError(message: "Missing declaration: \(signature)")
        }
        guard let brace = source[start.lowerBound...].firstIndex(of: "{") else {
            throw ProbeError(message: "Missing body: \(signature)")
        }
        var depth = 1
        var index = source.index(after: brace)
        while depth > 0 {
            guard index < source.endIndex else {
                throw ProbeError(message: "Unclosed declaration: \(signature)")
            }
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        return String(source[start.lowerBound..<index])
    }

    @Test("Offscreen Mac SwiftUI probe: A->B->A restores 317pt-up long_history and parked middle without hiding or flashing bottom")
    func macOffscreenSwiftUIAtoBtoAWarmSwitch() throws {
        let transcriptWindowDecl = try Self.extractDeclaration(
            in: try Self.readRepoFile("Packages/HermesKit/Sources/HermesKit/Transcript/Transcript.swift"),
            signature: "public enum TranscriptWindow"
        )
        let warmCacheSource = try Self.readRepoFile("Packages/HermesKit/Sources/HermesKit/Transcript/TranscriptWarmCache.swift")
            .replacingOccurrences(of: "import Foundation\n", with: "")

        let program = #"""
        import AppKit
        import Foundation
        import SwiftUI

        \#(transcriptWindowDecl)
        \#(warmCacheSource)

        @MainActor
        final class WarmStore {
            var cache = TranscriptWarmCache(capacity: 5)
        }

        struct Row: Identifiable {
            let id: String
            let height: CGFloat
        }

        @MainActor
        final class MockConversation {
            let id = UUID()
            let key: String
            var rows: [Row]
            var loadStateLoaded = true
            var completedTurns = 60
            var disclosureRevision: UInt64 = 0
            var hasPendingUnread = false
            var hasSearchFocus = false
            var scrollCommand: ((CGFloat) -> Void)?
            init(key: String, rows: [Row]) {
                self.key = key
                self.rows = rows
            }
        }

        @MainActor
        final class VisitTrace {
            let label: String
            var frameMarks: [String] = []
            var frame1Settled: Bool?
            var frame1Width: CGFloat?
            var frame1Opacity: Double?
            var frame1Top: CGFloat?
            var frame1Distance: CGFloat?
            var frame1BuiltKeys: [String] = []
            var finalTop: CGFloat?
            var finalDistance: CGFloat?
            var finalFollowing: Bool?
            var sleptMs = 0
            var decision: TranscriptWarmDecision?
            var warmHit: Bool { decision?.restore != nil }
            init(_ label: String) { self.label = label }
        }

        @MainActor
        final class EdgeBox {
            var warmRestored: TranscriptWarmRestore?
            var warmGeneration: UInt64 = 0
            var isDisappeared = false
            var markedWarmShowing = false
            var top: CGFloat = 0
            var distance: CGFloat = .greatestFiniteMagnitude
            var container: CGFloat = 0
            var columnWidth: CGFloat = 0
            var isScrolledPastTop = false
            var visibleKeys: [String] = []
            var droppedAbove: [(key: String, height: CGFloat)] = []
            var droppedAboveWidth: CGFloat?
        }

        struct WarmTranscriptProbeView: View {
            let conversation: MockConversation
            let windowID: UUID
            let workspaceID: UUID
            let store: WarmStore
            let trace: VisitTrace
            let onTopScrolledChange: (Bool) -> Void

            @State private var position: ScrollPosition
            @State private var isFollowing: Bool
            @State private var settled: Bool
            @State private var firstShownKey: String?
            @State private var lastShownKey: String?
            @State private var aboveRoom: CGFloat
            @State private var pageDue: Bool
            @State private var edge: EdgeBox

            init(
                conversation: MockConversation,
                windowID: UUID,
                workspaceID: UUID,
                store: WarmStore,
                columnWidth: CGFloat,
                trace: VisitTrace,
                onTopScrolledChange: @escaping (Bool) -> Void
            ) {
                self.conversation = conversation
                self.windowID = windowID
                self.workspaceID = workspaceID
                self.store = store
                self.trace = trace
                self.onTopScrolledChange = onTopScrolledChange

                let warmKey = TranscriptWarmKey(windowID: windowID, workspaceID: workspaceID, conversationKey: conversation.key)
                let probe = TranscriptWarmProbe(
                    key: warmKey,
                    conversationID: conversation.id,
                    sessionID: conversation.key,
                    stableKey: conversation.key,
                    isLoaded: conversation.loadStateLoaded,
                    rowKeys: conversation.rows.map(\.id),
                    completedTurns: conversation.completedTurns,
                    disclosureRevision: conversation.disclosureRevision,
                    currentColumnWidth: Double(columnWidth),
                    hasPendingUnread: conversation.hasPendingUnread,
                    hasSearchFocus: conversation.hasSearchFocus,
                    hasPendingSend: false
                )
                let decision = store.cache.lookup(probe)
                trace.decision = decision
                if let restored = decision.restore {
                    let tracker = EdgeBox()
                    tracker.warmRestored = restored
                    tracker.isScrolledPastTop = restored.isScrolledPastTop
                    tracker.visibleKeys = restored.visibleKeys
                    tracker.droppedAbove = restored.droppedAbove.map { ($0.key, CGFloat($0.height)) }
                    tracker.droppedAboveWidth = restored.droppedAboveWidth.map { CGFloat($0) }
                    tracker.columnWidth = columnWidth
                    tracker.container = CGFloat(restored.containerHeight)
                    let pos: ScrollPosition
                    switch restored.scrollTarget {
                    case .bottom:
                        pos = ScrollPosition(edge: .bottom)
                    case .offset(let y):
                        pos = ScrollPosition(y: CGFloat(y))
                        tracker.top = CGFloat(y)
                    }
                    _position = State(initialValue: pos)
                    _isFollowing = State(initialValue: restored.isFollowing)
                    _settled = State(initialValue: true)
                    _firstShownKey = State(initialValue: restored.firstShownKey)
                    _lastShownKey = State(initialValue: restored.lastShownKey)
                    _aboveRoom = State(initialValue: CGFloat(restored.aboveRoom))
                    _pageDue = State(initialValue: restored.pageDue)
                    _edge = State(initialValue: tracker)
                } else {
                    _position = State(initialValue: ScrollPosition(edge: .bottom))
                    _isFollowing = State(initialValue: true)
                    _settled = State(initialValue: false)
                    _firstShownKey = State(initialValue: nil)
                    _lastShownKey = State(initialValue: nil)
                    _aboveRoom = State(initialValue: 0)
                    _pageDue = State(initialValue: false)
                    _edge = State(initialValue: EdgeBox())
                }
            }

            private var warmKey: TranscriptWarmKey {
                TranscriptWarmKey(windowID: windowID, workspaceID: workspaceID, conversationKey: conversation.key)
            }

            private func displayedRows() -> [Row] {
                let all = conversation.rows
                let first: Int
                if let firstShownKey, let idx = all.firstIndex(where: { $0.id == firstShownKey }) {
                    first = idx
                } else {
                    first = max(0, all.count - 8)
                }
                let end: Int
                if let lastShownKey, let idx = all.firstIndex(where: { $0.id == lastShownKey }) {
                    end = min(all.count, max(first, idx + 1))
                } else {
                    end = all.count
                }
                return Array(all[first..<end])
            }

            private func saveWarm() {
                guard !edge.isDisappeared, store.cache.isCurrent(generation: edge.warmGeneration, for: warmKey) else { return }
                guard settled, edge.container > 0, edge.columnWidth > 0 else { return }
                let all = conversation.rows
                let ids = all.map(\.id)
                let shown = displayedRows()
                guard let firstID = shown.first?.id, let first = ids.firstIndex(of: firstID) else { return }
                let end = first + shown.count
                let snap = TranscriptWarmSnapshot(
                    conversationID: conversation.id,
                    sessionID: conversation.key,
                    stableKey: conversation.key,
                    isFollowing: isFollowing,
                    firstShownKey: firstShownKey ?? firstID,
                    lastShownKey: lastShownKey,
                    topOffset: Double(max(0, edge.top)),
                    anchorKey: edge.visibleKeys.first,
                    visibleKeys: edge.visibleKeys,
                    aboveRoom: Double(max(0, aboveRoom)),
                    droppedAbove: edge.droppedAbove.map { .init(key: $0.key, height: Double($0.height)) },
                    droppedAboveWidth: edge.droppedAboveWidth.map { Double($0) },
                    columnWidth: Double(edge.columnWidth),
                    containerHeight: Double(edge.container),
                    isScrolledPastTop: edge.isScrolledPastTop,
                    pageDue: pageDue,
                    openCalls: [],
                    rowCount: ids.count,
                    firstRowID: ids.first,
                    lastRowID: ids.last,
                    windowFirstIndex: first,
                    windowEndIndex: end,
                    windowKeysDigest: TranscriptWarmSnapshot.digest(of: ids[first..<end]),
                    completedTurns: conversation.completedTurns,
                    disclosureRevision: conversation.disclosureRevision
                )
                _ = store.cache.save(snap, for: warmKey, generation: edge.warmGeneration)
            }

            var body: some View {
                let shown = displayedRows()
                let _ = {
                    if trace.frame1BuiltKeys.isEmpty {
                        trace.frame1BuiltKeys = shown.map(\.id)
                    }
                }()
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        ForEach(shown) { row in
                            Text(row.id)
                                .frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .topLeading)
                                .id(row.id)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.top, 20 + aboveRoom)
                    .padding(.bottom, 12)
                }
                .scrollPosition($position)
                .defaultScrollAnchor(edge.warmRestored?.isFollowing == false ? .top : .bottom, for: .initialOffset)
                .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, g in
                    edge.top = g.contentOffset.y + g.contentInsets.top
                    edge.distance = g.contentSize.height + g.contentInsets.bottom - g.visibleRect.maxY
                    edge.container = g.containerSize.height
                    edge.columnWidth = g.containerSize.width
                    let scrolledPastTop = edge.top > 4
                    if scrolledPastTop != edge.isScrolledPastTop {
                        edge.isScrolledPastTop = scrolledPastTop
                        if !edge.isDisappeared && store.cache.isActive(generation: edge.warmGeneration) {
                            onTopScrolledChange(scrolledPastTop)
                        }
                    }
                    if trace.frame1Distance == nil {
                        trace.frame1Settled = settled
                        trace.frame1Width = g.containerSize.width
                        trace.frame1Opacity = settled ? 1 : 0
                        trace.frame1Top = edge.top
                        trace.frame1Distance = edge.distance
                    }
                    trace.finalTop = edge.top
                    trace.finalDistance = edge.distance
                    trace.finalFollowing = isFollowing
                    saveWarm()
                }
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.4) { keys in
                    edge.visibleKeys = keys
                    saveWarm()
                }
                .onAppear {
                    edge.isDisappeared = false
                    edge.warmGeneration = store.cache.activate(warmKey)
                    conversation.scrollCommand = { targetY in
                        isFollowing = false
                        var instant = Transaction()
                        instant.disablesAnimations = true
                        withTransaction(instant) { position.scrollTo(y: targetY) }
                    }
                    if edge.warmRestored != nil, !edge.markedWarmShowing {
                        edge.markedWarmShowing = true
                        trace.frameMarks.append("chat showing:\(conversation.key)")
                        if store.cache.isActive(generation: edge.warmGeneration) {
                            onTopScrolledChange(edge.isScrolledPastTop)
                        }
                    }
                }
                .onDisappear {
                    saveWarm()
                    edge.isDisappeared = true
                    conversation.scrollCommand = nil
                }
                .task {
                    if edge.warmRestored != nil {
                        saveWarm()
                        return
                    }
                    for delay in [16, 60, 60] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        trace.sleptMs += delay
                        if edge.distance <= 16 { break }
                        position.scrollTo(edge: .bottom)
                    }
                    if !settled {
                        trace.frameMarks.append("chat showing:\(conversation.key)")
                        settled = true
                    }
                    saveWarm()
                }
                .opacity(settled ? 1 : 0)
            }
        }

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        let windowID = UUID(), workspaceID = UUID()
        let store = WarmStore()

        // Chat A ("long_history"): 26 rows ending with tm2043 + m2072.
        var rowsA: [Row] = (0..<24).map { Row(id: "m\(2000 + $0)", height: 220) }
        rowsA.append(Row(id: "tm2043", height: 420))
        rowsA.append(Row(id: "m2072", height: 140))
        let chatA = MockConversation(key: "long_history", rows: rowsA)

        // Chat B ("welcome"): tail-following chat.
        let rowsB: [Row] = (0..<12).map { Row(id: "b\($0)", height: 160) }
        let chatB = MockConversation(key: "welcome", rows: rowsB)

        // Chat M ("middle_long"): 60 rows parked deep in middle with aboveRoom & lastShownKey.
        let rowsM: [Row] = (0..<60).map { Row(id: "mid\($0)", height: 180) }
        let chatM = MockConversation(key: "middle_long", rows: rowsM)

        var activeConvID = chatA.id
        var titleBarDivider = false

        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        host.frame = window.contentView!.bounds
        window.contentView = host

        func settle(_ ticks: Int = 8) {
            for _ in 0..<ticks {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
        }

        func show(_ conv: MockConversation, label: String) -> VisitTrace {
            activeConvID = conv.id
            let trace = VisitTrace(label)
            let expectedID = conv.id
            host.rootView = AnyView(
                WarmTranscriptProbeView(
                    conversation: conv,
                    windowID: windowID,
                    workspaceID: workspaceID,
                    store: store,
                    columnWidth: host.bounds.width,
                    trace: trace,
                    onTopScrolledChange: { scrolled in
                        if activeConvID == expectedID { titleBarDivider = scrolled }
                    }
                )
                .id(ObjectIdentifier(conv))
            )
            settle()
            return trace
        }

        // 1. Cold open A (long_history), then actually scroll A up 317pt from bottom (isFollowing=false, tm2043 visible).
        let coldA = show(chatA, label: "A-cold")
        let bottomTopA = coldA.finalTop ?? 0
        let targetTop317 = max(0, bottomTopA - 317)
        chatA.scrollCommand?(targetTop317)
        settle(6)
        print("SCROLLED_A top=\(Int((coldA.finalTop ?? -1).rounded())) dist=\(Int((coldA.finalDistance ?? -1).rounded())) following=\(coldA.finalFollowing ?? true)")

        // 2. Switch A -> B (A's real onDisappear saves its 317pt-up state; cold open B at bottom).
        let coldB = show(chatB, label: "B-cold")
        print("COLD_B settled=\(coldB.frame1Settled ?? false) slept=\(coldB.sleptMs) dist=\(coldB.finalDistance ?? -1)")

        // 3. Switch B -> A (warm hit at exact 317pt up from bottom!).
        let warmA = show(chatA, label: "A-warm")
        print("WARM_A hit=\(warmA.warmHit) f1Settled=\(warmA.frame1Settled ?? false) f1Opacity=\(warmA.frame1Opacity ?? -1) f1Dist=\(Int((warmA.frame1Distance ?? -1).rounded())) finalDist=\(Int((warmA.finalDistance ?? -1).rounded())) slept=\(warmA.sleptMs) following=\(warmA.finalFollowing ?? true) divider=\(titleBarDivider)")

        // 4. Switch A -> B (warm hit at bottom!).
        let warmB = show(chatB, label: "B-warm")
        print("WARM_B hit=\(warmB.warmHit) f1Settled=\(warmB.frame1Settled ?? false) f1Opacity=\(warmB.frame1Opacity ?? -1) f1Dist=\(Int((warmB.frame1Distance ?? -1).rounded())) slept=\(warmB.sleptMs) following=\(warmB.finalFollowing ?? false)")

        // 5. Fast-switch stale callback check: capture A's old generation, switch A -> B -> A, fire stale write & titlebar callback.
        let genBeforeFast = store.cache.activeGeneration
        _ = show(chatA, label: "A-fast-1")
        let genA1 = store.cache.activeGeneration
        _ = show(chatB, label: "B-fast-2")
        let genB2 = store.cache.activeGeneration
        let warmAFast = show(chatA, label: "A-fast-3")
        let genA3 = store.cache.activeGeneration
        let staleActiveRejected = !store.cache.isActive(generation: genA1) && !store.cache.isActive(generation: genB2) && store.cache.isActive(generation: genA3) && genA3 > genBeforeFast
        let keyA = TranscriptWarmKey(windowID: windowID, workspaceID: workspaceID, conversationKey: chatA.key)
        let staleSaveRejected = !store.cache.save(
            TranscriptWarmSnapshot(
                conversationID: chatA.id, sessionID: chatA.key, stableKey: chatA.key,
                isFollowing: true, firstShownKey: rowsA.first?.id, lastShownKey: nil,
                topOffset: 0, anchorKey: nil, visibleKeys: [], aboveRoom: 0,
                droppedAbove: [], droppedAboveWidth: nil, columnWidth: 760, containerHeight: 600,
                isScrolledPastTop: false, pageDue: true, openCalls: [], rowCount: rowsA.count,
                firstRowID: rowsA.first?.id, lastRowID: rowsA.last?.id,
                windowFirstIndex: 0, windowEndIndex: rowsA.count,
                windowKeysDigest: TranscriptWarmSnapshot.digest(of: rowsA.map(\.id)),
                completedTurns: chatA.completedTurns, disclosureRevision: 0
            ),
            for: keyA,
            generation: genA1
        )
        print("STALE_GUARD activeRejected=\(staleActiveRejected) saveRejected=\(staleSaveRejected) fastDist=\(Int((warmAFast.frame1Distance ?? -1).rounded()))")

        // 6. Seed middle-parked chat M (rows 20..34 with aboveRoom=3200), switch to M, verify Frame 1 builds ONLY middle window (no bottom rows!).
        let keyM = TranscriptWarmKey(windowID: windowID, workspaceID: workspaceID, conversationKey: chatM.key)
        let genM = store.cache.activate(keyM)
        let idsM = rowsM.map(\.id)
        let middleSnap = TranscriptWarmSnapshot(
            conversationID: chatM.id,
            sessionID: chatM.key,
            stableKey: chatM.key,
            isFollowing: false,
            firstShownKey: "mid20",
            lastShownKey: "mid34",
            topOffset: 4120,
            anchorKey: "mid24",
            visibleKeys: ["mid24", "mid25"],
            aboveRoom: 3200,
            droppedAbove: [.init(key: "mid10", height: 1600), .init(key: "mid15", height: 1600)],
            droppedAboveWidth: 760,
            columnWidth: 760,
            containerHeight: 600,
            isScrolledPastTop: true,
            pageDue: true,
            openCalls: [],
            rowCount: idsM.count,
            firstRowID: idsM.first,
            lastRowID: idsM.last,
            windowFirstIndex: 20,
            windowEndIndex: 35,
            windowKeysDigest: TranscriptWarmSnapshot.digest(of: idsM[20..<35]),
            completedTurns: chatM.completedTurns,
            disclosureRevision: chatM.disclosureRevision
        )
        precondition(store.cache.save(middleSnap, for: keyM, generation: genM))
        let warmM = show(chatM, label: "M-warm")
        let builtOnlyMiddle = warmM.frame1BuiltKeys.first == "mid20" && warmM.frame1BuiltKeys.last == "mid34" && !warmM.frame1BuiltKeys.contains("mid59")
        print("WARM_M hit=\(warmM.warmHit) f1Settled=\(warmM.frame1Settled ?? false) f1Top=\(Int((warmM.frame1Top ?? -1).rounded())) builtOnlyMiddle=\(builtOnlyMiddle) slept=\(warmM.sleptMs)")

        // 7. Unmount M before resizing so the return cannot reuse its SwiftUI state.
        _ = show(chatA, label: "A-before-resize")
        precondition(store.cache.activeKey == keyA)
        window.setContentSize(NSSize(width: 540, height: host.bounds.height))
        settle()
        let resizedM = show(chatM, label: "M-resized")
        guard let oldWidth = warmM.frame1Width, let newWidth = resizedM.frame1Width,
              let resizedSettled = resizedM.frame1Settled else {
            print("Missing first scroll geometry for M before or after resize")
            exit(1)
        }
        print("RESIZED_M hit=\(resizedM.warmHit) f1Settled=\(resizedSettled)")
        print("M_WIDTH before=\(oldWidth) after=\(newWidth) widthChanged=\(resizedM.decision == .miss(.widthChanged))")

        // 8. Cap-5 eviction in real UI: open 4 more chats (C3..C6) -> LRU chat B evicted, falls back to cold.
        let extras = (3...6).map { i in MockConversation(key: "extra-\(i)", rows: (0..<8).map { Row(id: "e\(i)-\($0)", height: 150) }) }
        for extra in extras { _ = show(extra, label: extra.key) }
        let evictedB = show(chatB, label: "B-evicted")
        guard let evictedSettled = evictedB.frame1Settled else {
            print("Missing first scroll geometry for B after eviction")
            exit(1)
        }
        print("EVICTED_B hit=\(evictedB.warmHit) f1Settled=\(evictedSettled) slots=\(store.cache.occupiedSlots) notCached=\(evictedB.decision == .miss(.notCached))")

        // 9. Neither a cold open nor a later switch can supply a warm visit's mark.
        for visit in [warmA, warmB, warmM] {
            print("MARK \(visit.label) count=\(visit.frameMarks.count) \(visit.frameMarks.joined(separator: ","))")
        }
        """#

        let out = try Self.runCompiledProbe(program)
        #expect(out.contains("SCROLLED_A ") && out.contains("dist=317 following=false"))
        #expect(out.contains("WARM_A hit=true f1Settled=true f1Opacity=1.0 f1Dist=317 finalDist=317 slept=0 following=false divider=true"))
        #expect(out.contains("WARM_B hit=true f1Settled=true f1Opacity=1.0 f1Dist=0 slept=0 following=true"))
        #expect(out.contains("STALE_GUARD activeRejected=true saveRejected=true fastDist=317"))
        #expect(out.contains("WARM_M hit=true f1Settled=true f1Top=4120 builtOnlyMiddle=true slept=0"))
        #expect(out.contains("RESIZED_M hit=false f1Settled=false"))
        #expect(out.contains("EVICTED_B hit=false f1Settled=false slots=5"))
        #expect(out.contains("chat showing:long_history"))
        #expect(out.contains("chat showing:welcome"))
        #expect(out.contains("chat showing:middle_long"))
        #expect(out.contains("M_WIDTH before=760.0 after=540.0 widthChanged=true"))
        #expect(out.contains("EVICTED_B hit=false f1Settled=false slots=5 notCached=true"))
        #expect(out.contains("MARK A-warm count=1 chat showing:long_history"))
        #expect(out.contains("MARK B-warm count=1 chat showing:welcome"))
        #expect(out.contains("MARK M-warm count=1 chat showing:middle_long"))
    }

    @Test("Offscreen Mac TranscriptCollection probe: warm restore lands at exact offset on first applyChanges pass")
    func macOffscreenTranscriptCollectionWarmRestore() throws {
        let collectionSource = try Self.readRepoFile("App/Views/Chat/TranscriptCollection.swift")
        let transcriptWindowDecl = try Self.extractDeclaration(
            in: try Self.readRepoFile("Packages/HermesKit/Sources/HermesKit/Transcript/Transcript.swift"),
            signature: "public enum TranscriptWindow"
        )
        let warmCacheSource = try Self.readRepoFile("Packages/HermesKit/Sources/HermesKit/Transcript/TranscriptWarmCache.swift")
            .replacingOccurrences(of: "import Foundation\n", with: "")

        let program = #"""
        \#(collectionSource)
        \#(transcriptWindowDecl)
        \#(warmCacheSource)

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)

        // Build rows ending with tm2043 + m2072.
        var rows: [(id: String, height: CGFloat)] = (0..<12).map { ("m\(2030 + $0)", 220) }
        rows.append(("tm2043", 420))
        rows.append(("m2072", 140))

        func makeEntries() -> [TranscriptCollection.Entry] {
            rows.map { row in
                TranscriptCollection.Entry(
                    id: .message(row.id),
                    content: AnyView(Text(row.id).frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .topLeading))
                )
            }
        }

        // First mount: scroll to 317pt above bottom and capture exact offset.
        let scroll1 = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll1
        scroll1.install()
        var layoutHeight: CGFloat = 0
        var lastTop1: CGFloat = 0
        let data1 = TranscriptCollection(
            entries: makeEntries(),
            column: 720, spacing: 30, topPadding: 20, bottomPadding: 42, runway: 0,
            following: { true }, attach: { _ in }, phase: { _ in },
            changed: { layout, top, _ in layoutHeight = layout.height; lastTop1 = top }
        )
        scroll1.update(data1, environment: EnvironmentValues())
        for _ in 0..<6 {
            scroll1.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        let targetTop = max(0, layoutHeight - 600 - 317)
        scroll1.stop()

        // Second mount (warm return): attach queues pending .point(targetTop) before first applyChanges().
        let scroll2 = TranscriptCollectionScroll(frame: window.contentView!.bounds)
        window.contentView = scroll2
        scroll2.install()
        var observedTops: [CGFloat] = []
        var observedDistances: [CGFloat] = []
        let data2 = TranscriptCollection(
            entries: makeEntries(),
            column: 720, spacing: 30, topPadding: 20, bottomPadding: 42, runway: 0,
            following: { false }, attach: { _ in }, phase: { _ in },
            changed: { layout, top, size in
                observedTops.append(top)
                observedDistances.append(layout.height - top - size.height)
            }
        )
        // Mirror EdgeTracker.collection didSet queueing pendingWarmCollectionDestination on attach.
        scroll2.move(to: .point(targetTop))
        scroll2.update(data2, environment: EnvironmentValues())
        for _ in 0..<6 {
            scroll2.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        let firstTop = observedTops.first ?? -1
        let firstDist = observedDistances.first ?? -1
        let exactFirstPass = abs(firstTop - targetTop) < 0.5 && abs(firstDist - 317) < 0.5
        let noBottomFlash = observedDistances.allSatisfy { abs($0 - 317) < 0.5 }
        print("COLLECTION_WARM exactFirstPass=\(exactFirstPass) noBottomFlash=\(noBottomFlash) firstDist=\(Int(firstDist.rounded())) samples=\(observedTops.count)")
        scroll2.stop()
        """#

        let out = try Self.runCompiledProbe(program, defines: ["DEBUG"], environment: [:])
        #expect(out.contains("COLLECTION_WARM exactFirstPass=true noBottomFlash=true firstDist=317"))
    }

    @Test("App integration hooks preserve iOS cold path and emit FrameMonitor chat showing on Mac warm hits")
    func appIntegrationHooksCheck() throws {
        let transcript = try Self.readRepoFile("App/Views/Chat/TranscriptView.swift")
        let chatScreen = try Self.readRepoFile("App/Views/Chat/ChatScreen.swift")
        let router = try Self.readRepoFile("App/Model/WindowRouter.swift")
        let unread = try Self.readRepoFile("App/Model/UnreadStore.swift")
        let workspace = try Self.readRepoFile("App/Model/BotWorkspace.swift")

        #expect(chatScreen.contains("warmStore: router?.transcriptWarmStore"))
        #expect(chatScreen.contains("guard workspace.currentConversation.id == activeConversationID else { return }"))
        #expect(transcript.contains("transcript warm hit, showing"))
        #expect(transcript.contains(#"FrameMonitor.shared.mark("chat showing")"#))
        #expect(transcript.contains("defaultScrollAnchor(initialScrollAnchor, for: .initialOffset)"))
        #expect(transcript.contains("pendingWarmCollectionDestination"))
        #expect(router.contains("let transcriptWarmStore = TranscriptWarmStore()"))
        #expect(unread.contains("func canWarmOpenWithoutUnread("))
        #expect(workspace.contains("invalidateWarmTranscript(workspaceID: id"))
    }
    #endif
}
