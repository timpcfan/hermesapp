@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os

/// Metadata inspected from a local video file before previewing or trimming.
public struct VideoMetadata: Sendable, Equatable {
    public let duration: TimeInterval
    public let naturalSize: CGSize
    public let preferredTransform: CGAffineTransform
    public let hasAudio: Bool
    public let fileSize: Int64
    public let isPlayable: Bool

    /// Display dimensions after applying the video track's orientation transform.
    public var displaySize: CGSize {
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let w = abs(transformed.width)
        let h = abs(transformed.height)
        guard w > 0, h > 0 else { return CGSize(width: 16, height: 9) }
        return CGSize(width: w, height: h)
    }
}

/// How the person chose to attach a video from the pre-send trim sheet.
public enum VideoTrimChoice: Sendable, Equatable {
    case clip(VideoTrimRange)
    case fullVideo
}

/// Final validated video bytes ready to attach locally to the composer (uploaded only on Send).
public struct VideoTrimOutput: Sendable, Equatable {
    public let filename: String
    public let data: Data
    public let duration: TimeInterval
    public let wasTrimmed: Bool

    public init(filename: String, data: Data, duration: TimeInterval, wasTrimmed: Bool) {
        self.filename = filename
        self.data = data
        self.duration = duration
        self.wasTrimmed = wasTrimmed
    }
}

/// Failures surfaced inside the pre-send trim sheet so the user can shorten or cancel cleanly.
public enum VideoTrimError: LocalizedError, Sendable, Equatable {
    case unreadable
    case noVideoTrack
    case unsupportedFormat(String)
    case invalidRange
    case outputTooLarge(actualBytes: Int64, limitBytes: Int64)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable:
            return "This video couldn't be read."
        case .noVideoTrack:
            return "This file doesn't contain a readable video track."
        case .unsupportedFormat(let name):
            return "“\(name)” isn't a supported video format. Try an MP4 or MOV file."
        case .invalidRange:
            return "Choose a valid clip range before attaching."
        case .outputTooLarge(let actualBytes, let limitBytes):
            let actual = VideoTrimRange.formatSize(actualBytes, limitBytes: limitBytes)
            let limit = VideoTrimRange.formatSize(limitBytes)
            return "This video is \(actual), which exceeds the \(limit) limit. Shorten the clip and try again."
        case .exportFailed(let detail):
            return detail.isEmpty ? "The trimmed clip couldn't be exported. Try again." : detail
        }
    }
}

/// Local video inspection and re-encoding trimmer (`AVAssetReader` + `AVAssetWriter`).
///
/// Re-encodes only the selected `[start, end]` range starting at `CMTime.zero`, dropping any
/// decoded keyframe preroll frames before `start`, preserving `preferredTransform` orientation,
/// preserving audio when present, and supporting silent videos cleanly.
public enum VideoTrimmer {
    /// Reads duration, orientation, audio presence, and on-disk file size without loading video
    /// bytes into memory.
    public static func inspect(url: URL) async throws -> VideoMetadata {
        let fileSize = fileSizeBytes(at: url)
        guard fileSize > 0 else { throw VideoTrimError.unreadable }

        let asset = AVURLAsset(url: url)
        let isPlayable = (try? await asset.load(.isPlayable)) ?? false
        let durationTime = try await asset.load(.duration)
        let duration = durationTime.isNumeric ? max(0, durationTime.seconds) : 0
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw VideoTrimError.noVideoTrack
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        return VideoMetadata(
            duration: duration,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            hasAudio: !audioTracks.isEmpty,
            fileSize: fileSize,
            isPlayable: isPlayable && duration > 0
        )
    }

    /// Produces the final validated video bytes for either `.fullVideo` or `.clip(range)`.
    ///
    /// - Never reads a source or exported file over `limit` into memory.
    /// - Always deletes its own temporary export file before returning or throwing.
    public static func export(
        sourceURL: URL,
        displayName: String,
        choice: VideoTrimChoice,
        limit: Int = FileUpload.appLimit,
        temporaryDirectory: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> VideoTrimOutput {
        switch choice {
        case .fullVideo:
            return try await exportFullVideo(
                sourceURL: sourceURL,
                displayName: displayName,
                limit: limit
            )
        case .clip(let range):
            return try await exportClip(
                sourceURL: sourceURL,
                displayName: displayName,
                range: range,
                limit: limit,
                temporaryDirectory: temporaryDirectory,
                progress: progress
            )
        }
    }

    /// Generates a trimmed filename with an `.mp4` extension matching the re-encoded container.
    public static func trimmedFilename(for displayName: String) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "video" : ((trimmed as NSString).deletingPathExtension)
        let stem = base.isEmpty ? "video" : base
        return "\(stem)-trimmed.mp4"
    }

