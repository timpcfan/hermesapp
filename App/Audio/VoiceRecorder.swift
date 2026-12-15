import Foundation
import HermesKit
import Observation
import os

/// Records a voice message (`docs/voice.md` §2): hold the microphone, or lock it to record
/// hands-free; pause into Review to listen back and fix the transcript.
///
/// - It holds the coordinator's recording role (`docs/voice.md` §7): a call takes the microphone
///   from it, and the recording pauses into Review.
/// - One input tap feeds the encoder (AAC, 24 kHz mono, about 32 kbps, in `.m4a`), the waveform
///   and the transcriber (`SpeechInput`).
/// - Each stretch of recording is its own file; pausing joins them, so Review and Send always
///   have one.
@MainActor
@Observable
final class VoiceRecorder {
    enum Phase: Equatable {
        case idle
        /// The microphone and the speech model are coming up; the finger is already down.
        case preparing
        /// Holding the button: let go to send, slide left to cancel, up to lock.
        case holding
        /// Recording hands-free.
        case locked
        /// Paused: play back, scrub, fix the transcript, keep recording or send.
        case review
    }

    /// A finished voice message, ready to send.
    struct Recording {
        var file: URL
        var transcript: String
        var duration: TimeInterval
    }

    private(set) var phase: Phase = .idle
    /// Settled words, then the ones still being heard (drawn lighter).
    private(set) var finalized = ""
    private(set) var volatile = ""
    /// The transcript as fixed in Review; it's what's sent.
    var edited: String?
    /// Words from before Review, when recording carried on after it.
    private(set) var earlierWords = ""
    /// The person fixed the transcript in Review: it's theirs, never rewritten.
    @ObservationIgnored private var isEditedByHand = false
    /// The transcriber joined after recording had started, so it may have missed the first words.
    @ObservationIgnored private var missedWords = false
    @ObservationIgnored private var segmentStartedAt: ContinuousClock.Instant?
    /// The recording's levels so far, about 20 a second.
    private(set) var levels: [Float] = []
    /// Seconds recorded.
    private(set) var duration: TimeInterval = 0
    /// What went wrong, in a sentence; the recording stays.
    private(set) var failure: String?
    /// Review: what's playing back.
    let playback = ClipPlayer()

