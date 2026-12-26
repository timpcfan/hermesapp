"""Interleave real ConversationModel history read/commit methods without starting an app or server."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
KIT = ROOT / 'Packages/HermesKit/Sources/HermesKit'


def declaration(source, signature):
    start = source.index(signature)
    indent = signature[:len(signature) - len(signature.lstrip())]
    end = source.index('\n' + indent + '}', start) + len(indent) + 2
    return source[start:end]


def strip_logs(text):
    return '\n'.join(line for line in text.splitlines() if 'ConnectionLog.logger' not in line)


def program(root=ROOT):
    kit = root / 'Packages/HermesKit/Sources/HermesKit'
    app = (root / 'App/Model/ConversationModel.swift').read_text()
    models = (kit / 'Models/SessionModels.swift').read_text()
    builder = (kit / 'Transcript/Transcript.swift').read_text()
    members = [
        '    private var isSwitchingBotSession: Bool {',
        '    func reload(attaching: Bool)',
        '    private func isQuietlyRetryable(',
        '    func adoptSessionID(',
        '    private func apply(_ transcript:',
        '    private struct FoldedPage {',
        '    private func fold(_ transcript:',
        '    private func commitPage(',
        '    private func merge(_ transcript:',
        '    private func applyLoaded(',
        '    private func lookAtStoredMidTurn(',
        '    private func showKept(',
        '    private func historyUnderTurn(',
        '    private func showHistoryUnderTurn(',
        '    private func fetchLatest(_ id: String, holding',
        '    private func latest(_ page:',
        '    func loadEarlier() async -> Bool',
        '    private func startsWhere(',
        '    private func lookAtHeldTurn(',
        '    fileprivate func reloadBotChat(',
    ]
    if '    private func beginHistoryRead(' in app:
        members.append('    private func beginHistoryRead(')
    if '    private var inFlightTurnKey:' in app:
        members.append('    private var inFlightTurnKey:')
    extracted = []
    for sig in members:
        sec = strip_logs(declaration(app, sig))
        if 'fileprivate func reloadBotChat(' in sig:
            sec = sec.replace('fileprivate func reloadBotChat(', 'func reloadBotChat(', 1)
        if 'private func applyLoaded(' in sig:
            sec = '    @discardableResult\n' + sec
        if 'private func showKept(' in sig:
            sec = '    @discardableResult\n' + sec
        if 'func loadEarlier()' in sig:
            sec = '    @discardableResult\n' + sec
        extracted.append(sec)

    session_message_same = declaration(models, '    public func isSameMessage(as other:')
    types = TYPES.replace('    // IS_SAME_MESSAGE_PLACEHOLDER', session_message_same)
    return '\n'.join([
        types,
        (kit / 'BotMode/BotChatColdStart.swift').read_text().replace('import Foundation\n', ''),
        declaration(models, 'public struct SessionTranscript:'),
        'enum TranscriptBuilder {',
        declaration(builder, '    public static func history('),
        '    static func endsOwnMidTurn(_ rows: [SessionMessage]) -> Bool { rows.last?.role == "tool" }',
        '}',
        '@MainActor final class Probe {',
        FIELDS,
        *extracted,
        '}',
        RUN,
    ])


class HistorySnapshotOrderTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which('swiftc'), 'requires Swift')
    def test_snapshot_order_and_interleavings(self):
        with tempfile.TemporaryDirectory(prefix='history-snapshot-order-') as tmp:
            code = Path(tmp) / 'Probe.swift'
            code.write_text(program(ROOT))
            binary = Path(tmp) / 'probe'
            build = subprocess.run(
                ['swiftc', '-swift-version', '6', '-parse-as-library',
                 '-warnings-as-errors', str(code), '-o', str(binary)],
                text=True, capture_output=True, timeout=90,
            )
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            run = subprocess.run([str(binary)], text=True, capture_output=True, timeout=20)
        print(run.stdout, end='')
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn('history checks passed', run.stdout)


TYPES = r"""
import Foundation
public struct SessionMessage: Equatable, Sendable {
    public struct Call: Equatable, Sendable { public var id: String? }
    public var id: Int?
    public var role: String
    public var content: String
    public var timestamp: Date?
    public var displayKind: String?
    public var toolCalls: [Call] = []
    public var toolCallID: String?
    public var toolName: String?
    // IS_SAME_MESSAGE_PLACEHOLDER
}
extension String { var text: String { self } }
struct Live { var sessionID: String?; var turn: Turn; struct Turn { var id = "live"; var startedAt: Date } }
struct Pending { var id = "pending"; var text: String; var timestamp: Date }
typealias TranscriptItem = String
enum TranscriptCache { typealias Entry = SessionTranscript }
enum LoadState { case loading, loaded, failed(HermesError) }
enum HermesError: Error { case notFound, botMode(any Error), invalidResponse(String) }
enum BackendClient {
    enum Failure: Error { case http(Int, String?) }
    static func isUnroutedPath(_ path: String) -> Bool { false }
    static func isSlowAnswer(_ error: any Error) -> Bool { false }
}
enum TurnRecovery {
    enum Look { case gone, running, stored, partway, unreachable }
    static func look(after error: any Error) -> Look { .unreachable }
}
struct Workspace { var client: String? }
struct BotSessionInfo { var resolvedID: String?; var lastActive: Date? }
struct BotProfile { var canonicalSession: BotSessionInfo?; var activitySession: BotSessionInfo? }
struct BotChatMark: Equatable { init(_ info: BotSessionInfo) {} }
@MainActor final class Roster {
    var isConnected = true
    var bots: [String: BotProfile] = [:]
    func bot(named name: String) -> BotProfile? { bots[name] }
    func retryNow() {}
    func resolveBotChat(_ name: String) async throws -> String? {
        bots[name]?.canonicalSession?.resolvedID
    }
}
enum LoadTrace {
    static func begin(_ key: String, _ text: String) {}
    static func mark(_ key: String?, _ text: String) {}
}
"""

FIELDS = r"""
    var historyRead = 0, acceptedHistoryRead = 0
    var rawMessages: [SessionMessage] = []
    var items: [TranscriptItem] = []
    var rowsGeneration = 0, saved = 0, quietRetries = 0
    var hasEarlierMessages = false, isLoadingEarlier = false
    var isWorking = false, isFinishing = false, needsReconcile = false
    var isBotChat = false, usesGateway = false, canUseBackend = false
    var checksQueueAfterLoad = false, canLoadTranscript = true, isTornDown = false
    var sessionID: String? = "s", rowsSessionID: String? = "s", runtimeSessionID: String?
    var latestFetchedSessionID: String?, switchingToSessionID: String?
    var stableKey: String?, botName: String?
    var waitingChat: String?, heldOver: String?, sendOnLoad: String?, draft = ""
    var workspace: Workspace?, roster: Roster?, gatewayRoster: Roster?, banner: HermesError?
    var loadTask: Task<Void, Never>?, loadEarlierTask: Task<Bool, Never>?, loadState: LoadState = .loaded
    var fetchToken: UUID?, fetchIsAttaching = true, fetchAgain = false, reconnectGeneration = 0
    var lastFetchedAt: Date?, turnReceipts: [String] = [], keptFromBefore: [String] = []
    var seenActivity: Date?, seenChat: BotChatMark?
    var backgroundSyncRetryDelays: [Duration] = [.milliseconds(10)]
    var remainingBackgroundSyncAttempts: Int?
    var backgroundSyncChainID: UUID?
    var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
    var pendingUser: Pending?, live: Live?
    var turnInFlight: Bool { pendingUser != nil || live != nil }
    var cache: TranscriptCache.Entry?
    var pages: [SessionTranscript] = []
    var offsets: [Int] = []
    var attachments = 0
    var duringRead: (() async -> Void)?, duringPrepare: (() async -> Void)?
    func resetReadingContinuity() {}
    func reload() { reload(attaching: false) }
    func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
        offsets.append(offset)
        guard !pages.isEmpty else { throw HermesError.notFound }
        let page = pages.removeFirst()
        let action = duringRead
        duringRead = nil
        await action?()
        return page
    }
    func fetchLatest(_ id: String, within limit: TimeInterval?) async throws -> SessionTranscript {
        try await fetchLatest(id)
    }
    static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool,
                        warming end: Int = 0) async -> [TranscriptItem] { messages.map(\.content) }
    func preloadImages(for built: [TranscriptItem]) async {
        let action = duringPrepare
        duringPrepare = nil
        await action?()
    }
    func rebuild(from messages: [SessionMessage], built: [TranscriptItem]? = nil) {
        rowsGeneration += 1
        rawMessages = messages
        items = built ?? messages.map(\.content)
    }
    func saveCache() { saved += 1 }
    func keptTranscript() async -> TranscriptCache.Entry? { cache }
    func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool { false }
    func settleOutbox() {}
    func settleLostTurn() {}
    func settleUncertainTurn() {}
    func send() { fatalError() }
    func askUnheardRun() async {}
    func attachGatewayChat() async -> Bool? { attachments += 1; runtimeSessionID = "rt"; return true }
    func drainQueueIfIdle(afterLoad: Bool) {}
    func finish(_ page: SessionTranscript) {
        if let messages = merge(page) { rebuild(from: messages) }
    }
    func showCache(_ entry: SessionTranscript) async { _ = await showKept(entry) }
    func compact(_ page: SessionTranscript) async { _ = await apply(page) }
    func refresh() async {
        reload(attaching: false)
        await loadTask?.value
    }
    func reconnect() async {
        if heldOver == nil { _ = await lookAtStoredMidTurn(within: 1) }
        else { _ = await lookAtHeldTurn(within: 1) }
    }
