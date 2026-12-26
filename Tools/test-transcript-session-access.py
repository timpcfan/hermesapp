"""Offline Mac probe. From the project root run python3 -IB Tools/test-transcript-session-access.py.
Reuse the refusal probe's real routing, workspace, two cache layers and original checks.
Only the requests, page sink and outstanding prefetch work are synthetic.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

workspace = Path('App/Model/BotWorkspace.swift').read_text()
start = workspace.index('    func loadMoreSessions()')
paging = workspace[start:workspace.index('    private func appendSessionsPage(', start)]
program = r"""
struct SessionPage {
    var sessions: [String] = []
    var hasMore = true
    func hasMore(offset: Int, limit: Int) -> Bool { true }
}
enum ProfileRows { static func tagged(_ rows: [String], home: String?) -> [String] { rows } }
extension BotConfiguration { var profileName: String? { nil } }
final class Request {
    var loading = false, appended = false, fallback = false
    var during = {}
    var failure: (any Error)?
    var calls: [String] = []
    func answer(_ route: String) throws -> SessionPage {
        calls.append(route)
        if route == "backend", fallback { throw GatewayRPCError(code: -32601, message: "unavailable") }
        during()
        if let failure { throw failure }
        return SessionPage()
    }
}
var request = Request()
extension HermesClient {
    func sessions(limit: Int, offset: Int) async throws -> SessionPage { try request.answer("legacy") }
}
extension BotRoster {
    enum Archived { case exclude }
    var boardClient: BotRoster { self }
    var backendClient: BotRoster { self }
    func profileSessions(archived: Archived, limit: Int, offset: Int) async throws -> SessionPage {
        try request.answer("profile")
    }
    func sessionPage(limit: Int, offset: Int, profile: String?) async throws -> SessionPage {
        try request.answer("backend")
    }
}
extension BotWorkspace {
    var hasMoreSessions: Bool { true }
    var listsEveryProfile: Bool { false }
    var backendProfile: String? { nil }
    var isLoadingSessions: Bool {
        get { request.loading }
        set { request.loading = newValue }
    }
    func appendSessionsPage(_ page: SessionPage, pageSize: Int, generation: Int, offset: Int) {
        request.appended = true
    }
    func track(_ job: Task<Void, Never>) { prefetchTasks[UUID()] = job; prefetched.insert("C") }
    var tracking: Bool { !prefetchTasks.isEmpty && prefetched.contains("C") }
""" + paging + r"""
}
func pageCase(_ label: String, fallback: Bool = false, backend: Bool = false, error: (any Error)?,
              stale: Bool = false, reconnect: Bool = false, disconnect: Bool = false, deny: Bool) async {
    let before = failures
    request = Request()
    let w = BotWorkspace(), app = AppModel(), left = WindowRouter(), right = WindowRouter()
    w.app = app
    app.add(left); app.add(right)
    w.bot.baseURL = "fixture"
    w.client = HermesClient(baseURL: "fixture", apiKey: "synthetic")
    request.fallback = fallback
    if fallback || backend { w.roster!.workspace = w; w.roster!.open(1) }
    else { w.bot.backend = nil; w.roster = nil; w.change(.online(version: nil)) }
    w.currentList()
    let a = ConversationModel(w, "A"), b = ConversationModel(w, "B")
    w.put(a); w.put(b)
    let job = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
    defer {
        job.cancel(); request = Request()
        left.transcriptWarmStore.tearDown(); right.transcriptWarmStore.tearDown()
        withExtendedLifetime((w, app)) {}
    }
    var mounts: [Mount] = []
    func prepare() {
        mounts = [Mount(left, a), Mount(right, a), Mount(left, b), Mount(right, b)]
        w.track(job)
        precondition(pool.charged == 2 * unit && w.tracking)
    }
    if stale {
        if reconnect { w.sessionsFailure(.unauthorized) }
        request.during = {
            if !reconnect { w.update(bot: w.bot, apiKey: "replacement", keyChanged: false, accessChanged: true) }
            if fallback || backend { w.roster!.installSynthetic(2) } else { w.legacyReply(quietly: false) {} }
            w.currentList()
            prepare()
        }
    } else { prepare() }
    if disconnect {
        w.client = nil
        request.during = { w.roster!.disconnect() }
    }
    request.failure = error
    await w.loadMoreSessions()
    check(request.calls == (fallback ? ["backend", "legacy"] : [backend ? "backend" : "legacy"]), label + " route")
    check(request.appended == (error == nil && !stale), label + " page")
    check(TranscriptRefusal.blocks(w.id) == deny && job.isCancelled == deny && w.tracking != deny, label + " refusal")
    check(pool.charged == (deny ? 0 : 2 * unit), label + " residency")
    check(mounts.count == 4 && mounts.allSatisfy {
        $0.current != deny && ($0.decision.restore != nil) != deny && $0.save() != deny
    }, label + " both windows")
    print(before == failures ? "PASS" : "FAIL", label, "fallback", fallback)
}
for fallback in [false, true] {
    await pageCase("401", fallback: fallback, error: HermesError.unauthorized, deny: true)
    await pageCase("stale 401", fallback: fallback, error: HermesError.unauthorized, stale: true, deny: false)
    await pageCase("503", fallback: fallback, error: unavailable, deny: false)
    await pageCase("success", fallback: fallback, error: nil, deny: false)
    await pageCase("stale success", fallback: fallback, error: nil, stale: true, deny: false)
}
await pageCase("legacy reauthorized", error: HermesError.unauthorized, stale: true, reconnect: true, deny: false)
await pageCase("backend 401", backend: true, error: BackendClient.Failure.signInRequired, deny: true)
await pageCase("stale backend 401", backend: true, error: BackendClient.Failure.signInRequired, stale: true, deny: false)
await pageCase("backend 403", backend: true, error: BackendClient.Failure.http(403, nil), deny: true)
await pageCase("backend access", backend: true, error: HermesError.accessRefused(host: "fixture", .signInExpired), deny: true)
await pageCase("backend 503", backend: true, error: BackendClient.Failure.http(503, nil), deny: false)
await pageCase("disconnect during 503", backend: true, error: BackendClient.Failure.http(503, nil), disconnect: true, deny: false)
await pageCase("disconnect during 401", backend: true, error: BackendClient.Failure.signInRequired, disconnect: true, deny: true)
print("session access failures", failures)
if failures != 0 { exit(1) }
"""
with tempfile.TemporaryDirectory(prefix='session-access-') as folder:
    subprocess.run([sys.executable, '-IB', 'Tools/test-transcript-refusal.py', folder, '.', '--emit'], check=True)
    source, binary = Path(folder)/'main.swift', Path(folder)/'probe'
    source.write_text(source.read_text() + '\n' + program)
    subprocess.run(['swiftc', '-j', '1', '-swift-version', '6', '-default-isolation', 'MainActor',
                    '-warnings-as-errors', str(source), '-o', str(binary)], check=True)
    raise SystemExit(subprocess.run([str(binary)]).returncode)
