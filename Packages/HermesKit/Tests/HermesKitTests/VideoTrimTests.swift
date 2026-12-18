@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import HermesKit

@Suite("Video trim selection and queue")
struct VideoTrimSelectionTests {
    @Test func rangeClampsBoundsEnforcesMinimumDurationAndPreventsCrossover() {
        var range = VideoTrimRange(totalDuration: 10.0)
        #expect(range.start == 0)
        #expect(range.end == 10.0)
        #expect(range.duration == 10.0)
        #expect(range.isFullVideo)

        range.setStart(-3.0)
        #expect(range.start == 0)

        range.setEnd(15.0)
        #expect(range.end == 10.0)

        range.setStart(4.0)
        range.setEnd(6.5)
        #expect(!range.isFullVideo)
        #expect(abs(range.duration - 2.5) < 0.001)

        // Start cannot cross end minus minimum clip duration.
        range.setStart(9.0)
        #expect(abs(range.start - (6.5 - range.minimumClipDuration)) < 0.001)
        #expect(range.duration >= range.minimumClipDuration - 0.0001)

        // End cannot cross start plus minimum clip duration.
        range.setStart(4.0)
        range.setEnd(2.0)
        #expect(abs(range.end - (4.0 + range.minimumClipDuration)) < 0.001)
        #expect(range.duration >= range.minimumClipDuration - 0.0001)
    }

    @Test func shortAndZeroDurationVideosClampSafely() {
        let short = VideoTrimRange(totalDuration: 0.04, minimumClipDuration: 0.1)
        #expect(short.start == 0)
        #expect(abs(short.end - 0.04) < 0.0001)
        #expect(short.isFullVideo)

        let zero = VideoTrimRange(totalDuration: 0)
        #expect(zero.start == 0)
        #expect(zero.end == 0)
        #expect(zero.duration == 0)
    }

    @Test func playbackPreviewStartsAtSelectionStartWhenOutsideOrAtEnd() {
        let range = VideoTrimRange(totalDuration: 12.0, start: 2.0, end: 5.0)
        #expect(range.playbackStartTime(from: 0.0) == 2.0)
        #expect(range.playbackStartTime(from: 1.9) == 2.0)
        #expect(range.playbackStartTime(from: 3.2) == 3.2)
        #expect(range.playbackStartTime(from: 4.99) == 2.0)
        #expect(range.playbackStartTime(from: 6.0) == 2.0)

        #expect(range.clampedPlayhead(0.5) == 2.0)
        #expect(range.clampedPlayhead(3.4) == 3.4)
        #expect(range.clampedPlayhead(9.0) == 5.0)
    }

    @Test func timestampsAndLimitSizesFormatAccurately() {
        #expect(VideoTrimRange.formatTime(0) == "0:00.0")
        #expect(VideoTrimRange.formatTime(4.25) == "0:04.3")
        #expect(VideoTrimRange.formatTime(65.1) == "1:05.1")
        #expect(VideoTrimRange.formatTime(3661.4) == "1:01:01.4")
        #expect(VideoTrimRange.formatTime(-5) == "0:00.0")
        #expect(VideoTrimRange.formatTime(.nan) == "0:00.0")

        // Anything strictly over the 20 MB app limit must never display as "20.0 MB".
        let barelyOver = VideoTrimRange.formatSize(Int64(FileUpload.appLimit + 1024), limitBytes: Int64(FileUpload.appLimit))
        #expect(barelyOver != "20.0 MB")
        #expect(barelyOver.hasSuffix("MB"))
    }

    @Test func multiVideoQueueTracksProgressProtectsSessionAndReturnsItemsForCleanup() {
        let sessionA = UUID()
        let sessionB = UUID()
        let first = VideoTrimQueue.Item(
            sourceURL: URL(fileURLWithPath: "/tmp/first.mov"),
            displayName: "first.mov",
            fileSize: 1024,
            isTemporarySource: true
        )
        let second = VideoTrimQueue.Item(
            sourceURL: URL(fileURLWithPath: "/tmp/second.mp4"),
            displayName: "second.mp4",
            fileSize: 2048,
            isTemporarySource: true
        )

        var queue = VideoTrimQueue(sessionID: sessionA, items: [first, second])
        #expect(queue.accepts(conversationID: sessionA))
        #expect(!queue.accepts(conversationID: sessionB))
        #expect(queue.current?.id == first.id)
        #expect(queue.positionLabel == "Video 1 of 2")

        let finishedFirst = queue.advance()
        #expect(finishedFirst?.id == first.id)
        #expect(queue.current?.id == second.id)
        #expect(queue.positionLabel == "Video 2 of 2")

        // Switching sessions cancels the rest and returns remaining items for cleanup.
        let remaining = queue.cancelAll()
        #expect(remaining.map(\.id) == [second.id])
        #expect(queue.current == nil)
        #expect(!queue.isActive)

        let single = VideoTrimQueue(sessionID: sessionA, items: [first])
        #expect(single.positionLabel == nil)
    }
}

