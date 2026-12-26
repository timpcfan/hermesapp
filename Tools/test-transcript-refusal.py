"""Offline Mac regression probe. From the checkout root run
python3 -I Tools/test-transcript-refusal.py OUTPUT [SOURCE_ROOT]
with a new output directory. The optional root selects the app under test.
No processes other than swiftc and the synthetic probe, no UI, pressure sources or I/O clients.
"""
import os
from pathlib import Path
import subprocess
import sys
import textwrap

out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)
root = Path(sys.argv[2]) if len(sys.argv) > 2 else Path.cwd()
lib = root / "Packages/HermesKit/Sources/HermesKit"
workspace = (root / "App/Model/BotWorkspace.swift").read_text()
roster = (root / "App/Model/BotRoster.swift").read_text()
router = (root / "App/Model/WindowRouter.swift").read_text()
app = (root / "App/Model/AppModel.swift").read_text()
tests = Path("Packages/HermesKit/Tests/HermesKitTests/TranscriptOwnershipTests.swift").read_text()


def section(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i + len(start))]


def member(text, start):
    return section(text, "    " + start, "\n    }") + "\n    }"


def fixture(name):
    block = section(tests, 'private static let ' + name + ' = #"""\n', '    """#')
    return textwrap.dedent(block.split("\n", 1)[1])


def without_log(text):
    return "\n".join(line for line in text.splitlines() if "ConnectionLog.logger" not in line)


def cache_source():
    # Replace OS pressure subscriptions and footprint reads with a fixed zero delta.
    start = router.rindex("#if os(macOS)", 0, router.index("final class TranscriptWarmStore {"))
    code = router[start:]
    code = code.replace(section(code, "        let source = DispatchSource.", "\n    }"),
                        "        Self.windows.add(self)" if "Self.windows.add(self)" in code else "")
    code = code.replace(section(code, "    private let pressure:", "\n}\n"),
                        "    static func footprint() -> Int? { 0 }")
    transcript = (lib / "Transcript/Transcript.swift").read_text()
    return "\n".join([transcript[transcript.index("public enum TranscriptWindow {"):],
                      (lib / "Transcript/TranscriptWarmCache.swift").read_text(),
                      (lib / "Transcript/TranscriptPageBudget.swift").read_text(), code])


fixtures = fixture("fixtures").replace("enum HermesError: Equatable {",
                                      "enum HermesError: Error, Equatable {\n    case invalidResponse(String), rateLimited")
