import Foundation

/// The gateway backend a call uses for Realtime and the Bot's voice (`docs/voice.md` §4.1).
public struct TalkBackend: Sendable {
    public var client: BackendClient
    public var profile: String?

    public init(client: BackendClient, profile: String?) {
        self.client = client
        self.profile = profile
    }
}

/// One call's start (`docs/voice.md` §4.1): the backend may still be connecting, whether Realtime
/// runs is asked while the microphone is taken, and a Realtime failure falls back to Hermes
/// Voice. Every wait resumes through the gate: once the call has ended (or a newer start took
/// over), a late answer starts nothing.
@MainActor
public final class TalkStartGate<Backend: Sendable> {
    public struct Attempt: Equatable, Sendable {
        fileprivate let number: Int
    }

    public struct Steps {
        public var waitForBackend: @MainActor (Attempt) async -> Backend?
        public var activateLease: @MainActor (Backend) -> Void
        public var realtimeOffered: @MainActor (Backend?) async -> Bool
        public var takeAudio: @MainActor () async -> Bool
        public var startRealtime: @MainActor (Backend, Attempt) async -> Bool
        public var startHermesVoice: @MainActor (Attempt) async -> Void
        public var audioUnavailable: @MainActor () -> Void

        public init(
            waitForBackend: @escaping @MainActor (Attempt) async -> Backend?,
            activateLease: @escaping @MainActor (Backend) -> Void,
            realtimeOffered: @escaping @MainActor (Backend?) async -> Bool,
            takeAudio: @escaping @MainActor () async -> Bool,
            startRealtime: @escaping @MainActor (Backend, Attempt) async -> Bool,
            startHermesVoice: @escaping @MainActor (Attempt) async -> Void,
            audioUnavailable: @escaping @MainActor () -> Void
        ) {
            self.waitForBackend = waitForBackend
            self.activateLease = activateLease
            self.realtimeOffered = realtimeOffered
            self.takeAudio = takeAudio
            self.startRealtime = startRealtime
            self.startHermesVoice = startHermesVoice
            self.audioUnavailable = audioUnavailable
        }
    }

    private var generation = 0
    private var ended = false

    public init() {}

    public var isEnded: Bool { ended }

    /// Starts one attempt, superseding any still waiting. `nil` after the call ended.
    public func begin() -> Attempt? {
        guard !ended else { return nil }
        generation += 1
        return Attempt(number: generation)
    }

    public func isCurrent(_ attempt: Attempt) -> Bool {
        !ended && attempt.number == generation
    }

    /// Ends the call: every attempt still waiting is stale from here on.
    public func end() {
        ended = true
        generation += 1
    }

    public func start(_ steps: Steps) async {
        guard let attempt = begin() else { return }
        let backend = await steps.waitForBackend(attempt)
        guard isCurrent(attempt) else { return }
        if let backend { steps.activateLease(backend) }
        let offered = Task { @MainActor in await steps.realtimeOffered(backend) }
        let audio = await steps.takeAudio()
        let offeredNow = await offered.value
        guard isCurrent(attempt) else { return }
        guard audio else {
            steps.audioUnavailable()
            return
        }
        if let backend, offeredNow {
            if await steps.startRealtime(backend, attempt) { return }
            guard isCurrent(attempt) else { return }
        }
        await steps.startHermesVoice(attempt)
    }
}
