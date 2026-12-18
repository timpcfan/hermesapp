import Foundation

/// Whether a chat takes the model and reasoning effort Hermes reports for its session, so a pick
/// made for the chat on another device is the one this device's next message uses
/// (`docs/sessions-and-models.md` §4).
///
/// The chat follows a live report only when it is news: it differs from what this device last sent
/// or took from another device, and the person hasn't picked a model or level here since. A live
/// report is authoritative for the model/provider and `reasoning_effort` as a pair, so a level
/// changed on the same model counts too. Hermes keeps a session's row on its first model while API
/// server turns run on others, so a row counts only once it moves, and a report that hasn't changed
/// says nothing about another device.
///
/// The report's level is tri-state: `.auto` when Hermes explicitly reports no level (`""` or
/// null), `.level` for one it names, and `nil` when the report leaves `reasoning_effort` out
/// (an older gateway). Missing is unknown, never Auto: it neither clears the chat's level nor
/// triggers an implicit reset. The latest live report is kept as `baseline`, even while an unsent
/// manual pick is protected, so the next send writes only what differs from the session.
public struct ChatModelFollow: Sendable, Equatable {
    /// A reasoning level as Hermes reports it, including the explicit Auto (no level) that `nil`
    /// on its own cannot tell apart from an unknown/missing report.
    public enum Effort: Sendable, Equatable {
        case auto
        case level(ReasoningEffort)

        public init(_ effort: ReasoningEffort?) {
            self = effort.map(Self.level) ?? .auto
        }

        public var reasoning: ReasoningEffort? {
            switch self {
            case .auto: nil
            case .level(let level): level
            }
        }
    }

    /// The session's model and effort as Hermes reports them: `info.model`, `info.provider` and
    /// `info.reasoning_effort` over the socket (`tui_gateway/server.py` `_session_info`), or the
    /// `model` of the session's row, which carries neither provider nor level
    /// (`api_server.py` `_session_response`).
    public struct Report: Sendable, Equatable {
        public enum Source: Sendable, Equatable {
            /// The session's row in the chat list.
            case row
            /// The socket's session info: `session.resume`, `session.create` and `session.info`.
            case live
        }

        public var model: String
        public var provider: String?
        /// The level Hermes reports, or `nil` when the report leaves it out (unknown).
        public var effort: Effort?
        public var source: Source

        public init(model: String, provider: String? = nil, effort: Effort? = nil, source: Source = .live) {
            self.model = model
            self.provider = provider
            self.effort = effort
            self.source = source
        }
    }

    /// What one live report means: the session's baseline, and the settings this chat adopts when
    /// no unsent local pick protects its own.
    public struct Observation: Sendable, Equatable {
        /// What Hermes's live session runs, as the report names it; nil when the report can't be
        /// read yet or says nothing authoritative (an older row, a fallback, an empty model).
        public var baseline: RunSettings?
        /// The model and effort the chat should show and send now; nil keeps its own.
        public var adopted: RunSettings?

        public init(baseline: RunSettings? = nil, adopted: RunSettings? = nil) {
            self.baseline = baseline
            self.adopted = adopted
        }
    }

    /// What this device last sent with a turn, set on the session or took from another device;
    /// `model == nil` is the gateway's default model, and `effort == nil` is an unknown level.
    private struct Sent: Equatable {
        var model: ModelSelection?
        var effort: Effort?
    }

    private var sent: Sent?
    /// What each source last reported: the row and the socket can disagree for a while.
    private var seen: [Report.Source: Report] = [:]
    private var pickedHere = false
    /// Models Hermes fell back to in this chat: it reports them as the session's model until the
    /// next turn restores the primary, and they are never the person's pick.
    private var fallbacks: Set<String> = []
    /// The latest authoritative live session state, tracked even while a local pick is pending.
    public private(set) var baseline: RunSettings?

    public init() {}

    /// The person picked a model or level on this device: it wins for this device's next turn.
    public mutating func picked() {
        pickedHere = true
    }

    /// This device sent a turn with this model (and level, when known), or set it on the session.
    public mutating func sent(_ selection: ModelSelection?, effort: Effort? = nil) {
        sent = Sent(model: selection, effort: effort)
        baseline = RunSettings(model: selection, effort: effort?.reasoning, effortKnown: effort != nil)
        pickedHere = false
    }

    /// This device sent or applied the complete settings Hermes's session runs.
    public mutating func sent(settings: RunSettings) {
        if settings.effortKnown {
            sent(settings.model, effort: Effort(settings.effort))
        } else {
            sent(settings.model)
        }
        baseline = settings
    }