    /// The words as they stand: fixed in Review, else heard.
    var transcript: String {
        if let edited { return edited }
        return Self.joined(earlierWords, (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Settled words, for drawing: what's before the lighter ones.
    var settled: String {
        Self.joined(earlierWords, finalized.trimmingCharacters(in: .whitespaces))
    }

    var isActive: Bool { phase != .idle }
    var isRecording: Bool { phase == .holding || phase == .locked }
    /// 30 seconds left.
    var isNearLimit: Bool { duration >= Self.warning }

    /// Up to 10 minutes; a banner at 9:30 (`docs/voice.md` §2).
    static let limit: TimeInterval = 600
    static let warning: TimeInterval = 570
    /// Shorter than this with no words is a slip, not a message.
    static let minimum: TimeInterval = 0.6

    /// Words to recognise: Bot names, projects, skills.
    @ObservationIgnored var contextualStrings: [String] = []
    @ObservationIgnored private var lease: AudioLease?
    @ObservationIgnored private var input: SpeechInput?
    @ObservationIgnored private var writer: VoiceFileWriter?
    /// The writer's close, so a cancel meanwhile lets its queue finish before the file goes.
    @ObservationIgnored private var writerClosing: (id: UUID, task: Task<TimeInterval, Never>)?
    /// One recording's identity: a cancel or a new recording changes it, a pause followed by Send
    /// doesn't, so an in-flight close still counts for the same recording's length.
    @ObservationIgnored private var recordingSession = UUID()
    /// Writer closes whose seconds are already in `closedDuration`.
    @ObservationIgnored private var accountedCloses: Set<UUID> = []
    @ObservationIgnored private var segments: [URL] = []
    /// Seconds in the segments already closed.
    @ObservationIgnored private var closedDuration: TimeInterval = 0
    @ObservationIgnored private var listeners: Task<Void, Never>?
    @ObservationIgnored private var transcriber: Task<Void, Never>?
    /// Bumped by every stop, so a start still waiting gives up (AGENTS.md).
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let id = UUID()

    nonisolated static let logger = Logger(subsystem: "co.caffeinatedcode.hermes", category: "audio")
    /// The speech model, prepared once for the session's language.
    private static var prepared: (configuration: String, value: SpeechInput.Prepared)?

    // MARK: Recording

    /// Starts recording; `locked` starts hands-free (VoiceOver, the Mac's menu). Returns `false`
    /// when the microphone is off for Hermes.
    @discardableResult
    func start(locked: Bool = false) async -> Bool {
        guard phase == .idle else { return true }
        generation += 1
        let attempt = generation
        reset()
        isEditedByHand = false
        missedWords = false
        phase = .preparing
        guard await SpeechInput.requestMicrophone() else {
            if attempt == generation { phase = .idle }
            return false
        }
        guard attempt == generation else { return true }
        await record(attempt: attempt)
        guard attempt == generation, phase == .preparing else { return true }
        phase = locked ? .locked : .holding
        return true
    }

    /// Slid up onto the lock: recording carries on hands-free.
    func lock() {
        guard phase == .holding || phase == .preparing else { return }
        if phase == .holding { phase = .locked } else { lockWhenReady = true }
    }

    @ObservationIgnored private var lockWhenReady = false

    /// Pause opens Review: the recording so far is joined into one file to play back.
    func pause() async {
        guard isRecording || phase == .preparing else { return }
        generation += 1
        let attempt = generation
        await closeSegment(attempt: attempt)
        guard attempt == generation, await join(attempt: attempt) else { return }
        await recoverMissedWords()
        guard attempt == generation else { return }
        phase = .review
    }

    /// Review → keep recording, after what's there.
    func resume() async {
        guard phase == .review else { return }
        playback.stop()
        generation += 1
        let attempt = generation
        earlierWords = transcript
        edited = nil
        finalized = ""
        volatile = ""
        phase = .preparing
        await record(attempt: attempt)
        guard attempt == generation, phase == .preparing else { return }
        phase = .locked
    }

    /// Ends the recording. `nil` when it was too short to be a message (under 0.6 s with no words),
    /// or nothing was recorded.
    func finish() async -> Recording? {
        guard phase != .idle else { return nil }
        generation += 1
        let attempt = generation
        playback.stop()
        await closeSegment(attempt: attempt)
        guard attempt == generation, await join(attempt: attempt) else { return nil }
        guard attempt == generation else { return nil }
        await recoverMissedWords()
        guard attempt == generation else { return nil }
        let words = transcript
        let total = duration
        guard let file = segments.first, total >= Self.minimum || !words.isEmpty else {
            discard()
            return nil
        }
        segments = []
        phase = .idle
        return Recording(file: file, transcript: words, duration: total)
    }

    /// Deletes the recording.
    func cancel() {
        generation += 1
        playback.stop()
        let input = input
        let writer = writer
        let lease = lease
        let closing = writerClosing?.task
        self.input = nil
        self.writer = nil
        self.lease = nil
        self.writerClosing = nil
        listeners?.cancel()
        listeners = nil
        transcriber?.cancel()
        transcriber = nil
        let files = segments
        segments = []
        phase = .idle
        reset()
        Task {
            await input?.cancel()
            // The writer's queue may still have buffers: close it before its file is removed.
            _ = await writer?.close()
            _ = await closing?.value
            if let lease { await AudioCoordinator.shared.release(lease) }
            for url in files { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// The recording so far, for Review's player.
    var reviewFile: URL? { phase == .review ? segments.first : nil }

    #if DEBUG
    /// The design gallery: a recorder drawn in `phase` without a microphone.
    func stage(_ phase: Phase, settled: String, volatile: String = "", duration: TimeInterval, levels: [Float]) {
        self.phase = phase
        if phase == .review {
            edited = settled
        } else {
            finalized = settled
            self.volatile = volatile
        }
        self.duration = duration
        self.levels = levels
    }
    #endif

    /// Review: the person fixed a word.
    func editTranscript(_ text: String) {
        edited = text
        isEditedByHand = true
    }

    /// The transcriber missed the start: the whole recording, transcribed on the device, if that
    /// gives more words than were heard live.
    private func recoverMissedWords() async {
        guard missedWords, !isEditedByHand, let file = segments.first, !AudioGraph.isSimulated else { return }
        missedWords = false
        let configuration = SpeechInput.Configuration(model: .conversation, locale: TalkPreferences.language ?? .current, contextualStrings: contextualStrings)
        guard let words = try? await SpeechInput.transcribe(file: file, configuration: configuration),
              words.count > transcript.count else { return }
        edited = words
    }

    // MARK: Internals

    private func reset() {
        finalized = ""
        volatile = ""
        edited = nil
        levels = []
        duration = 0
        failure = nil
        segments = []
        closedDuration = 0
        earlierWords = ""
        lockWhenReady = false
        recordingSession = UUID()
        accountedCloses = []
    }

    private func discard() {
        for url in segments { try? FileManager.default.removeItem(at: url) }
        segments = []
        phase = .idle
        reset()
    }

    /// Opens a new segment: the recording role, the encoder and the transcriber on one tap. The
    /// recording starts at once; the transcriber joins as soon as its model is ready (the gateway
    /// transcribes what it missed when it heard nothing).
    private func record(attempt: Int) async {
        do {
            let lease = try await AudioCoordinator.shared.acquire(
                .recording, owner: "voice-message",
                options: AudioRoleOptions(highQualityBluetoothRecording: TalkPreferences.studioMic)
            )
            guard attempt == generation else {
                await AudioCoordinator.shared.release(lease)
                return
            }
            let url = VoiceMessageStore.segmentURL()
            let (levels, levelSink) = AsyncStream<VoiceFileWriter.Progress>.makeStream(bufferingPolicy: .bufferingNewest(32))
            let writer = VoiceFileWriter(url: url, progress: levelSink)
            writer.graph = lease.graph
            // Held before anything else is awaited, so a stop meanwhile closes them.
            self.lease = lease
            self.writer = writer
            segments.append(url)
            segmentStartedAt = .now
            writer.consumer = try lease.graph.addInputConsumer { buffer, _ in writer.append(buffer) }
            #if DEBUG
            lease.graph.simulatedListeningStarted()
            #endif
            listeners = Task { [weak self] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { [weak self] in
                        for await progress in levels { await self?.handle(progress) }
                    }
                    group.addTask { [weak self] in
                        for await event in lease.events { await self?.handle(event) }
                    }
                }
            }
            if lockWhenReady {
                lockWhenReady = false
                phase = .locked
            }
            transcriber = Task { [weak self] in await self?.transcribe(on: lease, attempt: attempt) }
        } catch AudioCoordinatorError.busy {
            failure = String(localized: "The microphone is in a call.")
            phase = .idle
        } catch {
            Self.logger.error("voice message didn't start: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
            failure = String(localized: "Couldn't start recording. Try again.")
            phase = .idle
        }
    }

    /// Starts the transcriber on the recording's microphone, once its model is ready.
    private func transcribe(on lease: AudioLease, attempt: Int) async {
        guard let speech = await prepareSpeech(), attempt == generation, self.lease === lease else { return }
        let input = SpeechInput(SpeechInput.Configuration(model: .conversation, locale: TalkPreferences.language ?? .current, contextualStrings: contextualStrings))
        do {
            let words = try await input.start(on: lease.graph, prepared: speech)
            guard attempt == generation, self.lease === lease else {
                await input.cancel()
                return
            }
            self.input = input
            if let segmentStartedAt, ContinuousClock.now - segmentStartedAt > .milliseconds(500) { missedWords = true }
            for await event in words {
                handle(event)
            }
        } catch {
            Self.logger.error("voice message transcriber didn't start: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
        }
    }

    /// The transcriber, its model installed. `nil` when speech recognition can't run here: the
    /// recording still works, and the gateway transcribes it on Send.
    private func prepareSpeech() async -> SpeechInput.Prepared? {
        let configuration = Self.speechConfiguration
        let key = configuration.locale.identifier
        if let prepared = Self.prepared, prepared.configuration == key { return prepared.value }
        do {
            let value = try await SpeechInput.prepare(configuration) { _ in }
            Self.prepared = (key, value)
            return value
        } catch {
            Self.logger.error("voice message without on-device words: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    private static var speechConfiguration: SpeechInput.Configuration {
        SpeechInput.Configuration(model: .conversation, locale: TalkPreferences.language ?? .current, contextualStrings: [])
    }

    /// Gets the transcriber ready ahead of the first recording, if its model is already on the
    /// device (nothing is downloaded until the person records).
    static func prewarm() async {
        let configuration = speechConfiguration
        let key = configuration.locale.identifier
        guard prepared?.configuration != key, let value = await SpeechInput.prepareIfInstalled(configuration) else { return }
        prepared = (key, value)
    }

    /// Stops this stretch: the last words settle, the file is finished, the microphone goes back.
    private func closeSegment(attempt: Int) async {
        let session = recordingSession
        // A close from an earlier stop may still be finishing its writer: wait for it too.
        let pending = writerClosing
        // The transcriber never joined this stretch: its words are only in the file.
        if input == nil, writer != nil { missedWords = true }
        let input = input
        let writer = writer
        let lease = lease
        self.input = nil
        self.writer = nil
        self.lease = nil
        // Queued before this waits on the transcriber: a cancel meanwhile can wait on the same
        // close instead of deleting a file the writer's queue is still encoding.
        var closing: (id: UUID, task: Task<TimeInterval, Never>)?
        if let writer {
            let close = (id: UUID(), task: Task { await writer.close() })
            writerClosing = close
            closing = close
        }
        if let input {
            let words = await input.stop()
            if attempt == generation, !words.isEmpty {
                finalized = words
                volatile = ""
            }
        }
        // A recording started meanwhile has listeners and a transcriber of its own.
        if attempt == generation {
            listeners?.cancel()
            listeners = nil
            transcriber?.cancel()
            transcriber = nil
        }
        if let pending {
            await countClosedSegment(pending, session: session)
        }
        if let closing {
            await countClosedSegment(closing, session: session)
        }
        if let lease { await AudioCoordinator.shared.release(lease) }
        guard attempt == generation else { return }
        if edited == nil { edited = transcript }
        finalized = ""
        volatile = ""
        earlierWords = ""
    }

    /// Waits for a segment's writer to finish and adds its length once, for the recording it
    /// belonged to: a pause followed by Send must not lose the last stretch's time.
    private func countClosedSegment(_ closing: (id: UUID, task: Task<TimeInterval, Never>), session: UUID) async {
        let seconds = await closing.task.value
        // A recording started meanwhile has its own close to wait for.
        if writerClosing?.id == closing.id { writerClosing = nil }
        guard session == recordingSession, accountedCloses.insert(closing.id).inserted else { return }
        closedDuration += seconds
        duration = closedDuration
    }

    /// One file from the segments recorded so far. `false` when they couldn't be joined: the
    /// recording is then dropped whole, never sent as only its first stretch.
    private func join(attempt: Int) async -> Bool {
        guard segments.count > 1 else { return true }
        let parts = segments
        let joined = VoiceMessageStore.segmentURL()
        do {
            try await VoiceFileWriter.join(parts, into: joined)
            guard attempt == generation else {
                try? FileManager.default.removeItem(at: joined)
                return false
            }
            for url in parts { try? FileManager.default.removeItem(at: url) }
            segments = [joined]
            return true
        } catch {
            try? FileManager.default.removeItem(at: joined)
            Self.logger.error("couldn't join the recording: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
            guard attempt == generation else { return false }
            discard()
            failure = String(localized: "Couldn't finish the recording. Try again.")
            return false
        }
    }

    private static func joined(_ first: String, _ second: String) -> String {
        [first, second].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func handle(_ progress: VoiceFileWriter.Progress) async {
        guard isRecording || phase == .preparing else { return }
        levels.append(contentsOf: progress.levels)
        duration = closedDuration + progress.seconds
        if duration >= Self.limit {
            // At 10:00 it pauses into Review.
            await pause()
        }
    }

    private func handle(_ event: SpeechInput.Event) {
        switch event {
        case .words(let final, let volatile, _):
            finalized = final
            self.volatile = volatile
        case .failed(let message):
            Self.logger.error("voice message transcriber stopped: \(message, privacy: .private)")
        case .level, .frames, .unavailable:
            break
        }
    }

    private func handle(_ event: AudioLeaseEvent) async {
        switch event {
        case .paused, .ended:
            // A call or an interruption took the microphone: keep what's there, in Review.
            guard isRecording else { return }
            await pause()
        default:
            break
        }
    }
}
