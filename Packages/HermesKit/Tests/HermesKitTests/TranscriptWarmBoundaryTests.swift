import Foundation
import Testing
@testable import HermesKit

@Suite("Identity of measured Mac transcript rows")
struct TranscriptWarmBoundaryTests {
    private let rows = ["head", "before", "m0", "m3", "m6", "m9", "v", "w", "tail"]

    private func lookup(
        _ current: [String], hasBatches: Bool = true,
        measurements: [TranscriptWarmDroppedBatch.Measurement?] = [nil, nil]
    ) -> TranscriptWarmDecision {
        let id = UUID()
        let key = TranscriptWarmKey(windowID: UUID(), workspaceID: UUID(), conversationKey: "chat")
        var cache = TranscriptWarmCache()
        let generation = cache.activate(key)
        let window = 6..<8
        let snapshot = TranscriptWarmSnapshot(
            conversationID: id, sessionID: "s", stableKey: "s", isFollowing: false,
            firstShownKey: "v", lastShownKey: "w", topOffset: 97.5, anchorKey: "v",
            visibleKeys: ["v"], aboveRoom: 40,
            droppedAbove: hasBatches ? [
                .init(key: "m0", height: 10, measurement: measurements[0]),
                .init(key: "m3", height: 30, measurement: measurements[1])
            ] : [],
            droppedAboveWidth: 760, columnWidth: 760, containerHeight: 640,
            isScrolledPastTop: true, pageDue: true, openCalls: [],
            rowCount: rows.count, firstRowID: rows.first, lastRowID: rows.last,
            windowFirstIndex: window.lowerBound, windowEndIndex: window.upperBound,
            windowKeysDigest: TranscriptWarmSnapshot.digest(of: rows[window]),
            measuredContent: TranscriptWarmContent(rows[(hasBatches ? 2 : 6)..<8], revision: 1) { _ in "x" },
            completedTurns: 0, disclosureRevision: 0
        )
        let saved = cache.save(snapshot, for: key, generation: generation)
        #expect(saved)
        return cache.lookup(.init(
            key: key, conversationID: id, sessionID: "s", stableKey: "s",
            isLoaded: true, rowKeys: current,
            measuredContent: { range in TranscriptWarmContent(current[range], revision: 2) { _ in "x" } },
            completedTurns: 0, disclosureRevision: 0, currentColumnWidth: 760,
            hasPendingUnread: false, hasSearchFocus: false, hasPendingSend: false
        ))
    }

    @Test func earlierDuplicateChangesTheFirstRowBroughtBack() {
        var changed = rows
        changed[1] = "m3"
        #expect(changed.firstIndex(of: "m3") == 1)
        #expect(changed.lastIndex(of: "m3") == 3)
        #expect(lookup(changed) == .miss(.contentChanged))
    }

    @Test func equalBodiesCannotMoveTheSecondBatchStart() {
        var changed = rows
        changed.swapAt(3, 4)
        func counts(_ ids: [String]) -> [Int] {
            let marks = ["m0", "m3", "v"].compactMap { ids.firstIndex(of: $0) }
            return zip(marks, marks.dropFirst()).map { $1 - $0 }
        }
        #expect(counts(rows) == [1, 3])
        #expect(counts(changed) == [2, 2])
        #expect(lookup(changed) == .miss(.contentChanged))
        #expect(lookup(changed + ["extra"]) == .miss(.contentChanged))
    }

    @Test func recordedRangesMustTileTheSpaceAboveTheWindow() throws {
        typealias Measurement = TranscriptWarmDroppedBatch.Measurement
        let first = Measurement(range: 2..<3, content: TranscriptWarmContent(rows[2..<3], revision: 1) { _ in "x" })
        let second = Measurement(range: 3..<6, content: TranscriptWarmContent(rows[3..<6], revision: 1) { _ in "x" })
        let hit = try #require(lookup(rows + ["extra"], measurements: [first, second]).restore)
        #expect(hit.droppedAbove.map(\.measurement) == [first, second])
        #expect(lookup(rows, measurements: [first, nil]) == .miss(.contentChanged))
        #expect(lookup(rows, measurements: [nil, second]) == .miss(.contentChanged))
        for range in [2..<2, 1..<3, 2..<4, -1..<3, 2..<Int.max] {
            let wrong = Measurement(range: range, content: first.content)
            #expect(lookup(rows, measurements: [wrong, second]) == .miss(.contentChanged))
        }
        let changed = Measurement(range: 3..<6, content: TranscriptWarmContent(rows[3..<6], revision: 1) { _ in "y" })
        #expect(lookup(rows, measurements: [first, changed]) == .miss(.contentChanged))
    }

    @Test func ambiguousMeasuredKeysAndUnexplainedRoomMiss() {
        for duplicate in ["m0", "m6", "v"] {
            #expect(lookup(rows + [duplicate]) == .miss(.contentChanged))
        }
        #expect(lookup(rows, hasBatches: false) == .miss(.contentChanged))
    }

    @Test func unrelatedDuplicatesOutsideTheMeasurementDoNotDiscardIt() throws {
        let restored = try #require(lookup(rows + ["before"]).restore)
        #expect(restored.scrollTarget == .offset(97.5))
        #expect(restored.droppedAbove.map(\.height) == [10, 30])
    }
}
