import Foundation

/// Keeps an already-readable streaming reply visible for the same turn if a transient
/// snapshot miss, body-less outline fallback, or stale empty working refresh would otherwise
/// regress the row back to "Thinking…".
///
/// Scoped to one conversation instance and strictly keyed by turn ID: never global, never
/// timed, and never recomputed per token. Shorter authoritative corrections, explicit empty
/// retractions, transitions into tool narration or steps, terminal states, retries, new turns,
/// and session switches all pass through with their original semantics.
public struct LiveReadingContinuity: Sendable, Equatable {
    public struct Anomaly: Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable {
            /// A live row had no snapshot and would have fallen back to its body-less outline.
            case missingLiveSnapshot = "missing_live_snapshot"
            /// A live row saw a live snapshot belonging to a different turn ID than the listed row.
            case mismatchedLiveTurnID = "mismatched_live_turn_id"
            /// The same working turn regressed from a readable answer to an empty working state
            /// without advancing into narration/tools or receiving an explicit retraction.
            case emptyWorkingRegression = "empty_working_regression"
        }

        public var kind: Kind
        public var previousAnswerLength: Int
        public var incomingAnswerLength: Int
        public var previousStepCount: Int
        public var incomingStepCount: Int

        public init(
            kind: Kind,
            previousAnswerLength: Int,
            incomingAnswerLength: Int,
            previousStepCount: Int,
            incomingStepCount: Int
        ) {
            self.kind = kind
            self.previousAnswerLength = previousAnswerLength
            self.incomingAnswerLength = incomingAnswerLength
            self.previousStepCount = previousStepCount
            self.incomingStepCount = incomingStepCount
        }
    }

    public struct Resolution: Sendable, Equatable {
        public var turn: AssistantTurn
        public var anomaly: Anomaly?

        public init(turn: AssistantTurn, anomaly: Anomaly? = nil) {
            self.turn = turn
            self.anomaly = anomaly
        }
    }

    /// Last readable turn state seen for the single live turn currently tracked.
    private var kept: AssistantTurn?

    public init() {}

    /// Clears retained state (new turn, retry, refusal/abort, or session switch).
    public mutating func reset() {
        kept = nil
    }

    /// Resolves the turn to draw for a live row (`isLive == true`).
    ///
    /// - Parameters:
    ///   - listed: The row from `listRows` (typically `liveOutline`, which omits `answer` and
    ///     non-delegation steps).
    ///   - liveTurn: The live snapshot from `ConversationModel.liveTurn`, or `nil` when unavailable.
    ///   - explicitlyCleared: `true` when the live turn received an explicit empty replacement
    ///     (such as an authoritative empty `.finalText("")`).
    public mutating func resolve(
        listed: AssistantTurn,
        liveTurn: AssistantTurn?,
        explicitlyCleared: Bool = false
    ) -> Resolution {
        guard let candidate = liveTurn else {
            if let previous = kept, previous.id == listed.id, !previous.answer.isEmpty {
                let merged = Self.preservingReadableAnswer(
                    from: previous,
                    into: listed,
                    keepStepsFromPrevious: true
                )
                return Resolution(
                    turn: merged,
                    anomaly: Anomaly(
                        kind: .missingLiveSnapshot,
                        previousAnswerLength: previous.answer.count,
                        incomingAnswerLength: listed.answer.count,
                        previousStepCount: previous.steps.count,
                        incomingStepCount: listed.steps.count
                    )
                )
            }
            return Resolution(turn: listed)
        }

        guard candidate.id == listed.id else {
            if let previous = kept, previous.id == listed.id, !previous.answer.isEmpty {
                let merged = Self.preservingReadableAnswer(
                    from: previous,
                    into: listed,
                    keepStepsFromPrevious: true
                )
                return Resolution(
                    turn: merged,
                    anomaly: Anomaly(
                        kind: .mismatchedLiveTurnID,
                        previousAnswerLength: previous.answer.count,
                        incomingAnswerLength: listed.answer.count,
                        previousStepCount: previous.steps.count,
                        incomingStepCount: listed.steps.count
                    )
                )
            }
            return Resolution(turn: listed)
        }

        if !candidate.isWorking {
            kept = candidate.answer.isEmpty ? nil : candidate
            return Resolution(turn: candidate)
        }

        if !candidate.answer.isEmpty {
            kept = candidate
            return Resolution(turn: candidate)
        }

        guard let previous = kept, previous.id == candidate.id, !previous.answer.isEmpty else {
            return Resolution(turn: candidate)
        }

        if explicitlyCleared {
            kept = nil
            return Resolution(turn: candidate)
        }

        if Self.progressedIntoSteps(from: previous, to: candidate) {
            kept = nil
            return Resolution(turn: candidate)
        }

        let merged = Self.preservingReadableAnswer(
            from: previous,
            into: candidate,
            keepStepsFromPrevious: candidate.steps.count < previous.steps.count
        )
        return Resolution(
            turn: merged,
            anomaly: Anomaly(
                kind: .emptyWorkingRegression,
                previousAnswerLength: previous.answer.count,
                incomingAnswerLength: candidate.answer.count,
                previousStepCount: previous.steps.count,
                incomingStepCount: candidate.steps.count
            )
        )
    }

    private static func progressedIntoSteps(from previous: AssistantTurn, to candidate: AssistantTurn) -> Bool {
        if candidate.steps.count > previous.steps.count { return true }
        if let last = candidate.steps.last {
            switch last {
            case .tool(let tool) where tool.status == .running:
                return true
            case .subagent(let agent) where agent.status == .running:
                return true
            case .narration, .reasoning:
                if previous.steps.last != last { return true }
            default:
                break
            }
        }
        return false
    }

    private static func preservingReadableAnswer(
        from previous: AssistantTurn,
        into base: AssistantTurn,
        keepStepsFromPrevious: Bool
    ) -> AssistantTurn {
        var merged = base
        merged.answer = previous.answer
        if merged.audio.isEmpty { merged.audio = previous.audio }
        if merged.attachments.isEmpty { merged.attachments = previous.attachments }
        if keepStepsFromPrevious, previous.steps.count > merged.steps.count {
            merged.steps = previous.steps
        }
        if merged.plan.isEmpty { merged.plan = previous.plan }
        if merged.models == nil { merged.models = previous.models }
        if merged.warning == nil { merged.warning = previous.warning }
        if merged.steers.isEmpty { merged.steers = previous.steers }
        if merged.questions.isEmpty { merged.questions = previous.questions }
        return merged
    }
}