    /// Ensures a usable video filename with a supported extension for full-video attachment.
    public static func resolvedFullFilename(displayName: String, sourceURL: URL) -> String? {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, FileUpload.videoExtension(for: trimmed) != nil {
            return trimmed
        }
        let sourceExt = FileUpload.videoExtension(for: sourceURL.lastPathComponent)
        if let sourceExt {
            let stem = trimmed.isEmpty ? "video" : (trimmed as NSString).deletingPathExtension
            let cleanStem = stem.isEmpty ? "video" : stem
            return "\(cleanStem).\(sourceExt)"
        }
        return nil
    }

    // MARK: - Full video

    private static func exportFullVideo(
        sourceURL: URL,
        displayName: String,
        limit: Int
    ) async throws -> VideoTrimOutput {
        try Task.checkCancellation()
        let fileSize = fileSizeBytes(at: sourceURL)
        guard fileSize > 0 else { throw VideoTrimError.unreadable }
        if fileSize > Int64(limit) {
            throw VideoTrimError.outputTooLarge(actualBytes: fileSize, limitBytes: Int64(limit))
        }
        guard let filename = resolvedFullFilename(displayName: displayName, sourceURL: sourceURL) else {
            throw VideoTrimError.unsupportedFormat(displayName)
        }

        let duration: TimeInterval
        if let loaded = try? await AVURLAsset(url: sourceURL).load(.duration), loaded.isNumeric {
            duration = max(0, loaded.seconds)
        } else {
            duration = 0
        }

        try Task.checkCancellation()
        let data: Data
        do {
            data = try Data(contentsOf: sourceURL)
        } catch {
            throw VideoTrimError.unreadable
        }
        guard !data.isEmpty else { throw VideoTrimError.unreadable }
        if data.count > limit {
            throw VideoTrimError.outputTooLarge(actualBytes: Int64(data.count), limitBytes: Int64(limit))
        }
        return VideoTrimOutput(filename: filename, data: data, duration: duration, wasTrimmed: false)
    }

    // MARK: - Re-encoded clip export

