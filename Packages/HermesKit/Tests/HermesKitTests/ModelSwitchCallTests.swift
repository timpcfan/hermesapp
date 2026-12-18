import Foundation
import Testing
@testable import HermesKit

/// The payload a `session.mutate` frame carried, for the assertions below.
private func jsonObject(_ value: JSONValue?) -> [String: JSONValue] {
    if case .object(let object)? = value { return object }
    return [:]
}

/// A pick on a gateway with the session authority is the revision-fenced `session.mutate`
/// operation: `config.set model` is refused there (`use_session_mutation_model`), so a pick sent
/// that way never lands (`gateway/session_busy_controls.py`, `docs/sessions-and-models.md` §4).
@Suite("Model switch mutation")
struct ModelSwitchCallTests {
    private let minimax = ModelSelection(provider: "magpie", model: "auto/minimax-m4")
    private let deepseek = ModelSelection(provider: "custom:magpie", model: "auto/deepseek-v4.1-flash")

    private actor Sent {
        enum Call: Equatable, Sendable {
            case resume(sessionID: String)
            case mutate(operation: String, payload: [String: JSONValue], revision: Int, generation: Int, requestID: String)
        }

        private(set) var calls: [Call] = []
        func add(_ call: Call) { calls.append(call) }
    }

    private func answer(_ result: JSONValue) -> ModelSwitchCall.Answer {
        ModelSwitchCall.answer(result)
    }

    // MARK: - Reading the authority's answers

    @Test func theChangeIsReadFromItsModel() {
        let result: JSONValue = .object([
            "session_id": .string("local-x"), "revision": .number(13),
            "execution_generation": .number(6), "operation": .string("model"),
            "model": .string("auto/minimax-m4"), "provider": .string("magpie"),
        ])
        #expect(answer(result) == .applied(deferred: false))
    }

    @Test func aGuardedPickIsReadWithItsToken() {
        let result: JSONValue = .object([
            "status": .string("confirmation_required"), "confirm_required": .bool(true),
            "confirm": .string("tok-1"), "confirm_message": .string("It costs more."),
        ])
        #expect(answer(result) == .confirmRequired(message: "It costs more.", token: "tok-1"))
    }

    @Test func aRunningTurnDefersThePick() {
        let result: JSONValue = .object([
            "session_id": .string("local-x"), "operation": .string("model"),
            "status": .string("deferred"), "model": .string("auto/minimax-m4"),
        ])
        #expect(answer(result) == .applied(deferred: true))
    }

