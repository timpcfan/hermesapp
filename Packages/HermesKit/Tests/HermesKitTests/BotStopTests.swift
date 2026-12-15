import Foundation
import Testing
@testable import HermesKit

/// A Bot Chat's Stop on Hermes's session authority names the running turn's execution, and Hermes
/// keeps its queue (`docs/chat.md` §4c, `docs/follow-ups.md` §4).
@Suite("Stop names the turn it stops")
struct BotStopTests {
    @Test("Stop, then the queued message: a late Stop still names the stopped turn, never the next")
    func stopThenQueuedSend() {
        var fence = ExecutionFence()
        var hold = NextTurnHold<Int?>()
        // The first message runs as execution 7; a second waits in Hermes's queue behind it.
        fence.event(7, turn: "first")
        #expect(fence.generation(for: "first") == 7)
        // Stop goes, the first turn ends, and Hermes starts the queued message as execution 8
        // right after its idle notice: its events wait while the app finishes the first turn.
        let start = hold.holds(8, startsTurn: true, turnEnded: true)
        #expect(start)
        // A Stop tapped again meanwhile still names the stopped turn, which Hermes refuses
        // (`stale_generation`) instead of stopping the queued message.
        #expect(fence.generation(for: "first") == 7)
        // The first turn settles; the held events reach the next turn, named by them.
        for generation in hold.release() { fence.event(generation, turn: "queued") }
        #expect(fence.generation(for: "first") == nil)
        #expect(fence.generation(for: "queued") == 8)
    }

    @Test("A resume names a turn only until its own events do")
    func resumeNeverOverridesTheTurnsEvents() {
        var fence = ExecutionFence()
        // Attached mid-turn: nothing has named it yet, so the resume does.
        fence.resumed(4, turn: "attached")
        #expect(fence.generation(for: "attached") == 4)
        // Its events say which execution it is.
        fence.event(5, turn: "attached")
        // A resume answered after Hermes moved on to the next message never renames this turn.
        fence.resumed(6, turn: "attached")
        #expect(fence.generation(for: "attached") == 5)
        // Events from the legacy dispatcher name nothing.
        fence.event(nil, turn: "attached")
        #expect(fence.generation(for: "attached") == 5)
    }

    @Test("The legacy dispatcher takes the session alone")
    func legacyParams() throws {
        let params = try GatewaySocket.interruptParams(sessionID: "s1", profile: "researcher", generation: 3, authority: false)
        #expect(params == ["session_id": .string("s1")])
    }

    @Test("The session authority takes the generation and the profile")
    func authorityParams() throws {
        let params = try GatewaySocket.interruptParams(sessionID: "s1", profile: "researcher", generation: 3, authority: true)
        #expect(params == ["session_id": .string("s1"), "execution_generation": .number(3), "profile": .string("researcher")])
        let gatewayOwn = try GatewaySocket.interruptParams(sessionID: "s1", profile: nil, generation: 3, authority: true)
        #expect(gatewayOwn == ["session_id": .string("s1"), "execution_generation": .number(3)])
    }

    @Test("A Stop that can't name the execution never goes to the session authority")
    func authorityWithoutGeneration() {
        #expect(throws: GatewaySocket.Failure.missingExecutionGeneration) {
            try GatewaySocket.interruptParams(sessionID: "s1", profile: nil, generation: nil, authority: true)
        }
    }

    @Test("A steer and a redirect name the generation their turn claimed")
    func correctionParamsNameTheGeneration() {
        // `session_busy_controls.py::correct` refuses a correction that names no generation as
        // `invalid_params` before the handler runs, so the text never reaches the turn and the
        // client sees it go as the next message: a Steer that always queues. Both verbs go through
        // that one handler, so both carry the fence.
        let params = GatewaySocket.correctionParams(sessionID: "s1", text: "keep going", generation: 7)
        #expect(params == ["session_id": .string("s1"), "text": .string("keep going"), "execution_generation": .number(7)])
        // The keys are the contract's closed set: an unknown key is refused the same way.
        #expect(Set(params.keys) == ["session_id", "text", "execution_generation"])
        // The generation is an integer on the wire, never a fractional number.
        #expect(params["execution_generation"]?.truncatedIntValue == 7)
    }

    @Test("A correction names the turn it was typed into, never a later one")
    func correctionNamesItsOwnTurn() {
        var fence = ExecutionFence()
        fence.event(7, turn: "first")
        #expect(fence.generation(for: "first") == 7)
        // The turn ends and the queued message runs as execution 8: a correction typed into the
        // first turn can no longer name it, so nothing goes rather than reaching the second.
        fence.event(8, turn: "queued")
        #expect(fence.generation(for: "first") == nil)
        #expect(fence.generation(for: "queued") == 8)
    }

    @Test("Taken: the legacy dispatcher empties its queue, the session authority keeps it")
    func taken() {
        #expect(BotStopOutcome(authority: false, error: nil) == .taken(queueCleared: true))
        #expect(BotStopOutcome(authority: true, error: nil) == .taken(queueCleared: false))
    }

    @Test("Lost on the way: the turn may still be running")
    func unanswered() {
        #expect(BotStopOutcome(authority: true, error: URLError(.timedOut)) == .unanswered)
        #expect(BotStopOutcome(authority: false, error: GatewaySocket.Failure.timedOut(method: "session.interrupt")) == .unanswered)
        #expect(BotStopOutcome(authority: false, error: GatewaySocket.Failure.notConnected) == .unanswered)
    }

    @Test("Not named yet: nothing went, and the turn goes on")
    func notNamed() {
        let outcome = BotStopOutcome(authority: true, error: GatewaySocket.Failure.missingExecutionGeneration)
        #expect(outcome == .refused(reason: nil, turnGoesOn: true))
    }
}

