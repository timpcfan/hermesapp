import Testing
@testable import HermesKit

/// A chat follows the model picked for it on another device (#104, `docs/sessions-and-models.md` §4).
@Suite("A chat's model follows other devices")
struct ChatModelFollowTests {
    private let sonnet = ModelSelection(provider: "openrouter", model: "anthropic/claude-sonnet-4.6")
    private let opus = ModelSelection(provider: "anthropic", model: "claude-opus-5-5")
    private let gpt = ModelSelection(provider: "openai-codex", model: "gpt-6-sol")
    private let options = ModelOptions(providers: [
        ModelProvider(slug: "openrouter", name: "OpenRouter", isCurrent: true, models: ["anthropic/claude-sonnet-4.6", "claude-opus-5-5"]),
        ModelProvider(slug: "anthropic", name: "Anthropic", isCurrent: false, models: ["claude-opus-5-5"]),
        ModelProvider(slug: "openai-codex", name: "OpenAI Codex", isCurrent: false, models: ["gpt-6-sol"]),
    ], model: "anthropic/claude-sonnet-4.6", provider: "openrouter")

    @Test("Restore Defaults picks a concrete model and the configured effort, even from Auto")
    func restoreExplicitDefault() {
        let expected = RunSettings(model: sonnet, effort: .medium)
        #expect(RunSettings.restoring(options, configured: .medium, current: .high) == expected)
        #expect(RunSettings.restoring(options, configured: .medium, current: nil) == expected)
        #expect(RunSettings.restoring(options, configured: nil, current: .high)?.effort == .high)
        var unavailable = options
        unavailable.provider = "missing"
        #expect(RunSettings.restoring(unavailable, configured: .medium, current: .high) == nil)
    }

    private func report(_ selection: ModelSelection) -> ChatModelFollow.Report {
        .init(model: selection.model, provider: selection.provider)
    }

    @Test("Another device changed the model: the chat takes it")
    func anotherDevice() {
        var follow = ChatModelFollow()
        follow.sent(sonnet)
        #expect(follow.reported(report(sonnet), current: sonnet, options: options) == nil)
        #expect(follow.reported(report(opus), current: sonnet, options: options) == opus)
    }

    @Test("A chat opened on a device whose last pick differs takes the session's model")
    func opened() {
        var follow = ChatModelFollow()
        #expect(follow.reported(report(opus), current: sonnet, options: options) == opus)
    }

    @Test("This device changed it: Hermes reporting that pick changes nothing")
    func thisDevice() {
        var follow = ChatModelFollow()
        #expect(follow.reported(report(sonnet), current: sonnet, options: options) == nil)
        follow.picked()
        follow.sent(opus)
        #expect(follow.reported(report(opus), current: opus, options: options) == nil)
    }

    @Test("Both changed it: the pick made here wins for this device's next turn")
    func both() {
        var follow = ChatModelFollow()
        follow.sent(sonnet)
        follow.picked()
        #expect(follow.reported(report(opus), current: gpt, options: options) == nil)
        follow.sent(gpt)
        // The other device's pick, reported again, isn't news any more.
        #expect(follow.reported(report(opus), current: gpt, options: options) == nil)
        // A later change there is.
        #expect(follow.reported(report(sonnet), current: gpt, options: options) == sonnet)
    }

    @Test("Hermes reports nothing: the chat keeps its model")
    func nothing() {
        var follow = ChatModelFollow()
        follow.sent(sonnet)
        #expect(follow.reported(.init(model: ""), current: sonnet, options: options) == nil)
        #expect(follow.reported(.init(model: "  ", provider: "  "), current: sonnet, options: options) == nil)
        #expect(follow.reported(.init(model: "hermes-agent"), current: sonnet, options: options) == nil)
    }

    @Test("A fallback turn isn't mistaken for a switch")
    func fallback() {
        var follow = ChatModelFollow()
        follow.sent(opus)
        follow.fellBack(to: ModelSwitch.Model(name: "gpt-6-sol", provider: "openai-codex"))
        #expect(follow.reported(report(gpt), current: opus, options: options) == nil)
        // The next turn restores the primary.
        #expect(follow.reported(report(opus), current: opus, options: options) == nil)
    }