    @Test func aRefusalNamesItsReason() {
        #expect(answer(.object(["status": .string("refused"), "reason": .string("model_resolution_failed")]))
            == .failed(message: "model_resolution_failed"))
    }

    // MARK: - The call itself

    @Test func aPickReadsTheFencesThenMutates() async throws {
        let sent = Sent()
        let call = ModelSwitchCall(profile: "paimon") { method, params in
            switch method {
            case "session.resume":
                await sent.add(.resume(sessionID: params["session_id"]?.stringValue ?? ""))
                return .object([
                    "session_id": .string("local-x"), "revision": .number(11),
                    "execution_generation": .number(4),
                ])
            case "session.mutate":
                await sent.add(.mutate(
                    operation: params["operation"]?.stringValue ?? "",
                    payload: jsonObject(params["payload"]),
                    revision: params["expected_revision"]?.truncatedIntValue ?? -1,
                    generation: params["expected_generation"]?.truncatedIntValue ?? -1,
                    requestID: params["request_id"]?.stringValue ?? ""
                ))
                return .object([
                    "session_id": .string("local-x"), "revision": .number(12),
                    "execution_generation": .number(5), "operation": .string("model"),
                    "model": .string("auto/minimax-m4"), "provider": .string("magpie"),
                ])
            default:
                Issue.record("unexpected method \(method)")
                return .null
            }
        }
        let result = try await call.pickModel(sessionID: "local-x", model: minimax,
                                              effort: .high, confirm: nil)
        #expect(result == .applied(deferred: false))
        let calls = await sent.calls
        #expect(calls.count == 2)
        guard case .mutate(let operation, let payload, let revision, let generation, _) = calls.last else {
            Issue.record("no mutate sent")
            return
        }
        #expect(operation == "model")
        #expect(payload["model"]?.stringValue == "auto/minimax-m4")
        #expect(payload["provider"]?.stringValue == "magpie")
        // The chat's level rides with the pick: Hermes applies the two in one commit.
        #expect(payload["reasoning"]?.stringValue == "high")
        #expect(payload["confirm"] == nil)
        #expect(revision == 11)
        #expect(generation == 4)
    }

    @Test func theConfirmedPickCarriesTheToken() async throws {
        let sent = Sent()
        let call = ModelSwitchCall(profile: nil) { method, params in
            if method == "session.resume" {
                return .object([
                    "session_id": .string("local-x"), "revision": .number(1),
                    "execution_generation": .number(0),
                ])
            }
            await sent.add(.mutate(
                operation: params["operation"]?.stringValue ?? "",
                payload: jsonObject(params["payload"]),
                revision: params["expected_revision"]?.truncatedIntValue ?? -1,
                generation: params["expected_generation"]?.truncatedIntValue ?? -1,
                requestID: params["request_id"]?.stringValue ?? ""
            ))
            return .object([
                "session_id": .string("local-x"), "revision": .number(2),
                "execution_generation": .number(1), "operation": .string("model"),
                "model": .string("auto/minimax-m4"), "provider": .string("magpie"),
            ])
        }
        _ = try await call.pickModel(sessionID: "local-x", model: minimax, effort: nil, confirm: "tok-9")
        let calls = await sent.calls
        guard case .mutate(_, let payload, _, _, _) = calls.last else {
            Issue.record("no mutate sent")
            return
        }
        #expect(payload["confirm"]?.stringValue == "tok-9")
        #expect(payload["reasoning"] == nil)
    }

    @Test func autoReasoningSendsItsExplicitNullEffort() async throws {
        let sent = Sent()
        let call = ModelSwitchCall(profile: nil) { method, params in
            if method == "session.resume" {
                return .object([
                    "session_id": .string("local-x"), "revision": .number(1),
                    "execution_generation": .number(0),
                ])
            }
            await sent.add(.mutate(
                operation: params["operation"]?.stringValue ?? "",
                payload: jsonObject(params["payload"]),
                revision: params["expected_revision"]?.truncatedIntValue ?? -1,
                generation: params["expected_generation"]?.truncatedIntValue ?? -1,
                requestID: params["request_id"]?.stringValue ?? ""
            ))
            return .object([
                "session_id": .string("local-x"), "revision": .number(2),
                "execution_generation": .number(1), "operation": .string("reasoning"),
                "model": .string("auto/minimax-m4"), "provider": .string("magpie"),
                "effort": .null,
            ])
        }
        let result = try await call.pickEffort(sessionID: "local-x", effort: nil)
        #expect(result == .applied(deferred: false))
        let calls = await sent.calls
        guard case .mutate(let operation, let payload, _, _, _) = calls.last else {
            Issue.record("no mutate sent")
            return
        }
        #expect(operation == "reasoning")
        // Auto is the operation's explicit null: omitting `effort` would be invalid, not Auto.
        #expect(payload["effort"] == .null)
        #expect(payload["model"] == nil)
    }

    @Test func aLostRaceIsSentAgainWithTheFreshFences() async throws {
        let sent = Sent()
        let state = RetryState()
        let call = ModelSwitchCall(profile: nil) { method, params in
            if method == "session.resume" {
                return .object([
                    "session_id": .string("local-x"), "revision": .number(7),
                    "execution_generation": .number(2),
                ])
            }
            await sent.add(.mutate(
                operation: params["operation"]?.stringValue ?? "",
                payload: jsonObject(params["payload"]),
                revision: params["expected_revision"]?.truncatedIntValue ?? -1,
                generation: params["expected_generation"]?.truncatedIntValue ?? -1,
                requestID: params["request_id"]?.stringValue ?? ""
            ))
            if await state.first {
                await state.spent()
                throw GatewayRPCError(code: 4001, message: "revision_conflict", data: .object([
                    "reason": .string("revision_conflict"),
                    "session_id": .string("local-x"),
                    "revision": .number(8), "execution_generation": .number(3),
                ]))
            }
            return .object([
                "session_id": .string("local-x"), "revision": .number(9),
                "execution_generation": .number(4), "operation": .string("model"),
                "model": .string("auto/minimax-m4"), "provider": .string("magpie"),
            ])
        }
        let result = try await call.pickModel(sessionID: "local-x", model: minimax, effort: nil, confirm: nil)
        #expect(result == .applied(deferred: false))
        let calls = await sent.calls
        #expect(calls.count == 2)
        guard case .mutate(_, _, let revision, let generation, let firstID) = calls.first,
              case .mutate(_, _, let retryRevision, let retryGeneration, let retryID) = calls.last else {
            Issue.record("unexpected calls")
            return
        }
        #expect((revision, generation) == (7, 2))
        #expect((retryRevision, retryGeneration) == (8, 3))
        // The same request id: Hermes applies the change at most once.
        #expect(firstID == retryID)
    }

    @Test func aBusyTurnTakesThePickForTheNextOne() async throws {
        let call = ModelSwitchCall(profile: nil) { method, _ in
            if method == "session.resume" {
                return .object([
                    "session_id": .string("local-x"), "revision": .number(1),
                    "execution_generation": .number(5),
                ])
            }
            throw GatewayRPCError(code: 4001, message: "session_busy", data: .object([
                "reason": .string("session_busy"),
            ]))
        }
        #expect(try await call.pickModel(sessionID: "local-x", model: minimax, effort: nil, confirm: nil)
            == .applied(deferred: true))
    }

    @Test func aSessionThatVanishedBeforeTheMutationIsReportedForResume() async throws {
        let sent = Sent()
        let call = ModelSwitchCall(profile: nil) { method, params in
            if method == "session.resume" {
                return .object([
                    "session_id": .string("local-x"), "revision": .number(3),
                    "execution_generation": .number(1),
                ])
            }
            await sent.add(.mutate(
                operation: params["operation"]?.stringValue ?? "",
                payload: jsonObject(params["payload"]),
                revision: params["expected_revision"]?.truncatedIntValue ?? -1,
                generation: params["expected_generation"]?.truncatedIntValue ?? -1,
                requestID: params["request_id"]?.stringValue ?? ""
            ))
            throw GatewayRPCError(code: 4001, message: "not_found", data: .object([
                "reason": .string("not_found"),
            ]))
        }
        let result = try await call.pickModel(sessionID: "local-x", model: minimax, effort: .high, confirm: nil)
        #expect(result.configSetAnswer == .sessionNotFound)
        #expect(await sent.calls.count == 1)
    }

    private actor RetryState {
        private(set) var first = true
        func spent() { first = false }
    }
}
