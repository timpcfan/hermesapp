import Foundation
import Testing
@testable import HermesKit

@Suite("Content behind a parked Mac transcript's measurements")
struct TranscriptWarmContentTests {
    private let key = TranscriptWarmKey(windowID: UUID(), workspaceID: UUID(), conversationKey: "chat")
    private let conversation = UUID()
    private let window = 12..<26
    private let original = (0..<32).map { [10, 13].contains($0) ? "a b c" : "row \($0)" }

    private func lookup(_ texts: [String], revision: Int = 2, in otherWindow: UUID? = nil) -> TranscriptWarmDecision {
        var cache = TranscriptWarmCache()
        let generation = cache.activate(key)
        let ids = original.indices.map { "m\($0)" }
        let snapshot = TranscriptWarmSnapshot(
            conversationID: conversation, sessionID: "s", stableKey: "s", isFollowing: false,
            firstShownKey: "m12", lastShownKey: "m25", topOffset: 3560.5, anchorKey: "m16",
            visibleKeys: ["m16", "m17"], aboveRoom: 2200,
            droppedAbove: [.init(key: "m6", height: 1290), .init(key: "m9", height: 910)],
            droppedAboveWidth: 760, columnWidth: 760, containerHeight: 640,
            isScrolledPastTop: true, pageDue: true, openCalls: [],
            rowCount: ids.count, firstRowID: ids.first, lastRowID: ids.last,
            windowFirstIndex: window.lowerBound, windowEndIndex: window.upperBound,
            windowKeysDigest: TranscriptWarmSnapshot.digest(of: ids[window]),
            measuredContent: TranscriptWarmContent(original[6..<window.upperBound], revision: 1, body: { $0 }),
            completedTurns: 0, disclosureRevision: 0
        )
        cache.save(snapshot, for: key, generation: generation)
        cache.activate(.init(windowID: key.windowID, workspaceID: key.workspaceID, conversationKey: "other"))
        let probeKey = TranscriptWarmKey(windowID: otherWindow ?? key.windowID, workspaceID: key.workspaceID,
                                         conversationKey: key.conversationKey)
        return cache.lookup(.init(
            key: probeKey, conversationID: conversation, sessionID: "s", stableKey: "s",
            isLoaded: true, rowKeys: texts.indices.map { "m\($0)" },
            measuredContent: { range in TranscriptWarmContent(texts[range], revision: revision, body: { $0 }) },
            completedTurns: 0, disclosureRevision: 0, currentColumnWidth: 760,
            hasPendingUnread: false, hasSearchFocus: false, hasPendingSend: false
        ))
    }

    @Test func sameSizeEditBeforeAnchorRejectsOldOffsetEvenWithNewTail() {
        var edited = original
        edited[13] = "a\nb\nc"
        #expect(edited[13].utf8.count == original[13].utf8.count)
        #expect(lookup(edited) == .miss(.contentChanged))
        #expect(lookup(edited + ["tail"]) == .miss(.contentChanged))
        #expect(lookup(edited, revision: 1) == .miss(.contentChanged))
    }

    @Test func sameSizeEditInsideDroppedBatchRejectsOldHeight() {
        var edited = original
        // m10 is between the batch start m9 and the first rendered row m12.
        edited[10] = "a\nb\nc"
        #expect(lookup(edited) == .miss(.contentChanged))
    }

    @Test func unchangedMeasurementsSurviveTailGrowthAndUnrelatedEdits() throws {
        var outside = original
        outside[5] = "before the first measured batch"
        outside[26] = "after the window"
        for texts in [original, original + ["tail"], outside] {
            let restored = try #require(lookup(texts).restore)
            #expect(restored.scrollTarget == .offset(3560.5))
            #expect(restored.anchorKey == "m16")
            #expect(restored.aboveRoom == 2200)
            #expect(restored.droppedAbove.map(\.height) == [1290, 910])
        }
        #expect(lookup(original, in: UUID()) == .miss(.notCached))
    }

    @Test func oversizeMeasurementsRequireTheOriginalModelRevision() {
        let many = Array(repeating: "text", count: TranscriptWarmContent.maxRows + 1)
        var inspected = 0
        let saved = TranscriptWarmContent(many[...], revision: 1) { text in
            inspected += 1
            return text
        }
        #expect(inspected == 0)
        #expect(saved == .revision(1))
        #expect(TranscriptWarmContent(many[...], revision: 2, body: { $0 }) != saved)

        let large = [String(repeating: "a", count: 300_000)]
        #expect(TranscriptWarmContent(large[...], revision: 2, body: { $0 }) == .revision(2))
    }
}
