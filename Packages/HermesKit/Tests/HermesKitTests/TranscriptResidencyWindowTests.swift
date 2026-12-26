#if os(macOS)
import Foundation
import Testing

/// Exercise the app's real per-window store and shared budget without starting a GUI or a gateway.
@Suite("Mac resident transcript windows")
struct TranscriptResidencyWindowTests {
    @Test func windowLifetimes() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appending(path: path), encoding: .utf8)
        }
        let base = "Packages/HermesKit/Sources/HermesKit/Transcript/"
        let router = try read("App/Model/WindowRouter.swift")
        let store = try #require(router.range(of: "final class TranscriptWarmStore {"))
        let start = try #require(router[..<store.lowerBound].range(of: "#if os(macOS)", options: .backwards))
        let transcript = try read(base + "Transcript.swift")
        let window = try #require(transcript.range(of: "public enum TranscriptWindow {"))
        // Only exercise state transitions. The standalone program has no SwiftUI observers.
        let logic = String(router[start.lowerBound...])
            .replacingOccurrences(of: "@Observable", with: "")
            .replacingOccurrences(of: "@ObservationIgnored ", with: "")
        let source = [
            Self.models, String(transcript[window.lowerBound...]), try read(base + "TranscriptWarmCache.swift"),
            try read(base + "TranscriptPageBudget.swift"), logic, Self.scenarios
        ].joined(separator: "\n")
        let folder = FileManager.default.temporaryDirectory.appending(path: "resident-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "main.swift"), binary = folder.appending(path: "probe")
        try source.write(to: file, atomically: true, encoding: .utf8)

        func run(_ path: String, _ arguments: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "\(output)")
            return output
        }
        _ = try run("/usr/bin/xcrun", ["swiftc", "-j", "1", "-swift-version", "6", "-strict-concurrency=complete",
                                      "-default-isolation", "MainActor",
                                      file.path, "-o", binary.path])
        let result = try run(binary.path, [])
        #expect(result.contains("finished"))
        for failure in result.split(separator: "\n") where failure.hasPrefix("FAIL ") {
            Issue.record("\(failure)")
        }
    }

    private static let models = #"""
    import Darwin
    import Dispatch
    import Foundation
    import Observation

    enum HermesError {
        case accessRefused, unauthorized, missingAPIKey, server(status: Int, code: String?, message: String?)
        case offline
    }
    final class BotWorkspace {
        enum Connection { case online, failed(HermesError) }
        let id = UUID()
        private var transcriptRefusal: TranscriptRefusal?
        var connection: Connection = .online {
            didSet {
                switch connection {
                case .failed(.offline): break
                case .failed: transcriptRefusal = TranscriptRefusal(workspace: id, connected: false)
                case .online: transcriptRefusal = nil
                }
            }
        }
        var chats: [String: ConversationModel] = [:]
        func loadedConversation(forKey key: String) -> ConversationModel? { chats[key] }
    }
    final class ConversationModel {
        enum LoadState { case loaded, loading }
        let id = UUID()
        weak var workspace: BotWorkspace?
        var stableKey: String?
        var inboxKey: String? { stableKey }
        var sessionID: String?
        var completedTurns = 1
        var lastLineVersion = 1
        var loadState = LoadState.loaded
        var isEmpty = false, isBotChat = false, isWorking = false
        var isStopping = false, isFinishing = false, isBotTurnOpen = false
        var pendingUser: String?, searchFocus: String?, findText: String?
        init(_ name: String, in workspace: BotWorkspace) {
            self.workspace = workspace
            stableKey = name
            sessionID = name
            workspace.chats[name] = self
        }
    }
    """#

    private static let scenarios = #"""
    // Shadow the OS sample so the probe never needs to allocate the memory it accounts for.
    private extension TranscriptResidency {
        static var sample: UInt64 = 0
        static func proc_pid_rusage(_ pid: pid_t, _ flavor: Int32, _ buffer: UnsafeMutablePointer<rusage_info_t?>) -> Int32 {
            buffer.withMemoryRebound(to: rusage_info_v0.self, capacity: 1) { $0.pointee.ri_phys_footprint = sample }
            return 0
        }
    }
    let pool = TranscriptResidency.shared.budget
    let left = UUID(), right = UUID()
    func scenario(_ run: (BotWorkspace, ConversationModel, ConversationModel, ConversationModel) -> Void) {
        TranscriptResidency.sample = 0
        let space = BotWorkspace()
        withExtendedLifetime(space) {
            run(space, ConversationModel("a", in: space), ConversationModel("b", in: space),
                ConversationModel("c", in: space))
        }
        check(pool.charged == 0 && pool.canPark(bytes: 0), "scenario released all reservations and pressure")
    }
    let floorBytes = 150 * 1024 * 1024
    func check(_ value: Bool, _ label: String) {
        if !value { print("FAIL", label, "charged", pool.charged) }
    }
    func key(_ model: ConversationModel, _ window: UUID = left) -> TranscriptWarmKey {
        TranscriptWarmKey(windowID: window, workspaceID: model.workspace!.id, conversationKey: model.inboxKey!)
    }
    func select(_ deck: TranscriptPageDeck, _ model: ConversationModel, _ window: UUID = left) {
        deck.select(model, workspace: model.workspace!.id, window: window)
    }
    func shown(_ deck: TranscriptPageDeck, _ incoming: ConversationModel) -> [UUID] {
        deck.visible(incoming, workspace: incoming.workspace!.id).map(\.id)
    }
    @discardableResult
    func prepare(_ store: TranscriptWarmStore, _ model: ConversationModel, _ window: UUID = left) -> UInt64 {
        let k = key(model, window)
        let generation = store.activate(k)
        check(store.save(snapshot(model), for: k, generation: generation), "settled snapshot accepted")
        return generation
    }
    func parkA(_ store: TranscriptWarmStore, _ a: ConversationModel, _ b: ConversationModel, _ window: UUID = left) {
        select(store.pages, a, window)
        prepare(store, a, window)
        select(store.pages, b, window)
    }
    func snapshot(_ model: ConversationModel) -> TranscriptWarmSnapshot {
        TranscriptWarmSnapshot(
            conversationID: model.id, sessionID: model.sessionID, stableKey: model.stableKey,
            isFollowing: true, firstShownKey: "row", lastShownKey: nil, topOffset: 0, anchorKey: nil,
            visibleKeys: ["row"], aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil,
            columnWidth: 600, containerHeight: 400, isScrolledPastTop: false, pageDue: true, openCalls: [],
            rowCount: 1, firstRowID: "row", lastRowID: "row", windowFirstIndex: 0, windowEndIndex: 1,
            windowKeysDigest: 0, completedTurns: 1, disclosureRevision: 0
        )
    }

    scenario { space, a, b, _ in
        let first = TranscriptWarmStore(), second = TranscriptWarmStore()
        parkA(first, a, b)
        parkA(second, a, b, right)
        check(pool.charged == 2 * floorBytes, "same chat in two windows")
        first.invalidate(key: key(a, right))
        check(pool.charged == 2 * floorBytes, "foreign window invalidation")
        first.tearDown()
        first.tearDown()
        check(pool.charged == floorBytes && shown(second.pages, b) == [a.id, b.id], "close one window")
        second.invalidate(workspaceID: space.id, conversationKey: "a")
        check(pool.charged == 0 && shown(second.pages, b) == [b.id], "delete")
        second.tearDown()
    }

    scenario { space, a, b, _ in
        let store = TranscriptWarmStore()
        select(store.pages, a)
        let old = store.activate(key(a))
        store.invalidate(workspaceID: space.id)
        check(!store.isActive(generation: old), "revoked generation is active")
        check(!store.save(snapshot(a), for: key(a), generation: old), "save after revocation")
        let fresh = store.activate(key(a))
        check(fresh != old && !store.isCurrent(generation: old, for: key(a)), "same key reactivation")
        check(store.save(snapshot(a), for: key(a), generation: fresh), "current save")
        store.tearDown()
        check(!store.isActive(generation: fresh), "closed generation is active")
        check(!store.isCurrent(generation: fresh, for: key(a)), "closed generation is current")
        check(!store.save(snapshot(a), for: key(a), generation: fresh), "save after teardown")
        check(store.activate(key(b)) == 0, "late activation after teardown")
        select(store.pages, a)
        check(!store.save(snapshot(a), for: key(a), generation: fresh), "late preparation after teardown")
        select(store.pages, b)
        check(pool.charged == 0, "late selection after teardown")
        store.tearDown()
    }

    scenario { space, a, b, _ in
        let store = TranscriptWarmStore()
        defer { store.tearDown() }
        let deck = store.pages
        parkA(store, a, b)
        let replacement = ConversationModel("a", in: space)
        check(!shown(deck, replacement).contains(a.id), "parked duplicate before select")
        check(!shown(deck, b).contains(a.id), "workspace replaced an unselected chat")
        select(deck, replacement)
        check(pool.charged == 0, "old charge after replacement")
        prepare(store, replacement)
        space.chats["a"] = a
        check(shown(deck, a) == [a.id], "current duplicate before select")
        select(deck, a)
        select(deck, b)
        check(pool.charged == 0, "replacement inherits readiness")
        deck.clear()
    }

    scenario { space, a, b, _ in
        let store = TranscriptWarmStore()
        defer { store.tearDown() }
        let deck = store.pages
        select(deck, a)
        let old = prepare(store, a)
        deck.remove(workspace: space.id, name: "a")
        check(store.save(snapshot(a), for: key(a), generation: old), "last save after unmount")
        select(deck, b)
        check(pool.charged == 0, "late preparation after removal")
        deck.clear()
    }

    scenario { _, a, b, c in
        let store = TranscriptWarmStore()
        defer { store.tearDown() }
        let deck = store.pages
        parkA(store, a, b)
        prepare(store, b)
        pool.setUnderPressure(true)
        check(pool.charged == 0 && shown(deck, b) == [b.id], "pressure flush")
        check(shown(deck, c) == [c.id], "pressure during switch")
        select(deck, c)
        check(pool.charged == 0 && shown(deck, c) == [c.id], "pressure blocks admission")
        pool.setUnderPressure(false)
        prepare(store, c)
        select(deck, a)
        check(pool.charged == floorBytes && shown(deck, a) == [c.id, a.id], "normal resumes admission")
        deck.clear()
    }

    scenario { _, a, b, c in
        let store = TranscriptWarmStore()
        defer { store.tearDown() }
        let deck = store.pages
        pool.park(key(c, right), bytes: 0) {
            // An earlier victim reopens the same model before its own stale callback runs.
            pool.setUnderPressure(false)
            select(deck, a)
            prepare(store, a)
            select(deck, c)
        }
        parkA(store, a, b)
        pool.setUnderPressure(true)
        check(shown(deck, c) == [a.id, c.id] && pool.charged == floorBytes, "late eviction of reparked page")
        deck.clear()
        check(pool.charged == 0, "orphaned reservation after stale callback")
        pool.setUnderPressure(true)
        pool.setUnderPressure(false)
    }

    scenario { _, a, b, _ in
        var owner: TranscriptWarmStore? = TranscriptWarmStore()
        parkA(owner!, a, b)
        owner = nil
        check(pool.charged == 0, "owner released without explicit teardown")
        pool.setUnderPressure(true)
        pool.setUnderPressure(false)
    }

    for denial in [HermesError.accessRefused, .unauthorized, .missingAPIKey,
                   .server(status: 401, code: "needs_sign_in", message: nil),
                   .server(status: 403, code: nil, message: nil)] {
        scenario { space, a, b, c in
            let store = TranscriptWarmStore()
            defer { store.tearDown() }
            let deck = store.pages
            parkA(store, a, b)
            space.connection = .failed(.offline)
            check(shown(deck, b) == [a.id, b.id], "offline still available")
            space.connection = .failed(denial)
            check(shown(deck, b) == [b.id], "revoked page exposed")
            deck.discardInvalid()
            check(pool.charged == 0, "revoked charge")
            let blocked = store.activate(key(b))
            check(!store.save(snapshot(b), for: key(b), generation: blocked), "write while revoked")
            // Seed a valid snapshot, then deny access between the save and parking.
            space.connection = .online
            prepare(store, b)
            space.connection = .failed(denial)
            select(deck, c)
            check(pool.charged == 0, "readmission while revoked")
            deck.clear()
            space.connection = .online
        }
    }

    scenario { space, a, b, _ in
        let store = TranscriptWarmStore()
        defer { store.tearDown() }
        let deck = store.pages
        let remote = BotWorkspace()
        let other = ConversationModel("a", in: remote)
        parkA(store, a, b)
        check(deck.visible(other, workspace: remote.id).map(\.id) == [other.id], "workspace isolation")
        deck.select(other, workspace: remote.id, window: left)
        check(pool.charged == 0, "workspace switch")
        prepare(store, other)
        deck.clear(workspace: space.id)
        let next = ConversationModel("b", in: remote)
        deck.select(next, workspace: remote.id, window: left)
        check(pool.charged == floorBytes, "old workspace disappearance")
        withExtendedLifetime(remote) {}
        deck.clear()
    }

    for change in 0..<7 {
        scenario { _, a, b, c in
            let store = TranscriptWarmStore()
            defer { store.tearDown() }
            let deck = store.pages
            parkA(store, a, b)
            switch change {
            case 0: a.isWorking = true
            case 1: a.pendingUser = "send"
            case 2: a.searchFocus = "target"
            case 3: a.findText = "find"
            case 4: a.lastLineVersion += 1
            case 5: a.completedTurns += 1
            default: a.sessionID = "rotated"
            }
            check(shown(deck, b) == [b.id], "stale page visible")
            deck.discardInvalid()
            check(pool.charged == 0, "stale page held")
            select(deck, a)
            prepare(store, a)
            select(deck, c)
            if change < 4 { check(pool.charged == 0, "work or navigation admitted") }
            if change == 0 { check(a.isWorking, "eviction interrupted work") }
            deck.clear()
        }
    }
    scenario { _, a, b, c in
        let store = TranscriptWarmStore()
        let old = store.activate(key(a))
        select(store.pages, a)
        select(store.pages, b)
        store.activate(key(b))
        select(store.pages, a)
        // The old mount may still save L2 as it disappears. It cannot prepare the new mount.
        check(store.save(snapshot(a), for: key(a), generation: old), "last outgoing snapshot")
        select(store.pages, c)
        check(pool.charged == 0, "outgoing snapshot prepared an unsettled remount")
        store.tearDown()
    }

    scenario { _, a, b, _ in
        let store = TranscriptWarmStore()
        select(store.pages, a)
        let generation = store.activate(key(a))
        a.isWorking = true
        check(store.save(snapshot(a), for: key(a), generation: generation), "settled layout before switching")
        select(store.pages, b)
        check(shown(store.pages, b) == [b.id] && pool.charged == 0, "live page fallback")
        @MainActor func restore(pending: Bool) -> TranscriptWarmDecision {
            store.lookup(TranscriptWarmProbe(
                key: key(a), conversationID: a.id, sessionID: a.sessionID, stableKey: a.stableKey,
                isLoaded: true, rowKeys: ["row", "live"], completedTurns: a.completedTurns,
                disclosureRevision: 0, currentColumnWidth: 600, hasPendingUnread: false,
                hasSearchFocus: false, hasPendingSend: pending
            ))
        }
        check(restore(pending: false).restore?.scrollTarget == .bottom, "following a live tail via L2")
        check(restore(pending: true) == .miss(.pendingSend), "pending sends keep their own path")
        a.isWorking = false
        store.tearDown()
    }

    // The last streamed word can precede reconciliation of a remote turn by a network fetch.
    for flag in [\ConversationModel.isFinishing, \.isBotTurnOpen, \.isStopping] {
        scenario { _, a, b, _ in
            let store = TranscriptWarmStore()
            defer { store.tearDown() }
            let deck = store.pages
            a[keyPath: flag] = true
            parkA(store, a, b)
            check(pool.charged == 0 && shown(deck, b) == [b.id], "turn still held after streaming")
            check(a[keyPath: flag], "page lifetime changed the turn")
            a[keyPath: flag] = false
            deck.clear()
        }
    }

    scenario { space, _, _, _ in
        let first = TranscriptWarmStore(), second = TranscriptWarmStore()
        let chats = (0..<8).map { ConversationModel("chat-\($0)", in: space) }
        for index in chats.indices {
            let model = chats[index]
            for (store, window) in [(first, left), (second, right)] {
                select(store.pages, model, window)
                prepare(store, model, window)
            }
        }
        let expected = chats.suffix(6).map(\.id)
        check(shown(first.pages, chats[7]) == expected && shown(second.pages, chats[7]) == expected,
              "global LRU across windows")
        check(pool.charged == 10 * floorBytes, "global limit and uncharged current pages")
        for _ in 0..<20 {
            select(first.pages, chats[2])
            select(first.pages, chats[7])
            check(pool.charged == 10 * floorBytes, "repeated promotion and demotion")
        }
        first.tearDown()
        check(pool.charged == 5 * floorBytes, "partial close")
        second.tearDown()
        check(pool.charged == 0, "last close")
    }
    scenario { _, a, b, c in
        let store = TranscriptWarmStore()
        defer { store.tearDown() }
        let deck = store.pages
        let mib = 1024 * 1024
        select(deck, a)
        prepare(store, a)
        TranscriptResidency.sample = UInt64(800 * mib)
        select(deck, b)
        check(pool.charged == 800 * mib, "larger than the minimum")
        select(deck, a)
        check(pool.charged == 0, "promoted page is free")
        TranscriptResidency.sample += UInt64(30 * mib)
        select(deck, b)
        check(pool.charged == 800 * mib, "retained high water mark")
        select(deck, a)
        TranscriptResidency.sample += UInt64(900 * mib)
        select(deck, b)
        check(pool.charged == 900 * mib, "increased high water mark")
        prepare(store, b)
        TranscriptResidency.sample += UInt64(1600 * mib)
        select(deck, c)
        check(pool.charged == 900 * mib && shown(deck, c) == [a.id, c.id], "oversized bypass")
        deck.clear()
        check(pool.charged == 0, "release measured charge")
    }

    // A loading or empty intermediate chat need not mount a transcript or activate a warm key.
    for path in ["rebind", "skip", "clear", "activated"] {
        scenario { _, a, b, c in
            let store = TranscriptWarmStore()
            let deck = store.pages
            let target = path == "rebind" ? right : left
            select(deck, a)
            let g = store.activate(key(a))
            if path == "clear" { deck.clear() }
            if path == "skip" || path == "activated" { select(deck, b) }
            if path == "activated" { store.activate(key(b)) }
            select(deck, a, target)
            check(store.save(snapshot(a), for: key(a), generation: g), "outgoing L2 \(path)")
            check(shown(deck, c) == [c.id], "late preparation visible \(path)")
            select(deck, c, target)
            check(pool.charged == 0, "late preparation charged \(path)")
            store.tearDown()
        }
    }
    scenario { space, a, _, c in
        let store = TranscriptWarmStore()
        select(store.pages, a)
        let g = store.activate(key(a))
        select(store.pages, ConversationModel("a", in: space))
        space.chats["a"] = a
        select(store.pages, a)
        check(store.save(snapshot(a), for: key(a), generation: g), "same-key outgoing L2")
        check(shown(store.pages, c) == [c.id], "same-key remount visible")
        select(store.pages, c)
        check(pool.charged == 0, "same-key remount charged")
        store.tearDown()
    }
    scenario { space, a, b, _ in
        let store = TranscriptWarmStore()
        select(store.pages, a)
        space.chats["a"] = nil
        let g = store.activate(key(a))
        space.chats["a"] = a
        check(store.save(snapshot(a), for: key(a), generation: g), "owner loaded after activation")
        select(store.pages, b)
        check(pool.charged == floorBytes, "owner loaded by admission")
        store.tearDown()
    }

    scenario { space, a, b, _ in
        let store = TranscriptWarmStore()
        select(store.pages, a)
        let prior = store.activate(key(a))
        let replacement = ConversationModel("a", in: space)
        let g = store.activate(key(replacement))
        select(store.pages, replacement)
        check(!store.save(snapshot(a), for: key(a), generation: prior), "old generation after reactivation")
        check(store.save(snapshot(replacement), for: key(replacement), generation: g), "new same-key owner settles")
        select(store.pages, b)
        check(pool.charged == floorBytes && shown(store.pages, b) == [replacement.id, b.id], "activated before replacement")
        store.tearDown()
    }
    for activateFirst in [false, true] {
        scenario { _, a, b, c in
            let store = TranscriptWarmStore()
            let deck = store.pages
            parkA(store, a, b)
            prepare(store, b)
            if !activateFirst { select(deck, b, right) }
            let g = store.activate(key(b, right))
            if activateFirst {
                check(shown(deck, c) == [c.id], "foreign window visible before select")
                select(deck, b, right)
            }
            check(shown(deck, c) == [c.id] && pool.charged == 0, "new window starts cold")
            check(store.save(snapshot(b), for: key(b, right), generation: g), "new window settles")
            check(shown(deck, c) == [b.id, c.id], "new window visible")
            select(deck, c, right)
            check(pool.charged == floorBytes, "new window charged")
            store.tearDown()
        }
    }

    scenario { space, _, b, _ in
        let old = TranscriptWarmStore(), new = TranscriptWarmStore()
        weak var previous: ConversationModel?
        do {
            let original = ConversationModel("shared", in: space)
            previous = original
            parkA(old, original, b)
        }
        let replacement = ConversationModel("shared", in: space)
        check(previous != nil, "original held by old deck alone")
        parkA(new, replacement, b)
        check(previous == nil, "replaced page released before old window closes")
        old.tearDown()
        check(pool.charged == floorBytes, "replacement still charged")
        new.tearDown()
    }

    for action in ["promote", "close", "release", "pressure"] {
        scenario { _, a, b, _ in
            var old: TranscriptWarmStore? = TranscriptWarmStore()
            let new = TranscriptWarmStore()
            parkA(old!, a, b)
            select(new.pages, a)
            let g = new.activate(key(a))
            check(new.save(snapshot(a), for: key(a), generation: g), "new generation \(action)")
            TranscriptResidency.sample = UInt64(3 * floorBytes)
            select(new.pages, b)
            check(pool.charged == 3 * floorBytes, "replace charge \(action)")
            check(shown(old!.pages, b) == [b.id], "old owner exposed \(action)")
            switch action {
            case "promote": select(old!.pages, a)
            case "close": old!.tearDown()
            case "release": old = nil
            default: pool.setUnderPressure(true)
            }
            if action == "pressure" {
                check(pool.charged == 0 && shown(old!.pages, b) == [b.id] && shown(new.pages, b) == [b.id], "both flushed")
                pool.setUnderPressure(false)
            } else {
                check(shown(new.pages, b) == [a.id, b.id] && pool.charged == 3 * floorBytes, "new owner lost charge \(action)")
            }
            old?.tearDown()
            new.tearDown()
            check(pool.charged == 0, "overlap cleanup \(action)")
        }
    }
    scenario { _, a, b, c in
        let stale = TranscriptWarmStore(), fresh = TranscriptWarmStore()
        pool.park(key(c, right), bytes: 0) {
            pool.setUnderPressure(false)
            parkA(fresh, a, b)
            check(shown(stale.pages, b) == [b.id], "visible before pending eviction")
            select(stale.pages, a)
            check(pool.charged == floorBytes, "stale promotion reentered")
            select(stale.pages, b)
            check(shown(stale.pages, b) == [b.id], "stale promotion inherited readiness")
        }
        parkA(stale, a, b)
        pool.setUnderPressure(true)
        stale.tearDown()
        check(pool.charged == floorBytes && shown(fresh.pages, b) == [a.id, b.id], "reentrant charge survived")
        fresh.tearDown()
        check(pool.charged == 0, "reentrant cleanup")
    }

    scenario { space, a, b, c in
        let first = TranscriptWarmStore(), second = TranscriptWarmStore()
        @MainActor func lookup(
            _ store: TranscriptWarmStore, _ model: ConversationModel, _ window: UUID
        ) -> TranscriptWarmDecision {
            store.lookup(TranscriptWarmProbe(
                key: key(model, window), conversationID: model.id, sessionID: model.sessionID,
                stableKey: model.stableKey, isLoaded: true, rowKeys: ["row"], completedTurns: model.completedTurns,
                disclosureRevision: 0, currentColumnWidth: 600, hasPendingUnread: false,
                hasSearchFocus: false, hasPendingSend: false
            ))
        }
        let other = BotWorkspace()
        let foreign = ConversationModel("a", in: other)
        let windows = [(first, left), (second, right)]
        var saved: [(TranscriptWarmStore, UUID, ConversationModel, UInt64)] = []
        for (store, window) in windows {
            for model in [foreign, a, b, c] {
                select(store.pages, model, window)
                let g = store.activate(key(model, window))
                check(lookup(store, model, window) == .miss(.notCached), "fresh slot")
                check(store.save(snapshot(model), for: key(model, window), generation: g), "seed L2")
                saved.append((store, window, model, g))
            }
        }
        space.connection = .failed(.offline)
        for (store, window, model, _) in saved {
            check(lookup(store, model, window).restore != nil, "offline keeps all snapshots")
        }
        check(pool.charged == 4 * floorBytes, "offline keeps both windows")
        for (store, _) in windows {
            check(shown(store.pages, c) == [a.id, b.id, c.id], "offline keeps all pages")
        }
        space.connection = .failed(.accessRefused)
        for (store, _) in windows { store.invalidate(workspaceID: space.id) }
        space.connection = .online
        check(pool.charged == 0, "denial evicted all windows")
        for (store, window, model, g) in saved {
            if model === foreign {
                check(lookup(store, model, window).restore != nil, "unrelated workspace retained")
                continue
            }
            check(!store.isCurrent(generation: g, for: key(model, window)), "invalidated mount")
            check(!store.save(snapshot(model), for: key(model, window), generation: g), "late save rejected")
            check(lookup(store, model, window) == .miss(.notCached), "denied snapshot absent")
            check(shown(store.pages, model) == [model.id], "denied pages absent after reconnect")
        }
        for (store, window) in windows {
            select(store.pages, c, window)
            let fresh = store.activate(key(c, window))
            let old = saved.first { $0.0 === store && $0.2 === c }!.3
            check(!store.save(snapshot(c), for: key(c, window), generation: old), "late save after reactivation")
            check(lookup(store, c, window) == .miss(.notCached), "reactivation starts cold")
            check(store.save(snapshot(c), for: key(c, window), generation: fresh), "authorized mount settles")
            select(store.pages, a, window)
            check(pool.charged == floorBytes, "authorized mount can park")
            store.tearDown()
        }
        withExtendedLifetime(other) {}
    }
    // The child can activate a different key while the previous parent still owns the deck.
    for path in ["replace", "same window", "rebind", "other workspace", "reenter"] {
        scenario { space, a, b, c in
            let store = TranscriptWarmStore(), other = BotWorkspace()
            defer { store.tearDown(); withExtendedLifetime(other) {} }
            let deck = store.pages
            let target = path == "rebind" ? right : left
            let next = path == "other workspace" ? ConversationModel("a", in: other) : b
            let end = path == "other workspace" ? ConversationModel("c", in: other) : c
            select(deck, a)
            prepare(store, a)
            let early = store.activate(key(next, target))
            let generation = store.activate(key(next, target))
            if path == "reenter" {
                pool.park(key(c, right), bytes: 0) {
                    pool.setUnderPressure(false)
                    deck.remove(workspace: space.id, name: "a")
                }
                pool.setUnderPressure(true)
            } else if path == "other workspace" {
                deck.clear(workspace: space.id)
            } else if path == "same window" {
                store.invalidate(key: key(a))
            } else {
                _ = ConversationModel("a", in: space)
                store.invalidate(workspaceID: space.id, conversationKey: "a")
            }
            check(shown(deck, next) == [next.id], "only incoming before select \(path)")
            select(deck, next, target)
            check(!store.save(snapshot(next), for: key(next, target), generation: early), "remounted generation \(path)")
            check(shown(deck, end) == [end.id], "unsettled remount \(path)")
            check(store.save(snapshot(next), for: key(next, target), generation: generation), "valid save \(path)")
            check(shown(deck, end) == [next.id, end.id], "pending activation lost \(path)")
            for _ in 0..<3 {
                select(deck, end, target)
                check(pool.charged == floorBytes, "park after invalidation \(path)")
                select(deck, next, target)
                check(pool.charged == 0, "promote after invalidation \(path)")
            }
        }
    }
    // A direct unmount may keep an outgoing L2 save, never its preparation.
    for action in ["matching key", "matching scope", "other window", "other key"] {
        scenario { space, a, b, c in
            let store = TranscriptWarmStore()
            defer { store.tearDown() }
            select(store.pages, a)
            let generation = store.activate(key(b))
            switch action {
            case "matching key": store.pages.remove(workspace: space.id, name: "b")
            case "matching scope": store.pages.clear(workspace: space.id)
            case "other window": store.invalidate(key: key(b, right))
            default: store.pages.remove(workspace: space.id, name: "c")
            }
            select(store.pages, b)
            check(store.save(snapshot(b), for: key(b), generation: generation), "outgoing save \(action)")
            select(store.pages, c)
            let kept = action == "other window" || action == "other key"
            check(pool.charged == (kept ? floorBytes : 0), "pending unmount \(action)")
        }
    }
    for sameModel in [true, false] {
        scenario { space, a, b, c in
            let store = TranscriptWarmStore()
            defer { store.tearDown() }
            parkA(store, a, b)
            let replacement = sameModel ? a : ConversationModel("a", in: space)
            if sameModel { a.lastLineVersion += 1 }
            let g = store.activate(key(replacement))
            check(shown(store.pages, replacement) == [replacement.id], "visible before old owner discard")
            store.pages.discardInvalid()
            select(store.pages, replacement)
            check(shown(store.pages, c) == [c.id], "invalid page passed on its preparation")
            check(store.save(snapshot(replacement), for: key(replacement), generation: g), "replacement after discard")
            select(store.pages, c)
            check(pool.charged == floorBytes, "discard erased the new activation, same model \(sameModel)")
        }
    }
    print("finished")
    """#
}
#endif