"""

RUN = r"""
@main struct Run {
    @MainActor static func main() async {
        var failed = 0
        func check(_ name: String, _ condition: Bool) {
            if !condition { failed += 1 }
            print(condition ? "PASS" : "FAIL", name)
        }
        func row(_ id: Int, _ text: String, _ role: String = "assistant") -> SessionMessage {
            SessionMessage(id: id, role: role, content: text)
        }
        func page(_ rows: [SessionMessage], earlier: Bool = false, sessionID: String = "s") -> SessionTranscript {
            SessionTranscript(sessionID: sessionID, messages: rows, hasEarlier: earlier)
        }
        let user = row(1, "ask", "user"), tool = row(2, "pending", "tool")
        let long = row(3, "long answer"), short = row(3, "OK")
        let start = [user, tool]
        let original = start + [long]

        // --- Baseline 10 assertions (matching cases.json / release-subset.log) ---
        for preparing in [false, true] {
            for (name, stale, fresh) in [
                ("cross-device reply", original, original + [row(4, "ask", "user"), row(5, "long answer")]),
                ("same-ID short edit", original, start + [short]),
                ("authoritative rewind", original, [user]),
                ("unchanged newer snapshot", original, start),
            ] {
                let p = Probe()
                p.rebuild(from: start)
                p.pages = [page(stale), page(fresh)]
                if preparing { p.duringPrepare = { await p.refresh() } }
                else { p.duringRead = { await p.refresh() } }
                await p.reconnect()
                check("\(name) during \(preparing ? "prepare" : "request")",
                      p.pages.isEmpty && p.rawMessages == fresh && p.saved == (fresh == start ? 0 : 1))
            }
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original)]
            p.duringRead = { await p.refresh() }
            await p.reconnect()
            check("newer read failed", p.offsets == [0, 0] && p.rawMessages == original)
        }
        do {
            let p = Probe()
            p.rebuild(from: original)
            p.pages = [page(start + [short])]
            await p.refresh()
            check("uncontested short correction", p.rawMessages == start + [short])
        }

        // --- Extended Unit 2 assertions (metadata, pagination, session switch, cancel, refusal, empty, bot reload, attach) ---
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original), page([user])]
            p.heldOver = "unheard"
            p.duringRead = { await p.reconnect() }
            await p.refresh()
            check("recovery wins over an older reload", p.rawMessages == [user] && p.saved == 1)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page([tool, long], earlier: true, sessionID: "rotated")]
            p.duringPrepare = { p.live = Live(turn: .init(startedAt: .now)) }
            await p.refresh()
            check("new stream blocks old metadata as well as rows",
                  p.sessionID == "s" && p.rowsSessionID == "s" && p.rawMessages == start
                  && !p.hasEarlierMessages && p.lastFetchedAt == nil && p.saved == 0)
        }
        do {
            let p = Probe()
            p.rebuild(from: [tool])
            p.hasEarlierMessages = true
            p.pages = [page([tool, long], earlier: true), page([user])]
            p.duringPrepare = { _ = await p.loadEarlier() }
            await p.refresh()
            check("earlier page and catch-up survive together",
                  p.rawMessages == original && !p.hasEarlierMessages && p.saved == 2)
        }
        do {
            let p = Probe()
            p.rebuild(from: [tool, long])
            p.hasEarlierMessages = true
            p.pages = [page([user, tool]), page([tool, long, row(4, "next", "user")], earlier: true)]
            p.duringPrepare = { await p.refresh() }
            _ = await p.loadEarlier()
            check("new tail during pagination keeps both ends",
                  p.rawMessages.compactMap(\.id) == [1, 2, 3, 4] && !p.hasEarlierMessages)
        }
        for preparing in [false, true] {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page([user, tool, row(3, "draft")])]
            if preparing { p.duringPrepare = { p.finish(page(original)) } }
            else { p.duringRead = { p.finish(page(original)) } }
            await p.reconnect()
            check("stored handover survives stale \(preparing ? "prepare" : "read")",
                  p.rawMessages == original && p.saved == 0)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page([user, tool, row(3, "draft")])]
            p.duringRead = { await p.compact(page(original)) }
            await p.reconnect()
            check("compaction supersedes recovery", p.rawMessages == original && p.saved == 1)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(start + [short])]
            p.duringPrepare = { await p.refresh() }
            await p.compact(page(original))
            check("compaction preparing before reload yields to newer page",
                  p.rawMessages == start + [short] && p.saved == 1)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original)]
            p.duringRead = { p.adoptSessionID("rotated") }
            await p.reconnect()
            check("prior session cannot reclaim the conversation",
                  p.sessionID == "rotated" && p.rowsSessionID == "rotated" && p.rawMessages == start && p.saved == 0)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original)]
            p.duringPrepare = { p.adoptSessionID("rotated") }
            await p.refresh()
            check("rotation during prepare",
                  p.sessionID == "rotated" && p.rowsSessionID == "rotated" && p.rawMessages == start && p.saved == 0)
        }
        do {
            let p = Probe()
            p.pages = [page(original), page([short], sessionID: "rotated")]
            p.duringRead = { p.adoptSessionID("rotated") }
            p.reload(attaching: true)
            await p.loadTask?.value
            await p.loadTask?.value
            check("cold open follows rotation instead of staying in loading",
                  p.sessionID == "rotated" && p.rawMessages == [short] && p.pages.isEmpty)
        }
        do {
            let p = Probe()
            p.usesGateway = true
            p.loadState = .loading
            p.pages = [page(original), page(start + [short])]
            p.duringRead = { await p.reconnect() }
            p.reload(attaching: true)
            await p.loadTask?.value
            let loaded: Bool = if case .loaded = p.loadState { true } else { false }
            check("winning recovery still lets the opener attach once",
                  loaded && p.attachments == 1 && p.rawMessages == start + [short] && p.saved == 1)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original), page(start + [short])]
            p.duringRead = {
                p.reload(attaching: false)
                p.loadTask?.cancel()
                await p.loadTask?.value
            }
            await p.reconnect()
            check("cancelled newer reload lets older valid read succeed",
                  p.rawMessages == original && p.saved == 1)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original), page(start + [short])]
            p.duringRead = {
                p.isWorking = true
                await p.refresh()
                p.isWorking = false
            }
            await p.reconnect()
            check("rejected newer read lets older valid read succeed",
                  p.rawMessages == original && p.saved == 1)
        }
        do {
            let p = Probe()
            p.rebuild(from: start)
            p.pages = [page(original), page([])]
            p.duringRead = { await p.refresh() }
            await p.reconnect()
            check("authoritative empty result blocks stale refill",
                  p.rawMessages.isEmpty && p.saved == 1)
        }
        do {
            let p = Probe()
            p.pages = [page([])]
            p.duringPrepare = { await p.reconnect() }
            await p.showCache(page(original, earlier: true))
            check("late cache cannot refill a confirmed empty chat",
                  p.rawMessages.isEmpty && !p.hasEarlierMessages)
        }
        do {
            let p = Probe()
            p.live = Live(sessionID: "s", turn: .init(id: "A", startedAt: .now))
            p.isWorking = true
            p.pages = [page(original, earlier: true)]
            p.duringPrepare = { p.live = Live(sessionID: "s", turn: .init(id: "B", startedAt: .now)) }
            await p.refresh()
            check("history belongs to the original live turn",
                  p.rawMessages.isEmpty && p.lastFetchedAt == nil && !p.hasEarlierMessages)
        }
        do {
            let p = Probe()
            p.isBotChat = true
            p.botName = "ada"
            let roster = Roster()
            roster.bots["ada"] = BotProfile(canonicalSession: BotSessionInfo(resolvedID: "s", lastActive: nil), activitySession: nil)
            p.roster = roster
            p.rebuild(from: start)
            p.pages = [page(original), page(start + [short])]
            p.duringPrepare = {
                p.reloadBotChat(attaching: false)
                await p.loadTask?.value
            }
            await p.reconnect()
            check("bot reload newer short edit beats stale recovery",
                  p.rawMessages == start + [short] && p.saved == 1)
        }
        for preparing in [false, true] {
            let p = Probe()
            p.rebuild(from: [tool, long])
            p.hasEarlierMessages = true
            p.pages = [page([user]), page([user])]
            if preparing { p.duringPrepare = { p.isFinishing = true } }
            else { p.duringRead = { p.isFinishing = true } }
            let paused = await p.loadEarlier()
            check("finish overlap keeps retry \(preparing)", !paused && p.hasEarlierMessages && !p.isLoadingEarlier && p.rawMessages == [tool, long])
            p.isFinishing = false
            let done = await p.loadEarlier()
            check("retry after finish \(preparing)", done && !p.hasEarlierMessages && p.rawMessages == original && p.saved == 1)
        }
        for preparing in [false, true] {
            let p = Probe()
            p.rebuild(from: [tool, long])
            p.hasEarlierMessages = true
            p.pages = [page([user])]
            let fresh = [tool, long, row(4, "new", "user"), row(5, "reply")]
            if preparing { p.duringPrepare = { p.finish(page(fresh, earlier: true)) } }
            else { p.duringRead = { p.finish(page(fresh, earlier: true)) } }
            let done = await p.loadEarlier()
            check("finish keeps new tail \(preparing)", done && p.rawMessages == [user] + fresh && !p.hasEarlierMessages)
        }
        for preparing in [false, true] {
            let p = Probe()
            p.rebuild(from: [tool, long])
            p.hasEarlierMessages = true
            p.pages = [page([user])]
            if preparing { p.duringPrepare = { p.adoptSessionID("B") } }
            else { p.duringRead = { p.adoptSessionID("B") } }
            let done = await p.loadEarlier()
            check("rotation discards old page \(preparing)", !done && !p.isLoadingEarlier && p.saved == 0 && !p.rawMessages.contains(user))
        }
        do {
            let p = Probe()
            p.rebuild(from: [tool,long])
            p.hasEarlierMessages = true
            p.pages = [page([row(1,"other session","user")], sessionID: "other")]
            let done = await p.loadEarlier()
            check("foreign page never joins current rows", !done && p.rawMessages == [tool,long] && p.saved == 0 && p.hasEarlierMessages)
        }
        do {
            let p = Probe()
            p.rebuild(from: [tool,long])
            p.hasEarlierMessages = true
            p.pages = [page([tool, long], earlier: true), page([tool,long], earlier: true)]
            let first = await p.loadEarlier()
            check("drift keeps retry", !first && p.rawMessages == [tool,long] && p.hasEarlierMessages)
            p.pages = [page([user])]
            let retried = await p.loadEarlier()
            check("successful retry", retried && p.rawMessages == original && !p.hasEarlierMessages)
        }
        do {
            let p = Probe()
            p.rebuild(from: [tool,long])
            p.hasEarlierMessages = true
            p.pages = [page([row(7,"foreign")],earlier:true),page([row(1,"other prefix","user"),tool],sessionID:"other")]
            let result = await p.loadEarlier()
            check("second page rotation cannot leak", !result && p.hasEarlierMessages && p.rawMessages == [tool,long])
        }
        for preparing in [false,true] {
            let p = Probe(), q = Probe()
            let final = original + [row(4,"ask-2","user"),row(5,"answer-2")]
            p.rebuild(from: start)
            q.rebuild(from: original)
            q.pages = [page(final)]
            p.pages = [page(original),page(final),page(final)]
            if preparing { p.duringPrepare = { await q.refresh(); await p.refresh() } }
            else { p.duringRead = { await q.refresh(); await p.refresh() } }
            await p.reconnect()
            await p.refresh()
            check("pair recovers and replays once \(preparing)", p.rawMessages == final && q.rawMessages == final && p.items == q.items && p.saved == 1 && q.saved == 1)
        }
        if failed != 0 { exit(1) }
        print("history checks passed")
    }
}
"""

if __name__ == '__main__':
    unittest.main()
