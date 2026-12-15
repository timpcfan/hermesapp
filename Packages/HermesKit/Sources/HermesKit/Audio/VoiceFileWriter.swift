@preconcurrency import AVFoundation
import Foundation
import os

/// Encodes a voice message's microphone audio to AAC as it arrives, off the audio thread, and
/// reports levels and time (`docs/voice.md` §2). Each stretch between pauses is a file; pausing
/// joins them.
public final class VoiceFileWriter: @unchecked Sendable {
    public struct Progress: Sendable {
        public var levels: [Float]
        public var seconds: TimeInterval

        public init(levels: [Float], seconds: TimeInterval) {
            self.levels = levels
            self.seconds = seconds
        }
    }

    private let url: URL
    private let queue = DispatchQueue(label: "co.caffeinatedcode.hermes.voice-writer", qos: .userInitiated)
    private let progress: AsyncStream<Progress>.Continuation
    /// A close has started: later buffers are dropped, including ones already copied by the tap.
    private let closing = OSAllocatedUnfairLock(initialState: false)
    /// Only touched on `queue`.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var failed = false
    private var frames: AVAudioFramePosition = 0
    private var meter = LevelWindow()
    private var closed = false
    private var closedSeconds: TimeInterval = 0
    public var consumer: UUID?
    public weak var graph: AudioGraph?

    /// AAC mono at 24 kHz, about 32 kbps (`docs/voice.md` §2).
    public static var settings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
    }

    public init(url: URL, progress: AsyncStream<Progress>.Continuation) {
        self.url = url
        self.progress = progress
    }

    /// From the input tap: copied, then encoded on the writer's queue.
    public func append(_ buffer: AVAudioPCMBuffer) {
        guard !closing.withLock({ $0 }) else { return }
        guard let copy = Self.copy(buffer) else { return }
        queue.async { self.write(copy) }
    }

    /// Finishes the file. Returns its length in seconds. Safe to call more than once, and to call
    /// while a buffered append is still on its way: the file is closed after them, and a buffer
    /// that arrives afterwards writes nothing.
    public func close() async -> TimeInterval {
        closing.withLock { $0 = true }
        if let consumer { graph?.removeInputConsumer(consumer) }
        consumer = nil
        return await withCheckedContinuation { continuation in
            queue.async {
                guard !self.closed else {
                    continuation.resume(returning: self.closedSeconds)
                    return
                }
                self.closed = true
                let seconds = self.file.map { Double(self.frames) / $0.processingFormat.sampleRate } ?? 0
                self.closedSeconds = seconds
                self.file?.close()
                self.file = nil
                self.progress.finish()
                continuation.resume(returning: seconds)
            }
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        guard !closed, !failed else { return }
        do {
            if file == nil {
                let file = try AVAudioFile(forWriting: url, settings: Self.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                self.file = file
                meter = LevelWindow(window: Int(file.processingFormat.sampleRate / 20))
            }
            // The microphone's rate changes mid-message when AirPods connect or a call comes in.
            if let file, converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: file.processingFormat)
            }
            guard let file, let converter else { return }
            let ratio = file.processingFormat.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else { return }
            var given = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if given {
                    status.pointee = .noDataNow
                    return nil
                }
                given = true
                status.pointee = .haveData
                return buffer
            }
            if let error { throw error }
            guard output.frameLength > 0 else { return }
            try file.write(from: output)
            frames += AVAudioFramePosition(output.frameLength)
            let levels = meter.add(output)
            progress.yield(Progress(levels: levels, seconds: Double(frames) / file.processingFormat.sampleRate))
        } catch {
            failed = true
            Self.logger.error("voice message encoding failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
        }
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, target) {
            guard let data = from.mData, let destination = to.mData else { continue }
            memcpy(destination, data, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }

    /// Joins recordings into one `.m4a`, in order. A join that fails leaves no half-written file
    /// behind: the caller's parts stay as they were.
    @concurrent public static func join(_ parts: [URL], into url: URL) async throws {
        var output: AVAudioFile?
        do {
            for part in parts {
                let input = try AVAudioFile(forReading: part)
                if output == nil {
                    output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                }
                guard let output, let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 8192) else { continue }
                while input.framePosition < input.length {
                    try input.read(into: buffer)
                    guard buffer.frameLength > 0 else { break }
                    try output.write(from: buffer)
                }
            }
            output?.close()
        } catch {
            output?.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static let logger = Logger(subsystem: "co.caffeinatedcode.hermes", category: "audio")
}

/// Levels per 50 ms of a stream of buffers.
public struct LevelWindow: Sendable {
    public var window: Int
    private var sum: Float = 0
    private var count = 0

    public init(window: Int = 1200) {
        self.window = max(1, window)
    }

    public mutating func add(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let samples = buffer.floatChannelData?[0] else { return [] }
        var levels: [Float] = []
        for index in 0..<Int(buffer.frameLength) {
            sum += samples[index] * samples[index]
            count += 1
            if count == window {
                levels.append(AudioLevel.normalised(rms: (sum / Float(count)).squareRoot()))
                sum = 0
                count = 0
            }
        }
        return levels
    }
}
