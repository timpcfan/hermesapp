import Foundation
import Testing
@testable import HermesKit

@Suite("Mac transcript reservation lifetimes")
@MainActor
struct TranscriptResidencyBudgetTests {
    private let mib = 1024 * 1024
    private let workspace = UUID()

    private func key(_ name: String, in window: UUID = UUID()) -> TranscriptWarmKey {
        TranscriptWarmKey(windowID: window, workspaceID: workspace, conversationKey: name)
    }

    @Test func multipleVictimsAcrossWindowsAndRepeatedPromotions() {
        let pool = TranscriptPageBudget()
        let left = UUID(), right = UUID()
        let a = key("a", in: left), b = key("a", in: right), c = key("c", in: left)
        let d = key("d", in: right), e = key("e", in: left)
        var removed: [TranscriptWarmKey] = []
        #expect(pool.charged == 0)
        for page in [a, b, c] {
            pool.park(page, bytes: 400 * mib) { removed.append(page) }
        }
        pool.park(a, bytes: 380 * mib) { removed.append(a) }
        #expect(removed.isEmpty)
        #expect(pool.charged == 1180 * mib)
        pool.park(d, bytes: 1100 * mib) { removed.append(d) }
        #expect(removed == [b, c])
        #expect(pool.charged == 1480 * mib)
        pool.park(e, bytes: .min) { removed.append(e) }
        #expect(removed == [b, c, a])
        #expect(pool.take(e) == 150 * mib)
        #expect(pool.take(d) == 1100 * mib)
        #expect(pool.take(b) == nil)
        #expect(pool.charged == 0)
    }

    @Test func pressureDuringEvictionCannotLeaveAPageCharged() {
        let pool = TranscriptPageBudget(limit: 300 * mib)
        let a = key("a"), b = key("b"), c = key("c")
        var removed: [TranscriptWarmKey] = []
        pool.park(a, bytes: 0) {
            removed.append(a)
            pool.setUnderPressure(true)
        }
        pool.park(b, bytes: 0) { removed.append(b) }
        pool.park(c, bytes: 0) { removed.append(c) }
        #expect(removed == [a, b, c])
        #expect(pool.charged == 0)
        pool.setUnderPressure(true)
        #expect(removed == [a, b, c])
        pool.setUnderPressure(false)
        pool.park(c, bytes: 0) { removed.append(c) }
        #expect(pool.take(c) == 150 * mib)
    }

    @Test func reentrantReplacementHasOneChargeAndTheLatestOwner() {
        let pool = TranscriptPageBudget(limit: 400 * mib)
        let a = key("a"), b = key("b")
        var removed: [String] = []
        pool.park(a, bytes: 300 * mib) {
            removed.append("a")
            pool.park(b, bytes: 200 * mib) { removed.append("new b") }
        }
        pool.park(b, bytes: 150 * mib) { removed.append("old b") }
        #expect(pool.charged == 200 * mib)
        pool.setUnderPressure(true)
        #expect(removed == ["a", "new b"])
        #expect(pool.charged == 0)
    }

    @Test func onlyTheCurrentReservationCanReleaseOrRepriceAPage() {
        let pool = TranscriptPageBudget(limit: 400 * mib)
        let a = key("a"), first = UUID(), second = UUID()
        var removed: [String] = []
        pool.park(a, bytes: 320 * mib, reservation: first) { removed.append("original") }
        pool.park(a, bytes: 200 * mib, reservation: first) { removed.append("repriced") }
        #expect(removed.isEmpty)
        #expect(pool.charged == 200 * mib)
        pool.park(a, bytes: .max, reservation: second) { removed.append("oversized") }
        #expect(removed == ["oversized"])
        #expect(pool.owns(a, reservation: first))
        pool.park(a, bytes: 0, reservation: second) { removed.append("replacement") }
        #expect(removed == ["oversized", "repriced"])
        #expect(!pool.owns(a, reservation: first))
        #expect(pool.take(a, reservation: first) == nil)
        #expect(pool.take(a) == nil)
        #expect(pool.charged == 150 * mib)
        #expect(pool.take(a, reservation: second) == 150 * mib)
        #expect(pool.charged == 0)
    }

    @Test func sameKeyReplacementDuringEvictionPreservesTheLastReservation() {
        let pool = TranscriptPageBudget()
        let a = key("a"), first = UUID(), second = UUID(), third = UUID()
        var removed: [String] = []
        var staleTakes: [Int?] = []
        let finalCost = 280 * mib
        pool.park(a, bytes: 0, reservation: first) {
            removed.append("first")
            staleTakes.append(pool.take(a, reservation: first))
            pool.park(a, bytes: finalCost, reservation: third) { removed.append("third") }
        }
        pool.park(a, bytes: 190 * mib, reservation: second) {
            removed.append("second")
            staleTakes.append(pool.take(a, reservation: second))
        }
        #expect(removed == ["first", "second"])
        #expect(staleTakes == [nil, nil])
        #expect(pool.charged == finalCost)
        #expect(pool.owns(a, reservation: third))
        pool.setUnderPressure(true)
        #expect(removed == ["first", "second", "third"])
        #expect(pool.charged == 0)
    }
}
