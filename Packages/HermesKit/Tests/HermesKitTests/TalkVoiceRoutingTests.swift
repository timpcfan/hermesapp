import Foundation
import Testing
@testable import HermesKit

/// Routing spoken requests and sending spoken commentary with Realtime (`docs/voice.md` §4.1,
/// §4.3).
@Suite("Talk voice routing")
struct TalkVoiceRoutingTests {
    @Test func aPendingApprovalTakesTheSpokenAnswer() {
        #expect(TalkInputRouter.route("allow once", pendingApproval: true, clarifying: false, hasTypedRequest: false, stopWords: 2) == .approval)
        // A deny word still answers the approval rather than becoming a new turn or stopping the call.
        #expect(TalkInputRouter.route("stop", pendingApproval: true, clarifying: false, hasTypedRequest: false, stopWords: 2) == .approval)
    }

    @Test func aClarifyQuestionTakesTheSpokenAnswer() {
        #expect(TalkInputRouter.route("the second one", pendingApproval: false, clarifying: true, hasTypedRequest: false, stopWords: 3) == .clarify)
    }

    @Test func secretsAskForTheCardAndStopPhrasesStop() {
        #expect(TalkInputRouter.route("hunter2", pendingApproval: false, clarifying: false, hasTypedRequest: true, stopWords: 3) == .typeOnCard)
        #expect(TalkInputRouter.route("stop", pendingApproval: false, clarifying: false, hasTypedRequest: false, stopWords: 3) == .stop)
        #expect(TalkInputRouter.route("stop now please", pendingApproval: false, clarifying: false, hasTypedRequest: false, stopWords: 2) == .turn)
        #expect(TalkInputRouter.route("stop now please", pendingApproval: false, clarifying: false, hasTypedRequest: false, stopWords: 3) == .stop)
        #expect(TalkInputRouter.route("check the NAS", pendingApproval: false, clarifying: false, hasTypedRequest: false, stopWords: 3) == .turn)
    }

    @Test func commentaryIsSentWithItsDelegationOrNull() {
        let withDelegation = RealtimeEvents.commentary(delegation: "deleg_1", eventID: "say_1", content: "I need your OK to run a command.")
        #expect(withDelegation["type"]?.stringValue == "session.commentary.append")
        #expect(withDelegation["delegation_id"]?.stringValue == "deleg_1")
        #expect(withDelegation["event_id"]?.stringValue == "say_1")
        #expect(withDelegation["content"]?.stringValue == "I need your OK to run a command.")

        let noDelegation = RealtimeEvents.commentary(delegation: nil, eventID: "say_2", content: "I need you to type that. It's on the card.")
        #expect(noDelegation["delegation_id"] == .null)
        #expect(noDelegation["type"]?.stringValue == "session.commentary.append")
    }

    @Test func commentaryChunksLongSpeech() {
        let text = "First sentence is here. Second sentence is here. Third sentence is here."
        let chunks = RealtimeEvents.chunks(text, limit: 30)
        #expect(chunks.count > 1)
        #expect(chunks.allSatisfy { $0.count <= 30 })
        #expect(chunks.joined(separator: " ").contains("First sentence"))
        #expect(chunks.joined(separator: " ").contains("Third sentence"))
    }
}