@Suite("Video trim export, limits, and send contract")
struct VideoTrimExportTests {
    @Test(.timeLimit(.minutes(1)))
    func trimmedExportReencodesExactRangeWithoutHiddenKeyframePreroll() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("bands.mp4")
        // 6.0 s at 10 fps with a 2.0 s keyframe interval:
        // [0..2s) red, [2..4s) green, [4..6s) blue.
        try await SyntheticMP4.write(
            to: sourceURL,
            duration: 6.0,
            fps: 10,
            keyframeInterval: 20,
            size: CGSize(width: 160, height: 120),
            transform: .identity,
            includeAudio: true
        )

        // Start mid-GOP (2.5s is 0.5s after the 2.0s keyframe) and end mid-GOP (3.5s).
        let range = VideoTrimRange(totalDuration: 6.0, start: 2.5, end: 3.5)
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let output = try await VideoTrimmer.export(
            sourceURL: sourceURL,
            displayName: "bands.mp4",
            choice: .clip(range),
            limit: FileUpload.appLimit,
            temporaryDirectory: workDir
        )

        #expect(output.wasTrimmed)
        #expect(FileUpload.videoExtension(for: output.filename) == "mp4")
        #expect(!output.data.isEmpty)
        #expect(output.data.count <= FileUpload.appLimit)
        // Temporary export file must be cleaned up automatically.
        let leftover = try FileManager.default.contentsOfDirectory(atPath: workDir.path)
        #expect(leftover.isEmpty)

        let exportedURL = dir.appendingPathComponent("exported-green.mp4")
        try output.data.write(to: exportedURL)
        let inspection = try await SyntheticMP4.inspect(exportedURL)