    /// Hermes moved a turn onto a fallback model.
    public mutating func fellBack(to model: ModelSwitch.Model) {
        fallbacks.insert(model.name)
    }

    /// Takes a live report for the session and says what it does to this chat.
    /// - Parameters:
    ///   - current: the chat's model and effort now; a nil model is the gateway's default.
    ///   - options: the gateway's models, to name a provider when the report has none and to
    ///     know the default.
    ///   - turnRunning: a turn is running, so the report may name a fallback mid-switch. It still
    ///     reports the session baseline for an open chat, but changes no pick until it ends.
    public mutating func observed(_ report: Report, current: RunSettings?, options: ModelOptions?,
                                  turnRunning: Bool = false, snapshot: Bool = false) -> Observation {
        let model = report.model.trimmingCharacters(in: .whitespacesAndNewlines)
        // The API server's virtual model is no model at all.
        guard !model.isEmpty, model != "hermes-agent" else { return Observation() }
        let provider = report.provider.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let report = Report(model: model, provider: provider, effort: report.effort, source: report.source)
        let live = report.source == .live
        let fallback = isFallback(model)
        // A live report names the live session. A fallback model is not the session's choice;
        // keep the baseline it had rather than adopting a mid-turn fallback as the baseline.
        let server = live && !fallback ? serverSettings(for: report, current: current, options: options) : nil
        if turnRunning && !snapshot {
            if let server { baseline = server }
            return Observation(baseline: server)
        }
        if !snapshot, let previous = seen[report.source], Self.same(report, previous) {
            if let server { baseline = server }
            return Observation(baseline: server)
        } else if seen[report.source] == nil && report.source == .row {
            // A row keeps the session's first model while API server turns run on others, so the
            // first one seen is only where it stands; the socket's info is the live agent's model.
            keep(report)
            return Observation()
        }
        if fallback {
            // A report that can't be read yet (the gateway's models aren't known) isn't kept as
            // seen, so it counts once it can be.
            keep(report)
            return Observation()
        }
        if let server { baseline = server }
        if !snapshot, let sent {
            guard let same = matches(report, sent: sent, options: options) else {
                return Observation(baseline: server)
            }
            if same {
                keep(report)
                return Observation(baseline: server)
            }
        }
        if pickedHere {
            keep(report)
            return Observation(baseline: server)
        }
        // A resume can arrive before the model catalogue. A complete pair is self-contained.
        if snapshot, let server, server.effortKnown, report.provider != nil {
            keep(report)
            sent = Sent(model: server.model, effort: report.effort)
            return Observation(baseline: server, adopted: current == server ? nil : server)
        }
        guard let same = matches(report, current: current, options: options) else {
            return Observation(baseline: server)
        }
        if same {
            keep(report)
            return Observation(baseline: server)
        }
        guard let adopted = adoption(for: report, current: current, options: options) else {
            return Observation(baseline: server)
        }
        seen[report.source] = report
        // The selection taken is what this device now runs on, so the other device switching back
        // to this device's earlier pick is news too.
        sent = Sent(model: adopted.model, effort: report.effort)
        return Observation(baseline: server, adopted: adopted)
    }

    /// The chat's model after a report, for callers that only follow the model (the chat list's
    /// row). The live path uses `observed` so the level travels with the model.
    public mutating func reported(_ report: Report, current: ModelSelection?, options: ModelOptions?,
                                  turnRunning: Bool = false) -> ModelSelection? {
        let settings = RunSettings(model: current, effort: nil, effortKnown: false)
        return observed(report, current: settings, options: options, turnRunning: turnRunning).adopted?.model
    }

    /// Notes the report as seen and keeps the chat's settings.
    private mutating func keep(_ report: Report) {
        seen[report.source] = report
    }

    private func isFallback(_ model: String) -> Bool {
        fallbacks.contains(model) || fallbacks.contains(ModelSelection(provider: "", model: model).shortName)
    }

    /// Two reports name the same model and level; a missing provider matches any, while a missing
    /// level differs from an explicitly reported one so a later report can fill it in.
    private static func same(_ a: Report, _ b: Report) -> Bool {
        sameModel(a, b) && a.effort == b.effort
    }

    /// Two reports name the same model; a missing provider matches any.
    private static func sameModel(_ a: Report, _ b: Report) -> Bool {
        a.model == b.model && (a.provider == nil || b.provider == nil || a.provider == b.provider)
    }

