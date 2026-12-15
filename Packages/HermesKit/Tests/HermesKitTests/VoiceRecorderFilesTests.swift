import AVFoundation
import Foundation
import Testing
@testable import HermesKit

/// The writer's file and the recordings kept for a voice message (`docs/voice.md` §2): a join
/// that fails leaves no half-written file, an append that arrives after close writes nothing,
/// and a recording that couldn't be kept doesn't stay in the temporary folder.
@Suite("Voice recordings on the device")
struct VoiceRecorderFilesTests {
    private final class Temp {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "voice-recording-\(UUID().uuidString)", directoryHint: .isDirectory)

        init() {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func file(_ name: String) -> URL { root.appending(path: name) }

        func exists(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private static func makeRecording(at url: URL, frames: AVAudioFrameCount = 2_400) throws {
        let file = try AVAudioFile(forWriting: url, settings: VoiceFileWriter.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<Int(frames) { samples[index] = 0.1 }
        }
        try file.write(from: buffer)
        file.close()
    }

    private static func sampleBuffer() throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        return buffer
    }

    @Test func joiningKeepsEveryStretch() async throws {
        let temp = Temp()
        let first = temp.file("first.m4a")
        let second = temp.file("second.m4a")
        try Self.makeRecording(at: first, frames: 2_400)
        try Self.makeRecording(at: second, frames: 4_800)
        let output = temp.file("joined.m4a")

        try await VoiceFileWriter.join([first, second], into: output)

        let joined = try AVAudioFile(forReading: output)
        let firstLength = try AVAudioFile(forReading: first).length
        let secondLength = try AVAudioFile(forReading: second).length
        #expect(joined.length == firstLength + secondLength)
    }

    @Test func aFailedJoinLeavesNoHalfWrittenFile() async throws {
        let temp = Temp()
        let first = temp.file("first.m4a")
        try Self.makeRecording(at: first)
        let missing = temp.file("missing.m4a")
        let output = temp.file("joined.m4a")

        await #expect(throws: (any Error).self) {
            try await VoiceFileWriter.join([first, missing], into: output)
        }

        #expect(!temp.exists(output))
        #expect(temp.exists(first), "the parts are still there for the recorder to discard")
    }

    /// A buffer the tap copied just before the recording stopped can reach the writer after it
    /// closed: it must not make the file again under the name the recorder is deleting.
    @Test func anAppendAfterCloseWritesNothing() async throws {
        let temp = Temp()
        let url = temp.file("late.m4a")
        let (_, continuation) = AsyncStream<VoiceFileWriter.Progress>.makeStream()
        let writer = VoiceFileWriter(url: url, progress: continuation)
        _ = await writer.close()

        writer.append(try Self.sampleBuffer())
        _ = await writer.close()

        #expect(!temp.exists(url))
    }

    @Test func keepingARecordingMovesItUnderItsMessageName() throws {
        let temp = Temp()
        let source = temp.file("recording.m4a")
        try Data("voice".utf8).write(to: source)
        let name = VoiceMessageFile.name()

        let kept = try VoiceMessageStore.keep(source, as: name, in: temp.root)

        #expect(kept.lastPathComponent == name)
        #expect(try Data(contentsOf: kept) == Data("voice".utf8))
        #expect(!temp.exists(source))
    }

    /// The message never got its name: nothing may be left behind in the temporary folder.
    @Test func aFailedKeepRemovesTheTemporaryRecording() throws {
        let temp = Temp()
        let notAFolder = temp.file("VoiceMessages")
        try Data("not a folder".utf8).write(to: notAFolder)
        let source = temp.file("recording.m4a")
        try Data("voice".utf8).write(to: source)

        #expect(throws: (any Error).self) {
            _ = try VoiceMessageStore.keep(source, as: VoiceMessageFile.name(), in: notAFolder)
        }

        #expect(!temp.exists(source))
    }

    @Test func removingAGatewaysVoiceMessagesClearsOnlyThatGatewaysCache() throws {
        let temp = Temp()
        let removed = UUID()
        let kept = UUID()
        let voices = temp.file("VoiceMessages")
        let removedFolder = voices.appending(path: removed.uuidString, directoryHint: .isDirectory)
        let keptFolder = voices.appending(path: kept.uuidString, directoryHint: .isDirectory)
        for folder in [removedFolder, keptFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("voice".utf8).write(to: removedFolder.appending(path: "voice-a.m4a"))
        try Data("voice".utf8).write(to: keptFolder.appending(path: "voice-b.m4a"))
        let roster = temp.file("Rosters")
        try FileManager.default.createDirectory(at: roster, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: roster.appending(path: "gateway.json"))

        VoiceMessageStore.removeAll(in: temp.root, gateway: removed)

        #expect(!temp.exists(removedFolder))
        #expect(temp.exists(keptFolder.appending(path: "voice-b.m4a")))
        #expect(temp.exists(roster.appending(path: "gateway.json")))
    }

    /// Cached audio must not grow forever: old files and files past the newest limit go.
    @Test func oldAndExcessCachedRecordingsArePruned() throws {
        let temp = Temp()
        let folder = temp.file("VoiceMessages")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = folder.appending(path: "old.m4a")
        try Data("voice".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-31 * 24 * 3600)], ofItemAtPath: old.path)
        var recent: [URL] = []
        for index in 0..<4 {
            let url = folder.appending(path: "recent-\(index).m4a")
            try Data("voice".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(index))], ofItemAtPath: url.path)
            recent.append(url)
        }

        VoiceMessageStore.prune(in: folder, now: now, olderThan: 30 * 24 * 3600, keeping: 2)

        #expect(!temp.exists(old))
        #expect(!temp.exists(recent[0]))
        #expect(!temp.exists(recent[1]))
        #expect(temp.exists(recent[2]))
        #expect(temp.exists(recent[3]))
    }

    /// Keeping a new recording is one of the moments the cache is bounded.
    @Test func keepingARecordingPrunesOldCachedAudio() throws {
        let temp = Temp()
        let old = temp.file("old.m4a")
        try Data("voice".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-31 * 24 * 3600)], ofItemAtPath: old.path)
        let source = temp.file("recording.m4a")
        try Data("voice".utf8).write(to: source)

        let kept = try VoiceMessageStore.keep(source, as: VoiceMessageFile.name(), in: temp.root)

        #expect(temp.exists(kept))
        #expect(!temp.exists(old))
    }
}