    private static func exportClip(
        sourceURL: URL,
        displayName: String,
        range: VideoTrimRange,
        limit: Int,
        temporaryDirectory: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> VideoTrimOutput {
        guard range.duration > 0, range.totalDuration > 0 else {
            throw VideoTrimError.invalidRange
        }
        try Task.checkCancellation()

        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw VideoTrimError.noVideoTrack
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let sourceDataRate = (try? await videoTrack.load(.estimatedDataRate)) ?? 0
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let audioTrack = audioTracks.first

        let workDir = temporaryDirectory ?? FileManager.default.temporaryDirectory
        let exportDir = workDir.appendingPathComponent("hermes-trim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDir) }
        let tempOutputURL = exportDir.appendingPathComponent("clip.mp4")

        let timeRange = range.cmTimeRange
        let startTime = timeRange.start
        let endTime = timeRange.end
        let rangeDuration = timeRange.duration

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw VideoTrimError.exportFailed("The video couldn't be opened for trimming.")
        }
        reader.timeRange = timeRange

        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
        )
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw VideoTrimError.exportFailed("This video stream couldn't be decoded.")
        }
        reader.add(videoOutput)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: tempOutputURL, fileType: .mp4)
        } catch {
            throw VideoTrimError.exportFailed("Couldn't create temporary file for trimmed clip.")
        }
        writer.shouldOptimizeForNetworkUse = true
        writer.directoryForTemporaryFiles = exportDir

        let encodedWidth = evenDimension(naturalSize.width)
        let encodedHeight = evenDimension(naturalSize.height)
        let videoBitRate = targetVideoBitRate(width: encodedWidth, height: encodedHeight, sourceBitRate: Double(sourceDataRate))
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: encodedWidth,
                AVVideoHeightKey: encodedHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: videoBitRate,
                ],
            ]
        )
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = preferredTransform
        guard writer.canAdd(videoInput) else {
            throw VideoTrimError.exportFailed("Couldn't configure video encoder.")
        }
        writer.add(videoInput)

        // Configure audio track when present; silent videos skip audio cleanly.
        var audioPair: (output: AVAssetReaderTrackOutput, input: AVAssetWriterInput, sampleRate: Double)?
        if let audioTrack {
            let audioInfo = await audioFormatInfo(for: audioTrack)
            let aOutput = AVAssetReaderTrackOutput(
                track: audioTrack,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: audioInfo.sampleRate,
                    AVNumberOfChannelsKey: audioInfo.channels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            )
            aOutput.alwaysCopiesSampleData = false
            let aInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: audioInfo.sampleRate,
                    AVNumberOfChannelsKey: audioInfo.channels,
                    AVEncoderBitRateKey: audioInfo.channels == 1 ? 64_000 : 128_000,
                ]
            )
            aInput.expectsMediaDataInRealTime = false
            if reader.canAdd(aOutput), writer.canAdd(aInput) {
                reader.add(aOutput)
                writer.add(aInput)
                audioPair = (aOutput, aInput, audioInfo.sampleRate)
            }
        }

        guard writer.startWriting() else {
            throw VideoTrimError.exportFailed(writer.error?.localizedDescription ?? "Couldn't start video export.")
        }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw VideoTrimError.exportFailed(reader.error?.localizedDescription ?? "Couldn't read video frames.")
        }
        writer.startSession(atSourceTime: .zero)

        let cancelState = ExportCancelState(reader: reader, writer: writer)

        let videoPump = TrackPump(
            label: "hermes.videoTrim.video",
            output: videoOutput,
            input: videoInput,
            cancelState: cancelState,
            mode: .video(
                startTime: startTime,
                endTime: endTime,
                rangeDuration: rangeDuration,
                progress: progress
            )
        )
        let audioPump: TrackPump? = audioPair.map { pair in
            TrackPump(
                label: "hermes.videoTrim.audio",
                output: pair.output,
                input: pair.input,
                cancelState: cancelState,
                mode: .audio(
                    startTime: startTime,
                    endTime: endTime,
                    sampleRate: pair.sampleRate
                )
            )
        }

        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await videoPump.run() }
                if let audioPump {
                    group.addTask { try await audioPump.run() }
                }
                try await group.waitForAll()
            }
        } onCancel: {
            cancelState.cancel()
        }

        if cancelState.isCancelled || Task.isCancelled {
            cancelState.cancel()
            throw CancellationError()
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw VideoTrimError.exportFailed(reader.error?.localizedDescription ?? "Couldn't decode the selected range.")
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw VideoTrimError.exportFailed(writer.error?.localizedDescription ?? "Couldn't finish exporting the clip.")
        }
        guard videoPump.emittedSamples > 0 else {
            throw VideoTrimError.exportFailed("No video frames were found in the selected range.")
        }
        progress?(1.0)

        try Task.checkCancellation()
        let exportedSize = fileSizeBytes(at: tempOutputURL)
        guard exportedSize > 0 else {
            throw VideoTrimError.exportFailed("The exported clip was empty.")
        }
        if exportedSize > Int64(limit) {
            throw VideoTrimError.outputTooLarge(actualBytes: exportedSize, limitBytes: Int64(limit))
        }

        let data: Data
        do {
            data = try Data(contentsOf: tempOutputURL)
        } catch {
            throw VideoTrimError.unreadable
        }
        guard !data.isEmpty else { throw VideoTrimError.unreadable }
        if data.count > limit {
            throw VideoTrimError.outputTooLarge(actualBytes: Int64(data.count), limitBytes: Int64(limit))
        }

        return VideoTrimOutput(
            filename: trimmedFilename(for: displayName),
            data: data,
            duration: range.duration,
            wasTrimmed: true
        )
    }

    // MARK: - Helpers

    private static func fileSizeBytes(at url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize {
            return Int64(size)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber {
            return size.int64Value
        }
        return 0
    }

    private static func evenDimension(_ value: CGFloat) -> Int {
        let rounded = max(16, Int(abs(value).rounded()))
        return rounded - (rounded % 2)
    }

    private static func targetVideoBitRate(width: Int, height: Int, sourceBitRate: Double) -> Int {
        let pixels = Double(width * height)
        let heuristic = min(max(pixels * 3.0, 500_000), 8_000_000)
        if sourceBitRate > 0 {
            let cappedSource = max(500_000, sourceBitRate * 1.15)
            return Int(min(heuristic, cappedSource))
        }
        return Int(heuristic)
    }

    private static func audioFormatInfo(for track: AVAssetTrack) async -> (sampleRate: Double, channels: Int) {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let first = descriptions.first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(first)?.pointee else {
            return (44_100, 2)
        }
        let rawRate = asbd.mSampleRate
        let sampleRate = (rawRate >= 8_000 && rawRate <= 48_000) ? rawRate : 44_100
        let channels = min(max(Int(asbd.mChannelsPerFrame), 1), 2)
        return (sampleRate, channels)
    }
}