    /// The report names this sent selection, or `nil` when that can't be told yet: for the
    /// gateway's default it compares with the default the gateway lists.
    private func matches(_ report: Report, sent: Sent, options: ModelOptions?) -> Bool? {
        guard let same = modelMatches(report, selection: sent.model, options: options) else { return nil }
        guard same else { return false }
        guard let reported = report.effort else { return true }
        guard let effort = sent.effort else { return false }
        return reported == effort
    }

    /// The report names this current selection, or `nil` when that can't be told yet.
    private func matches(_ report: Report, current: RunSettings?, options: ModelOptions?) -> Bool? {
        guard let same = modelMatches(report, selection: current?.model, options: options) else { return nil }
        guard same else { return false }
        guard let reported = report.effort else { return true }
        guard let current, current.effortKnown else { return false }
        return reported == Effort(current.effort)
    }

    /// The report's model matches the selection. A missing provider matches any; a nil selection is
    /// the gateway's default, read from the options.
    private func modelMatches(_ report: Report, selection: ModelSelection?, options: ModelOptions?) -> Bool? {
        if let selection {
            return Self.sameModel(report, Report(model: selection.model, provider: selection.provider))
        }
        guard let model = options?.model, !model.isEmpty else { return nil }
        return Self.sameModel(report, Report(model: model, provider: options?.provider))
    }

    /// The session state a live report names, resolving a missing provider from the options.
    private func serverSettings(for report: Report, current: RunSettings?,
                                options: ModelOptions?) -> RunSettings? {
        guard let selection = selection(for: report, current: current?.model, options: options) else {
            return nil
        }
        return RunSettings(model: selection, effort: report.effort?.reasoning,
                           effortKnown: report.effort != nil)
    }

    /// Both fields of the pair to adopt: a named report takes the model/provider and the level
    /// together, while an omitted level preserves what the chat had instead of resetting it.
    private func adoption(for report: Report, current: RunSettings?,
                          options: ModelOptions?) -> RunSettings? {
        let sameModel: Bool
        if let current, let matches = modelMatches(report, selection: current.model, options: options) {
            sameModel = matches
        } else {
            sameModel = false
        }
        let model: ModelSelection?
        if sameModel {
            // Keep nil for the gateway's default: the chat still shows it as the default.
            model = current?.model
        } else {
            guard let resolved = selection(for: report, current: current?.model, options: options) else {
                return nil
            }
            model = resolved
        }
        let effort: ReasoningEffort?
        let effortKnown: Bool
        if let reported = report.effort {
            effort = reported.reasoning
            effortKnown = true
        } else {
            effort = current?.effort
            effortKnown = current?.effortKnown ?? false
        }
        return RunSettings(model: model, effort: effort, effortKnown: effortKnown)
    }

    /// The report as a selection the chat can send. A row names no provider: the chat's own
    /// provider when it lists the model, else the first one that does.
    private func selection(for report: Report, current: ModelSelection?, options: ModelOptions?) -> ModelSelection? {
        if let provider = report.provider { return ModelSelection(provider: provider, model: report.model) }
        let providers = options?.providers ?? []
        if let current, providers.contains(where: { $0.slug == current.provider && $0.models.contains(report.model) }) {
            return ModelSelection(provider: current.provider, model: report.model)
        }
        let listing = providers.first { $0.isUsable && $0.models.contains(report.model) }
            ?? providers.first { $0.models.contains(report.model) }
        return listing.map { ModelSelection(provider: $0.slug, model: report.model) }
    }
}

extension ChatModelFollow.Report {
    /// Reads the socket's session info (`session.resume`'s `info`, `session.create`'s `info`, or a
    /// `session.info` payload). Hermes reports `""` for Auto/provider default and a level name for a
    /// pinned level; a payload without `reasoning_effort` is an older gateway, so its level stays
    /// unknown rather than becoming Auto.
    public init?(info: JSONValue, source: Source = .live) {
        guard let rawModel = info["model"]?.stringValue else { return nil }
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return nil }
        let provider = info["provider"]?.stringValue
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        self.init(
            model: model,
            provider: provider?.isEmpty == true ? nil : provider,
            effort: Self.effort(in: info),
            source: source
        )
    }

    /// The effort field as Hermes reports it: an empty string (or null) is its explicit Auto, a
    /// known level is that level, and an absent or unreadable field is unknown.
    public static func effort(in info: JSONValue) -> ChatModelFollow.Effort? {
        guard let raw = info["reasoning_effort"] else { return nil }
        switch raw {
        case .null:
            return .auto
        case .string(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty { return .auto }
            guard let level = ReasoningEffort(rawValue: trimmed) else { return nil }
            return .level(level)
        default:
            return nil
        }
    }
}
