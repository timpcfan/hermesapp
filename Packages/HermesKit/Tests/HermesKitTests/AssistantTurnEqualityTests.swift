import Foundation
import Testing
@testable import HermesKit

/// A turn is compared by hand, so that a frame of a streaming reply, where only the answer has
/// changed, doesn't compare every step first. That comparison must decide exactly as comparing
/// the turn's fields one by one does.
struct AssistantTurnEqualityTests {
    /// A turn with every field set, so that a field left out of `==` would show.
    private func turn() throws -> AssistantTurn {
        var turn = AssistantTurn(
            id: "turn-1",
            steps: [
                .reasoning(id: "r1", text: "Thinking it through."),
                .tool(Self.tool(result: "ok", status: .succeeded)),
                .narration(id: "n1", text: "Done."),
            ],
            answer: "The release build finished.",
            state: .complete,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 20)
        )
        turn.plan = [PlanItem(id: "p1", content: "Build", status: .completed)]
        turn.replyMessageID = 7
        turn.usage = TokenUsage(inputTokens: 10, outputTokens: 20, totalTokens: 30, avgTPS: 5, avgLatency: 1, cacheHitPercent: 50, apiCalls: 2)
        turn.warning = "The context was compressed."
        var models = ModelsProgress()
        models.references = [ModelsProgress.Reference(label: "A", isDone: true, text: "a")]
        models.total = 2
        models.aggregator = "B"
        turn.models = models
        turn.steers = [SteerNote(id: "s1", text: "and update the docs", afterStep: 1, timestamp: Date(timeIntervalSince1970: 5))]
        turn.audio = [AgentAudio(path: "/tmp/tts/reply.ogg", isVoice: true)]
        turn.attachments = [try #require(ReplyAttachment(path: "/a/report.pdf"))]
        turn.providerProblem = ProviderProblem(kind: .key(envVar: "OPENAI_API_KEY"))
        turn.review = "Checked the changelog."
        turn.keptQuiet = true
        turn.questions = [SettledQuestion(id: "q1", parts: [SettledQuestion.Part(question: "Ship it?", choices: ["Yes", "No"], answer: .given(picks: ["Yes"], words: "yes"))], outcome: .answered)]
        return turn
    }

    private static func tool(result: String, status: ToolActivity.Status, command: String = "make release") -> ToolActivity {
        ToolActivity(
            id: "t1", callID: "call-1", name: "terminal", preview: command,
            arguments: .object(["command": .string(command), "flags": .array([.number(1), .bool(true), .null])]),
            result: result, status: status, startedAt: Date(timeIntervalSince1970: 10), duration: 2
        )
    }

    /// What the compiler's own comparison did: every stored property, one by one.
    private func sameFields(_ a: AssistantTurn, _ b: AssistantTurn) -> Bool {
        a.id == b.id && a.steps == b.steps && a.answer == b.answer && a.replyMessageID == b.replyMessageID && a.state == b.state && a.startedAt == b.startedAt
            && a.finishedAt == b.finishedAt && a.plan == b.plan && a.usage == b.usage && a.warning == b.warning
            && a.models == b.models && a.steers == b.steers && a.audio == b.audio && a.attachments == b.attachments
            && a.providerProblem == b.providerProblem && a.review == b.review && a.keptQuiet == b.keptQuiet
            && a.questions == b.questions
    }

    @Test func turnsWithTheSameFieldsAreEqual() throws {
        let a = try turn(), b = try turn()
        #expect(a == b)
        #expect(sameFields(a, b))
        #expect(a.hashValue == b.hashValue)
        #expect(AssistantTurn(id: "empty") == AssistantTurn(id: "empty"))
    }

    @Test func onlyTheAnswerDiffers() throws {
        let a = try turn()
        var rewritten = a
        rewritten.answer = "The release build failed."
        var streamed = a
        streamed.answer += " Signed."
        for b in [rewritten, streamed] {
            #expect(a != b)
            #expect(!sameFields(a, b))
            #expect((a == b) == sameFields(a, b))
        }
        #expect(streamed != rewritten)
    }

    @Test func onlyTheStepsDiffer() throws {
        let a = try turn()
        var otherResult = a
        otherResult.steps[1] = .tool(Self.tool(result: "failed", status: .failed))
        var otherArguments = a
        otherArguments.steps[1] = .tool(Self.tool(result: "ok", status: .succeeded, command: "make notarize"))
        var added = a
        added.steps.append(.reasoning(id: "r2", text: "One more thought."))
        var removed = a
        removed.steps.removeLast()
        for b in [otherResult, otherArguments, added, removed] {
            #expect(a != b)
            #expect(!sameFields(a, b))
            #expect((a == b) == sameFields(a, b))
        }
    }

    @Test func everyFieldDecidesAlone() throws {
        let a = try turn()
        let changes: [(String, (inout AssistantTurn) -> Void)] = [
            ("id", { $0.id = "turn-2" }),
            ("steps", { $0.steps.removeLast() }),
            ("answer", { $0.answer += " Signed." }),
            ("replyMessageID", { $0.replyMessageID = nil }),
            ("state", { $0.state = .failed("The gateway went away.") }),
            ("startedAt", { $0.startedAt = nil }),
            ("finishedAt", { $0.finishedAt = Date(timeIntervalSince1970: 21) }),
            ("plan", { $0.plan = [] }),
            ("usage", { $0.usage = nil }),
            ("warning", { $0.warning = nil }),
            ("models", { $0.models = nil }),
            ("steers", { $0.steers = [] }),
            ("audio", { $0.audio = [] }),
            ("attachments", { $0.attachments = [] }),
            ("providerProblem", { $0.providerProblem = nil }),
            ("review", { $0.review = nil }),
            ("keptQuiet", { $0.keptQuiet = false }),
            ("questions", { $0.questions = [] }),
        ]
        #expect(changes.count == Mirror(reflecting: a).children.count, "every stored property is changed in turn")
        for (name, change) in changes {
            var b = a
            change(&b)
            #expect(a != b, "\(name) was left out of ==")
            #expect(!sameFields(a, b), "\(name) didn't change the fields")
        }
    }
}