fixtures = fixtures.replace(section(fixtures, "final class BotRoster {", "struct BotStore"), "")
owner = fixture("owner").replace("@MainActor final class BotWorkspace", "@MainActor @Observable final class BotWorkspace")
owner = owner.replace(", client: HermesClient?", "\n    var client: HermesClient?")
owner = owner.replace("lazy var draft", "@ObservationIgnored lazy var draft")
# Keep the original setters, equality checks, callback and derived connectivity. Give the
# test one explicit socket identifier per successful handshake, independent of roster state.
socket = """
@MainActor @Observable final class BotRoster {
    weak var workspace: BotWorkspace?
    var socket: Int?
    var isPaused = false
    var version: String?
    var hasLoaded = false
    func resumeConnectedWaiters() {}
""" + member(roster, "enum State:") + "\n" + without_log(member(roster, "private(set) var state:")) + """
    var isSignInRequired: Bool { state.isSignInRequired }
""" + section(roster, "    var isConnected: Bool", "\n") + """
    func open(_ id: Int) {
        precondition(socket == nil)
        socket = id
        state = .online(version: version)
    }
    func disconnect() { socket = nil; isPaused = false; state = .idle }
    func connecting() { state = .connecting }
    func reject() { socket = nil; state = .signInRequired(nil) }
    func replacementRefused() { state = .signInRequired(nil) }
    func retryNow() {}
    func connectIfNeeded(quietly: Bool) {}
    func failedRead() {
        precondition(socket != nil)
""" + section(roster, "if !hasLoaded {\n                state = .failed", "\n        }\n    }").replace(
    "Self.describe(error, host: link.url.host())", '"first read failed"') + """
    }
    func listReply() {
        hasLoaded = true
""" + section(roster, "        if socket != nil, !state.isOnline { state = .online", "\n") + """
    }
    func versionReply() {
""" + section(roster, "            if self.state.isOnline { self.state = .online(version: status.version)", "\n").replace(
    "status.version", '"new"') + """
    }
}
"""
cap = (lib / "Networking/BackendCapabilities.swift").read_text()
backend = (lib / "Networking/BackendClient.swift").read_text()
routing = """
public enum BackendDomain: String { case sessions; var supportsLegacyFallback: Bool { true } }
struct GatewayRPCError: Error { let code: Int, message: String }
enum BackendClient {
    static func isSlowAnswer(_ error: any Error) -> Bool { false }
    static func isUnroutedPath(_ detail: String) -> Bool { false }
""" + section(backend, "    public enum Failure: Error", "        public var errorDescription:") + """
        public var errorDescription: String? { "fixture" }
    }
}
""" + section(cap, "public enum BackendDomainProbe:", "public enum BackendTransport:") + """
enum BackendCapabilities {
""" + section(cap, "    public enum Failure: Error", "        public var errorDescription:") + """
        public var errorDescription: String? { "fixture" }
    }
""" + member(cap, "public static func decide(") + "\n" + member(cap, "public static func classifyProbe(") + """
}
"""
refresh = member(workspace, "func refreshSessions()")
on_failure = section(refresh, "                guard requestAccess == sessionsAccess else { return }\n                switch recordBackendFailure(", "\n            }")
# No dual-configured records in this fixture, so omit the branch that would call a client.
on_failure = on_failure.replace(section(on_failure, "                case .legacy where", "                case .missing:"), "")
connection = without_log(section(workspace, "    let imageStore:", "    private(set) var capabilities:").split("\n", 1)[1])
connect = member(workspace, "private func performConnect(")
# A synchronous interleaving at the real await. No other connect can run while this one
# is in flight. A sessions refresh can complete independently.
replies = """
    var hasFetchedSessions = false
    var listPaging = ChatListPaging()
    var domainProbes = [BackendDomain: BackendDomainProbe]()
    var hasLegacyAPIKey: Bool { client != nil }
    func backendFailure(_ status: Int) {
        let error: BackendClient.Failure = status == 401 ? .signInRequired : .http(status, nil)
""" + textwrap.indent(textwrap.dedent(on_failure), "        ") + """
    }
    func sessionsFailure(_ failure: HermesError) {
        failSessionsRefresh(with: failure, rawError: failure)
    }
    func sessionsReply(_ generation: Int) {
""" + section(workspace, "        guard listPaging.accepts(generation) else { return }", "\n") + """
        hasFetchedSessions = true
""" + section(workspace, "        if case .failed = connection { connection = .online", "\n") + """
    }
    func projectExisting(_ quietly: Bool) {
""" + section(connect, "        if bot.backend != nil, let roster {", "        guard let endpoint") + """
    }
    func legacyReply(quietly: Bool, during: () -> Void) {
        let endpoint = bot.baseURL!, status = Reply(), features = Reply()
        precondition(endpoint == "fixture")
""" + section(connect, "        if !connection.isOnline,", "        do {") + """
        during()
""" + section(connect, "            guard requestAccess == sessionsAccess", "            LaunchTrace.mark(") + """
    }
"""
paging = (lib / "Inbox/ProfileRows.swift").read_text()
common = section(fixture("scenarios"), "let pool =", "func exercise(")
code = "\n".join([
    fixtures, section(app, "    func invalidateWarmTranscript(workspaceID:", "    #endif"), "}", routing,
    socket, section(paging, "public struct ChatListPaging:", "\n}") + "\n}",
    owner, member(workspace, "enum Connection:"), connection, member(workspace, "func rosterStateChanged("),
    section(workspace, "    var hasBackendSession:", "    var hasLegacyAPIKey:"),
    member(workspace, "func loadedConversation(forKey"), member(workspace, "private func hold("),
    member(workspace, "func recordBackendFailure("), member(workspace, "func route("),
    member(workspace, "private func sessionsRouteError("), member(workspace, "private func sessionsError("),
    member(workspace, "func missingDetail("),
    member(workspace, "private func failSessionsRefresh("), replies, "}", cache_source(), common
])

