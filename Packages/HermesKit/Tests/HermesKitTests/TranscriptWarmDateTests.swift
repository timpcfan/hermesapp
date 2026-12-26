import Foundation
import Testing
@testable import HermesKit

@Suite("Date separators at the start of measured Mac transcript rows")
struct TranscriptWarmDateTests {
    @Test func anEarlierHiddenAskChangesOnlyTheDateBoundary() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let noon = Date(timeIntervalSince1970: 1_704_110_400)
        let tail = [
            SessionMessage(id: 11, role: "assistant", content: .text("Reply"), timestamp: noon),
            SessionMessage(id: 12, role: "assistant", content: .text("Notice"), displayKind: "model_switch"),
            SessionMessage(id: 13, role: "user", content: .text("Next"), timestamp: noon)
        ]
        let original = TranscriptBuilder.build(tail)
        for seconds in [0, 10, 3600, 3601, 7200, 86400] {
            let ask = SessionMessage(id: 10, role: "user", content: .text("Ask"),
                                     timestamp: noon.addingTimeInterval(-Double(seconds)), displayKind: "hidden")
            let rows = TranscriptBuilder.build([ask] + tail)
            #expect(rows.map(\.id) == original.map(\.id))
            #expect(rows.dropFirst() == original.dropFirst())
            for start in [1, 2] {
                let marks = TranscriptSeparators.marks(in: rows, from: start, datesOpening: true, calendar: calendar)
                let separator = TranscriptWarmContent.leadingSeparator(
                    in: rows, range: start..<3, calendar: calendar, date: UnreadCounter.startTime
                )
                switch marks["m13"] {
                case .day: #expect(separator == .day)
                case .gap: #expect(separator == .gap)
                case nil: #expect(separator == .continuous)
                }
                #expect((separator == .continuous) == (seconds <= 3600))
            }
        }
    }

    @Test func onlyLookBackOneMeasurementBudget() {
        let limit = TranscriptWarmContent.maxRows
        let now = Date(timeIntervalSince1970: 1_704_110_400)
        let rows = [now] + Array<Date?>(repeating: nil, count: limit) + [now]
        var visits = 0
        let separator = TranscriptWarmContent.leadingSeparator(in: rows, range: (limit + 1)..<rows.count) {
            visits += 1
            return $0
        }
        #expect(separator == nil)
        #expect(visits == limit + 1)
        #expect(TranscriptWarmContent.leadingSeparator(in: rows, range: 1..<(limit + 1)) { $0 } == .continuous)
        #expect(TranscriptWarmContent.leadingSeparator(in: rows, range: 0..<1) { $0 } == .opening)
    }
}
