import Testing
@testable import HermesKit

@Suite("Read dividers in dropped Mac transcript rows")
struct TranscriptWarmDividerTests {
    private func batches(marker: Int) -> [TranscriptWarmDroppedBatch] {
        let cuts = [1, 4, 7, 10, 13, 15]
        return zip(cuts, cuts.dropFirst()).map { start, end in
            let range = start..<end
            let height = Double(range.count * 400 + (range.contains(marker) ? 72 : 0))
            return TranscriptWarmDroppedBatch(
                key: "r\(start)", height: height, measurement: .init(range: range, content: .digest(start))
            )
        }
    }

    @Test func readDividerLeavesBothTheRoomAndItsBatch() throws {
        for marker in [1, 3, 4, 7, 11, 13, 14] {
            var saved = batches(marker: marker)
            var room = try #require(TranscriptWarmSnapshot.removingDivider(
                at: marker, height: 42, spacing: 30, from: 5672, batches: &saved
            ))
            let top = TranscriptWarmSnapshot.readingOffset(
                top: 7342, dividerTop: Double(70 + (marker - 1) * 400), dividerHeight: 42, spacing: 30
            )
            #expect(saved == batches(marker: 15))
            #expect(70 + room + 4 * 400 - top == 0)
            while let batch = saved.popLast() {
                let start = try #require(batch.measurement?.range.lowerBound)
                room -= batch.height
                #expect(70 + room + Double(19 - start) * 400 - top == 0)
            }
            #expect(room == 0)
        }
    }

    @Test func invalidMeasurementsDoNotAlterTheBatches() {
        let original = batches(marker: 1)
        var saved = original
        for (row, height, room) in [(15, 42.0, 5672.0), (1, 0, 5672), (1, 42, 20), (14, 770, 5672)] {
            let result = TranscriptWarmSnapshot.removingDivider(
                at: row, height: height, spacing: 30, from: room, batches: &saved
            )
            #expect(result == nil)
            #expect(saved == original)
        }
    }
}