code += r"""
let mib = 1024 * 1024
check(pool.limit == 1536 * mib && pool.charged == 0, "shared budget")
let unavailable = HermesError.server(status: 503, code: nil, message: nil)
let offline = HermesError.unreachable(host: "fixture", reason: .offline)
extension TranscriptPageDeck { var parkedCount: Int { parked.count } }

func run(_ name: String, legacy: Bool = false, allowed: Bool = false,
         event: (BotWorkspace, BotRoster) -> Void) {
    let initial = failures
    let owner = BotWorkspace(), peer = BotWorkspace(), app = AppModel()
    let left = WindowRouter(), right = WindowRouter(), waiting = WindowRouter(), other = WindowRouter()
    defer {
        for win in [left, right, waiting, other] { win.transcriptWarmStore.tearDown() }
        check(pool.charged == 0, name + " release")
        withExtendedLifetime((owner, peer, app)) {}
    }
    owner.app = app
    peer.app = app
    for win in [left, right, other] { app.add(win) }
    let r = owner.roster!
    if legacy {
        owner.bot.backend = nil
        owner.bot.baseURL = "fixture"
        owner.roster = nil
    } else {
        r.workspace = owner
        r.open(1)
    }
    let a = ConversationModel(owner, "A"), b = ConversationModel(owner, "B")
    let x = ConversationModel(peer, "A"), y = ConversationModel(peer, "B")
    owner.put(a); owner.put(b); peer.put(x); peer.put(y)
    let foreign = Mount(other, x)
    _ = Mount(other, y)
    _ = Mount(left, a)
    let old = Mount(left, b), sibling = Mount(right, a)
    let pending = waiting.transcriptWarmStore
    let key = TranscriptWarmKey(windowID: waiting.windowID, workspaceID: owner.id, conversationKey: "A")
    let early = pending.activate(key)
    check(pool.charged == 2 * unit && foreign.decision.restore != nil, name + " precondition")
    if !allowed {
        withObservationTracking {
            _ = old.store.pages.parkedCount
        } onChange: {
            MainActor.assumeIsolated {
                owner.notifications += 1
                check(!sibling.save() && sibling.decision.restore == nil, name + " sibling during removal")
            }
        }
    }
    event(owner, r)
    check(allowed || owner.notifications == 1, name + " synchronous removal")
    let valid = [old.current, old.save(), sibling.current, sibling.save(),
                 pending.save(sibling.snapshot, for: key, generation: early)].allSatisfy { !$0 }
    check(allowed || valid, name + " pre-denial cross-window generations")
    check(pool.charged == (allowed ? 2 : 1) * unit, name + " immediate charge")
    let mount = Mount(left, a, attemptOnly: true)
    let fresh = pending.activate(key)
    let wrote = mount.save()
    let cross = pending.save(mount.snapshot, for: key, generation: fresh)
    let hit = mount.decision.restore != nil
    let active = mount.current && mount.store.isActive(generation: mount.generation)
    let state = owner.connection
    owner.change(.failed(offline))
    let offlineSave = mount.save()
    let offlineHit = mount.decision.restore != nil
    owner.change(.failed(unavailable))
    let late = mount.save()
    let after = mount.decision.restore != nil
    let deck = mount.store.pages
    let offered = deck.visible(b, workspace: owner.id).contains { $0 === a }
    deck.select(b, workspace: owner.id, window: left.windowID)
    let resident = deck.visible(b, workspace: owner.id).contains { $0 === a }
    let charge = pool.charged - unit
    print("TRACE", name, "state", state, "socket", r.socket ?? 0, "oldBlocked", valid,
          "gen", mount.generation, "active", active, "save", wrote, "lookup", hit, "cross", cross,
          "offline-save/restore", offlineSave, offlineHit,
          "503-save/restore", late, after, "L1-offered/resident", offered, resident, "MiB", charge / mib)
    check([active, wrote, hit, cross, offlineSave, offlineHit, late, after, offered, resident].allSatisfy { $0 == allowed }
          && charge == (allowed ? unit : 0), name + " access")
    check(foreign.current && foreign.save() && foreign.decision.restore != nil, name + " unrelated workspace")
    if !allowed {
        if legacy {
            owner.legacyReply(quietly: false) {}
        } else {
            r.disconnect(); r.connecting(); r.open(2)
        }
        check(!old.save() && !sibling.save() && !mount.save() && !mount.current &&
              !pending.save(mount.snapshot, for: key, generation: fresh), name + " stale after reconnect")
        let restored = Mount(left, a)
        check(restored.decision.restore != nil, name + " authorized")
        deck.select(b, workspace: owner.id, window: left.windowID)
        check(pool.charged == 2 * unit, name + " re-admit after reconnect")
    }
    print(initial == failures ? "PASS" : "FAIL", name)
}

for status in [401, 403] {
    run("same-\(status)") { w, _ in w.backendFailure(status) }
    run("project-\(status)") { w, r in
        w.backendFailure(status); w.projectExisting(false); r.versionReply()
    }
    run("old-list-\(status)") { w, _ in
        _ = w.listPaging.beginRefresh()
        let second = w.listPaging.beginRefresh()
        w.backendFailure(status); w.sessionsReply(second)
    }
    run("first-read-failed-\(status)") { w, r in
        w.backendFailure(status); r.failedRead()
        check(r.socket == 1 && !w.hasBackendSession, "retained but no longer online")
    }
    run("same-socket-recovered-\(status)") { w, r in
        w.backendFailure(status); r.failedRead(); r.listReply()
        check(r.socket == 1 && w.hasBackendSession, "same socket came online")
    }
}
run("refusal-after-failed-read") { w, r in
    r.failedRead(); w.backendFailure(401); r.listReply()
}
run("refused-replacement") { _, r in
    r.replacementRefused(); r.listReply()
    check(r.socket == 1, "other socket was not installed")
}
run("loaded-backend-403") { w, _ in
    w.sessionsReply(w.listPaging.beginRefresh())
    let label = w.connection
    w.backendFailure(403)
    check(w.connection == label, "keep the existing connection label")
}
run("loaded-legacy-unauthorized", legacy: true) { w, _ in
    w.legacyReply(quietly: false) {}
    w.sessionsReply(w.listPaging.beginRefresh())
    let label = w.connection
    w.sessionsFailure(.unauthorized)
    check(w.connection == label, "keep the existing connection label")
}
run("loaded-backend-503", allowed: true) { w, _ in
    w.sessionsReply(w.listPaging.beginRefresh())
    w.backendFailure(503)
}
run("sign-in-required") { w, r in
    r.reject(); w.change(.failed(.offline)); w.change(.failed(.keychainUnavailable))
    w.change(.online(version: nil)); w.rosterStateChanged(.online(version: "stale"))
}
run("legacy-no-reconnect", legacy: true) { w, _ in
    w.sessionsFailure(.unauthorized); w.change(.failed(.offline))
}
run("legacy-preexisting-request", legacy: true) { w, _ in
    w.legacyReply(quietly: true) { w.sessionsFailure(.unauthorized) }
}
for quiet in [false, true] {
    for repeated in [false, true] {
        run("legacy-quiet-\(quiet)-equal-\(repeated)", legacy: true) { w, _ in
            w.sessionsFailure(.unauthorized)
            w.legacyReply(quietly: quiet) {
                check(w.connection == (quiet ? .failed(.unauthorized) : .connecting), "quiet retry state")
                w.sessionsFailure(repeated ? .unauthorized : .missingAPIKey)
            }
        }
    }
}
for (name, error) in [("offline", HermesError.offline), ("503", unavailable), ("key-unavailable", .keychainUnavailable)] {
    run(name, allowed: true) { w, _ in w.change(.failed(error)) }
}
func reconnectWhileShowingOnline() {
    let owner = BotWorkspace(), window = WindowRouter()
    let r = owner.roster!, a = ConversationModel(owner, "A")
    defer { window.transcriptWarmStore.tearDown(); withExtendedLifetime(owner) {} }
    owner.put(a)
    r.workspace = owner
    r.open(1)
    owner.backendFailure(401)
    owner.projectExisting(false)
    check(owner.connection.isOnline && !Mount(window, a, attemptOnly: true).save(), "reprojection")
    r.disconnect(); r.connecting()
    check(!Mount(window, a, attemptOnly: true).save(), "reconnecting")
    r.open(2)
    let fresh = Mount(window, a, attemptOnly: true)
    let ok = fresh.save() && fresh.decision.restore != nil
    print("TRACE projected-online then reconnect", r.socket ?? 0, "save/restore", ok)
    check(ok, "real reconnect while showing online")
}
reconnectWhileShowingOnline()
func releaseOwner() {
    let window = WindowRouter()
    weak var released: BotWorkspace?
    func capture() -> (Mount, ConversationModel, ConversationModel) {
        let owner = BotWorkspace()
        released = owner
        let a = ConversationModel(owner, "A")
        owner.put(a)
        let mount = Mount(window, a)
        owner.change(.failed(.unauthorized))
        return (mount, a, ConversationModel(owner, "B"))
    }
    let (old, a, b) = capture()
    check(released == nil && !old.current && !old.save() && old.decision.restore == nil, "owner deallocated")
    // Diagnostic only. A view holding the old workspace could not outlive it.
    let deck = old.store.pages
    deck.select(a, workspace: old.key.workspaceID, window: window.windowID)
    let direct = old.store.activate(old.key)
    let saved = old.store.save(old.snapshot, for: old.key, generation: direct)
    deck.select(b, workspace: old.key.workspaceID, window: window.windowID)
    check(pool.charged == 0 && !old.save(), "orphan L1 or stale save")
    print("DIAGNOSTIC orphan key-only activation", direct, "newSave", saved, "newHit", old.decision.restore != nil,
          "oldSave", old.save(), "MiB", pool.charged / mib)
    old.store.tearDown()
}
releaseOwner()
print("refusal failures", failures)
"""
# The fixture records the authorization in force for each outstanding beginRefresh.
# A success closes its own request. A delayed failure completes the oldest outstanding one.
# All responses, socket identities and interleavings are local.
code = code.replace('    var listPaging = ChatListPaging()', '''    var pendingRefreshes: [Int: UUID] = [:]
    var listPaging = ChatListPaging() {
        didSet { pendingRefreshes[listPaging.generation] = sessionsAccess }
    }''')
