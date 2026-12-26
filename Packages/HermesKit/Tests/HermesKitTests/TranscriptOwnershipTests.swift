#if os(macOS)
import Foundation
import Testing

/// Run the workspace transitions and the per-window caches in one synchronous MainActor turn.
/// Nothing drives a view update or prunes the deck between the event and the assertions.
struct TranscriptOwnershipTests {
    @Test func invalidatesAtTheOwnerChange() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appending(path: path), encoding: .utf8)
        }
        func section(_ source: String, from start: String, until end: String) throws -> String {
            let first = try #require(source.range(of: start))
            let last = try #require(source[first.upperBound...].range(of: end))
            return String(source[first.lowerBound..<last.lowerBound])
        }
        let workspace = try read("App/Model/BotWorkspace.swift")
        func member(_ signature: String) throws -> String {
            try section(workspace, from: signature, until: "\n    }") + "\n    }"
        }
        let app = try read("App/Model/AppModel.swift")
        let router = try read("App/Model/WindowRouter.swift")
        let library = "Packages/HermesKit/Sources/HermesKit/Transcript/"
        let transcript = try read(library + "Transcript.swift")
        let window = try #require(transcript.range(of: "public enum TranscriptWindow {"))
        let store = try #require(router.range(of: "final class TranscriptWarmStore {"))
        let start = try #require(router[..<store.lowerBound].range(of: "#if os(macOS)", options: .backwards))

        // Keep the real authorization, replacement and reset branches. Stop before resetting
        // persistent settings or scheduling a connection. Logging needs the app's private logger.
        let connection = try section(workspace, from: "    let imageStore:", until: "    private(set) var capabilities:")
            .components(separatedBy: "\n").dropFirst().filter { !$0.contains("ConnectionLog.logger") }
            .joined(separator: "\n").replacingOccurrences(of: "@ObservationIgnored ", with: "")
        let update = try section(workspace, from: "    func update(\n", until: "            closeSelection()")
        // Replace only the two requests with synthetic answers and a synchronous interleaving.
        let connect = try member("    private func performConnect(")
        let legacy = try [
            "    func legacyReply(duringRequest: () -> Void) {",
            "        let endpoint = bot.baseURL!, quietly = false, status = Reply(), features = Reply()",
            section(connect, from: "        if !connection.isOnline,", until: "        do {"),
            "        duringRequest()",
            section(connect, from: "            guard requestAccess == sessionsAccess", until: "            LaunchTrace.mark("),
            "    }",
            "    func legacyTimeout(duringRequest: () -> Void) {",
            "        let endpoint = bot.baseURL!",
            section(connect, from: "        let requestAccess = sessionsAccess", until: "        do {"),
            "        do { duringRequest(); throw TooSlow()",
            section(connect, from: "        } catch is TooSlow {", until: "        } catch {"),
            "        } catch { preconditionFailure() }",
            "    }",
            "    private struct TooSlow: Error {}"
        ].joined(separator: "\n")
        let program = try [
            Self.fixtures,
            section(app, from: "    func invalidateWarmTranscript(workspaceID:", until: "    #endif"), "}",
            Self.owner, member("    enum Connection:"), connection, member("    func rosterStateChanged("), legacy,
            section(workspace, from: "    var hasBackendSession:", until: "    var hasLegacyAPIKey:"),
            member("    func loadedConversation(forKey"), member("    private func hold("),
            "    func finishDeletion(_ stableID: String) { let session = Session(stableID: stableID)",
            section(member("    func delete(_ session:"), from: "        conversations[session.stableID]?.cancelAll()",
                    until: "        TranscriptCache.remove("),
            "    }", "    struct Session { let stableID: String }", update, "    }\n}",
            "}", String(transcript[window.lowerBound...]), read(library + "TranscriptWarmCache.swift"),
            read(library + "TranscriptPageBudget.swift"), String(router[start.lowerBound...]), Self.scenarios
        ].joined(separator: "\n")

        let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let folder = (temp ?? FileManager.default.temporaryDirectory).appending(path: "owner-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "main.swift"), binary = folder.appending(path: "probe")
        try program.write(to: source, atomically: true, encoding: .utf8)
        func run(_ executable: String, _ arguments: [String]) throws {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "\(output)")
        }
        try run("/usr/bin/env", ["swiftc", "-j", "1", "-swift-version", "6", "-default-isolation", "MainActor",
                                 source.path, "-o", binary.path])
        try run(binary.path, [])
    }

    private static let fixtures = #"""
    import Foundation
    import Observation
    import Darwin
    import Dispatch
    enum HermesError: Equatable {
        case unauthorized, accessRefused(host: String, String), missingAPIKey, keychainUnavailable, offline
        case server(status: Int, code: String?, message: String?)
        case unsupportedServer
        enum Reason { case cannotConnect, offline }
        case unreachable(host: String, reason: Reason)
        var errorDescription: String? { "fixture" }
    }
    struct BackendLink: Equatable {
        var username = "one"
        let url = URL(string: "https://fixture.invalid")!
    }
    struct BotConfiguration {
        let name = "fixture", displayAddress = "fixture"
        var baseURL: String?
        var backend: BackendLink? = BackendLink()
        var primaryURL: String? { backend == nil ? baseURL : "fixture" }
    }
    struct HermesClient { init(baseURL: String, apiKey: String) {} }
    enum BotModeStop {}
    final class BotRoster {
        enum State { case idle, connecting, online(version: String?), signInRequired(String?), failed(String) }
        var isConnected = true, isPaused = false, isSignInRequired = false
    }
    struct BotStore { func isVerified(_ bot: BotConfiguration) -> Bool { true } }
    struct BusySignal { mutating func reset() {} }
    struct Reply { let supportsNativeClient = true; var version: String? }
    enum LaunchTrace { static func mark(_ message: String) {} }
    final class ConversationModel {
        enum Load { case loaded }
        let loadState = Load.loaded, id = UUID()
        weak var workspace: BotWorkspace?
        let stableKey: String?
        var inboxKey: String? { stableKey }
        var sessionID: String? { stableKey }
        let completedTurns = 1, lastLineVersion = 1
        var isWorking = false, isStopping = false, isFinishing = false, isBotTurnOpen = false
        var isEmpty = false, isBotChat = false, cancelled = false
        var draftText = ""
        let work = Task { @MainActor in }
        var pendingUser: String?, searchFocus: String?, findText: String?
        init(_ owner: BotWorkspace, _ name: String) { workspace = owner; stableKey = name }
        func cancelAll() { cancelled = true; work.cancel() }
    }
    final class WindowRouter {
        let windowID = UUID()
        let transcriptWarmStore = TranscriptWarmStore()
    }
    final class AppModel {
        struct Holder { let value: WindowRouter? }
        var monitoringRouters = [UUID: Holder]()
        func add(_ window: WindowRouter) { monitoringRouters[window.windowID] = Holder(value: window) }
    """#

    private static let owner = #"""
    @MainActor final class BotWorkspace {
        let id = UUID()
        var prefetched = Set<String>()
        weak var app: AppModel?
        var bot = BotConfiguration(), client: HermesClient?
        var roster: BotRoster? = BotRoster()
        struct PromptHistory { func clear() {} }
        let promptHistory = PromptHistory()
        let store = BotStore()
        var capabilities: Reply?
        func updateBusy(_ change: (inout BusySignal) -> Void) {}
        func loadInitialBackendData() async {}
        var deliveryProtection: (version: String, enabled: Bool)?
        var conversations = [String: ConversationModel]()
        var conversationAskedAt = [String: Date]()
        var releasedConversationKeys = Set<String>()
        lazy var draft = ConversationModel(self, "draft")
        var notifications = 0
        var resumed = 0
        func signedIn() { resumed += 1 }
        func updateBackend(_ link: BackendLink?, signInChanged: Bool, profileChanged: Bool, stopped: BotModeStop?) {}
        func noteDeliveries(_ ids: [String]) {}
        func releaseIdleConversations() {}
        func put(_ chat: ConversationModel) { hold(chat, forKey: chat.inboxKey!) }
        func change(_ next: Connection) { connection = next }
    """#

    private static let scenarios = #"""
    let pool = TranscriptResidency.shared.budget
    let unit = 150 * 1024 * 1024
    var failures = 0
    func check(_ value: Bool, _ message: String) {
        if !value {
            print("FAIL", message, "L1 MiB", pool.charged / 1048576)
            failures += 1
        }
    }
    struct Mount {
        let store: TranscriptWarmStore
        let key: TranscriptWarmKey
        let snapshot: TranscriptWarmSnapshot
        let generation: UInt64

        init(_ window: WindowRouter, _ chat: ConversationModel, attemptOnly: Bool = false) {
            let owner = chat.workspace!
            store = window.transcriptWarmStore
            key = TranscriptWarmKey(windowID: window.windowID, workspaceID: owner.id, conversationKey: chat.inboxKey!)
            store.pages.select(chat, workspace: owner.id, window: window.windowID)
            generation = store.activate(key)
            snapshot = TranscriptWarmSnapshot(
                conversationID: chat.id, sessionID: chat.sessionID, stableKey: chat.stableKey, isFollowing: true,
                firstShownKey: "r", lastShownKey: nil, topOffset: 0, anchorKey: nil, visibleKeys: ["r"],
                aboveRoom: 0, droppedAbove: [], droppedAboveWidth: nil, columnWidth: 640, containerHeight: 480,
                isScrolledPastTop: false, pageDue: false, openCalls: [], rowCount: 1, firstRowID: "r", lastRowID: "r",
                windowFirstIndex: 0, windowEndIndex: 1, windowKeysDigest: 0, completedTurns: 1, disclosureRevision: 0)
            if !attemptOnly { check(save(), "initial save") }
        }

        func save() -> Bool { store.save(snapshot, for: key, generation: generation) }
        var current: Bool { store.isCurrent(generation: generation, for: key) }
        var decision: TranscriptWarmDecision {
            store.lookup(TranscriptWarmProbe(key: key, conversationID: snapshot.conversationID, sessionID: snapshot.sessionID,
                stableKey: snapshot.stableKey, isLoaded: true, rowKeys: ["r"], completedTurns: 1, disclosureRevision: 0,
                currentColumnWidth: 640, hasPendingUnread: false, hasSearchFocus: false, hasPendingSend: false))
        }
    }
    func exercise(_ name: String, replace: Bool = false, denied: Bool = false,
                  _ event: (BotWorkspace, ConversationModel) -> Void) {
        let app = AppModel(), owner = BotWorkspace(), other = BotWorkspace()
        defer { withExtendedLifetime(app) {} }
        owner.app = app
        other.app = app
        owner.change(.online(version: nil))
        let chat = ConversationModel(owner, "p:work:x"), home = ConversationModel(owner, "x")
        let peer = ConversationModel(other, "p:work:x"), next = ConversationModel(other, "next")
        let fresh = replace ? ConversationModel(owner, "p:work:x") : chat
        let draft = owner.draft
        draft.draftText = "unsent"
        draft.isWorking = true
        owner.put(chat)
        owner.put(home)
        other.put(peer)
        other.put(next)
        let left = WindowRouter(), right = WindowRouter(), third = WindowRouter()
        let opening = WindowRouter()
        for window in [left, right, third, opening] { app.add(window) }
        let pending = opening.transcriptWarmStore
        let pendingKey = TranscriptWarmKey(windowID: opening.windowID, workspaceID: owner.id, conversationKey: "p:work:x")
        let unsaved = pending.activate(pendingKey)
        let old = [Mount(left, chat), Mount(right, chat)]
        let active = [Mount(left, home), Mount(right, home)]
        let unaffected = Mount(third, peer)
        _ = Mount(third, next)
        check(pool.charged == 3 * unit, "setup")
        owner.put(chat)
        owner.update(bot: owner.bot, apiKey: nil, keyChanged: true)
        for status in [HermesError.offline, .unreachable(host: "fixture", reason: .offline),
                       .keychainUnavailable, .server(status: 503, code: nil, message: nil)] {
            owner.change(.failed(status))
            check(pool.charged == 3 * unit && old.allSatisfy { $0.current && $0.decision.restore != nil }, "transient")
        }
        owner.change(.online(version: nil))
        if replace {
            // Observation fires before the page array changes. The new owner must already be installed.
            withObservationTracking {
                _ = left.transcriptWarmStore.pages.visible(home, workspace: owner.id)
            } onChange: {
                MainActor.assumeIsolated {
                    owner.notifications += 1
                    check(owner.loadedConversation(forKey: "p:work:x") === fresh, "owner during page removal")
                }
            }
        }
        event(owner, fresh)
        // No layout, select, discardInvalid, actor hop or sleep before these assertions.
        if replace { check(owner.notifications == 1, "synchronous removal notification") }
        check(pool.charged == unit, name + " immediate reservations")
        check(old.allSatisfy { !$0.current && $0.decision == .miss(.notCached) }, name + " L2")
        check(!pending.isActive(generation: unsaved) && !pending.isCurrent(generation: unsaved, for: pendingKey),
              name + " unsaved generation")
        check(old.allSatisfy { !$0.save() }, name + " delayed outgoing writes")
        check(active.allSatisfy {
            $0.current == replace && $0.store.isActive(generation: $0.generation) == replace
        }, name + " active")
        check(unaffected.current && unaffected.decision.restore != nil, name + " unrelated workspace")
        check(owner.loadedConversation(forKey: "p:work:x") === fresh && !chat.cancelled && !fresh.cancelled,
              name + " ownership")
        check(owner.draft === draft && draft.draftText == "unsent" && !draft.work.isCancelled, name + " draft")
        if denied {
            let retry = Mount(right, home, attemptOnly: true)
            check(!retry.save() && retry.decision.restore == nil && !retry.current, name + " refused retry")
        }
        owner.change(.online(version: nil))
        let back = Mount(left, fresh)
        check(!old[0].save() && back.current && back.decision.restore != nil, name + " late save after return")
        owner.put(fresh)
        check(back.current, name + " repeated hold")
        _ = Mount(left, home)
        let visible = left.transcriptWarmStore.pages.visible(home, workspace: owner.id)
        check(visible.map(\.id) == [fresh.id, home.id], name + " readmission")
        for window in [left, right, third, opening] { window.transcriptWarmStore.tearDown() }
        check(pool.charged == 0, "teardown")
    }
    for error in [HermesError.unauthorized, .accessRefused(host: "fixture", "expired"), .missingAPIKey,
                  .server(status: 401, code: "needs_sign_in", message: nil), .server(status: 403, code: nil, message: nil)] {
        exercise("denial \(error)", denied: true) { owner, _ in
            owner.roster!.isConnected = false
            owner.change(.failed(error))
            owner.change(.failed(error))
            owner.roster!.isConnected = true
        }
    }
    exercise("credential") { owner, _ in
        owner.update(bot: owner.bot, apiKey: nil, keyChanged: true, backendSignInChanged: true)
    }
    exercise("access") { owner, _ in
        owner.bot.baseURL = "fallback"
        owner.update(bot: owner.bot, apiKey: nil, keyChanged: false, accessChanged: true)
        check(owner.resumed == 1, "resumption")
    }
    exercise("username") { owner, _ in
        var edited = owner.bot
        edited.backend?.username = "two"
        owner.update(bot: edited, apiKey: nil, keyChanged: false, backendSignInChanged: true)
    }
    exercise("dual key") { owner, _ in
        owner.bot.baseURL = "fallback"
        owner.update(bot: owner.bot, apiKey: "fixture", keyChanged: true)
    }
    exercise("replacement", replace: true) { owner, fresh in owner.put(fresh) }
    func checkReset(_ profile: Bool) {
        let app = AppModel(), owner = BotWorkspace(), window = WindowRouter()
        app.add(window)
        defer { withExtendedLifetime(app) {} }
        owner.app = app
        let chat = ConversationModel(owner, "x")
        owner.put(chat)
        let mount = Mount(window, chat)
        if !profile {
            owner.bot.backend = nil
            owner.bot.baseURL = "legacy"
        }
        owner.update(bot: owner.bot, apiKey: nil, keyChanged: !profile, profileChanged: profile)
        check(!mount.current && !mount.save() && chat.cancelled && owner.conversations.isEmpty, "existing reset")
        window.transcriptWarmStore.tearDown()
    }
    checkReset(true)
    checkReset(false)
    func checkRefusedMounts() {
        let app = AppModel(), owner = BotWorkspace(), peer = BotWorkspace()
        let left = WindowRouter(), right = WindowRouter(), opening = WindowRouter()
        let a = ConversationModel(owner, "a"), b = ConversationModel(owner, "b")
        let other = ConversationModel(peer, "a")
        owner.app = app
        peer.app = app
        owner.put(a)
        owner.put(b)
        peer.put(other)
        for window in [left, right, opening] { app.add(window) }
        defer {
            for window in [left, right, opening] { window.transcriptWarmStore.tearDown() }
            withExtendedLifetime((app, peer)) {}
        }
        let foreign = Mount(opening, other)
        owner.rosterStateChanged(.online(version: nil))
        let parked = [Mount(left, b), Mount(right, b)]
        let old = [Mount(left, a), Mount(right, a)]
        // The child can appear before RootView registers its router.
        let starting = WindowRouter()
        let earlyMount = Mount(starting, a)
        defer { starting.transcriptWarmStore.tearDown() }
        check(pool.charged == 2 * unit, "refusal setup")
        // Whichever window goes first, its observer can still call into the other one.
        for index in old.indices {
            let mount = old[index], sibling = old[1 - index]
            withObservationTracking {
                _ = mount.store.pages.visible(a, workspace: owner.id)
            } onChange: {
                MainActor.assumeIsolated {
                    owner.notifications += 1
                    check(!mount.save() && !sibling.save(), "write during refusal notification")
                    check(mount.decision.restore == nil && sibling.decision.restore == nil, "restore during notification")
                    check(!mount.current && !sibling.current, "mount during notification")
                }
            }
        }
        owner.roster!.isConnected = false
        owner.rosterStateChanged(.signInRequired(nil))
        app.add(starting)
        check(!earlyMount.save() && earlyMount.decision.restore == nil, "unregistered window during refusal")
        check(owner.notifications == 2 && pool.charged == 0, "both decks notified")
        check((old + parked).allSatisfy { !$0.save() && $0.decision.restore == nil }, "old refusal mounts")
        let denied = Mount(left, a, attemptOnly: true)
        check(!denied.save(), "401 accepted a new snapshot")
        check(denied.decision.restore == nil, "401 restored a new snapshot")
        let pending = opening.transcriptWarmStore
        let key = TranscriptWarmKey(windowID: opening.windowID, workspaceID: owner.id, conversationKey: "a")
        let early = pending.activate(key)
        check(!pending.save(denied.snapshot, for: key, generation: early), "child before selection during denial")
        owner.change(.failed(.offline))
        let deck = denied.store.pages
        check(!denied.save() && denied.decision.restore == nil, "denied mount became writable offline")
        check(deck.visible(b, workspace: owner.id).map(\.id) == [b.id], "denied page visible offline")
        deck.select(b, workspace: owner.id, window: left.windowID)
        check(pool.charged == 0, "401 then offline parked A")
        var refused = [denied]
        for state in [BotWorkspace.Connection.failed(.offline), .failed(.keychainUnavailable),
                      .failed(.server(status: 503, code: nil, message: nil)), .idle, .connecting, .online(version: nil)] {
            // A busy refresh can set online(nil) without an authenticated socket.
            owner.change(state)
            let mount = Mount(right, a, attemptOnly: true)
            refused.append(mount)
            check(!mount.save() && mount.decision.restore == nil, "no authorization after \(state)")
            mount.store.pages.select(b, workspace: owner.id, window: right.windowID)
            check(pool.charged == 0, "no admission after \(state)")
        }
        check(foreign.current && foreign.save() && foreign.decision.restore != nil, "other workspace, same key")
        owner.rosterStateChanged(.online(version: "stale"))
        check(!refused.last!.save(), "disconnected roster online")
        owner.roster!.isConnected = true
        owner.roster!.isPaused = true
        owner.rosterStateChanged(.online(version: nil))
        check(!Mount(right, a, attemptOnly: true).save(), "paused roster isn't a fresh sign-in")
        owner.roster!.isPaused = false
        owner.rosterStateChanged(.online(version: nil))
        check(!earlyMount.save() && earlyMount.decision.restore == nil, "pre-registration generation revived")
        check((refused + old).allSatisfy { !$0.save() && $0.decision.restore == nil }, "refused generation revived")
        check(!pending.save(denied.snapshot, for: key, generation: early), "child revived after authorization")
        let fresh = Mount(left, a)
        check(!denied.save() && fresh.decision.restore != nil, "authorized generation only")
        deck.select(b, workspace: owner.id, window: left.windowID)
        check(pool.charged == unit && deck.visible(b, workspace: owner.id).map(\.id) == [a.id, b.id],
              "authorized mount parks")
    }
    checkRefusedMounts()
    func checkExistingSocket() {
        let app = AppModel(), owner = BotWorkspace(), window = WindowRouter()
        app.add(window)
        owner.app = app
        defer { window.transcriptWarmStore.tearDown(); withExtendedLifetime(app) {} }
        let a = ConversationModel(owner, "a")
        owner.put(a)
        owner.rosterStateChanged(.online(version: nil))
        owner.change(.failed(.server(status: 401, code: nil, message: nil)))
        owner.rosterStateChanged(.online(version: nil))
        check(!Mount(window, a, attemptOnly: true).save(), "old socket projected online")
        owner.roster!.isConnected = false
        owner.change(.failed(.offline))
        owner.roster!.isConnected = true
        owner.rosterStateChanged(.online(version: nil))
        check(Mount(window, a).decision.restore != nil, "reconnected socket")
    }
    checkExistingSocket()
    func checkLegacy() {
        let app = AppModel(), owner = BotWorkspace(), window = WindowRouter()
        app.add(window)
        owner.app = app
        owner.bot.baseURL = "legacy"
        owner.bot.backend = nil
        owner.roster = nil
        let a = ConversationModel(owner, "a")
        owner.put(a)
        defer { window.transcriptWarmStore.tearDown(); withExtendedLifetime(app) {} }
        let original = Mount(window, a)
        owner.change(.failed(.unauthorized))
        owner.change(.online(version: nil))
        check(!Mount(window, a, attemptOnly: true).save(), "busy gateway without capabilities")
        owner.legacyReply { owner.change(.failed(.missingAPIKey)) }
        check(!Mount(window, a, attemptOnly: true).save(), "capabilities predating another refusal")
        owner.legacyReply { owner.update(bot: owner.bot, apiKey: nil, keyChanged: false, accessChanged: true) }
        let stale = Mount(window, a, attemptOnly: true)
        check(!stale.save(), "capabilities predating an access change")
        owner.legacyReply {}
        check(!stale.save() && !original.save(), "legacy stale generation after successful authorization")
        check(Mount(window, a).decision.restore != nil, "fresh legacy access")
    }
    checkLegacy()
    func checkLegacyTimeout() {
        let owner = BotWorkspace()
        owner.bot.baseURL = "legacy"
        owner.bot.backend = nil
        owner.roster = nil
        owner.legacyTimeout { owner.change(.failed(.unauthorized)) }
        check(owner.connection == .failed(.unauthorized), "late timeout hid sign-in failure")
        owner.legacyTimeout { owner.bot.baseURL = "new" }
        check(owner.connection == .failed(.unauthorized), "timeout from old endpoint")
        owner.legacyTimeout {}
        check(owner.connection == .connecting, "current timeout")
    }
    checkLegacyTimeout()
    func checkPendingSelection() {
        let app = AppModel(), owner = BotWorkspace(), window = WindowRouter()
        owner.app = app
        app.add(window)
        let a = ConversationModel(owner, "a"), b = ConversationModel(owner, "b"), c = ConversationModel(owner, "c")
        for chat in [a, b, c] { owner.put(chat) }
        let store = window.transcriptWarmStore, deck = store.pages
        defer { store.tearDown(); withExtendedLifetime(app) {} }
        let previous = Mount(window, b)
        _ = Mount(window, a)
        // Start cold so a returning reservation can't mask the lost preparation.
        store.invalidate(key: previous.key)
        let generation = store.activate(previous.key)
        owner.put(ConversationModel(owner, "a"))
        check(deck.visible(b, workspace: owner.id).map(\.id) == [b.id], "replacement before select")
        deck.select(b, workspace: owner.id, window: window.windowID)
        check(store.save(previous.snapshot, for: previous.key, generation: generation), "B generation is valid")
        check(deck.visible(c, workspace: owner.id).map(\.id) == [b.id, c.id], "B lost preparation on A replacement")
        deck.select(c, workspace: owner.id, window: window.windowID)
        check(pool.charged == unit, "B lost residency on A replacement")
    }
    checkPendingSelection()
    func checkBeforeRegistration(delete: Bool) {
        let app = AppModel(), owner = BotWorkspace(), peer = BotWorkspace()
        let early = WindowRouter(), pending = WindowRouter(), other = WindowRouter()
        owner.app = app
        defer {
            for window in [early, pending, other] { window.transcriptWarmStore.tearDown() }
            withExtendedLifetime((app, peer)) {}
        }
        let a = ConversationModel(owner, "p:work:x"), b = ConversationModel(owner, "x")
        let copy = ConversationModel(peer, "p:work:x")
        owner.put(a); owner.put(b); peer.put(copy)
        let old = Mount(early, a), active = Mount(early, b), unrelated = Mount(other, copy)
        let first = Mount(pending, a, attemptOnly: true)
        check(pool.charged == unit && first.current, "early mounts")
        withObservationTracking {
            _ = old.store.pages.visible(b, workspace: owner.id)
        } onChange: {
            MainActor.assumeIsolated {
                check(!old.save() && !first.save(), "early writes during page removal")
            }
        }
        if delete { owner.finishDeletion("p:work:x") }
        else { owner.put(ConversationModel(owner, "p:work:x")) }
        app.add(early); app.add(pending)
        let label = delete ? "early delete" : "early replacement"
        check(pool.charged == 0 && old.decision == .miss(.notCached), label + " eviction")
        check(!old.current && !old.save() && !first.current && !first.save(), label + " stale writes")
        check(active.current && active.save() && unrelated.current && unrelated.save(), label + " isolation")
    }
    checkBeforeRegistration(delete: false)
    checkBeforeRegistration(delete: true)
    print("failures", failures)
    if failures > 0 { exit(1) }
    """#
}
#endif
