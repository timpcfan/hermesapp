import Foundation
import Testing
@testable import HermesKit

/// A picked model runs the very next message (`docs/sessions-and-models.md` §4): `config.set`'s
/// receipt is read, a stale runtime is resumed and set again before the prompt, and a set that
/// didn't take is never recorded as applied.
@Suite("Run settings")
struct RunSettingsTests {
    private let sonnet = ModelSelection(provider: "anthropic", model: "claude-sonnet-4-6")
    private let gpt = ModelSelection(provider: "openrouter", model: "openai/gpt-5")

    private var gptValue: String { "openai/gpt-5 --provider openrouter" }
    private var gptHighValue: String { "openai/gpt-5 --provider openrouter --reasoning high" }

    private actor Events {
        enum Event: Equatable, Sendable {
            case set(runtime: String, key: String, value: String)
            case confirmedSet(runtime: String, key: String, value: String)
            case mutate(runtime: String, model: String?, effort: String?)
            case asked(selection: ModelSelection, message: String)
            case reattach
        }

        private(set) var events: [Event] = []

        func add(_ event: Event) { events.append(event) }
    }

    // MARK: - The receipt

    @Test func aReceiptWithAppliedSaysWhatHermesDid() {
        #expect(ConfigSetAnswer(result: .object(["applied": .bool(true)]), error: nil) == .applied(deferred: false))
        #expect(ConfigSetAnswer(result: .object(["applied": .bool(true), "deferred": .bool(false)]), error: nil)
            == .applied(deferred: false))
        #expect(ConfigSetAnswer(result: .object(["applied": .bool(false), "deferred": .bool(true)]), error: nil)
            == .applied(deferred: true))
        #expect(ConfigSetAnswer(result: .object(["applied": .bool(false)]), error: nil) == .failed(message: ""))
        #expect(ConfigSetAnswer(result: .object(["applied": .bool(false), "message": .string("nope")]), error: nil)
            == .failed(message: "nope"))
    }

    @Test func anOlderGatewayWithoutAppliedIsReadByItsFields() {
        // No `applied`: an answer is a set that took, unless `deferred` or `confirm_required` says so.
        #expect(ConfigSetAnswer(result: .object(["key": .string("model"), "value": .string(gptValue)]), error: nil)
            == .applied(deferred: false))
        #expect(ConfigSetAnswer(result: .object(["deferred": .bool(true)]), error: nil) == .applied(deferred: true))
        let confirm = JSONValue.object([
            "confirm_required": .bool(true),
            "confirm_message": .string("It costs more."),
            "warning": .string("It costs more."),
        ])
        #expect(ConfigSetAnswer(result: confirm, error: nil) == .confirmRequired(message: "It costs more."))
        // A selection guard with no message still refuses: the person's pick is never taken.
        #expect(ConfigSetAnswer(result: .object(["confirm_required": .bool(true)]), error: nil)
            == .confirmRequired(message: ""))
    }

    @Test func anErrorIsNeverApplied() {
        #expect(ConfigSetAnswer(result: nil, error: GatewayRPCError(code: 5001, message: "config write failed"))
            == .failed(message: "config write failed"))
        #expect(ConfigSetAnswer(result: nil, error: GatewayRPCError(code: 5032, message: "compute host unavailable"))
            == .failed(message: "compute host unavailable"))
        #expect(ConfigSetAnswer(result: nil, error: GatewayRPCError(code: 4001, message: "session not found"))
            == .sessionNotFound)
        #expect(ConfigSetAnswer(result: nil, error: URLError(.timedOut)) != .applied(deferred: false))
    }

    // MARK: - Applying

    @Test func aDeferredSwitchCountsForThisMessage() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(false), "deferred": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.modelApplied)
        #expect(outcome.applied?.model == gpt)
        #expect(outcome.notice == nil)
        #expect(outcome.runtime == "runtime-1")
        #expect(await events.events == [.set(runtime: "runtime-1", key: "model", value: gptValue)])
    }

    // MARK: - A switch Hermes held for confirmation (docs/sessions-and-models.md §4.1)

    @Test func keepingTheCurrentModelSendsWithWhatItHad() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object([
                    "applied": .bool(false), "confirm_required": .bool(true),
                    "confirm_message": .string("It costs more."),
                ])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { selection, message in
                await events.add(.asked(selection: selection, message: message))
                return .keepCurrentModel
            }
        )
        // Hermes changed nothing, and the person kept it that way: the chat runs what it had.
        #expect(!outcome.modelApplied)
        #expect(outcome.keptCurrentModel)
        #expect(outcome.applied == RunSettings(model: sonnet, effort: nil))
        #expect(outcome.notice == nil)
        #expect(outcome.runtime == "runtime-1")
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .asked(selection: gpt, message: "It costs more."),
        ])
    }

    @Test func aConfirmedSwitchRunsThisMessageOnThePickedModel() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object([
                    "applied": .bool(false), "confirm_required": .bool(true),
                    "confirm_message": .string("It costs more."),
                ])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirmSet: { runtime, key, value in
                await events.add(.confirmedSet(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            confirm: { selection, message in
                await events.add(.asked(selection: selection, message: message))
                return .switchToThePickedModel
            }
        )
        #expect(outcome.modelApplied)
        #expect(!outcome.keptCurrentModel)
        #expect(outcome.applied == RunSettings(model: gpt, effort: nil))
        #expect(outcome.notice == nil)
        // The switch took before the caller's prompt went: the message runs on the pick.
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .asked(selection: gpt, message: "It costs more."),
            .confirmedSet(runtime: "runtime-1", key: "model", value: gptValue),
        ])
    }

    @Test func aConfirmedSwitchCarriesTheLevel() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .high),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["confirm_required": .bool(true), "confirm_message": .string("It costs more.")])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirmSet: { runtime, key, value in
                await events.add(.confirmedSet(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(false), "deferred": .bool(true)])
            },
            confirm: { _, _ in .switchToThePickedModel }
        )
        #expect(outcome.modelApplied)
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: .high))
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptHighValue),
            .confirmedSet(runtime: "runtime-1", key: "model", value: gptHighValue),
        ])
    }

    @Test func aConfirmedSwitchHermesStillRefusesSendsAndSaysSo() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["confirm_required": .bool(true), "confirm_message": .string("It costs more.")])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirmSet: { _, _, _ in
                throw GatewayRPCError(code: 5001, message: "config write failed")
            },
            confirm: { _, _ in .switchToThePickedModel }
        )
        // Confirmed, but Hermes still didn't switch: the chat keeps what it runs, and the message
        // says so instead of claiming the pick.
        #expect(!outcome.modelApplied)
        #expect(outcome.applied?.model == sonnet)
        #expect(outcome.notice == "Hermes didn't switch this chat to gpt-5. It still runs on claude-sonnet-4-6.")
    }

    @Test func aConfirmedSwitchOnADeadRuntimeAsksOnceAndSetsAgainAfterTheResume() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                guard runtime == "runtime-2" else {
                    throw GatewayRPCError(code: 4001, message: "session not found")
                }
                return .object(["confirm_required": .bool(true), "confirm_message": .string("It costs more.")])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirmSet: { runtime, key, value in
                await events.add(.confirmedSet(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            confirm: { selection, message in
                await events.add(.asked(selection: selection, message: message))
                return .switchToThePickedModel
            }
        )
        #expect(outcome.runtime == "runtime-2")
        #expect(outcome.modelApplied)
        #expect(outcome.applied?.model == gpt)
        // One question, asked on the runtime that answered it; the confirmed set goes there.
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .reattach,
            .set(runtime: "runtime-2", key: "model", value: gptValue),
            .asked(selection: gpt, message: "It costs more."),
            .confirmedSet(runtime: "runtime-2", key: "model", value: gptValue),
        ])
    }

    @Test func aConfirmedSwitchWhoseRuntimeDiedIsSetAgainWithoutAsking() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["confirm_required": .bool(true), "confirm_message": .string("It costs more.")])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirmSet: { runtime, key, value in
                await events.add(.confirmedSet(runtime: runtime, key: key, value: value))
                guard runtime == "runtime-2" else {
                    throw GatewayRPCError(code: 4001, message: "session not found")
                }
                return .object(["applied": .bool(true)])
            },
            confirm: { selection, message in
                await events.add(.asked(selection: selection, message: message))
                return .switchToThePickedModel
            }
        )
        #expect(outcome.runtime == "runtime-2")
        #expect(outcome.modelApplied)
        // The person answered Switch once; the consent goes with the resumed runtime.
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .asked(selection: gpt, message: "It costs more."),
            .confirmedSet(runtime: "runtime-1", key: "model", value: gptValue),
            .reattach,
            .confirmedSet(runtime: "runtime-2", key: "model", value: gptValue),
        ])
    }

    @Test func aCancelledQuestionNeverSendsTheMessageOnTheOldModel() async throws {
        let events = Events()
        await #expect(throws: CancellationError.self) {
            _ = try await RunSettingsApply.run(
                wanted: RunSettings(model: gpt, effort: nil),
                applied: RunSettings(model: sonnet, effort: nil),
                runtime: "runtime-1",
                set: { runtime, key, value in
                    await events.add(.set(runtime: runtime, key: key, value: value))
                    return .object(["confirm_required": .bool(true), "confirm_message": .string("It costs more.")])
                },
                reattach: { .init(runtime: "runtime-2", applied: nil) },
                confirmSet: { runtime, key, value in
                    await events.add(.confirmedSet(runtime: runtime, key: key, value: value))
                    return .object(["applied": .bool(true)])
                },
                confirm: { _, _ in throw CancellationError() }
            )
        }
        // Nothing went on either model: the caller gives the message back to the person.
        #expect(await events.events == [.set(runtime: "runtime-1", key: "model", value: gptValue)])
    }

    @Test func aFailedSwitchIsNotRecordedAndSaysSo() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                throw GatewayRPCError(code: 5001, message: "config write failed")
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(!outcome.modelApplied)
        // Never the pick: the chat goes back to the model the session really has.
        #expect(outcome.applied?.model == sonnet)
        #expect(outcome.runtime == "runtime-1")
        let notice = try? #require(outcome.notice)
        #expect(notice?.contains("gpt-5") == true)
        #expect(notice?.contains("claude-sonnet-4-6") == true)
        #expect(await events.events == [.set(runtime: "runtime-1", key: "model", value: gptValue)])
    }

    @Test func aDeadRuntimeIsResumedAndTheModelSetBeforeTheMessage() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .high),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                guard runtime == "runtime-2" else {
                    throw GatewayRPCError(code: 4001, message: "session not found")
                }
                return .object(["applied": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.runtime == "runtime-2")
        #expect(outcome.modelApplied)
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: .high))
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptHighValue),
            .reattach,
            .set(runtime: "runtime-2", key: "model", value: gptHighValue),
        ])
    }

    @Test func aResumedSessionThatAlreadyRunsThePickIsNotSetTwice() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                throw GatewayRPCError(code: 4001, message: "session not found")
            },
            reattach: {
                await events.add(.reattach)
                // Another device's switch landed before the runtime went: the resumed session runs it.
                return .init(runtime: "runtime-2", applied: RunSettings(model: gpt, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.runtime == "runtime-2")
        #expect(outcome.modelApplied)
        #expect(outcome.applied?.model == gpt)
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .reattach,
        ])
    }

    @Test func aPickWhoseSessionVanishedIsResumedAndSetAgain() async throws {
        let events = Events()
        let pick = ModelSwitchCall(profile: nil) { method, params in
            if method == "session.resume" {
                return .object([
                    "session_id": params["session_id"] ?? .string("runtime-2"),
                    "revision": .number(1), "execution_generation": .number(0),
                ])
            }
            let runtime = params["session_id"]?.stringValue ?? ""
            var payload: [String: JSONValue] = [:]
            if case .object(let object)? = params["payload"] { payload = object }
            await events.add(.mutate(
                runtime: runtime,
                model: payload["model"]?.stringValue,
                effort: payload["reasoning"]?.stringValue
            ))
            if runtime == "runtime-1" {
                throw GatewayRPCError(code: 4001, message: "not_found", data: .object([
                    "reason": .string("not_found"),
                ]))
            }
            return .object([
                "session_id": .string(runtime), "revision": .number(2),
                "execution_generation": .number(1), "operation": .string("model"),
                "model": .string("openai/gpt-5"), "provider": .string("openrouter"),
            ])
        }
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .high),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { _, _, _ in
                Issue.record("a session-authority pick must not use config.set")
                return .object(["applied": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel },
            mutate: { runtime, model, effort, _ in
                guard let model else { return .failed(message: "no model") }
                do {
                    return try await pick.pickModel(
                        sessionID: runtime, model: model, effort: effort, confirm: nil
                    ).configSetAnswer
                } catch {
                    return ConfigSetAnswer(result: nil, error: error)
                }
            }
        )
        #expect(outcome.runtime == "runtime-2")
        #expect(outcome.modelApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: .high))
        #expect(await events.events == [
            .mutate(runtime: "runtime-1", model: gpt.model, effort: "high"),
            .reattach,
            .mutate(runtime: "runtime-2", model: gpt.model, effort: "high"),
        ])
    }

    @Test func aCancelledResumeEndsTheRunWithoutSendingOnTheOldModel() async throws {
        let events = Events()
        await #expect(throws: CancellationError.self) {
            _ = try await RunSettingsApply.run(
                wanted: RunSettings(model: gpt, effort: nil),
                applied: RunSettings(model: sonnet, effort: nil),
                runtime: "runtime-1",
                set: { runtime, key, value in
                    await events.add(.set(runtime: runtime, key: key, value: value))
                    throw GatewayRPCError(code: 4001, message: "session not found")
                },
                reattach: {
                    await events.add(.reattach)
                    throw CancellationError()
                },
                confirm: { _, _ in .keepCurrentModel }
            )
        }
        // Nothing was set on the old runtime after the resume was cancelled.
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .reattach,
        ])
    }

    @Test func aResumeThatFailsEndsTheRunInsteadOfRevertingToTheOldModel() async throws {
        let events = Events()
        await #expect(throws: GatewayRPCError.self) {
            _ = try await RunSettingsApply.run(
                wanted: RunSettings(model: gpt, effort: nil),
                applied: RunSettings(model: sonnet, effort: nil),
                runtime: "runtime-1",
                set: { runtime, key, value in
                    await events.add(.set(runtime: runtime, key: key, value: value))
                    throw GatewayRPCError(code: 4001, message: "session not found")
                },
                reattach: {
                    await events.add(.reattach)
                    throw GatewayRPCError(code: 5001, message: "session resume failed")
                },
                confirm: { _, _ in .keepCurrentModel }
            )
        }
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .reattach,
        ])
    }

    @Test func aResumeThatReportsAnotherPickFollowsIt() async throws {
        let events = Events()
        let gemini = ModelSelection(provider: "openrouter", model: "google/gemini-3-pro")
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                throw GatewayRPCError(code: 4001, message: "session not found")
            },
            reattach: {
                await events.add(.reattach)
                // Opening the resumed session took another device's pick: that's what the chat wants now.
                return .init(
                    runtime: "runtime-2", applied: RunSettings(model: gemini, effort: nil),
                    wanted: RunSettings(model: gemini, effort: nil)
                )
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.runtime == "runtime-2")
        #expect(outcome.modelApplied)
        #expect(outcome.applied?.model == gemini)
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: gptValue),
            .reattach,
        ])
    }

    @Test func aFailedEffortIsNotRecordedAndDoesNotHoldTheMessage() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: sonnet, effort: .high),
            applied: RunSettings(model: sonnet, effort: .low),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                throw GatewayRPCError(code: 5001, message: "config write failed")
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        // The model is the one wanted, so the message runs on it; only the effort stays behind.
        #expect(outcome.modelApplied)
        #expect(!outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: sonnet, effort: .low))
        #expect(outcome.notice == nil)
        #expect(await events.events == [.set(runtime: "runtime-1", key: "reasoning", value: "high")])
    }

    @Test func aChatOnTheGatewaysDefaultSetsNoModel() async throws {
        let events = Events()
        // No pick from this device: the session's reported model is not a pick that could fail.
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: nil, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: RunSettings(model: sonnet, effort: nil))
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.modelApplied)
        #expect(outcome.applied?.model == sonnet)
        #expect(outcome.notice == nil)
        #expect(await events.events.isEmpty)
    }

    @Test func nothingChangedMakesNoCalls() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .high),
            applied: RunSettings(model: gpt, effort: .high),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: nil)
            },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.runtime == "runtime-1")
        #expect(outcome.modelApplied)
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: .high))
        #expect(await events.events.isEmpty)
    }

    // MARK: - The level rides the model switch

    @Test func aLevelTheChatAlreadyRanRidesTheNextModelSwitch() async throws {
        // Hermes re-reads the level from the new model's own config as it swaps the model, so
        // "already applied" from before the swap says nothing about after it: set on its own, or
        // not at all as here, the level was gone the moment the pick landed — the chip said High
        // while the turn ran the model's default.
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .high),
            applied: RunSettings(model: sonnet, effort: .high),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.modelApplied)
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: .high))
        // One call, the level in it: Hermes applies it after the swap.
        #expect(await events.events == [.set(runtime: "runtime-1", key: "model", value: gptHighValue)])
    }

    @Test func aQueuedSwitchCarriesTheLevelToo() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .max),
            applied: RunSettings(model: sonnet, effort: .max),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(false), "deferred": .bool(true)])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirm: { _, _ in .keepCurrentModel }
        )
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: .max))
        // Nothing goes to the live session ahead of the swap: the swap would undo it.
        #expect(await events.events == [
            .set(runtime: "runtime-1", key: "model", value: "openai/gpt-5 --provider openrouter --reasoning max"),
        ])
    }

    @Test func autoOnASwitchForgetsTheLevelTheOldModelRan() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: nil),
            applied: RunSettings(model: sonnet, effort: .high),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirm: { _, _ in .keepCurrentModel }
        )
        // Auto is no level to send: the new model's own is what the session runs now.
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: gpt, effort: nil))
        #expect(await events.events == [.set(runtime: "runtime-1", key: "model", value: gptValue)])
    }

    @Test func aSwitchHeldForConfirmationChangesNoEffort() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: gpt, effort: .high),
            applied: RunSettings(model: sonnet, effort: .high),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["confirm_required": .bool(true), "confirm_message": .string("It costs more.")])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirm: { _, _ in .keepCurrentModel }
        )
        // Hermes changed nothing, so nothing about the level changed either: not re-sent, not recorded.
        #expect(outcome.keptCurrentModel)
        #expect(!outcome.modelApplied)
        #expect(outcome.applied == RunSettings(model: sonnet, effort: .high))
        #expect(await events.events == [.set(runtime: "runtime-1", key: "model", value: gptHighValue)])
    }

    @Test func aSwitchValueNamesTheLevelOnlyWhenThereIsOne() {
        #expect(RunSettingsApply.switchValue(gpt, effort: nil) == gptValue)
        #expect(RunSettingsApply.switchValue(gpt, effort: .off) == "openai/gpt-5 --provider openrouter --reasoning none")
        #expect(RunSettingsApply.switchValue(gpt, effort: .max) == "openai/gpt-5 --provider openrouter --reasoning max")
    }

    // MARK: - Auto resets explicitly; a missing level is unknown

    @Test func autoOnTheSameModelResetsTheLevelWithAnExplicitNull() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: sonnet, effort: nil),
            applied: RunSettings(model: sonnet, effort: .high),
            runtime: "runtime-1",
            set: { _, _, _ in
                Issue.record("a level reset must use session.mutate on the authority")
                return .object(["applied": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: nil)
            },
            confirm: { _, _ in .keepCurrentModel },
            mutate: { runtime, model, effort, _ in
                await events.add(.mutate(runtime: runtime, model: model?.model, effort: effort?.rawValue))
                return .applied(deferred: false)
            }
        )
        // The level is nil (Auto) and the baseline now knows that: the explicit reset was sent.
        #expect(outcome.effortApplied)
        #expect(outcome.modelApplied)
        #expect(outcome.applied == RunSettings(model: sonnet, effort: nil))
        #expect(await events.events == [.mutate(runtime: "runtime-1", model: nil, effort: nil)])
    }

    @Test func anUnknownLevelNeverTriggersAnImplicitReset() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: sonnet, effort: nil),
            applied: RunSettings(model: sonnet, effort: nil, effortKnown: false),
            runtime: "runtime-1",
            set: { runtime, key, value in
                await events.add(.set(runtime: runtime, key: key, value: value))
                return .object(["applied": .bool(true)])
            },
            reattach: {
                await events.add(.reattach)
                return .init(runtime: "runtime-2", applied: nil)
            },
            confirm: { _, _ in .keepCurrentModel },
            mutate: { runtime, model, effort, _ in
                await events.add(.mutate(runtime: runtime, model: model?.model, effort: effort?.rawValue))
                return .applied(deferred: false)
            }
        )
        // A report without reasoning_effort is unknown, not Auto: nothing goes, no effort:null reset.
        #expect(outcome.effortApplied)
        #expect(outcome.modelApplied)
        #expect(outcome.applied?.effortKnown == false)
        #expect(await events.events.isEmpty)
    }

    @Test func aNamedLevelOnAnUnknownBaselineIsStillSent() async throws {
        let events = Events()
        let outcome = try await RunSettingsApply.run(
            wanted: RunSettings(model: sonnet, effort: .high),
            applied: RunSettings(model: sonnet, effort: nil, effortKnown: false),
            runtime: "runtime-1",
            set: { _, _, _ in
                Issue.record("a level pick must use session.mutate on the authority")
                return .object(["applied": .bool(true)])
            },
            reattach: { .init(runtime: "runtime-2", applied: nil) },
            confirm: { _, _ in .keepCurrentModel },
            mutate: { runtime, model, effort, _ in
                await events.add(.mutate(runtime: runtime, model: model?.model, effort: effort?.rawValue))
                return .applied(deferred: false)
            }
        )
        #expect(outcome.effortApplied)
        #expect(outcome.applied == RunSettings(model: sonnet, effort: .high))
        #expect(await events.events == [.mutate(runtime: "runtime-1", model: nil, effort: "high")])
    }
}