    @Test("A report while a turn runs is ignored: it may name a fallback mid-switch")
    func running() {
        var follow = ChatModelFollow()
        follow.sent(opus)
        #expect(follow.reported(report(gpt), current: opus, options: options, turnRunning: true) == nil)
        #expect(follow.reported(report(gpt), current: opus, options: options) == gpt)
    }

    @Test("A row that stays on the session's first model isn't news after this device sends others")
    func staleRow() {
        var follow = ChatModelFollow()
        let row = ChatModelFollow.Report(model: "anthropic/claude-sonnet-4.6", source: .row)
        #expect(follow.reported(row, current: sonnet, options: options) == nil)
        follow.picked()
        follow.sent(opus)
        #expect(follow.reported(report(opus), current: opus, options: options) == nil)
        #expect(follow.reported(row, current: opus, options: options) == nil)
        // The row moving is news.
        #expect(follow.reported(.init(model: "gpt-6-sol", source: .row), current: opus, options: options) == gpt)
    }

    @Test("A row's first model is only where it stands: a launch doesn't take a stale one")
    func rowBaseline() {
        var follow = ChatModelFollow()
        #expect(follow.reported(.init(model: "gpt-6-sol", source: .row), current: sonnet, options: options) == nil)
        // The socket's info is the live agent's model, and counts at once.
        #expect(follow.reported(report(opus), current: sonnet, options: options) == opus)
    }

    @Test("Before the gateway's models are known a moved row can't be read: it counts once they are")
    func optionsLater() {
        var follow = ChatModelFollow()
        #expect(follow.reported(.init(model: "anthropic/claude-sonnet-4.6", source: .row), current: nil, options: nil) == nil)
        let moved = ChatModelFollow.Report(model: "gpt-6-sol", source: .row)
        #expect(follow.reported(moved, current: sonnet, options: nil) == nil)
        #expect(follow.reported(moved, current: sonnet, options: options) == gpt)
    }

    @Test("A row names no provider: the chat's own provider when it lists the model, else the first")
    func rowProvider() {
        let first = ChatModelFollow.Report(model: "anthropic/claude-sonnet-4.6", source: .row)
        var follow = ChatModelFollow()
        follow.sent(sonnet)
        _ = follow.reported(first, current: sonnet, options: options)
        #expect(follow.reported(.init(model: "claude-opus-5-5", source: .row), current: sonnet, options: options)
            == ModelSelection(provider: "openrouter", model: "claude-opus-5-5"))

        var other = ChatModelFollow()
        other.sent(sonnet)
        _ = other.reported(first, current: sonnet, options: options)
        #expect(other.reported(.init(model: "gpt-6-sol", source: .row), current: sonnet, options: options) == gpt)

