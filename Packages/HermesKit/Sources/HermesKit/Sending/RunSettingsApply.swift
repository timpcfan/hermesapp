import Foundation

/// Sets a chat's model and reasoning effort on its gateway session before a turn, and says whether
/// the turn will really run on them (`docs/sessions-and-models.md` §4).
///
/// A stale runtime (`config.set` answers 4001) is resumed through `reattach` and the settings go
/// on the new runtime, before the caller submits its prompt: a picked model must run the very next
/// message, not the one after it. A set that didn't take is never recorded as applied, and a model
/// that will not run this message is said plainly (`notice`).
///
/// A selection guard's `confirm_required` stops here: `confirm` asks the person and this call
/// returns only once they answered (§4.1). Switch sends the set again with
/// `confirm_expensive_model: true` and records it only if it took; Keep Current Model leaves the
/// chat's settings as they were. Either way the caller's prompt then goes out: the message is
/// never sent on a model Hermes held back, and never left behind.
///
/// A model pick carries the chat's level, level changed or not: Hermes re-reads the level from the
/// new model's own config as it swaps the model, so one set on its own would be gone the moment
/// the pick landed.
///
/// Auto is a level too: when the session is known to run an explicit level and the chat wants Auto
/// (nil), the level is reset explicitly (`session.mutate` `reasoning` with `effort: null`). An
/// unknown level (a report without `reasoning_effort`) is never treated as Auto and never triggers
/// that reset.
public enum RunSettingsApply {
    /// The runtime a resume gave back, and the settings Hermes reports for it.
    public struct Reattach: Equatable, Sendable {
        public var runtime: String
        public var applied: RunSettings?
        /// What the chat wants now, when opening the resumed session changed it (another device's
        /// pick, which the chat follows). Nil keeps what was asked for.
        public var wanted: RunSettings?

        public init(runtime: String, applied: RunSettings?, wanted: RunSettings? = nil) {
            self.runtime = runtime
            self.applied = applied
            self.wanted = wanted
        }
    }

    /// What the session runs after the attempt, and what to tell the person.
    public struct Outcome: Equatable, Sendable {
        /// The runtime the prompt must go to (a resumed one after 4001).
        public var runtime: String
        /// The settings the session runs as far as this device knows. A model that didn't take is
        /// the one the chat already had, never the picked one.
        public var applied: RunSettings?
        public var modelApplied: Bool
        public var effortApplied: Bool
        /// The person was asked and kept the chat's model: nothing changed, and there is nothing
        /// to tell them.
        public var keptCurrentModel: Bool
        /// The sentence to show when this message runs on another model than the one picked.
        public var notice: String?

        public init(
            runtime: String, applied: RunSettings?, modelApplied: Bool, effortApplied: Bool,
            keptCurrentModel: Bool = false, notice: String? = nil
        ) {
            self.runtime = runtime
            self.applied = applied
            self.modelApplied = modelApplied
            self.effortApplied = effortApplied
            self.keptCurrentModel = keptCurrentModel
            self.notice = notice
        }
    }

