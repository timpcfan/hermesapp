import Foundation
import Testing
@testable import HermesKit

@Suite("Partial turn receipt boundaries")
struct PersistedTurnTests {
    private static func message(_ id: Int, role: String, displayKind: String? = nil, toolCalls: [ToolCall] = []) -> SessionMessage {
        SessionMessage(id: id, role: role, content: .text("m\(id)"), toolCalls: toolCalls, displayKind: displayKind)
    }

    @Test func partialReceiptBoundsMatchToOwnTurn() {
        let user = Self.message(10, role: "user")
        let own = Self.message(11, role: "assistant")
        let next = Self.message(12, role: "user")
        let later = Self.message(13, role: "assistant")
        let receipt = PersistedTurn(userRowID: 10, rowIDs: [10])
        let exact = PersistedTurn(userRowID: 10, rowIDs: [10, 11], finalAssistantRowID: 11, complete: true)

        #expect(receipt.isStored(in: [user, next, later]) == nil)
        #expect(!TranscriptBuilder.holdsTurn([user, next, later], after: 9, persisted: receipt))
        #expect(!TranscriptBuilder.holdsTurn([next, later], after: 9, persisted: receipt))
        #expect(TranscriptBuilder.holdsTurn([user, own, next], after: 9, persisted: receipt))
        #expect(TranscriptBuilder.holdsTurn([user, own, next, later], after: 9, persisted: receipt))

        let ownTool = Self.message(11, role: "assistant", toolCalls: [ToolCall(id: "c1", name: "terminal", arguments: "{}")])
        #expect(!TranscriptBuilder.holdsTurn([user, ownTool, next, later], after: 9, persisted: receipt))

        let unrelatedFail = Self.message(13, role: "user", displayKind: "failed_turn")
        #expect(!TranscriptBuilder.holdsTurn([user, next, unrelatedFail], after: 9, persisted: receipt))

        let ownFail = Self.message(11, role: "user", displayKind: "failed_turn")
        #expect(TranscriptBuilder.holdsTurn([user, ownFail], after: 9, persisted: receipt))

        let steer = Self.message(11, role: "user", displayKind: "steer")
        #expect(TranscriptBuilder.holdsTurn([user, steer, later], after: 9, persisted: receipt))

        #expect(!TranscriptBuilder.holdsTurn([next], after: 9, persisted: receipt, stopped: true))
        #expect(TranscriptBuilder.holdsTurn([user], after: 9, persisted: receipt, stopped: true))

        #expect(!TranscriptBuilder.holdsTurn([user, next, later], after: 9, persisted: exact))
        #expect(TranscriptBuilder.holdsTurn([user, own, next, later], after: 9, persisted: exact))

        let redirect = PersistedTurn(userRowID: 10, rowIDs: [10, 12])
        #expect(TranscriptBuilder.holdsTurn([user, next, later], after: 9, persisted: redirect))

        #expect(TranscriptBuilder.holdsTurn([user, own], after: 9, persisted: nil))
    }

    @Test func absentAnchorWaitsUntilAnchorAndReplyArrive() {
        let user = Self.message(10, role: "user")
        let own = Self.message(11, role: "assistant")
        let next = Self.message(12, role: "user")
        let later = Self.message(13, role: "assistant")
        let receipt = PersistedTurn(userRowID: 10, rowIDs: [10])

        #expect(!TranscriptBuilder.holdsTurn([next, later], after: 9, persisted: receipt))
        #expect(TranscriptBuilder.holdsTurn([user, own, next, later], after: 9, persisted: receipt))
    }
}