        #expect(inspection.duration >= 0.85 && inspection.duration <= 1.15)
        #expect(inspection.frameCount >= 8)
        #expect(inspection.minimumPTS >= -0.005)
        // Every frame must be green — zero red preroll frames from [0..2s) and zero blue frames from [4..6s).
        for sample in inspection.frameColors {
            #expect(sample.g > 170 && sample.r < 90 && sample.b < 90)
        }
        // Audio must be preserved and non-silent.
        #expect(inspection.hasAudio)
        #expect(inspection.audioPeakAmplitude > 0.05)
    }

    @Test(.timeLimit(.minutes(1)))
    func trimmedExportPreservesPortraitOrientationAndSupportsSilentVideo() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("portrait-silent.mp4")
        let ninetyDegrees = CGAffineTransform(rotationAngle: .pi / 2)
        try await SyntheticMP4.write(
            to: sourceURL,
            duration: 4.0,
            fps: 10,
            keyframeInterval: 20,
            size: CGSize(width: 160, height: 120),
            transform: ninetyDegrees,
            includeAudio: false
        )

        let range = VideoTrimRange(totalDuration: 4.0, start: 1.5, end: 2.5)
        let output = try await VideoTrimmer.export(
            sourceURL: sourceURL,
            displayName: "portrait-silent.mov",
            choice: .clip(range),
            limit: FileUpload.appLimit,
            temporaryDirectory: dir
        )

        let exportedURL = dir.appendingPathComponent("exported-portrait.mp4")
        try output.data.write(to: exportedURL)
        let inspection = try await SyntheticMP4.inspect(exportedURL)

        #expect(inspection.duration >= 0.85 && inspection.duration <= 1.15)
        #expect(!inspection.hasAudio)
        // Verify 90-degree rotation matrix (a ≈ 0, b ≈ 1, c ≈ -1, d ≈ 0).
        #expect(abs(inspection.preferredTransform.a) < 0.01)
        #expect(abs(inspection.preferredTransform.b - 1.0) < 0.01)
        #expect(abs(inspection.preferredTransform.c + 1.0) < 0.01)
        #expect(abs(inspection.preferredTransform.d) < 0.01)
        // [1.5..2.5s] spans red -> green boundary.
        let first = try #require(inspection.frameColors.first)
        let last = try #require(inspection.frameColors.last)
        #expect(first.r > 170 && first.g < 90)
        #expect(last.g > 170 && last.r < 90)
    }

    @Test(.timeLimit(.minutes(1)))
    func sourceOver20MBCanBeTrimmedUnderLimitWhileOversizedOutputRejectsWithoutUpload() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("over-20mb.mp4")
        try await SyntheticMP4.write(
            to: sourceURL,
            duration: 6.0,
            fps: 10,
            keyframeInterval: 20,
            size: CGSize(width: 160, height: 120),
            transform: .identity,
            includeAudio: false
        )
        // Append a valid MP4 'free' padding atom so the playable file exceeds 20 MB on disk.
        try SyntheticMP4.padWithFreeAtom(at: sourceURL, minimumTotalBytes: FileUpload.appLimit + 512 * 1024)

        let metadata = try await VideoTrimmer.inspect(url: sourceURL)
        #expect(metadata.fileSize > Int64(FileUpload.appLimit))
        #expect(metadata.duration >= 5.8)

        // Full video over 20 MB must fail without reading or uploading.
        var uploadCalls = 0
        let fullError = await #expect(throws: VideoTrimError.self) {
            _ = try await VideoTrimmer.export(
                sourceURL: sourceURL,
                displayName: "over-20mb.mp4",
                choice: .fullVideo,
                limit: FileUpload.appLimit,
                temporaryDirectory: dir
            )
            uploadCalls += 1
        }
        if case .outputTooLarge(let actual, let limit)? = fullError {
            #expect(actual > Int64(FileUpload.appLimit))
            #expect(limit == Int64(FileUpload.appLimit))
        } else {
            Issue.record("Expected outputTooLarge for >20 MB full video, got \(String(describing: fullError))")
        }
        #expect(uploadCalls == 0)

        // An exported clip over the cap must fail cleanly and delete its temp output.
        let tightWorkDir = dir.appendingPathComponent("tight", isDirectory: true)
        try FileManager.default.createDirectory(at: tightWorkDir, withIntermediateDirectories: true)
        let clipRange = VideoTrimRange(totalDuration: metadata.duration, start: 2.2, end: 3.4)
        let clipTooLarge = await #expect(throws: VideoTrimError.self) {
            _ = try await VideoTrimmer.export(
                sourceURL: sourceURL,
                displayName: "over-20mb.mp4",
                choice: .clip(clipRange),
                limit: 128,
                temporaryDirectory: tightWorkDir
            )
        }
        if case .outputTooLarge = clipTooLarge {
            // Expected.
        } else {
            Issue.record("Expected outputTooLarge for tight limit, got \(String(describing: clipTooLarge))")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tightWorkDir.path).isEmpty)

        // Trimming the >20 MB source under the 20 MB limit succeeds and sends through media.attach_bytes on Send.
        let trimmed = try await VideoTrimmer.export(
            sourceURL: sourceURL,
            displayName: "over-20mb.mp4",
            choice: .clip(clipRange),
            limit: FileUpload.appLimit,
            temporaryDirectory: tightWorkDir
        )
        #expect(trimmed.data.count <= FileUpload.appLimit)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tightWorkDir.path).isEmpty)

        var staged = StagedImages()
        let photo: JSONValue = .object(["path": .string("/photo.jpg"), "mime": .string("image/jpeg")])
        staged.staged(photo)
        try await staged.attachVideo(
            name: trimmed.filename,
            data: trimmed.data,
            scope: ["session_id": .string("s1")],
            sessionAuthority: true
        ) { call in
            uploadCalls += 1
            #expect(call.method == "media.attach_bytes")
            #expect(call.params["ext"] == .string("mp4"))
            #expect(call.params["content_base64"] == .string(trimmed.data.base64EncodedString()))
            return .object([
                "attached": .bool(true),
                "kind": .string("video"),
                "path": .string("/trimmed.mp4"),
                "mime": .string("video/mp4"),
                "bytes": .number(Double(trimmed.data.count)),
            ])
        }
        #expect(uploadCalls == 1)
        #expect(staged.references.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func fullVideoWithinLimitReturnsOriginalBytesAndCancelledExportCleansUp() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("short.mp4")
        try await SyntheticMP4.write(
            to: sourceURL,
            duration: 2.0,
            fps: 10,
            keyframeInterval: 10,
            size: CGSize(width: 160, height: 120),
            transform: .identity,
            includeAudio: false
        )
        let originalBytes = try Data(contentsOf: sourceURL)

        let full = try await VideoTrimmer.export(
            sourceURL: sourceURL,
            displayName: "short.mp4",
            choice: .fullVideo,
            limit: FileUpload.appLimit,
            temporaryDirectory: dir
        )
        #expect(!full.wasTrimmed)
        #expect(full.filename == "short.mp4")
        #expect(full.data == originalBytes)

        // Pre-cancelled task must abort cleanly without leaving temporary export folders behind.
        let cancelWorkDir = dir.appendingPathComponent("cancel-work", isDirectory: true)
        try FileManager.default.createDirectory(at: cancelWorkDir, withIntermediateDirectories: true)
        let task = Task {
            try await VideoTrimmer.export(
                sourceURL: sourceURL,
                displayName: "short.mp4",
                choice: .clip(VideoTrimRange(totalDuration: 2.0, start: 0.2, end: 1.8)),
                limit: FileUpload.appLimit,
                temporaryDirectory: cancelWorkDir
            )
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: cancelWorkDir.path).isEmpty)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermes-trim-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - Synthetic MP4 test fixture builder & inspector

