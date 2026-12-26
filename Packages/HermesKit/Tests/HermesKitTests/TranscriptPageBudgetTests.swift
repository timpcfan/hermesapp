import Foundation
import Testing
@testable import HermesKit

@Suite("Mac resident transcript budget")
@MainActor
struct TranscriptPageBudgetTests {
    private let mib = 1024 * 1024
    private func key(_ name: String, window: UUID = UUID()) -> TranscriptWarmKey {
        TranscriptWarmKey(windowID: window, workspaceID: UUID(), conversationKey: name)
    }

    @Test func crossWindowBudget() {
        let pool = TranscriptPageBudget()
        #expect(pool.limit == 1_610_612_736)
        let left = key("same"), right = key("same"), third = key("third")
        var removed: [TranscriptWarmKey] = []
        pool.park(left, bytes: 768 * mib) { removed.append(left) }
        pool.park(right, bytes: 768 * mib) { removed.append(right) }
        #expect(pool.charged == pool.limit)
        #expect(removed.isEmpty)
        pool.park(third, bytes: 1) { removed.append(third) }
        #expect(removed == [left])
        #expect(pool.charged == (768 + 150) * mib)
        #expect(pool.take(right) == 768 * mib)
        #expect(pool.take(right) == nil)
        #expect(pool.charged == 150 * mib)
    }

    @Test func pressureStopsAdmissionUntilNormal() {
        let pool = TranscriptPageBudget()
        let a = key("a"), b = key("b")
        var released: [TranscriptWarmKey] = []
        pool.park(a, bytes: 0) { released.append(a) }
        pool.setUnderPressure(true)
        #expect(released == [a])
        #expect(pool.charged == 0)
        pool.park(b, bytes: 0) { released.append(b) }
        #expect(released == [a, b])
        #expect(pool.charged == 0)
        pool.setUnderPressure(false)
        pool.park(b, bytes: 0) { released.append(b) }
        #expect(pool.take(b) == 150 * mib)
    }

    @Test func returnPromotesAndOversizedPageDoesNotFlushOthers() {
        let pool = TranscriptPageBudget(limit: 400 * mib)
        let a = key("a"), b = key("b"), c = key("c"), huge = key("heavy")
        var removed: [TranscriptWarmKey] = []
        pool.park(a, bytes: 180 * mib) { removed.append(a) }
        pool.park(b, bytes: 190 * mib) { removed.append(b) }
        let charge = pool.take(a)
        pool.park(a, bytes: charge ?? 0) { removed.append(a) }
        pool.park(huge, bytes: .max) { removed.append(huge) }
        #expect(removed == [huge])
        pool.park(c, bytes: 200 * mib) { removed.append(c) }
        #expect(removed == [huge, b])
        #expect(pool.charged == 380 * mib)
    }
}
