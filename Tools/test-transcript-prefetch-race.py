"""From the project root run python3 -IB Tools/test-transcript-prefetch-race.py.
Compile the real cache and workspace prefetch. Use a private directory and a suspended
in-process transport so late responses can be released in a deterministic order.
"""
from pathlib import Path
import subprocess
import tempfile

cache = Path('App/Model/TranscriptCache.swift').read_text()
workspace = Path('App/Model/BotWorkspace.swift').read_text()


def member(signature):
    start = workspace.index('    ' + signature)
    return workspace[start:workspace.index('\n    }', start) + 6]


job = member('private func prefetchRecent()')
job = job.replace('guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }', '')
job = job.replace('try? await Task.sleep(for: .seconds(2))', 'await Task.yield()')
job = job.replace('Task(priority: .utility) { [weak self] in',
                  'Task(priority: .utility) { [weak self, signal] in\n            defer { signal.done = true }')
program = r"""
import Foundation
nonisolated enum HermesStorage { static var cachesRoot: URL { URL(filePath: CommandLine.arguments[1]) } }
nonisolated struct JSONValue { subscript(_ key: String) -> JSONValue? { nil }; var stringValue: String? { nil } }
nonisolated enum WidgetPrivacy {
    static func atRest(_ rows: [String]) -> ([String], [JSONValue]) { (rows, []) }
}
nonisolated enum WidgetReader { static func read(_ value: JSONValue) -> Bool { false } }
nonisolated enum WidgetCache { static func save(_ value: JSONValue, result: Bool, gateway: UUID) {} }
typealias SessionMessage = String
struct SessionTranscript {
    let sessionID: String
    let messages: [String]
    let hasEarlier = false
    static let firstPage = 200
}
""" + cache[cache.index('nonisolated enum TranscriptCache {'):cache.index('/// The last Bot roster')] + r"""
struct Row {
    var id = "one", stableID = "profile-one", keyProfile: String?
    let activityDate = Date()
}
final class Signal { var done = false }
enum HermesError: Error {
    case unauthorized, accessRefused, missingAPIKey, rateLimited, invalidResponse(String)
    case server(status: Int, code: String?, message: String?)
}
enum BackendClient {
    enum Failure: Error { case http(Int, String?), rateLimited, signInRequired, invalidCredentials, tokenNotFound, notHermes }
}
struct TranscriptRefusal { let workspace: UUID, connected: Bool }
enum TranscriptWarmStore { static func revoke(workspaceID: UUID) {} }
typealias HermesClient = Transport
final class Transport {
    var wait: CheckedContinuation<SessionTranscript, any Error>?
    var boardClient: Transport { self }
    var fallback = false, legacy = false, checks = 0
    var verify = {}
    var gatewayError: HermesError?
    func capabilities() async throws -> Bool {
        checks += 1
        verify()
        if let gatewayError { throw gatewayError }
        return true
    }
    func transcript(storedSessionID: String, profile: String, limit: Int = 0) async throws -> SessionTranscript {
        if fallback { throw BackendClient.Failure.http(404, nil) }
        return try await withCheckedThrowingContinuation { wait = $0 }
    }
    func transcript(sessionID: String) async throws -> SessionTranscript {
        legacy = true
        return try await withCheckedThrowingContinuation { wait = $0 }
    }
}
final class Workspace {
    struct Chat { var isEmpty = false }
    struct Bot { let id = UUID() }
    enum Route { case backend, legacy, missing, needsSignIn }
    enum Domain { case sessions }
    let bot = Bot(), signal = Signal(), transport = Transport()
    var backendProfile: String?, prefetched: Set<String> = [], sessions = [Row()]
    var sessionsAccess = UUID(), prefetchTasks: [UUID: Task<Void, Never>] = [:]
    var conversations: [String: Chat] = [:]
    var sessionsByKey: [String: Row] { Dictionary(uniqueKeysWithValues: sessions.map { ($0.stableID, $0) }) }
    var roster: Transport? { transport }
    var client: Transport? { transport }
    var selection = Route.backend, hasLegacyAPIKey = true
    func route(_ domain: Domain) -> Route { selection }
    func recordBackendSuccess(for domain: Domain) {}
    var id: UUID { bot.id }
    var transcriptRefusal: TranscriptRefusal?, transcriptMayHaveSocket = false
    func recordBackendFailure(_ error: any Error, for domain: Domain) -> Route { transport.fallback ? .legacy : .backend }
    func start() { prefetchRecent() }
""" + member('private func sessionsError(') + '\n' + member('func noteTranscriptRefusal(') + '\n' + job + r"""
}
@main struct Check {
    static func main() async {
        var failures = 0
        for label in ["backend", "legacy", "profile", "access", "removed", "rotated", "foreign", "foreground", "opened", "cancelled", "deleted", "empty"] {
            let w = Workspace()
            if label == "legacy" { w.selection = .legacy }
            if label == "profile" { w.sessions[0].keyProfile = "test" }
            let key = "\(w.bot.id.uuidString)-profile-one"
            w.start()
            for _ in 0..<10000 where w.transport.wait == nil { await Task.yield() }
            guard let reply = w.transport.wait else { fatalError("prefetch did not start") }
            switch label {
            case "access": w.sessionsAccess = UUID()
            case "removed": w.sessions.removeAll()
            case "rotated": w.sessions[0].id = "next"
            case "opened": w.conversations["profile-one"] = Workspace.Chat()
            case "foreground": TranscriptCache.save(key, gateway: w.bot.id, sessionID: "one", messages: ["new"], hasEarlier: false)
            case "cancelled": for task in w.prefetchTasks.values { task.cancel() }
            case "deleted": TranscriptCache.remove(key)
            default: break
            }
            reply.resume(returning: SessionTranscript(sessionID: label == "foreign" ? "other" : "one", messages: label == "empty" ? [] : ["old"]))
            for _ in 0..<10000 where !w.signal.done { await Task.yield() }
            precondition(w.signal.done)
            let rows = await TranscriptCache.load(key)?.messages ?? []
            let expected = ["backend", "legacy", "profile"].contains(label) ? ["old"] : label == "foreground" ? ["new"] : []
            if rows != expected { failures += 1 }
            print(rows == expected ? "PASS" : "FAIL", label, rows)
        }
        for label in ["backend401", "profile401", "profile403", "backend503", "legacy401", "fallback401",
                      "session403", "accessRefusal", "stale401", "cancelled401", "staleCheck", "check503"] {
            let w = Workspace()
            if label.hasPrefix("profile") { w.sessions[0].keyProfile = "other" }
            if label == "fallback401" { w.transport.fallback = true }
            if ["legacy401", "session403", "accessRefusal", "staleCheck", "check503"].contains(label) { w.selection = .legacy }
            w.start()
            for _ in 0..<10000 where w.transport.wait == nil { await Task.yield() }
            guard let reply = w.transport.wait else { fatalError("no request") }
            if label == "stale401" { w.sessionsAccess = UUID() }
            if label == "cancelled401" { for task in w.prefetchTasks.values { task.cancel() } }
            if label == "staleCheck" { w.transport.verify = { [weak w] in w?.sessionsAccess = UUID() } }
            if label != "session403" { w.transport.gatewayError = .unauthorized }
            if label == "check503" { w.transport.gatewayError = .server(status: 503, code: nil, message: nil) }
            let failure: any Error = switch label {
            case "profile403": BackendClient.Failure.http(403, nil)
            case "backend503": BackendClient.Failure.http(503, nil)
            case "accessRefusal": HermesError.accessRefused
            default: w.transport.legacy ? HermesError.unauthorized as any Error : BackendClient.Failure.signInRequired
            }
            reply.resume(throwing: failure)
            for _ in 0..<10000 where !w.signal.done { await Task.yield() }
            precondition(w.signal.done)
            let deny = ["backend401", "profile401", "legacy401", "fallback401", "accessRefusal"].contains(label)
            let verify = ["legacy401", "fallback401", "session403", "check503", "staleCheck"].contains(label)
            let ok = (w.transcriptRefusal != nil) == deny && w.transport.checks == (verify ? 1 : 0)
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", label, "blocked", w.transcriptRefusal != nil, "checks", w.transport.checks)
        }
        // Begin with an actual offline snapshot. Reopen through the write queue after both
        // completions so a late prefetch cannot quietly resurrect a cleared conversation.
        for label in ["empty-foreground", "empty-prefetch", "partial-empty", "other-session", "other-pending", "newer-prefetch"] {
            let gateway = UUID(), key = "\(gateway.uuidString)-test"
            let initial = label == "other-session" ? "B" : "A"
            TranscriptCache.save(key, gateway: gateway, sessionID: initial, messages: ["kept"], hasEarlier: false)
            let disk = await TranscriptCache.load(key)
            precondition(disk?.messages == ["kept"])
            let old = TranscriptCache.Prefetch(key, sessionID: "A")
            switch label {
            case "empty-prefetch", "other-session":
                old.save(SessionTranscript(sessionID: "A", messages: []), gateway: gateway)
            case "other-pending":
                let other = TranscriptCache.Prefetch(key, sessionID: "B")
                TranscriptCache.save(key, gateway: gateway, sessionID: "A", messages: [], hasEarlier: false)
                other.save(SessionTranscript(sessionID: "B", messages: ["later"]), gateway: gateway)
            case "partial-empty":
                TranscriptCache.save(key, gateway: gateway, sessionID: "A", messages: [], hasEarlier: true)
            case "newer-prefetch":
                let newer = TranscriptCache.Prefetch(key, sessionID: "A")
                newer.save(SessionTranscript(sessionID: "A", messages: ["newer"]), gateway: gateway)
                old.save(SessionTranscript(sessionID: "A", messages: ["old"]), gateway: gateway)
            default:
                TranscriptCache.save(key, gateway: gateway, sessionID: "A", messages: [], hasEarlier: false)
                old.save(SessionTranscript(sessionID: "A", messages: ["old"]), gateway: gateway)
            }
            let reopened = await TranscriptCache.load(key)
            let ok: Bool = switch label {
            case "partial-empty", "other-session": reopened?.sessionID == initial && reopened?.messages == ["kept"]
            case "other-pending": reopened?.sessionID == "B" && reopened?.messages == ["later"]
            case "newer-prefetch": reopened?.messages == ["newer"]
            default: reopened == nil
            }
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", label, reopened?.messages ?? [])
        }
        print("prefetch failures", failures)
        if failures != 0 { exit(1) }
    }
}
"""
with tempfile.TemporaryDirectory(prefix='prefetch-') as d:
    source, binary = Path(d)/'Probe.swift', Path(d)/'probe'
    source.write_text(program)
    subprocess.run(['swiftc', '-j', '1', '-parse-as-library', '-swift-version', '6', '-default-isolation', 'MainActor',
                    '-warnings-as-errors', str(source), '-o', str(binary)], check=True)
    raise SystemExit(subprocess.run([str(binary), d]).returncode)
