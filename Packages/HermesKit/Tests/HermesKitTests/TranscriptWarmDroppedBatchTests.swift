import Foundation
import Testing
@testable import HermesKit

@Suite("Warm restoration of rows dropped above a parked transcript")
struct TranscriptWarmDroppedBatchTests {
    private let rows = (0..<30).map { "m\($0)" }
    private let key = TranscriptWarmKey(windowID: UUID(), workspaceID: UUID(), conversationKey: "chat")
    private let conversationID = UUID()

    private func parkedCache() -> TranscriptWarmCache {
        var cache = TranscriptWarmCache()
        let generation = cache.activate(key)
        let window = 10..<24
        let snapshot = TranscriptWarmSnapshot(
            conversationID: conversationID, sessionID: "s", stableKey: "s", isFollowing: false,
            firstShownKey: "m10", lastShownKey: "m23", topOffset: 1540.5, anchorKey: "m14",
            visibleKeys: ["m14", "m15"], aboveRoom: 1200,
            droppedAbove: [
                .init(key: "m0", height: 300), .init(key: "m3", height: 450),
                .init(key: "m6", height: 350), .init(key: "m9", height: 100)
            ],
            droppedAboveWidth: 760, columnWidth: 760, containerHeight: 640,
            isScrolledPastTop: true, pageDue: true, openCalls: [],
            rowCount: rows.count, firstRowID: rows.first, lastRowID: rows.last,
            windowFirstIndex: window.lowerBound, windowEndIndex: window.upperBound,
            windowKeysDigest: TranscriptWarmSnapshot.digest(of: rows[window]),
            completedTurns: 15, disclosureRevision: 1
        )
        cache.save(snapshot, for: key, generation: generation)
        cache.activate(.init(windowID: key.windowID, workspaceID: key.workspaceID, conversationKey: "other"))
        return cache
    }

    private func probe(_ keys: [String], width: Double = 760) -> TranscriptWarmProbe {
        TranscriptWarmProbe(
            key: key, conversationID: conversationID, sessionID: "s", stableKey: "s",
            isLoaded: true, rowKeys: keys, completedTurns: 15, disclosureRevision: 1,
            currentColumnWidth: width, hasPendingUnread: false, hasSearchFocus: false, hasPendingSend: false
        )
    }

    @Test func reorderedBatchStartsInvalidateAnUnchangedWindow() {
        let cache = parkedCache()
        var changed = rows
        // Bringing back m9 and then m6 would move the start forward on the second step.
        changed.swapAt(6, 9)
        #expect(cache.lookup(probe(changed)) == .miss(.contentChanged))
    }

    @Test func batchesMustStillBeAboveTheWindowAtTheMeasuredWidth() {
        let cache = parkedCache()
        var changed = rows
        changed.swapAt(3, 25)
        #expect(cache.lookup(probe(changed)) == .miss(.contentChanged))
        #expect(cache.lookup(probe(rows, width: 620)) == .miss(.widthChanged))
    }

    @Test func orderedBatchesKeepTheirHeightsAndParkedPositionAcrossTailGrowth() throws {
        let cache = parkedCache()
        let restore = try #require(cache.lookup(probe(rows + ["m30"])).restore)
        #expect(restore.scrollTarget == .offset(1540.5))
        #expect(restore.anchorKey == "m14")
        #expect(restore.aboveRoom == 1200)
        #expect(restore.droppedAbove.map(\.key) == ["m0", "m3", "m6", "m9"])
        #expect(restore.droppedAbove.map(\.height) == [300, 450, 350, 100])
    }
}