code = code.replace('    func sessionsReply(_ generation: Int) {',
                    '    func sessionsReply(_ generation: Int) {\n        pendingRefreshes[generation] = nil')
code = code.replace('    func backendFailure(_ status: Int) {', '''    func backendFailure(_ status: Int) {
        let requestAccess = pendingRefreshes.keys.min().flatMap { pendingRefreshes.removeValue(forKey: $0) } ?? sessionsAccess''')
err = (lib / 'Networking/HermesError.swift').read_text()
code = code.replace('accessRefused(host: String, String)', 'accessRefused(host: String, AccessRefusal), gatewayRestarting')
code = code.replace('    static func footprint() -> Int? { 0 }', '    static var sampled: Int? = 0\n    static func footprint() -> Int? { sampled }')
installation = section(roster, '            self.socket = socket\n', '            promptHistoryEpoch')
code = code.replace('        socket = id\n', '        let socket = id\n' + installation)
code += '\n'.join([
    'nonisolated enum AccessRefusal: Sendable, Equatable { case signInExpired,tokenRejected,certificateNeeded,certificateRejected,certificateExpired }',
    'extension HermesError {', member(err, 'public var accessRefusal:'), member(err, 'public var isTransient:'),
    member(err, 'public var keepsChecking:'), member(err, 'public var waitsForAccess:'), '}',
    'extension BotWorkspace {',
    section(workspace,'    func update(\n','            closeSelection()'), '        }\n    }',
    member(workspace, 'func recordBackendSuccess('), member(workspace, 'private func showUnavailableSessionsRoute('),
    '    func disconnectedRefresh() {\n        let _ = listPaging.beginRefresh()\n        switch route(.sessions) {',
    refresh[refresh.rindex('        case .needsSignIn:'):refresh.rindex('        }\n    }')],
    '        default: preconditionFailure()\n        }\n    }',
    '    func currentList() {\n        recordBackendSuccess(for: .sessions)\n        sessionsReply(listPaging.beginRefresh())\n    }',
    '    var refusalToken: UUID? { transcriptRefusal?.id }\n}',
    'extension BotStore { func missingKey(for b: BotConfiguration) -> HermesError { .missingAPIKey } }',
    'extension BotRoster {',
    '    func pauseSynthetic() {\n        precondition(socket != nil)',
    section(member(roster,'private func pause()'), '        self.socket = nil', '\n'),
    section(member(roster,'private func pause()'), '        if state.isOnline { isPaused = true }','\n'), '    }',
    '    func installSynthetic(_ socket: Int) {', installation,
    section(roster,'            state = .online(version: version)', '\n'),
    section(roster,'        if isPaused { isPaused = false }','\n'), '    }',
    '    var allConversations: [ConversationModel] { [] }',
    '    static func describe(_ error: HermesError) -> String { "access expired" }',
    member(roster, 'private func waitForAccess(').replace('private func', 'func'),
    '    func failAccess(_ error: any Error) {',
    section(roster,'        if let refusal = error as? HermesError, refusal.waitsForAccess {','\n        }'),
    '        }\n        preconditionFailure()\n    }\n}',
    'extension ConversationModel { func botChatWaitsForSignIn() {} }',
    'extension TranscriptPageDeck { var parkedNames: [String] { parked.map { $0.key.conversationKey } } }',
    'extension TranscriptWarmStore {',
    '    var slots: Int { cache.occupiedSlots }',
    '    var names: [String] { cache.cachedKeys.map { $0.conversationKey } }',
    '    func pressure(critical: Bool) { cache.evictForMemoryPressure(keepingActive: !critical) }\n}', ''
])
# Append the F8 scenarios with their original checks, including stale writes before registration.
code += r"""
func scenario(_ label:String, expectAccess:Bool, _ events:(BotWorkspace,BotRoster)->Void) {
    let owner=BotWorkspace(), app=AppModel(), left=WindowRouter(), right=WindowRouter()
    owner.app=app
    app.add(left); app.add(right)
    let r=owner.roster!
    r.workspace=owner; r.open(1); owner.currentList()
    let a=ConversationModel(owner,"A"), b=ConversationModel(owner,"B")
    owner.put(a); owner.put(b)
    let hidden=Mount(left,a), front=Mount(left,b), peer=Mount(right,b)
    _=Mount(right,a)
    precondition(pool.charged==2*unit)
    events(owner,r)
    let charge=pool.charged/mib
    let preHit=hidden.decision.restore != nil
    let stale=front.save() && peer.save()
    let another=Mount(right,b,attemptOnly:true)
    let restored=another.save() && another.decision.restore != nil
    _=Mount(right,a,attemptOnly:true)
    let parked=another.store.pages.parkedNames.contains("B")
    print("TRACE",label,"socket",r.socket ?? 0,"paused",r.isPaused,"label",owner.connection,"blocked",TranscriptRefusal.blocks(owner.id),"oldHit",preHit,"oldBothWrite",stale,"preMiB",charge,"newGen",another.generation,"newL2",restored,"newL1",parked)
    check(restored==expectAccess && parked==expectAccess,label)
    left.transcriptWarmStore.tearDown(); right.transcriptWarmStore.tearDown()
    precondition(pool.charged==0)
    withExtendedLifetime((app,owner)) {}
}
scenario("plain-disconnect",expectAccess:true) { _,r in r.disconnect();r.connecting() }
scenario("offline-poll-no-http",expectAccess:true) { w,r in
    r.disconnect();r.connecting()
    precondition(w.route(.sessions) == .needsSignIn)
    w.disconnectedRefresh()
}
scenario("offline-poll-reconnect",expectAccess:true) { w,r in
    r.disconnect();r.connecting();w.disconnectedRefresh();r.open(2);w.currentList()
}
scenario("socket-access-expired",expectAccess:false) { _,r in
    r.disconnect();r.connecting();r.failAccess(HermesError.accessRefused(host:"fixture",.signInExpired))
}
scenario("same-error-workspace",expectAccess:false) { w,_ in
    w.sessionsFailure(.accessRefused(host:"fixture",.signInExpired))
}
for status in [401,403] {
    scenario("old-socket-list-\(status)",expectAccess:false) { w,r in
        w.backendFailure(status);r.listReply();w.currentList()
    }
    scenario("real-relogin-\(status)",expectAccess:true) { w,r in
        w.backendFailure(status);r.disconnect();r.connecting();r.open(2);w.currentList()
    }
    scenario("stale-error-after-relogin-\(status)",expectAccess:true) { w,r in
        let old=w.listPaging.beginRefresh()
        w.update(bot:w.bot,apiKey:nil,keyChanged:false,backendSignInChanged:true)
        r.disconnect();r.connecting();r.open(2);w.currentList()
        precondition(!w.listPaging.accepts(old) && w.refusalToken==nil)
        w.backendFailure(status)
        w.currentList()
    }
}
for pause in [false,true] {
    scenario("fresh-socket-403-pause-\(pause)",expectAccess:true) { w,r in
        w.backendFailure(403)
        if pause {r.pauseSynthetic()}
        r.installSynthetic(2)
        w.currentList(); r.listReply(); r.versionReply(); w.projectExisting(true)
        precondition(r.isConnected && r.socket==2 && !r.isPaused)
    }
}
scenario("first-roster-read-then-offline-poll",expectAccess:true) { w,r in
    r.failedRead();w.disconnectedRefresh();r.listReply();w.currentList()
}
func legacy(_ second:HermesError) {
    let w=BotWorkspace()
    w.bot.backend=nil;w.bot.baseURL="fixture";w.roster=nil
    w.sessionsFailure(.unauthorized)
    let token=w.refusalToken!
    w.legacyReply(quietly:true) {
        precondition(w.connection == .failed(.unauthorized))
        w.sessionsFailure(second)
    }
    let changed=w.refusalToken != nil && w.refusalToken != token
    print("TOKEN",second,"rotated",changed,"lateSuccessBlocked",TranscriptRefusal.blocks(w.id))
    check(changed && TranscriptRefusal.blocks(w.id),"legacy-denied")
    w.change(.failed(offline))
    precondition(TranscriptRefusal.blocks(w.id))
    w.legacyReply(quietly:true){}
    precondition(!TranscriptRefusal.blocks(w.id))
}
legacy(.unauthorized)
legacy(.server(status:401,code:nil,message:nil))
legacy(.server(status:403,code:nil,message:nil))
func changeAccess(_ early:Bool){
    let w=BotWorkspace(), app=AppModel(), win=WindowRouter()
    w.app=app
    if !early {app.add(win)}
    let a=ConversationModel(w,"A"), b=ConversationModel(w,"B")
    w.put(a);w.put(b)
    let old=Mount(win,a)
    w.update(bot:w.bot,apiKey:nil,keyChanged:false,accessChanged:true)
    if early {app.add(win)}
    let saved=old.save(), hit=old.decision.restore != nil
    _=Mount(win,b)
    print("ACCESS early",early,"oldSave",saved,"oldRestore",hit,"parked",old.store.pages.parkedNames)
    check(!saved && !hit && pool.charged==0,"access-change-early-\(early)")
    old.store.tearDown()
    withExtendedLifetime((w,app)) {}
}
changeAccess(false);changeAccess(true)
func aligned(_ status: Int) {
    let w=BotWorkspace(), app=AppModel(), owner=BotWorkspace()
    let x=WindowRouter(),y=WindowRouter(),z=WindowRouter()
    w.app=app;owner.app=app
    for win in [x,y,z] {app.add(win)}
    let a=ConversationModel(w,"A"),b=ConversationModel(w,"B")
    w.put(a);w.put(b)
    let aa=ConversationModel(owner,"A"),bb=ConversationModel(owner,"B")
    owner.put(aa);owner.put(bb)
    let roster=w.roster!
    roster.workspace=w;roster.open(1);w.currentList()
    let p=Mount(z,aa),_=Mount(z,bb)
    let l=Mount(x,a),rr=Mount(y,a),l2=Mount(x,b),rr2=Mount(y,b)
    let before=pool.charged/mib
    if status==0 {
        roster.disconnect();roster.connecting()
        roster.failAccess(HermesError.accessRefused(host:"fixture",.tokenRejected))
    } else { w.backendFailure(status) }
    let after=pool.charged/mib
    let restore=[l,rr].map{$0.decision.restore != nil}
    let writes=[l2,rr2].map{$0.save()}
    l.store.tearDown()
    let afterClose=pool.charged/mib
    print("ALIGNED",status,"MiB",before,after,afterClose,"restore",restore,"write",writes,"peer",p.current)
    check(before==450 && after==150 && afterClose==150 && restore==[false,false] && writes==[false,false] && p.current,"aligned-\(status)")
    roster.disconnect();roster.connecting();roster.open(2);w.currentList()
    let m=Mount(y,a,attemptOnly:true)
    check(m.save() && !rr.save() && !l.save() && l.store.activate(l.key)==0,"only open new generation")
    p.store.tearDown();m.store.tearDown()
    precondition(pool.charged==0)
    withExtendedLifetime((owner,w,app)) {}
}
aligned(401);aligned(403);aligned(0)
func activationGap(_ denial:Bool) {
    let w=BotWorkspace(),win=WindowRouter(),app=AppModel()
    w.app=app
    let a=ConversationModel(w,"A"),b=ConversationModel(w,"B")
    w.put(a);w.put(b)
    let store=win.transcriptWarmStore
    let key=TranscriptWarmKey(windowID:win.windowID,workspaceID:w.id,conversationKey:"A")
    let gen=store.activate(key)
    if denial {w.sessionsFailure(.unauthorized)}
    w.update(bot:w.bot,apiKey:nil,keyChanged:false,accessChanged:true)
    w.roster!.workspace=w;w.roster!.connecting();w.roster!.open(2)
    app.add(win)
    store.pages.select(a,workspace:w.id,window:win.windowID)
    let other=WindowRouter(), reference=Mount(other,a)
    let save=store.save(reference.snapshot,for:key,generation:gen)
    store.pages.select(b,workspace:w.id,window:win.windowID)
    print("ACTIVATE-GAP denial",denial,"staleWrite",save,"MiB",pool.charged/mib)
    check(!save && pool.charged==0,"pre-registration-\(denial)")
    reference.store.tearDown();store.tearDown()
    withExtendedLifetime((w,app)) {}
}
activationGap(true);activationGap(false)
func legacyAccessChange() {
    let w=BotWorkspace(), app=AppModel(), win=WindowRouter()
    w.app=app;app.add(win)
    w.bot.baseURL="fixture";w.bot.backend=nil;w.roster=nil
    let m=ConversationModel(w,"A")
    w.put(m)
    let old=Mount(win,m)
    w.sessionsFailure(.unauthorized)
    let first=w.refusalToken
    w.legacyReply(quietly:true) {
        w.update(bot:w.bot,apiKey:"synthetic",keyChanged:false,accessChanged:true)
    }
    w.sessionsReply(w.listPaging.beginRefresh())
    let stillDenied=TranscriptRefusal.blocks(w.id)
    let mid=Mount(win,m,attemptOnly:true)
    let rotated=first != w.refusalToken
    w.legacyReply(quietly:false) {}
    let new=Mount(win,m,attemptOnly:true)
    print("LEGACY-ACCESS tokenRotated",rotated,"blockedAfterOld",stillDenied,"explicitFresh",new.save())
    check(rotated && stillDenied && mid.generation==0 && !old.save() && new.current && new.decision.restore != nil,"legacy changed during capabilities")
    old.store.tearDown()
    withExtendedLifetime((w,app)) {}
}
legacyAccessChange()

print("TOTAL expectation failures",failures)
if failures != 0 { exit(1) }
"""

source = out / "main.swift"
source.write_text(code)
if "--emit" in sys.argv:
    sys.exit(0)
binary = out / "probe"
cmd = [os.getenv("SWIFTC", "swiftc"), "-j", "1", "-swift-version", "6", "-strict-concurrency=complete",
       "-default-isolation", "MainActor", "-warnings-as-errors", "-module-cache-path",
       str(Path(os.environ.get("TMPDIR", out)) / "swift-cache"), str(source), "-o", str(binary)]
print("compile", *cmd, flush=True)
if subprocess.run(cmd).returncode:
    sys.exit(2)
print("compile OK", flush=True)
sys.exit(subprocess.run([str(binary)]).returncode)
