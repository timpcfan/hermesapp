import Foundation
import Testing
@testable import HermesKit

@Suite("When a turn is over")
struct TurnSettleGateTests {
    /// Folding background notifications cancels an unstarted admission while the same turn keeps running.
    @Test(arguments: [false, true])
    func cancellingQueuedWorkKeepsTheLiveTurnOpen(replayed: Bool) throws {
        let frame = try #require(JSONValue.parse(#"""
        {"type":"message.complete","session_id":"s","seq":12,"authority_epoch":1,"admission_id":"queued",
         "payload":{"admission_id":"queued","outcome":"cancelled","text":"","content":""}}
        """#))
        var cursor = ReplayCursor(seq: 11)
        var live = LiveTurn(id: "active", sessionID: "s")
        let event: GatewayEvent
        if replayed {
            let replay = try #require(EventReplay(.object(["events": .array([frame])]), runtime: "s"))
            event = try #require(replay.events.first)
        } else {
            event = GatewayEvent(params: frame)
        }
        let decision = EventIntake.decide(catchingUp: false, event: event, cursor: &cursor)
        if decision == .apply {
            for item in GatewayTurnDecoder.decode(event) { live.apply(item, now: .now) }
        }
        #expect(decision == .drop)
        #expect(cursor.seq == 12)
        #expect(!live.isFinished)

        let next = GatewayEvent(type: "message.delta", sessionID: "s", seq: 13,
                                payload: .object(["text": .string("still working")]), executionGeneration: 2)
        #expect(EventIntake.decide(catchingUp: false, event: next, cursor: &cursor) == .apply)
        for item in GatewayTurnDecoder.decode(next) { live.apply(item, now: .now) }
        #expect(live.pendingText == "still working")
    }

    @Test func executionAndLegacyCompletionsStillReachTheTurn() {
        var cursor = ReplayCursor()
        let cancelled: [String: JSONValue] = ["admission_id": .string("active"), "outcome": .string("cancelled")]
        var interrupted = cancelled
        interrupted["status"] = .string("interrupted")
        let frames = [
            GatewayEvent(type: "message.complete", sessionID: "s", seq: 1, payload: .object(cancelled), executionGeneration: 2),
            GatewayEvent(type: "message.complete", sessionID: "s", seq: 2, payload: .object(interrupted)),
            GatewayEvent(type: "message.complete", sessionID: "s", seq: 3, payload: .object(["text": .string("done")])),
        ]
        for frame in frames {
            #expect(EventIntake.decide(catchingUp: false, event: frame, cursor: &cursor) == .apply)
            #expect(EventIntake.decide(catchingUp: false, event: frame, cursor: &cursor) == .drop)
        }
    }

    private func idle() -> GatewayEvent {
        GatewayEvent(type: "session.info", sessionID: "s", seq: nil, payload: .object(["running": .bool(false), "model": .string("claude")]))
    }

    /// The owner's Butler chat (2026-10-19, 21:47): Hermes built the chat's agent after the prompt
    /// went out and said the session was idle as it did, before it took the prompt 14 s later. That
    /// idle notice isn't the end of the turn; the one after the reply is.
    @Test func idleBeforeHermesTakesThePromptIsNotTheEnd() {
        var gate = TurnSettleGate()
        let sentAt = Date(timeIntervalSince1970: 1_000)
        #expect(!gate.settles(at: sentAt)) // nothing sent: a chat being created settles too
        gate.send(now: sentAt)
        #expect(GatewayTurnDecoder.decode(idle()).map(\.event) == [.settled])
        #expect(!gate.settles(at: sentAt.addingTimeInterval(1))) // `_announce_built_agent`, the prompt not taken yet
        gate.take() // the submit answered `streaming`: the turn is the message's
        #expect(gate.settles(at: sentAt.addingTimeInterval(1)))
        gate.send(now: sentAt.addingTimeInterval(60)) // the next message
        #expect(!gate.settles(at: sentAt.addingTimeInterval(61)))
    }

    /// The session authority's admission receipt (`status: queued` with an admission id) is not the
    /// turn running: it starts the turn after the receipt and publishes an idle `session.info` in
    /// between (`gateway/session_authority.py` `_publish_pending`). Taking the receipt as "Hermes
    /// has it" ended the turn on screen at once, and the chat left Working until its first event.
    @Test func anAdmissionReceiptIsNotTheTurnRunning() {
        let answer = JSONValue.object([
            "status": .string("queued"),
            "admission_id": .string("adm-1"),
            "ref": .object(["session_id": .string("s")]),
        ])
        let outcome = SubmitAnswer(result: answer)
        #expect(outcome.ownsTheNextTurn)
        #expect(!outcome.startedItsTurn)

        var gate = TurnSettleGate()
        let sentAt = Date(timeIntervalSince1970: 2_000)
        gate.send(now: sentAt)
        // What `runGatewayTurn` does with the answer: only a turn that started is taken here.
        if outcome.startedItsTurn { gate.take() }
        #expect(!gate.settles(at: sentAt.addingTimeInterval(3))) // the admission's idle notice
        gate.take() // the turn's first event
        #expect(gate.settles(at: sentAt.addingTimeInterval(3)))
    }

    /// A turn that never comes must not hold the chat: past the grace, the idle notice ends it,
    /// as Hermes Desktop bounds the same wait (`PRE_TURN_LIVE_SETTLE_GRACE_MS`).
    @Test func aPromptLeftUntakenEndsPastTheGrace() {
        var gate = TurnSettleGate()
        let sentAt = Date(timeIntervalSince1970: 3_000)
        gate.send(now: sentAt)
        #expect(!gate.settles(at: sentAt.addingTimeInterval(TurnSettleGate.preTurnGrace - 0.5)))
        #expect(gate.settles(at: sentAt.addingTimeInterval(TurnSettleGate.preTurnGrace)))
    }

    /// A turn started elsewhere (another device, a routine) is taken from its first event.
    @Test func aTurnStartedElsewhereEndsWithItsIdleNotice() {
        var gate = TurnSettleGate()
        gate.take()
        #expect(gate.sent && gate.settles())
    }

    @Test func aTurnThatEndedWithNothingInItIsNotOver() {
        var turn = AssistantTurn(id: "t", state: .complete)
        #expect(turn.endedEmpty)
        turn.answer = "Your next event is the cleaning lady on Wednesday."
        #expect(!turn.endedEmpty)
        #expect(!AssistantTurn(id: "t", steps: [.reasoning(id: "r", text: "Checking the calendar")], state: .complete).endedEmpty)
        #expect(!AssistantTurn(id: "t", state: .failed("No model")).endedEmpty)
        #expect(!AssistantTurn(id: "t", state: .stopped).endedEmpty)
        #expect(!AssistantTurn(id: "t", state: .streaming).endedEmpty)
    }
}
