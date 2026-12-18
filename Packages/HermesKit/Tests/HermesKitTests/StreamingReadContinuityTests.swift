import Foundation
import Testing
@testable import HermesKit

@Suite("Streaming read continuity")
struct StreamingReadContinuityTests {
    /// Synthetic gateway `message.complete` without `text` or `rendered` keys must not fabricate
    /// an empty `.finalText("")` that wipes an already-streamed answer (mirroring commit f7933b63
    /// on `SessionStreamDecoder`).
    @Test func gatewayMessageCompleteWithoutTextFieldPreservesStreamedAnswer() {
        var live = LiveTurn(id: "live-1", sessionID: "s-synthetic")
        live.apply(SequencedTurnEvent(seq: 1, event: .toolStarted(id: "c1", name: "read_file", preview: "notes.md", at: nil)))
        live.apply(SequencedTurnEvent(seq: 2, event: .toolFinished(id: "c1", name: "read_file", failed: false, duration: 0.4, resultPreview: "ok", at: nil)))
        live.apply(SequencedTurnEvent(seq: 3, event: .textDelta("First paragraph of the synthetic answer.\n\n")))
        live.apply(SequencedTurnEvent(seq: 4, event: .textDelta("Second paragraph stays readable.")))

        let frame = GatewayEvent(
            type: "message.complete",
            sessionID: "rt-synthetic",
            seq: 5,
            payload: .object(["status": .string("complete")])
        )
        for event in GatewayTurnDecoder.decode(frame) {
            live.apply(event)
        }

        let snapshot = live.snapshot
        #expect(snapshot.state == .complete)
        #expect(snapshot.answer == "First paragraph of the synthetic answer.\n\nSecond paragraph stays readable.")
        #expect(snapshot.reading(stepsOpen: false)?.text == snapshot.answer)
    }

    /// Synthetic interrupted `message.complete` without `text` or `rendered` keys preserves the
    /// partial answer that already streamed to the reader.
    @Test func gatewayInterruptedCompleteWithoutTextFieldPreservesPartialAnswer() {
        var live = LiveTurn(id: "live-2", sessionID: "s-synthetic")
        live.apply(SequencedTurnEvent(seq: 1, event: .textDelta("Partial synthetic answer already visible.")))

        let frame = GatewayEvent(
            type: "message.complete",
            sessionID: "rt-synthetic",
            seq: 2,
            payload: .object(["status": .string("interrupted")])
        )
        for event in GatewayTurnDecoder.decode(frame) {
            live.apply(event)
        }

        let snapshot = live.snapshot
        #expect(snapshot.state == .stopped)
        #expect(snapshot.answer == "Partial synthetic answer already visible.")
    }