        var unknown = ChatModelFollow()
        unknown.sent(sonnet)
        _ = unknown.reported(first, current: sonnet, options: options)
        #expect(unknown.reported(.init(model: "mystery-1", source: .row), current: sonnet, options: options) == nil)
    }

    @Test("The gateway's default model is the same as no pick")
    func gatewayDefault() {
        var follow = ChatModelFollow()
        follow.sent(nil)
        #expect(follow.reported(report(sonnet), current: nil, options: options) == nil)
        #expect(follow.reported(report(opus), current: nil, options: options) == opus)
    }

    @Test("Another device switching back to this device's earlier pick is followed too")
    func switchedBack() {
        var follow = ChatModelFollow()
        follow.sent(sonnet)
        #expect(follow.reported(report(opus), current: sonnet, options: options) == opus)
        #expect(follow.reported(report(sonnet), current: opus, options: options) == sonnet)
    }

    @Test("Picking the gateway's default and sending lets the chat follow other devices again")
    func defaultPicked() {
        var follow = ChatModelFollow()
        follow.sent(sonnet)
        follow.picked()
        follow.sent(nil)
        #expect(follow.reported(report(opus), current: nil, options: options) == opus)
    }

    // MARK: - Model and reasoning effort as a pair (scheme A, live session info)

    private func live(_ selection: ModelSelection, effort: ChatModelFollow.Effort?) -> ChatModelFollow.Report {
        .init(model: selection.model, provider: selection.provider, effort: effort)
    }

    private func settings(_ selection: ModelSelection?, effort: ReasoningEffort?,
                          known: Bool = true) -> RunSettings {
        RunSettings(model: selection, effort: effort, effortKnown: known)
    }

    @Test("Another device changed the level on the same model: the chat takes it")
    func sameModelEffort() {
        var follow = ChatModelFollow()
        follow.sent(sonnet, effort: .level(.low))
        let current = settings(sonnet, effort: .low)
        #expect(follow.observed(live(sonnet, effort: .level(.low)), current: current, options: options).adopted == nil)
        let observed = follow.observed(live(sonnet, effort: .level(.high)), current: current, options: options)
        #expect(observed.adopted == settings(sonnet, effort: .high))
        #expect(observed.baseline == settings(sonnet, effort: .high))
        #expect(follow.baseline == settings(sonnet, effort: .high))
    }

    @Test("A live report takes the model, provider and level as one pair, Auto included")
    func pairAdoption() {
        var follow = ChatModelFollow()
        // The chat opens on this device's preferred model and effort; the session runs another pair.
        let current = settings(sonnet, effort: .high)
        let auto = follow.observed(live(opus, effort: .auto), current: current, options: options)
        #expect(auto.adopted == settings(opus, effort: nil))
        #expect(auto.baseline == settings(opus, effort: nil))
        // Switching back to a level is the same kind of news as a model move.
        follow.sent(settings: settings(opus, effort: nil))
        let high = follow.observed(live(opus, effort: .level(.high)),
                                   current: settings(opus, effort: nil), options: options)
        #expect(high.adopted == settings(opus, effort: .high))
    }

    @Test("An open chat adopts the live baseline without the report changing anything to write")
    func openBaseline() {
        var follow = ChatModelFollow()
        let current = settings(sonnet, effort: .medium)
        let observed = follow.observed(live(opus, effort: .level(.high)), current: current, options: options)
        #expect(observed.adopted == settings(opus, effort: .high))
        #expect(observed.baseline == settings(opus, effort: .high))
        // The same report on reconnect is no longer news, but still names the server baseline.
        let reconnect = follow.observed(live(opus, effort: .level(.high)),
                                        current: settings(opus, effort: .high), options: options)
        #expect(reconnect.adopted == nil)
        #expect(reconnect.baseline == settings(opus, effort: .high))
        // A reconnect after the session was reclaimed still compares against that baseline.
        follow = ChatModelFollow()
        let reopened = follow.observed(live(opus, effort: .level(.high)), current: current, options: options)
        #expect(reopened.baseline == settings(opus, effort: .high))
    }

    @Test("A level picked on this device protects its unsent pair while the remote baseline advances")
    func protectEffortOnlyPick() {
        var follow = ChatModelFollow()
        follow.sent(sonnet, effort: .level(.low))
        // The person changes only the level here, Auto included; the model stays as it was.
        follow.picked()
        let local = settings(sonnet, effort: nil)
        let remote = follow.observed(live(opus, effort: .level(.high)), current: local, options: options)
        #expect(remote.adopted == nil)
        #expect(remote.baseline == settings(opus, effort: .high))
        #expect(follow.baseline == settings(opus, effort: .high))
        // The same model from another device with a changed level is protected too.
        let sameModel = follow.observed(live(sonnet, effort: .level(.high)), current: local, options: options)
        #expect(sameModel.adopted == nil)
        #expect(sameModel.baseline == settings(sonnet, effort: .high))
        // Sending the local pair clears the protection: later remote reports are news again.
        follow.sent(settings: local)
        let afterSend = follow.observed(live(opus, effort: .level(.high)), current: local, options: options)
        #expect(afterSend.adopted == settings(opus, effort: .high))
    }

    @Test("An old report without reasoning_effort is unknown: it neither resets Auto nor clears a level")
    func missingEffortIsUnknown() {
        var follow = ChatModelFollow()
        follow.sent(sonnet, effort: .level(.high))
        let missing = ChatModelFollow.Report(model: sonnet.model, provider: sonnet.provider, effort: nil)
        let current = settings(sonnet, effort: nil)
        let observed = follow.observed(missing, current: current, options: options)
        #expect(observed.adopted == nil)
        #expect(observed.baseline == settings(sonnet, effort: nil, known: false))
        #expect(follow.baseline?.effortKnown == false)
        // A model-only report with no level keeps the chat's level and still fills in the model.
        let moved = follow.observed(.init(model: opus.model, provider: opus.provider),
                                    current: settings(sonnet, effort: .high), options: options)
        #expect(moved.adopted == settings(opus, effort: .high))
        #expect(moved.baseline?.effortKnown == false)
    }

    @Test("A report's effort field distinguishes explicit Auto from an absent one")
    func effortInfoParsing() {
        func report(_ json: String) -> ChatModelFollow.Report? {
            ChatModelFollow.Report(info: JSONValue.parse(json)!)
        }
        #expect(report(#"{"model":"m","provider":"p","reasoning_effort":"high"}"#)?.effort == .level(.high))
        #expect(report(#"{"model":"m","provider":"p","reasoning_effort":"none"}"#)?.effort == .level(.off))
        #expect(report(#"{"model":"m","provider":"p","reasoning_effort":""}"#)?.effort == .auto)
        #expect(report(#"{"model":"m","provider":"p","reasoning_effort":null}"#)?.effort == .auto)
        #expect(report(#"{"model":"m","provider":"p"}"#)?.effort == nil)
        #expect(report(#"{"model":"m","provider":"p","reasoning_effort":"unrecognized"}"#)?.effort == nil)
        #expect(report(#"{"provider":"p","reasoning_effort":"high"}"#) == nil)
        #expect(report(#"{"model":"  ","provider":"p"}"#) == nil)
    }

    @Test("A resumed runtime that reports the same model and a new level adopts it")
    func reconnectAdoptsLevel() {
        var follow = ChatModelFollow()
        follow.sent(opus, effort: .level(.low))
        let observed = follow.observed(live(opus, effort: .level(.max)),
                                       current: settings(opus, effort: .low), options: options)
        #expect(observed.adopted == settings(opus, effort: .max))
        #expect(observed.baseline == settings(opus, effort: .max))
    }

    @Test("A fallback report does not overwrite the live baseline")
    func fallbackKeepsBaseline() {
        var follow = ChatModelFollow()
        follow.sent(opus, effort: .level(.high))
        follow.fellBack(to: ModelSwitch.Model(name: gpt.model, provider: gpt.provider))
        let fallback = follow.observed(live(gpt, effort: .auto),
                                       current: settings(opus, effort: .high), options: options)
        #expect(fallback.adopted == nil)
        #expect(fallback.baseline == nil)
        #expect(follow.baseline == settings(opus, effort: .high))
        let restored = follow.observed(live(opus, effort: .level(.high)),
                                       current: settings(opus, effort: .high), options: options)
        #expect(restored.adopted == nil)
        #expect(restored.baseline == settings(opus, effort: .high))
    }

    @Test("Opening a busy session adopts its snapshot unless a local choice is waiting")
    func busySnapshot() {
        var follow = ChatModelFollow()
        let current = settings(sonnet, effort: .low)
        let report = live(opus, effort: .level(.high))
        let opened = follow.observed(report, current: current, options: options, turnRunning: true, snapshot: true)
        #expect(opened.adopted == settings(opus, effort: .high))
        follow.picked()
        let resumed = follow.observed(live(opus, effort: .level(.low)), current: current,
                                      options: options, turnRunning: true, snapshot: true)
        #expect(resumed.adopted == nil)
        #expect(resumed.baseline == settings(opus, effort: .low))
    }

    @Test("A report while a turn runs names the baseline but adopts nothing")
    func runningBaseline() {
        var follow = ChatModelFollow()
        let current = settings(sonnet, effort: .low)
        let running = follow.observed(live(opus, effort: .level(.high)), current: current,
                                      options: options, turnRunning: true)
        #expect(running.adopted == nil)
        #expect(running.baseline == settings(opus, effort: .high))
        // Once the turn ends the same report is news.
        let settled = follow.observed(live(opus, effort: .level(.high)), current: current, options: options)
        #expect(settled.adopted == settings(opus, effort: .high))
    }
}