// MARK: - Sample pumping & timestamp rebasing

private final class ExportCancelState: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    private let reader: AVAssetReader
    private let writer: AVAssetWriter

    init(reader: AVAssetReader, writer: AVAssetWriter) {
        self.reader = reader
        self.writer = writer
    }

    var isCancelled: Bool {
        lock.withLock { $0 }
    }

    func cancel() {
        let shouldCancel = lock.withLock { cancelled -> Bool in
            if cancelled { return false }
            cancelled = true
            return true
        }
        guard shouldCancel else { return }
        reader.cancelReading()
        writer.cancelWriting()
    }
}

private final class TrackPump: @unchecked Sendable {
    enum Mode: Sendable {
        case video(
            startTime: CMTime,
            endTime: CMTime,
            rangeDuration: CMTime,
            progress: (@Sendable (Double) -> Void)?
        )
        case audio(
            startTime: CMTime,
            endTime: CMTime,
            sampleRate: Double
        )
    }

    private let queue: DispatchQueue
    private let output: AVAssetReaderTrackOutput
    private let input: AVAssetWriterInput
    private let cancelState: ExportCancelState
    private let mode: Mode

    private var hasEmitted = false
    private var lastPTS: CMTime = .negativeInfinity
    private var sampleCount = 0
    private var completed = false

    var emittedSamples: Int { sampleCount }

    init(
        label: String,
        output: AVAssetReaderTrackOutput,
        input: AVAssetWriterInput,
        cancelState: ExportCancelState,
        mode: Mode
    ) {
        self.queue = DispatchQueue(label: label)
        self.output = output
        self.input = input
        self.cancelState = cancelState
        self.mode = mode
    }