    /// A live row whose snapshot is transiently `nil` must not fall back to the body-less
    /// `liveOutline` (which has empty `answer` and stripped steps, rendering only "Thinking…").
    /// Verifies every intermediate state and final takeover with no jumps or duplication.
    @Test func transientMissingSnapshotDoesNotRegressToOutlineThinking() {
        var continuity = LiveReadingContinuity()
        var live = LiveTurn(id: "live-turn-a", sessionID: "s-synthetic")

        // 1. Tool runs and finishes.
        live.apply(SequencedTurnEvent(seq: 1, event: .toolStarted(id: "call-1", name: "terminal", preview: "echo ok", at: nil)))
        let running = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(running.anomaly == nil)
        #expect(running.turn.answer.isEmpty)
        #expect(running.turn.steps.count == 1)

        live.apply(SequencedTurnEvent(seq: 2, event: .toolFinished(id: "call-1", name: "terminal", failed: false, duration: 1.0, resultPreview: "ok", at: nil)))

        // 2. Final answer streams in and becomes readable.
        live.apply(SequencedTurnEvent(seq: 3, event: .textDelta("Synthetic heading\n\nParagraph one is readable.")))
        let streamed1 = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(streamed1.anomaly == nil)
        #expect(streamed1.turn.answer == "Synthetic heading\n\nParagraph one is readable.")
        #expect(streamed1.turn.steps.count == 1)
        #expect(streamed1.turn.reading(stepsOpen: false)?.text == "Synthetic heading\n\nParagraph one is readable.")

        // 3. Transient nil snapshot while `listed` is the body-less `liveOutline`.
        let outline = live.turn.outline
        #expect(outline.answer.isEmpty)
        #expect(outline.steps.isEmpty)

        let guarded = continuity.resolve(listed: outline, liveTurn: nil)
        #expect(guarded.anomaly == LiveReadingContinuity.Anomaly(
            kind: .missingLiveSnapshot,
            previousAnswerLength: "Synthetic heading\n\nParagraph one is readable.".count,
            incomingAnswerLength: 0,
            previousStepCount: 1,
            incomingStepCount: 0
        ))
        #expect(guarded.turn.state == .streaming)
        #expect(guarded.turn.answer == "Synthetic heading\n\nParagraph one is readable.")
        #expect(guarded.turn.steps.count == 1)
        #expect(guarded.turn.reading(stepsOpen: false)?.text == "Synthetic heading\n\nParagraph one is readable.")

        // 4. Streaming resumes and finishes cleanly with no duplicated text.
        live.apply(SequencedTurnEvent(seq: 4, event: .textDelta("\n\nParagraph two completes it.")))
        let streamed2 = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(streamed2.anomaly == nil)
        #expect(streamed2.turn.answer == "Synthetic heading\n\nParagraph one is readable.\n\nParagraph two completes it.")

        live.apply(SequencedTurnEvent(seq: 5, event: .completed(output: streamed2.turn.answer, usage: nil, runtime: nil)))
        let finished = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(finished.anomaly == nil)
        #expect(finished.turn.state == .complete)
        #expect(finished.turn.answer == "Synthetic heading\n\nParagraph one is readable.\n\nParagraph two completes it.")
    }

    /// A stale empty working snapshot for the same turn preserves the already-readable answer
    /// while still allowing live progress metadata (plan, warning, steers) to update.
    @Test func emptyWorkingRegressionKeepsAnswerAndUpdatesProgressMetadata() {
        var continuity = LiveReadingContinuity()
        let tool = AssistantStep.tool(ToolActivity(id: "c:1", callID: "1", name: "read_file", status: .succeeded))
        var readable = AssistantTurn(id: "live-turn-b", steps: [tool], answer: "Readable synthetic body.", state: .streaming)
        readable.plan = [PlanItem(id: "1", content: "Step 1", status: .inProgress)]

        let initial = continuity.resolve(listed: readable.outline, liveTurn: readable)
        #expect(initial.anomaly == nil)
        #expect(initial.turn.answer == "Readable synthetic body.")

        // Same turn, still streaming, empty answer, no new step, but updated plan & warning.
        var stale = AssistantTurn(id: "live-turn-b", steps: [tool], answer: "", state: .streaming)
        stale.plan = [PlanItem(id: "1", content: "Step 1", status: .completed)]
        stale.warning = "Rate limit notice"

        let resolved = continuity.resolve(listed: stale.outline, liveTurn: stale)
        #expect(resolved.anomaly == LiveReadingContinuity.Anomaly(
            kind: .emptyWorkingRegression,
            previousAnswerLength: "Readable synthetic body.".count,
            incomingAnswerLength: 0,
            previousStepCount: 1,
            incomingStepCount: 1
        ))
        #expect(resolved.turn.answer == "Readable synthetic body.")
        #expect(resolved.turn.plan == [PlanItem(id: "1", content: "Step 1", status: .completed)])
        #expect(resolved.turn.warning == "Rate limit notice")
    }

    /// Normal tool narration (text streamed before a tool call, subagent, commentary, or reasoning)
    /// must transition into steps with original semantics and without duplicating or sticking text.
    @Test func normalToolNarrationAndStepTransitionsKeepOriginalSemantics() {
        var continuity = LiveReadingContinuity()
        var live = LiveTurn(id: "live-narration", sessionID: "s-synthetic")

        // Preamble before tool call.
        live.apply(SequencedTurnEvent(seq: 1, event: .textDelta("Let me check the synthetic log first.")))
        let preamble = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(preamble.anomaly == nil)
        #expect(preamble.turn.answer == "Let me check the synthetic log first.")

        // Tool starts -> flushes preamble into narration step and empties `answer`.
        live.apply(SequencedTurnEvent(seq: 2, event: .toolStarted(id: "c1", name: "read_file", preview: "log.txt", at: nil)))
        let afterToolStart = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(afterToolStart.anomaly == nil)
        #expect(afterToolStart.turn.answer.isEmpty)
        #expect(afterToolStart.turn.steps.count == 2)
        #expect(afterToolStart.turn.reading(stepsOpen: false)?.text == "Let me check the synthetic log first.")
        #expect(afterToolStart.turn.reading(stepsOpen: false)?.isInterim == true)
        #expect(afterToolStart.turn.reading(stepsOpen: true) == nil)

        // Tool finishes, commentary arrives -> also accepted cleanly.
        live.apply(SequencedTurnEvent(seq: 3, event: .toolFinished(id: "c1", name: "read_file", failed: false, duration: 0.2, resultPreview: "ok", at: nil)))
        live.apply(SequencedTurnEvent(seq: 4, event: .textDelta("Draft before commentary.")))
        _ = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)

        live.apply(SequencedTurnEvent(seq: 5, event: .commentary("Checking one more item.", alreadyStreamed: false)))
        let afterCommentary = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(afterCommentary.anomaly == nil)
        #expect(afterCommentary.turn.answer.isEmpty)
        #expect(afterCommentary.turn.reading(stepsOpen: false)?.text == "Checking one more item.")
    }

    /// Shorter authoritative corrections and explicit empty retractions (`.finalText("")`) must
    /// always take effect immediately without being overridden by older streamed text.
    @Test func shorterAuthoritativeCorrectionAndExplicitRetractionAreRespected() {
        var continuity = LiveReadingContinuity()
        var live = LiveTurn(id: "live-replace", sessionID: "s-synthetic")

        live.apply(SequencedTurnEvent(seq: 1, event: .textDelta("A much longer synthetic draft paragraph that will be replaced.")))
        let draft = continuity.resolve(listed: live.turn.outline, liveTurn: live.snapshot)
        #expect(draft.turn.answer.count > 20)

        // Shorter authoritative correction mid-stream.
        live.apply(SequencedTurnEvent(seq: 2, event: .finalText("Short.")))
        #expect(!live.answerRetracted)
        let corrected = continuity.resolve(
            listed: live.turn.outline,
            liveTurn: live.snapshot,
            explicitlyCleared: live.answerRetracted
        )
        #expect(corrected.anomaly == nil)
        #expect(corrected.turn.answer == "Short.")

        // Explicit empty retraction mid-stream.
        live.apply(SequencedTurnEvent(seq: 3, event: .finalText("")))
        #expect(live.answerRetracted)
        let retracted = continuity.resolve(
            listed: live.turn.outline,
            liveTurn: live.snapshot,
            explicitlyCleared: live.answerRetracted
        )
        #expect(retracted.anomaly == nil)
        #expect(retracted.turn.answer.isEmpty)

        // New deltas after retraction clear the flag again.
        live.apply(SequencedTurnEvent(seq: 4, event: .textDelta("Replacement text.")))
        #expect(!live.answerRetracted)
        let resumed = continuity.resolve(
            listed: live.turn.outline,
            liveTurn: live.snapshot,
            explicitlyCleared: live.answerRetracted
        )
        #expect(resumed.turn.answer == "Replacement text.")

        // Shorter authoritative completion.
        live.apply(SequencedTurnEvent(seq: 5, event: .completed(output: "OK.", usage: nil, runtime: nil)))
        let done = continuity.resolve(
            listed: live.turn.outline,
            liveTurn: live.snapshot,
            explicitlyCleared: live.answerRetracted
        )
        #expect(done.anomaly == nil)
        #expect(done.turn.state == .complete)
        #expect(done.turn.answer == "OK.")
    }

    /// Stop, failure, retry, new turns, mismatched turn IDs, and independent sessions must never
    /// leak text across turns or chats.
    @Test func stopRetryNewTurnAndSessionIsolationNeverLeakText() {
        var chatA = LiveReadingContinuity()
        var chatB = LiveReadingContinuity()

        // Turn 1 in chat A streams and stops.
        var turn1 = LiveTurn(id: "live-1", sessionID: "session-a")
        turn1.apply(SequencedTurnEvent(seq: 1, event: .textDelta("Chat A turn 1 text.")))
        _ = chatA.resolve(listed: turn1.turn.outline, liveTurn: turn1.snapshot)

        turn1.markStopped()
        let stopped = chatA.resolve(listed: turn1.turn.outline, liveTurn: turn1.snapshot)
        #expect(stopped.anomaly == nil)
        #expect(stopped.turn.state == .stopped)
        #expect(stopped.turn.answer == "Chat A turn 1 text.")

        // If a departing row for turn 1 sees a mismatched turn 2 live snapshot, it must not pull
        // turn 2's text into turn 1's row.
        var turn2 = LiveTurn(id: "live-2", sessionID: "session-a")
        turn2.apply(SequencedTurnEvent(seq: 1, event: .textDelta("Chat A turn 2 text.")))
        let mismatched = chatA.resolve(listed: turn1.turn.outline, liveTurn: turn2.snapshot)
        #expect(mismatched.anomaly?.kind == .mismatchedLiveTurnID)
        #expect(mismatched.turn.id == "live-1")
        #expect(mismatched.turn.answer == "Chat A turn 1 text.")

        // Starting a retry / new turn (even before explicit reset, and after reset) never leaks turn 1.
        let emptyTurn2 = LiveTurn(id: "live-2", sessionID: "session-a")
        let freshWithoutReset = chatA.resolve(listed: emptyTurn2.turn.outline, liveTurn: emptyTurn2.snapshot)
        #expect(freshWithoutReset.anomaly == nil)
        #expect(freshWithoutReset.turn.answer.isEmpty)

        chatA.reset()
        let freshAfterReset = chatA.resolve(listed: turn1.turn.outline, liveTurn: nil)
        #expect(freshAfterReset.anomaly == nil)
        #expect(freshAfterReset.turn.answer.isEmpty)

        // Independent conversation B has its own state and never sees chat A's text.
        let sessionB = chatB.resolve(listed: turn1.turn.outline, liveTurn: nil)
        #expect(sessionB.anomaly == nil)
        #expect(sessionB.turn.answer.isEmpty)
    }

    /// A stale transcript page fetched before a turn finished (ending at the last tool result)
    /// must be dropped by `SessionTranscript.isStale`; applying it would roll back the final answer
    /// and make `TranscriptBuilder.markMidTurn` revert the row to "Thinking…".
    @Test func stalePageEndingAtToolResultIsDroppedInsteadOfRollingBackToThinking() {
        let now = Date.now
        let user = SessionMessage(id: 100, role: "user", content: .text("Synthetic question"), timestamp: now.addingTimeInterval(-10))
        let call = SessionMessage(
            id: 101,
            role: "assistant",
            content: .text(""),
            toolCalls: [ToolCall(id: "tc-1", name: "read_file", arguments: #"{"path":"a.md"}"#)],
            timestamp: now.addingTimeInterval(-8)
        )
        let result = SessionMessage(id: 102, role: "tool", content: .text("ok"), toolCallID: "tc-1", toolName: "read_file", timestamp: now.addingTimeInterval(-6))
        let reply = SessionMessage(id: 103, role: "assistant", content: .text("Final synthetic answer."), timestamp: now.addingTimeInterval(-2))

        let completedHeld = [user, call, result, reply]
        let stalePage = SessionTranscript(sessionID: "s-bot", messages: [user, call, result], hasEarlier: true)

        // Confirm the underlying failure mode if a stale page were applied: `markMidTurn` turns it
        // back into a working turn with empty answer ("Thinking…").
        var rolledBack = TranscriptBuilder.build(stalePage.appending(toEarlier: completedHeld))
        let markedMidTurn = TranscriptBuilder.markMidTurn(&rolledBack, messages: stalePage.messages, now: now)
        #expect(markedMidTurn)
        if case .assistant(let reverted)? = rolledBack.last {
            #expect(reverted.state == .streaming)
            #expect(reverted.answer.isEmpty)
        } else {
            Issue.record("expected assistant turn")
        }

        // With `isStale`, a page fetched before `finishTurn`'s rebuild is dropped cleanly.
        #expect(stalePage.isStale(rowsChangedSinceFetch: true, heldNewest: completedHeld.last, heldSessionID: "s-bot"))
        // Fresh fetch (no intervening rebuild) still applies.
        #expect(!stalePage.isStale(rowsChangedSinceFetch: false, heldNewest: completedHeld.last, heldSessionID: "s-bot"))
        // Compression rotating to a new session ID still applies.
        #expect(!stalePage.isStale(rowsChangedSinceFetch: true, heldNewest: completedHeld.last, heldSessionID: "s-bot-old"))
        // Page that includes the final reply is not stale.
        let currentPage = SessionTranscript(sessionID: "s-bot", messages: completedHeld, hasEarlier: true)
        #expect(!currentPage.isStale(rowsChangedSinceFetch: true, heldNewest: completedHeld.last, heldSessionID: "s-bot"))
    }

    /// Preserving a readable completed turn in `heldOver` (as `settleStuckTurn` now does) keeps
    /// the answer visible via `TurnPlacement.place` even when a delayed reload still returns only
    /// tool rows, until the final stored reply arrives.
    @Test func heldReadableTurnSurvivesDelayedReloadWithoutRevertingToThinking() {
        let now = Date.now
        let user = SessionMessage(id: 200, role: "user", content: .text("Synthetic prompt"), timestamp: now.addingTimeInterval(-12))
        let call = SessionMessage(
            id: 201,
            role: "assistant",
            content: .text(""),
            toolCalls: [ToolCall(id: "tc-2", name: "read_file", arguments: #"{"path":"b.md"}"#)],
            timestamp: now.addingTimeInterval(-10)
        )
        let result = SessionMessage(id: 202, role: "tool", content: .text("done"), toolCallID: "tc-2", toolName: "read_file", timestamp: now.addingTimeInterval(-8))

        var live = LiveTurn(id: "live-stuck", sessionID: "s-bot", startedAt: now.addingTimeInterval(-12))
        live.apply(SequencedTurnEvent(seq: 1, event: .toolStarted(id: "tc-2", name: "read_file", preview: "b.md", at: now.addingTimeInterval(-10))))
        live.apply(SequencedTurnEvent(seq: 2, event: .toolFinished(id: "tc-2", name: "read_file", failed: false, duration: 2, resultPreview: "done", at: now.addingTimeInterval(-8))))
        live.apply(SequencedTurnEvent(seq: 3, event: .textDelta("Completed synthetic answer kept across slow DB write.")))
        live.apply(SequencedTurnEvent(seq: 4, event: .completed(output: "Completed synthetic answer kept across slow DB write.", usage: nil, runtime: nil)))

        let partialMessages = [user, call, result]
        let builtPartial = TranscriptBuilder.build(partialMessages)
        let placed = TurnPlacement.place(
            [.assistant(live.heldTurn)],
            userRowID: 200,
            after: 199,
            in: builtPartial,
            messages: partialMessages
        )
        let assistants = placed.compactMap { item -> AssistantTurn? in
            if case .assistant(let turn) = item { turn } else { nil }
        }
        #expect(assistants.count == 1)
        #expect(assistants[0].state == .complete)
        #expect(assistants[0].answer == "Completed synthetic answer kept across slow DB write.")
        #expect(assistants[0].reading(stepsOpen: false)?.text == "Completed synthetic answer kept across slow DB write.")
    }
}
