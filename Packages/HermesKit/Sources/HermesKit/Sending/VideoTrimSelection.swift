import CoreMedia
import Foundation

/// A validated `[start, end]` trim selection within a video's duration (`docs/composer.md` §2).
public struct VideoTrimRange: Sendable, Equatable {
    public let totalDuration: TimeInterval
    public let minimumClipDuration: TimeInterval
    public private(set) var start: TimeInterval
    public private(set) var end: TimeInterval

    /// Small tolerance for floating-point boundaries when checking if the full video is selected.
    private static let boundaryEpsilon: TimeInterval = 0.005

    public init(
        totalDuration: TimeInterval,
        start: TimeInterval = 0,
        end: TimeInterval? = nil,
        minimumClipDuration: TimeInterval = 0.1
    ) {
        let safeTotal = totalDuration.isFinite ? max(0, totalDuration) : 0
        let safeMin = minimumClipDuration.isFinite ? min(max(0, minimumClipDuration), safeTotal) : 0
        self.totalDuration = safeTotal
        self.minimumClipDuration = safeMin

        let rawStart = start.isFinite ? start : 0
        let clampedStart = min(max(0, rawStart), max(0, safeTotal - safeMin))
        let rawEnd = (end ?? safeTotal).isFinite ? (end ?? safeTotal) : safeTotal
        let clampedEnd = min(max(clampedStart + safeMin, rawEnd), safeTotal)

        self.start = clampedStart
        self.end = clampedEnd
    }

    public var duration: TimeInterval {
        max(0, end - start)
    }

    public var isFullVideo: Bool {
        start <= Self.boundaryEpsilon && (totalDuration - end) <= Self.boundaryEpsilon
    }

    public var cmTimeRange: CMTimeRange {
        let timescale: CMTimeScale = 600
        let startTime = CMTime(seconds: start, preferredTimescale: timescale)
        let durationTime = CMTime(seconds: duration, preferredTimescale: timescale)
        return CMTimeRange(start: startTime, duration: durationTime)
    }

    public mutating func setStart(_ proposed: TimeInterval) {
        guard proposed.isFinite else { return }
        let upper = max(0, end - minimumClipDuration)
        start = min(max(0, proposed), upper)
    }

    public mutating func setEnd(_ proposed: TimeInterval) {
        guard proposed.isFinite else { return }
        let lower = min(totalDuration, start + minimumClipDuration)
        end = min(max(lower, proposed), totalDuration)
    }

    /// Clamps any scrubber or player time into the active `[start, end]` selection.
    public func clampedPlayhead(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return start }
        return min(max(start, time), end)
    }

    /// Where interval preview playback should begin from the player's current time.
    public func playbackStartTime(from current: TimeInterval) -> TimeInterval {
        guard current.isFinite else { return start }
        if current < start - Self.boundaryEpsilon || current >= end - 0.03 {
            return start
        }
        return current
    }

    /// Formats a timestamp accurately with tenths of a second (`0:04.3`, `1:05.1`, `1:01:01.4`).
    public static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00.0" }
        let totalTenths = Int((seconds * 10).rounded())
        let tenths = totalTenths % 10
        let wholeSeconds = totalTenths / 10
        let secs = wholeSeconds % 60
        let mins = (wholeSeconds / 60) % 60
        let hours = wholeSeconds / 3600
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, mins, secs, tenths)
        }
        return String(format: "%d:%02d.%d", mins, secs, tenths)
    }

    /// Formats a file size in megabytes, rounding up when strictly over `limitBytes` so an
    /// oversized file never displays as equal to the limit (e.g. never "20.0 MB" when > 20 MiB).
    public static func formatSize(_ bytes: Int64, limitBytes: Int64? = nil) -> String {
        let clamped = max(0, bytes)
        let mib = Double(clamped) / Double(1024 * 1024)
        if let limitBytes, clamped > limitBytes {
            let limitMiB = Double(limitBytes) / Double(1024 * 1024)
            let roundedUp = max(ceil(mib * 10) / 10, limitMiB + 0.1)
            return String(format: "%.1f MB", roundedUp)
        }
        if clamped < 1024 * 1024 {
            let kib = max(1, Int((Double(clamped) / 1024.0).rounded()))
            return "\(kib) KB"
        }
        return String(format: "%.1f MB", mib)
    }
}

/// Manages a sequential queue of picked videos awaiting pre-send trim, bound to one conversation
/// session so switching chats never attaches a video to the wrong chat.
public struct VideoTrimQueue: Sendable, Equatable {
    public struct Item: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let sourceURL: URL
        public let displayName: String
        public let fileSize: Int64?
        public let isTemporarySource: Bool

        public init(
            id: UUID = UUID(),
            sourceURL: URL,
            displayName: String,
            fileSize: Int64?,
            isTemporarySource: Bool
        ) {
            self.id = id
            self.sourceURL = sourceURL
            self.displayName = displayName
            self.fileSize = fileSize
            self.isTemporarySource = isTemporarySource
        }
    }

    public let sessionID: UUID
    public private(set) var items: [Item]
    public private(set) var currentIndex: Int = 0

    public init(sessionID: UUID, items: [Item]) {
        self.sessionID = sessionID
        self.items = items
    }

    public var current: Item? {
        guard currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    public var isActive: Bool {
        current != nil
    }

    /// Shown when the user selected more than one video ("Video 1 of 2").
    public var positionLabel: String? {
        guard items.count > 1, current != nil else { return nil }
        return "Video \(currentIndex + 1) of \(items.count)"
    }

    public func accepts(conversationID: UUID) -> Bool {
        conversationID == sessionID
    }

    public mutating func enqueue(_ more: [Item]) {
        items.append(contentsOf: more)
    }

    /// Finishes or skips the current item and returns it so the caller can delete its temp copy.
    @discardableResult
    public mutating func advance() -> Item? {
        guard let item = current else { return nil }
        currentIndex += 1
        return item
    }

    /// Drops all unfinished items (e.g. on chat switch or sheet dismiss) and returns them for cleanup.
    @discardableResult
    public mutating func cancelAll() -> [Item] {
        guard currentIndex < items.count else { return [] }
        let remaining = Array(items[currentIndex...])
        currentIndex = items.count
        return remaining
    }
}