    /// - Parameters:
    ///   - wanted: The chat's model and effort now.
    ///   - applied: What the session was last known to run.
    ///   - runtime: The runtime id to set them on.
    ///   - set: one `config.set`: runtime, key, value.
    ///   - reattach: resumes the chat after 4001 and says what Hermes reports for the new runtime.
    ///     Throwing ends the run before anything is sent, `CancellationError` (Stop) included.
    ///   - confirmSet: the `config.set` after the person confirmed a switch, with
    ///     `confirm_expensive_model: true`. Nil uses `set`.
    ///   - confirm: asks the person about a switch Hermes held for confirmation, and returns only
    ///     when they answered. Throwing `CancellationError` ends the turn (Stop).
    ///   - mutate: a gateway with the session authority takes a pick as `session.mutate`
    ///     (`gateway/session_mutations.py`): it refuses `config.set model` with
    ///     `use_session_mutation_model`, so a pick sent that way never lands. When present this
    ///     replaces `set`/`confirmSet` for the model, and the effort set when the model isn't the
    ///     thing changing.
    public static func run(
        wanted: RunSettings,
        applied: RunSettings?,
        runtime: String,
        set: @escaping @Sendable (_ runtime: String, _ key: String, _ value: String) async throws -> JSONValue,
        reattach: @Sendable () async throws -> Reattach,
        confirmSet: (@Sendable (_ runtime: String, _ key: String, _ value: String) async throws -> JSONValue)? = nil,
        confirm: @Sendable (_ selection: ModelSelection, _ message: String) async throws -> ModelSwitchDecision,
        mutate: (@Sendable (_ runtime: String, _ model: ModelSelection?, _ effort: ReasoningEffort?,
                            _ confirmed: Bool) async -> ConfigSetAnswer)? = nil
    ) async throws -> Outcome {
        var wanted = wanted
        var runtime = runtime
        var effective = applied ?? RunSettings()
        // No pick from this device (the chat runs the gateway's default) is nothing to set: the
        // default is not a model name, and picking it back is not a switch.
        var modelApplied = wanted.model == nil || wanted.model == effective.model
        /// Whether the effort the session runs is the one the chat wants. Wanted Auto (nil) against
        /// an unknown baseline is unknown, not a reset to send: missing effort stays untouched.
        func effortSettled() -> Bool {
            if let wantedEffort = wanted.effort {
                return effective.effortKnown && effective.effort == wantedEffort
            }
            return !effective.effortKnown || effective.effort == nil
        }
        var effortApplied = effortSettled()
        // The model needs no further set this send: it took, the person kept it, or Hermes
        // refused it after the resume a send gets.
        var modelSettled = false
        var keptCurrentModel = false
        var switchFailed = false
        // The person answered Switch: a set on a runtime a later resume gave back carries their
        // consent with it, and never asks again (`docs/sessions-and-models.md` §4.1).
        var confirmedModel: ModelSelection?
        var reattached = false

        let confirmedSet = confirmSet ?? set

        func setConfig(
            _ set: @Sendable (_ runtime: String, _ key: String, _ value: String) async throws -> JSONValue,
            _ key: String, _ value: String
        ) async -> ConfigSetAnswer {
            do {
                return ConfigSetAnswer(result: try await set(runtime, key, value), error: nil)
            } catch {
                return ConfigSetAnswer(result: nil, error: error)
            }
        }

        /// A new runtime starts from what Hermes reports for it, so what this device knew about the
        /// old one is set again where it differs. One resume per send: a second 4001 is a failure.
        func resume() async throws -> Bool {
            guard !reattached else { return false }
            reattached = true
            let resumed = try await reattach()
            runtime = resumed.runtime
            if let updated = resumed.wanted { wanted = updated }
            effective = resumed.applied ?? RunSettings()
            modelApplied = wanted.model == nil || wanted.model == effective.model
            effortApplied = effortSettled()
            return true
        }

        /// Sets the model. Once the person confirmed the switch, the set carries their answer (and
        /// a new runtime it reached through a resume is not asked about again).
        func setModel(_ model: ModelSelection) async -> ConfigSetAnswer {
            if let mutate {
                return await mutate(runtime, model, wanted.effort, confirmedModel == model)
            }
            let value = Self.switchValue(model, effort: wanted.effort)
            if confirmedModel == model {
                return await setConfig(confirmedSet, "model", value)
            }
            return await setConfig(set, "model", value)
        }

        func modelTook(_ model: ModelSelection) {
            modelApplied = true
            effective.model = model
            // A swap makes Hermes re-read the level from the new model's own config, so what
            // the session ran before it says nothing about now: it runs the level that rode
            // along, or with Auto the new model's own.
            effective.effort = wanted.effort
            effective.effortKnown = true
            effortApplied = true
        }

        /// Sets what differs. Returns whether it resumed the chat, so the caller can go once more
        /// on the runtime Hermes gave back.
        func applyOnce() async throws -> Bool {
            if !modelApplied, !modelSettled, let model = wanted.model {
                let answer = await setModel(model)
                if case .sessionNotFound = answer, try await resume() { return true }
                switch answer {
                case .applied:
                    modelTook(model)
                case .confirmRequired(let message):
                    if confirmedModel == model {
                        // Confirmed already, and Hermes still holds it: the message goes on what
                        // the chat runs, said plainly below.
                        switchFailed = true
                        modelSettled = true
                    } else {
                        switch try await confirm(model, message) {
                        case .switchToThePickedModel:
                            confirmedModel = model
                            let confirmed = await setModel(model)
                            if case .sessionNotFound = confirmed, try await resume() { return true }
                            switch confirmed {
                            case .applied:
                                modelTook(model)
                            case .confirmRequired, .sessionNotFound, .failed:
                                switchFailed = true
                                modelSettled = true
                            }
                        case .keepCurrentModel:
                            keptCurrentModel = true
                            modelSettled = true
                        }
                    }
                case .sessionNotFound, .failed:
                    modelSettled = true
                }
            }
            if !effortApplied {
                // A named level always goes. Auto is a reset only when the session is known to run
                // another level and the authority's `reasoning` payload can null it; an unknown
                // baseline (no `reasoning_effort` reported) is never reset implicitly.
                let reset = wanted.effort == nil && effective.effortKnown && effective.effort != nil
                if wanted.effort != nil || (reset && mutate != nil) {
                    let answer: ConfigSetAnswer
                    if let mutate {
                        // A level on its own is the `reasoning` operation; a nil effort is the
                        // operation's explicit null back to Auto (`gateway/session_mutation_policy.py`).
                        // A level picked with a model rode in that pick's payload already
                        // (`modelTook` clears the set).
                        answer = await mutate(runtime, nil, wanted.effort, false)
                    } else if let effort = wanted.effort {
                        answer = await setConfig(set, "reasoning", effort.rawValue)
                    } else {
                        // The old config write has no reset; nothing to send.
                        answer = .failed(message: "")
                    }
                    if case .sessionNotFound = answer, try await resume() { return true }
                    if case .applied = answer {
                        effortApplied = true
                        effective.effort = wanted.effort
                        effective.effortKnown = true
                    }
                }
            }
            return false
        }

        if try await applyOnce() {
            _ = try await applyOnce()
        }

        var notice: String?
        if let model = wanted.model, !modelApplied, !keptCurrentModel {
            notice = switchFailed
                ? Self.confirmedNotice(wanted: model, used: effective.model)
                : Self.notice(wanted: model, used: effective.model)
        }

        return Outcome(
            runtime: runtime, applied: effective, modelApplied: modelApplied,
            effortApplied: effortApplied, keptCurrentModel: keptCurrentModel, notice: notice
        )
    }

    /// The `config.set {key: "model"}` value for a pick. The chat's level rides with the model
    /// (`--reasoning <level>`, hermes-agent v0.21.6+): Hermes applies it after the swap, and
    /// together with it when the swap is queued for the next turn.
    public static func switchValue(_ model: ModelSelection, effort: ReasoningEffort?) -> String {
        var value = "\(model.model) --provider \(model.provider)"
        if let effort { value += " --reasoning \(effort.rawValue)" }
        return value
    }

    /// The sentence for a model that didn't take: the one picked, and the one the message runs on.
    public static func notice(wanted: ModelSelection, used: ModelSelection?) -> String {
        let used = used.map(\.shortName) ?? String(localized: "the model the chat already had")
        return String(localized: "Hermes didn't switch this chat to \(wanted.shortName). This message runs on \(used).")
    }

    /// The sentence for a switch the person confirmed that Hermes still didn't make: the chat
    /// keeps running what it ran.
    public static func confirmedNotice(wanted: ModelSelection, used: ModelSelection?) -> String {
        let used = used.map(\.shortName) ?? String(localized: "the model the chat already had")
        return String(localized: "Hermes didn't switch this chat to \(wanted.shortName). It still runs on \(used).")
    }
}