/// A steer or redirect names only the turn it was typed into (`docs/follow-ups.md` §2,
/// `docs/chat.md` §4c): if that turn ended or was replaced, it never asks Hermes about the turn now
/// on screen, and the text recovers as the next message.
@MainActor
@Suite("A correction never names another turn")
struct CorrectionGenerationTests {
    @MainActor
    private final class Scene {
        var runtime: String? = "runtime-1"
        var turnID: String? = "turn-a"
        var isFinished = false
        var generation: Int?
        var running: Int? = 9
        var runningCalls = 0
        var duringRunning: (() -> Void)?

        func snapshot() -> CorrectionGeneration.Snapshot {
            .init(runtime: runtime, turnID: turnID, isFinished: isFinished, generation: generation)
        }

        func resolve(turnID: String? = "turn-a", runtime: String = "runtime-1",
                     timeout: Duration = .zero, poll: Duration = .zero,
                     sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> Int {
            try await CorrectionGeneration.resolve(
                turnID: turnID, runtime: runtime, timeout: timeout, poll: poll,
                state: { self.snapshot() },
                running: {
                    self.runningCalls += 1
                    self.duringRunning?()
                    return self.running
                },
                sleep: sleep
            )
        }
    }

    @Test("The turn's own generation goes without asking Hermes")
    func ownGeneration() async throws {
        let scene = Scene()
        scene.generation = 7
        #expect(try await scene.resolve() == 7)
        #expect(scene.runningCalls == 0)
    }

    @Test("A turn no longer on screen is never asked about")
    func replacedTurn() async {
        let scene = Scene()
        scene.turnID = "turn-b"
        await #expect(throws: CancellationError.self) { try await scene.resolve(turnID: "turn-a") }
        #expect(scene.runningCalls == 0)
    }

    @Test("An ended turn is never asked about")
    func endedTurn() async {
        let scene = Scene()
        scene.isFinished = true
        await #expect(throws: CancellationError.self) { try await scene.resolve() }
        #expect(scene.runningCalls == 0)
    }

    @Test("Without a turn there is nothing to name")
    func noTurn() async {
        let scene = Scene()
        await #expect(throws: CancellationError.self) { try await scene.resolve(turnID: nil) }
        #expect(scene.runningCalls == 0)
    }

    @Test("The same running turn with no local generation asks Hermes once")
    func sameTurnFallback() async throws {
        let scene = Scene()
        scene.running = 8
        #expect(try await scene.resolve() == 8)
        #expect(scene.runningCalls == 1)
    }

    @Test("A turn that ends while Hermes is asked names no generation")
    func endsDuringQuery() async {
        let scene = Scene()
        scene.duringRunning = { scene.isFinished = true }
        await #expect(throws: CancellationError.self) { try await scene.resolve() }
        #expect(scene.runningCalls == 1)
    }

    @Test("A turn replaced while Hermes is asked names no generation")
    func replacedDuringQuery() async {
        let scene = Scene()
        scene.duringRunning = { scene.turnID = "turn-b" }
        await #expect(throws: CancellationError.self) { try await scene.resolve() }
        #expect(scene.runningCalls == 1)
    }

    @Test("A reconnect while Hermes is asked names no generation")
    func reconnectsDuringQuery() async {
        let scene = Scene()
        scene.duringRunning = { scene.runtime = "runtime-2" }
        await #expect(throws: CancellationError.self) { try await scene.resolve(runtime: "runtime-1") }
        #expect(scene.runningCalls == 1)
    }

    @Test("A turn that changes while the correction waits is never asked about")
    func turnChangesWhileWaiting() async {
        let scene = Scene()
        await #expect(throws: CancellationError.self) {
            try await scene.resolve(timeout: .seconds(5), poll: .milliseconds(1), sleep: { _ in
                scene.turnID = "turn-b"
            })
        }
        #expect(scene.runningCalls == 0)
    }

    @Test("A generation that arrives while the correction waits is used")
    func generationWhileWaiting() async throws {
        let scene = Scene()
        let generation = try await scene.resolve(timeout: .seconds(5), poll: .milliseconds(1), sleep: { _ in
            scene.generation = 7
        })
        #expect(generation == 7)
        #expect(scene.runningCalls == 0)
    }

    @Test("A runtime that changes while the correction waits is never asked about")
    func runtimeChangesWhileWaiting() async {
        let scene = Scene()
        await #expect(throws: CancellationError.self) {
            try await scene.resolve(timeout: .seconds(5), poll: .milliseconds(1), sleep: { _ in
                scene.runtime = "runtime-2"
            })
        }
        #expect(scene.runningCalls == 0)
    }

    @Test("Same turn, but Hermes says nothing runs there: no generation")
    func notRunning() async {
        let scene = Scene()
        scene.running = nil
        await #expect(throws: GatewaySocket.Failure.missingExecutionGeneration) {
            try await scene.resolve()
        }
        #expect(scene.runningCalls == 1)
    }

    @Test("A correction that could not name its turn is recovered as the next message")
    func unnamedGoesNext() {
        #expect(SteerOutcome.failed(CancellationError()) == .nextMessage)
        #expect(SteerOutcome.failed(GatewaySocket.Failure.missingExecutionGeneration) == .nextMessage)
        #expect(SteerOutcome.steer(result: nil, error: CancellationError()) == .nextMessage)
        #expect(SteerOutcome.redirect(result: nil, error: CancellationError()) == .nextMessage)
    }
}
