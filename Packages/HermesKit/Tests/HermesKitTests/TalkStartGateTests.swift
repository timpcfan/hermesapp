import Foundation
import Testing
@testable import HermesKit

/// One call's start (`docs/voice.md` §4.1): a permission answer, a backend that connects late,
/// or a Realtime failure arriving after `end` starts nothing; a failure before `end` still falls
/// back to Hermes Voice.
@MainActor
struct TalkStartGateTests {
    /// A wait a test can hold open and then release.
    @MainActor
    final class Sluice {
        private var entered = false
        private var enteredWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var released = false

        func wait() async {
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            guard !released else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if released {
                    continuation.resume()
                } else {
                    releaseWaiter = continuation
                }
            }
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if entered {
                    continuation.resume()
                } else {
                    enteredWaiter = continuation
                }
            }
        }

        func release() {
            released = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    @MainActor
    final class Log {
        private(set) var events: [String] = []
        func add(_ event: String) { events.append(event) }
    }

    private func steps(
        _ log: Log,
        waitForBackend: @escaping @MainActor (TalkStartGate<String>.Attempt) async -> String?,
        activateLease: @escaping @MainActor (String) -> Void = { _ in },
        realtimeOffered: @escaping @MainActor (String?) async -> Bool = { _ in true },
        takeAudio: @escaping @MainActor () async -> Bool,
        startRealtime: @escaping @MainActor (String, TalkStartGate<String>.Attempt) async -> Bool = { _, _ in false },
        startHermesVoice: @escaping @MainActor (TalkStartGate<String>.Attempt) async -> Void
    ) -> TalkStartGate<String>.Steps {
        TalkStartGate<String>.Steps(
            waitForBackend: waitForBackend,
            activateLease: activateLease,
            realtimeOffered: realtimeOffered,
            takeAudio: takeAudio,
            startRealtime: startRealtime,
            startHermesVoice: startHermesVoice,
            audioUnavailable: { log.add("unavailable") }
        )
    }

    @Test func realtimeFailureFallsBackToHermesVoice() async {
        let gate = TalkStartGate<String>()
        let log = Log()
        await gate.start(steps(
            log,
            waitForBackend: { _ in log.add("backend"); return "bot" },
            activateLease: { _ in log.add("lease") },
            takeAudio: { log.add("audio"); return true },
            startRealtime: { _, _ in log.add("realtime"); return false },
            startHermesVoice: { _ in log.add("hermes") }
        ))
        #expect(log.events == ["backend", "lease", "audio", "realtime", "hermes"])
    }

    @Test func endingWhileAudioIsWaitedForStartsNothing() async {
        let gate = TalkStartGate<String>()
        let log = Log()
        let audio = Sluice()
        let task = Task { @MainActor in
            await gate.start(steps(
                log,
                waitForBackend: { _ in log.add("backend"); return "bot" },
                activateLease: { _ in log.add("lease") },
                takeAudio: { await audio.wait(); log.add("audio"); return true },
                startRealtime: { _, _ in log.add("realtime"); return false },
                startHermesVoice: { _ in log.add("hermes") }
            ))
        }
        await audio.waitUntilEntered()
        gate.end()
        audio.release()
        await task.value
        #expect(log.events == ["backend", "lease", "audio"])
    }

    @Test func endingWhileAudioIsWaitedForDoesNotReportUnavailableAfterDenial() async {
        let gate = TalkStartGate<String>()
        let log = Log()
        let audio = Sluice()
        let task = Task { @MainActor in
            await gate.start(steps(
                log,
                waitForBackend: { _ in log.add("backend"); return "bot" },
                activateLease: { _ in log.add("lease") },
                takeAudio: { await audio.wait(); return false },
                startHermesVoice: { _ in log.add("hermes") }
            ))
        }
        await audio.waitUntilEntered()
        gate.end()
        audio.release()
        await task.value
        #expect(log.events == ["backend", "lease"])
    }

    @Test func realtimeFailureAfterEndDoesNotFallBackOrRestartAudio() async {
        let gate = TalkStartGate<String>()
        let log = Log()
        let realtime = Sluice()
        var attempt: TalkStartGate<String>.Attempt?
        var current = true
        let task = Task { @MainActor in
            await gate.start(steps(
                log,
                waitForBackend: { _ in "bot" },
                activateLease: { _ in log.add("lease") },
                takeAudio: { log.add("audio"); return true },
                startRealtime: { _, given in
                    attempt = given
                    log.add("realtime")
                    await realtime.wait()
                    current = gate.isCurrent(given)
                    return false
                },
                startHermesVoice: { _ in log.add("hermes") }
            ))
        }
        await realtime.waitUntilEntered()
        gate.end()
        realtime.release()
        await task.value
        #expect(log.events == ["lease", "audio", "realtime"])
        #expect(!current)
        #expect(attempt.map { !gate.isCurrent($0) } == true)
        #expect(gate.begin() == nil)
    }

    @Test func endingWhileWaitingForBackendActivatesNoLeaseOrAudio() async {
        let gate = TalkStartGate<String>()
        let log = Log()
        let backend = Sluice()
        let task = Task { @MainActor in
            await gate.start(steps(
                log,
                waitForBackend: { _ in
                    await backend.wait()
                    log.add("backend")
                    return "bot"
                },
                activateLease: { _ in log.add("lease") },
                takeAudio: { log.add("audio"); return true },
                startRealtime: { _, _ in log.add("realtime"); return false },
                startHermesVoice: { _ in log.add("hermes") }
            ))
        }
        await backend.waitUntilEntered()
        gate.end()
        backend.release()
        await task.value
        #expect(log.events == ["backend"])
    }

    @Test func audioUnavailableBeforeEndIsReportedWithoutStartingHermesVoice() async {
        let gate = TalkStartGate<String>()
        let log = Log()
        await gate.start(steps(
            log,
            waitForBackend: { _ in "bot" },
            activateLease: { _ in log.add("lease") },
            takeAudio: { log.add("audio"); return false },
            startHermesVoice: { _ in log.add("hermes") }
        ))
        #expect(log.events == ["lease", "audio", "unavailable"])
    }

    @Test func aNewerStartSupersedesAnOlderWait() {
        let gate = TalkStartGate<String>()
        let older = gate.begin()
        let newer = gate.begin()
        #expect(older != nil)
        #expect(newer != nil)
        #expect(older.map { !gate.isCurrent($0) } == true)
        #expect(newer.map { gate.isCurrent($0) } == true)
    }
}
