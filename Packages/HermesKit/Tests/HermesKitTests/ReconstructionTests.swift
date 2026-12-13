import Testing
@testable import HermesKit

struct ReconstructionTests {
    @Test func projectedOriginalReplyKeepsItsOwnID() {
        let rows = [SessionMessage(id: 50878, role: "tool", content: .text("synthetic result")),
                    SessionMessage(id: 50879, role: "assistant", content: .text("synthetic reply"))]
        guard case .assistant(let turn)? = TranscriptBuilder.build(rows).last else { Issue.record("missing reply"); return }
        #expect(turn.replyMessageID == 50879)
    }
    @Test func unsavedReplyHasNoBoundary() throws {
        let items = TranscriptBuilder.build([SessionMessage(role: "assistant", content: .text("unsaved"))])
        guard case .assistant(let turn)? = items.first else { Issue.record("missing reply"); return }
        #expect(turn.replyMessageID == nil)
    }

    @Test func housekeepingReplyUsesTheAssistantRow() throws {
        let rows = [SessionMessage(id: 10, role: "assistant", content: .text("Answer"),
                                   toolCalls: [ToolCall(id: "c", name: "memory", arguments: "{}")]),
                    SessionMessage(id: 11, role: "tool", content: .text("ok"), toolCallID: "c")]
        guard case .assistant(let turn)? = TranscriptBuilder.build(rows).first else { Issue.record("missing reply"); return }
        #expect(turn.replyMessageID == 10)
    }
    @Test func promptNamesBoundaryAndForbidsReplayingActions() {
        let prompt = ReconstructionPrompt.make(sessionID: "session-old", messageID: 42)
        #expect(prompt.contains("session-old"))
        #expect(prompt.contains("42"))
        #expect(prompt.contains("session_search"))
        #expect(prompt.contains("after the boundary"))
        #expect(prompt.contains("Do not execute"))
        #expect(prompt.contains("gaps"))
        #expect(prompt.contains("may expose messages after the boundary"))
    }
    @Test func replyUsesItsOwnStoredRowRatherThanTurnStart() throws {
        let rows = [
            SessionMessage(id: 1, role: "user", content: .text("Question")),
            SessionMessage(id: 2, role: "assistant", content: .text("Thinking"), toolCalls: [ToolCall(id: "call", name: "terminal", arguments: "{}")]),
            SessionMessage(id: 3, role: "tool", content: .text("ok"), toolCallID: "call"),
            SessionMessage(id: 4, role: "assistant", content: .text("Answer")),
        ]
        let turns = TranscriptBuilder.build(rows).compactMap { item -> AssistantTurn? in
            if case .assistant(let turn) = item { return turn }; return nil
        }
        #expect(try #require(turns.first).replyMessageID == 4)
    }
}