private enum SyntheticMP4 {
    struct RGB {
        let r: UInt8
        let g: UInt8
        let b: UInt8
    }

    struct Inspection {
        let duration: TimeInterval
        let preferredTransform: CGAffineTransform
        let frameCount: Int
        let minimumPTS: TimeInterval
        let frameColors: [RGB]
        let hasAudio: Bool
        let audioPeakAmplitude: Float
    }

    static func write(
        to url: URL,
        duration: TimeInterval,
        fps: Int,
        keyframeInterval: Int,
        size: CGSize,
        transform: CGAffineTransform,
        includeAudio: Bool
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 500_000,
                AVVideoMaxKeyFrameIntervalKey: keyframeInterval,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.transform = transform
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
            ]
        )
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioInput = input
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "SyntheticMP4", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((duration * Double(fps)).rounded())
        let timescale: CMTimeScale = 600
        let frameStep = CMTime(value: CMTimeValue(timescale / CMTimeScale(fps)), timescale: timescale)

        let sampleRate = 44_100
        let totalSamples = Int((duration * Double(sampleRate)).rounded())
        let audioChunk = 1024

        var frameIndex = 0
        var sampleOffset = 0
        var videoMarkedFinished = false
        var audioMarkedFinished = (audioInput == nil)
        while !videoMarkedFinished || !audioMarkedFinished {
            var progressed = false
            if !videoMarkedFinished, videoInput.isReadyForMoreMediaData {
                if frameIndex < totalFrames {
                    let seconds = Double(frameIndex) / Double(fps)
                    let color: RGB = if seconds < 2.0 {
                        RGB(r: 235, g: 20, b: 20)
                    } else if seconds < 4.0 {
                        RGB(r: 20, g: 235, b: 20)
                    } else {
                        RGB(r: 20, g: 20, b: 235)
                    }
                    let pixelBuffer = try makePixelBuffer(size: size, color: color)
                    let pts = CMTimeMultiply(frameStep, multiplier: Int32(frameIndex))
                    guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                        throw writer.error ?? NSError(domain: "SyntheticMP4", code: 2)
                    }
                    frameIndex += 1
                    progressed = true
                }
                if frameIndex >= totalFrames {
                    videoInput.markAsFinished()
                    videoMarkedFinished = true
                    progressed = true
                }
            }
            if !audioMarkedFinished, let audioInput, audioInput.isReadyForMoreMediaData {
                if sampleOffset < totalSamples {
                    let count = min(audioChunk, totalSamples - sampleOffset)
                    let buffer = try makeToneSampleBuffer(
                        sampleOffset: sampleOffset,
                        sampleCount: count,
                        sampleRate: sampleRate,
                        frequency: 440
                    )
                    guard audioInput.append(buffer) else {
                        throw writer.error ?? NSError(domain: "SyntheticMP4", code: 3)
                    }
                    sampleOffset += count
                    progressed = true
                }
                if sampleOffset >= totalSamples {
                    audioInput.markAsFinished()
                    audioMarkedFinished = true
                    progressed = true
                }
            }
            if !progressed {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "SyntheticMP4", code: 4)
        }
    }

    static func padWithFreeAtom(at url: URL, minimumTotalBytes: Int) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let current = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard current < minimumTotalBytes else { return }
        let needed = max(8, minimumTotalBytes - current)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var sizeBE = UInt32(needed).bigEndian
        var header = Data(bytes: &sizeBE, count: 4)
        header.append(contentsOf: "free".utf8)
        try handle.write(contentsOf: header)
        let zeroChunk = Data(count: 256 * 1024)
        var remaining = needed - 8
        while remaining > 0 {
            let chunkSize = min(remaining, zeroChunk.count)
            try handle.write(contentsOf: zeroChunk.prefix(chunkSize))
            remaining -= chunkSize
        }
    }

    static func inspect(_ url: URL) async throws -> Inspection {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let videoTrack = try #require(videoTracks.first)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack = audioTracks.first {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(output)
            audioOutput = output
        }

        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "SyntheticMP4", code: 5)
        }

        var colors: [RGB] = []
        var minPTS = TimeInterval.infinity
        while let sample = videoOutput.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if pts < minPTS { minPTS = pts }
            if let buffer = CMSampleBufferGetImageBuffer(sample) {
                colors.append(sampleCenterColor(buffer))
            }
        }

        var peak: Float = 0
        if let audioOutput {
            while let sample = audioOutput.copyNextSampleBuffer() {
                if let block = CMSampleBufferGetDataBuffer(sample) {
                    var length = 0
                    var pointer: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
                       let pointer, length >= MemoryLayout<Float>.size {
                        let count = length / MemoryLayout<Float>.size
                        pointer.withMemoryRebound(to: Float.self, capacity: count) { floats in
                            for i in 0..<count {
                                let v = abs(floats[i])
                                if v > peak { peak = v }
                            }
                        }
                    }
                }
            }
        }

        return Inspection(
            duration: duration,
            preferredTransform: preferredTransform,
            frameCount: colors.count,
            minimumPTS: minPTS.isFinite ? minPTS : 0,
            frameColors: colors,
            hasAudio: !audioTracks.isEmpty,
            audioPeakAmplitude: peak
        )
    }

    private static func makePixelBuffer(size: CGSize, color: RGB) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(size.width),
            Int(size.height),
            kCVPixelFormatType_32BGRA,
            nil,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw NSError(domain: "SyntheticMP4", code: Int(status))
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw NSError(domain: "SyntheticMP4", code: 6)
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = ptr.advanced(by: y * bytesPerRow)
            for x in 0..<width {
                let offset = x * 4
                row[offset] = color.b
                row[offset + 1] = color.g
                row[offset + 2] = color.r
                row[offset + 3] = 255
            }
        }
        return buffer
    }

    private static func sampleCenterColor(_ buffer: CVPixelBuffer) -> RGB {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return RGB(r: 0, g: 0, b: 0) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let offset = (height / 2) * bytesPerRow + (width / 2) * 4
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        return RGB(r: ptr[offset + 2], g: ptr[offset + 1], b: ptr[offset])
    }

    private static func makeToneSampleBuffer(
        sampleOffset: Int,
        sampleCount: Int,
        sampleRate: Int,
        frequency: Double
    ) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &format
        )
        guard fmtStatus == noErr, let format else {
            throw NSError(domain: "SyntheticMP4", code: Int(fmtStatus))
        }

        let byteCount = sampleCount * MemoryLayout<Int16>.size
        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard blockStatus == kCMBlockBufferNoErr, let block else {
            throw NSError(domain: "SyntheticMP4", code: Int(blockStatus))
        }
        var dataPointer: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &dataPointer)
        if let dataPointer {
            dataPointer.withMemoryRebound(to: Int16.self, capacity: sampleCount) { samples in
                for i in 0..<sampleCount {
                    let t = Double(sampleOffset + i) / Double(sampleRate)
                    let value = sin(2.0 * .pi * frequency * t) * 0.5
                    samples[i] = Int16(value * Double(Int16.max))
                }
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: CMTimeValue(sampleOffset), timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: sampleCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw NSError(domain: "SyntheticMP4", code: Int(status))
        }
        return sampleBuffer
    }
}