    func run() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                guard !completed else { return }
                while input.isReadyForMoreMediaData {
                    if cancelState.isCancelled {
                        finish(with: .failure(CancellationError()), continuation: continuation)
                        return
                    }
                    guard let sample = output.copyNextSampleBuffer() else {
                        finish(with: .success(()), continuation: continuation)
                        return
                    }
                    guard let prepared = prepareSample(sample) else {
                        continue
                    }
                    if !input.append(prepared) {
                        cancelState.cancel()
                        finish(
                            with: .failure(VideoTrimError.exportFailed("Couldn't write trimmed media samples.")),
                            continuation: continuation
                        )
                        return
                    }
                    sampleCount += 1
                }
            }
        }
    }

    private func finish(with result: Result<Void, any Error>, continuation: CheckedContinuation<Void, any Error>) {
        guard !completed else { return }
        completed = true
        input.markAsFinished()
        continuation.resume(with: result)
    }

    private func prepareSample(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        switch mode {
        case .video(let startTime, let endTime, let rangeDuration, let progress):
            return prepareVideoSample(
                sample,
                startTime: startTime,
                endTime: endTime,
                rangeDuration: rangeDuration,
                progress: progress
            )
        case .audio(let startTime, let endTime, let sampleRate):
            return prepareAudioSample(
                sample,
                startTime: startTime,
                endTime: endTime,
                sampleRate: sampleRate
            )
        }
    }

    private func prepareVideoSample(
        _ sample: CMSampleBuffer,
        startTime: CMTime,
        endTime: CMTime,
        rangeDuration: CMTime,
        progress: (@Sendable (Double) -> Void)?
    ) -> CMSampleBuffer? {
        let eps = CMTime(value: 1, timescale: 1000)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isNumeric else { return nil }
        let rawDur = CMSampleBufferGetDuration(sample)

        // Drop any frame strictly at or past the end boundary.
        if pts >= CMTimeSubtract(endTime, eps) {
            return nil
        }

        // Drop any preroll frame ending at or before startTime; keep a frame only if it starts at
        // startTime or spans startTime as the first visible frame.
        let rebasedPTS: CMTime
        if pts < CMTimeSubtract(startTime, eps) {
            guard rawDur.isNumeric, rawDur > .zero else { return nil }
            let frameEnd = CMTimeAdd(pts, rawDur)
            guard !hasEmitted, frameEnd > CMTimeAdd(startTime, eps) else { return nil }
            rebasedPTS = .zero
        } else {
            let delta = CMTimeSubtract(pts, startTime)
            rebasedPTS = delta < .zero ? .zero : delta
        }

        if hasEmitted, rebasedPTS <= lastPTS {
            return nil
        }

        var adjustedDuration = rawDur
        if rawDur.isNumeric, rawDur > .zero {
            let remaining = CMTimeSubtract(rangeDuration, rebasedPTS)
            if remaining <= .zero { return nil }
            if adjustedDuration > remaining {
                adjustedDuration = remaining
            }
        }

        guard let rebased = rebaseTiming(of: sample, pts: rebasedPTS, duration: adjustedDuration) else {
            return nil
        }
        hasEmitted = true
        lastPTS = rebasedPTS

        if let progress, rangeDuration.seconds > 0 {
            let fraction = min(max(rebasedPTS.seconds / rangeDuration.seconds, 0), 0.99)
            progress(fraction)
        }
        return rebased
    }

    private func prepareAudioSample(
        _ sample: CMSampleBuffer,
        startTime: CMTime,
        endTime: CMTime,
        sampleRate: Double
    ) -> CMSampleBuffer? {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let totalSamples = CMSampleBufferGetNumSamples(sample)
        guard pts.isNumeric, totalSamples > 0, sampleRate > 0 else { return nil }

        let bufferDuration = CMTime(value: CMTimeValue(totalSamples), timescale: CMTimeScale(sampleRate))
        let bufferEnd = CMTimeAdd(pts, bufferDuration)
        if bufferEnd <= startTime || pts >= endTime {
            return nil
        }

        let leadingOffset: Int = if pts < startTime {
            Int(((startTime.seconds - pts.seconds) * sampleRate).rounded(.up))
        } else {
            0
        }
        let trailingLimit = Int(((endTime.seconds - pts.seconds) * sampleRate).rounded(.down))
        let keepStart = min(max(0, leadingOffset), totalSamples)
        let keepEnd = min(max(keepStart, trailingLimit), totalSamples)
        let keepCount = keepEnd - keepStart
        guard keepCount > 0 else { return nil }

        let workingSample: CMSampleBuffer
        if keepStart > 0 || keepEnd < totalSamples {
            var sliced: CMSampleBuffer?
            let status = CMSampleBufferCopySampleBufferForRange(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sample,
                sampleRange: CFRange(location: keepStart, length: keepCount),
                sampleBufferOut: &sliced
            )
            guard status == noErr, let sliced else { return nil }
            workingSample = sliced
        } else {
            workingSample = sample
        }

        let slicedPTS = CMTimeAdd(pts, CMTime(value: CMTimeValue(keepStart), timescale: CMTimeScale(sampleRate)))
        let delta = CMTimeSubtract(slicedPTS, startTime)
        var rebasedPTS = delta < .zero ? .zero : delta
        if hasEmitted, rebasedPTS < lastPTS {
            rebasedPTS = lastPTS
        }

        let perSampleDuration = CMTime(value: 1, timescale: CMTimeScale(sampleRate))
        guard let rebased = rebaseTiming(of: workingSample, pts: rebasedPTS, duration: perSampleDuration) else {
            return nil
        }
        hasEmitted = true
        lastPTS = CMTimeAdd(rebasedPTS, CMTime(value: CMTimeValue(keepCount), timescale: CMTimeScale(sampleRate)))
        return rebased
    }

    private func rebaseTiming(of sample: CMSampleBuffer, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        guard status == noErr else { return nil }
        return copy
    }
}
