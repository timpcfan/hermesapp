import Foundation

/// The execution a Bot Chat's Stop names on Hermes's session authority (`docs/chat.md` §4c).
/// Hermes stamps each event with the generation it claimed for the turn and keeps that stamp until
/// it claims the next one (hermes-agent `gateway/session_authority.py` `_stamp_claim`), and its
/// `session.interrupt` stops only the generation it names. So Stop names the turn on screen's own
/// generation: once that turn has ended, a late Stop can't stop the queued message that runs next.
public struct ExecutionFence: Sendable, Equatable {
    private var turnID: String?
    private var generation: Int?

    public init() {}

    /// A generation stamped on one of the turn's events: the newest is the turn's.
    public mutating func event(_ generation: Int?, turn turnID: String?) {
        guard let generation, let turnID else { return }
        self.turnID = turnID
        self.generation = generation
    }

    /// The generation `session.resume` says runs now, for a turn none of whose events named one
    /// yet (it was attached mid-turn). It never replaces one the turn's events named: by the time
    /// the answer lands, Hermes may already run the next message while this turn still finishes.
    public mutating func resumed(_ generation: Int?, turn turnID: String?) {
        guard self.turnID != turnID else { return }
        event(generation, turn: turnID)
    }

    /// What Stop names for `turnID`, or nil while nothing has said yet.
    public func generation(for turnID: String) -> Int? {
        self.turnID == turnID ? generation : nil
    }
}

/// The execution generation a steer or a redirect names for the turn it was typed into
/// (`docs/follow-ups.md` §2, `docs/chat.md` §4c). Hermes's session authority takes a correction
/// only for the execution it claims (`gateway/session_busy_controls.py::correct`), so the chat
/// waits for the turn's own events to name it, then asks Hermes which generation runs when they
/// did not. The query names this turn only while it is still the one on screen, in the same
/// runtime; after each await the chat checks again, so a turn that ended or was replaced meanwhile
/// names nothing and the correction goes as the next message (`SteerOutcome.failed`).
@MainActor
public enum CorrectionGeneration {
    /// What the chat knows about its live turn at one check.
    public struct Snapshot: Sendable, Equatable {
        public var runtime: String?
        public var turnID: String?
        public var isFinished: Bool
        /// The generation this turn's own events (or resume) named, or nil while none has.
        public var generation: Int?

        public init(runtime: String?, turnID: String?, isFinished: Bool, generation: Int?) {
            self.runtime = runtime
            self.turnID = turnID
            self.isFinished = isFinished
            self.generation = generation
        }

        /// Whether `turnID` is still this live turn, running, in `runtime`.
        public func isCurrent(_ turnID: String, runtime: String) -> Bool {
            self.runtime == runtime && self.turnID == turnID && !isFinished
        }
    }

    public static func resolve(turnID: String?, runtime: String,
                               state: @MainActor () -> Snapshot,
                               running: @MainActor () async -> Int?) async throws -> Int {
        try await resolve(turnID: turnID, runtime: runtime, timeout: .seconds(5), poll: .milliseconds(100),
                          state: state, running: running)
    }

    static func resolve(turnID: String?, runtime: String, timeout: Duration, poll: Duration,
                        state: @MainActor () -> Snapshot,
                        running: @MainActor () async -> Int?,
                        sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> Int {
        guard let turnID else { throw CancellationError() }
        let deadline = ContinuousClock.now + timeout
        while true {
            let current = state()
            guard current.isCurrent(turnID, runtime: runtime) else { throw CancellationError() }
            if let generation = current.generation { return generation }
            guard ContinuousClock.now < deadline else { break }
            try await sleep(poll)
        }
        let before = state()
        guard before.isCurrent(turnID, runtime: runtime) else { throw CancellationError() }
        if let generation = before.generation { return generation }
        // The turn's own events named none within the wait: ask Hermes which execution runs now,
        // but only while this same turn is still on screen. Check again after the answer so a turn
        // that ended or was replaced meanwhile cannot take another turn's generation.
        let generation = await running()
        let after = state()
        guard after.isCurrent(turnID, runtime: runtime) else { throw CancellationError() }
        if let local = after.generation { return local }
        guard let generation else { throw GatewaySocket.Failure.missingExecutionGeneration }
        return generation
    }
}

/// How a Bot Chat's Stop came back (`docs/follow-ups.md` §4), so the chat knows whether the turn
/// on screen is stopping, what became of Hermes's queue, and what to tell the person.
public enum BotStopOutcome: Sendable, Equatable {
    /// Hermes took it. The turn's own end arrives as its events. The legacy dispatcher also emptied
    /// its queue, so what the tray held comes back to Up Next; the session authority keeps its queue
    /// and runs the next message once the stopped turn settles.
    case taken(queueCleared: Bool)
    /// Hermes refused it. On the legacy dispatcher a refusal means nothing runs there. On the session
    /// authority the turn goes on: Stop named another turn than the running one
    /// (`stale_generation`), or the chat isn't this Bot's to stop.
    case refused(reason: String?, turnGoesOn: Bool)
    /// The Stop or its answer was lost: the turn may still be running.
    case unanswered

    /// - Parameters:
    ///   - authority: the socket speaks the session authority's contract (`GatewaySocket.sessionAuthority`).
    ///   - error: what `session.interrupt` threw, or nil when Hermes took it.
    public init(authority: Bool, error: (any Error)?) {
        guard let error else {
            self = .taken(queueCleared: !authority)
            return
        }
        if let refusal = error as? GatewayRPCError {
            self = .refused(reason: refusal.refusalReason, turnGoesOn: authority)
        } else if let failure = error as? GatewaySocket.Failure, failure == .missingExecutionGeneration {
            // Nothing went to Hermes: the turn on screen never said which execution it is.
            self = .refused(reason: nil, turnGoesOn: true)
        } else {
            self = .unanswered
        }
    }
}
