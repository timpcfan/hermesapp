import Foundation
import Testing
@testable import HermesKit

/// Listen and Talk keep the gateway's voice warm while they play (`docs/voice.md` §3, §4.1). A
/// stop's `active: false` must never reach the gateway after the next reading or call's `true`.
@Suite("TTS warm lease")
@MainActor
struct TTSWarmLeaseTests {
    private actor Calls {
        private(set) var values: [(lease: String, active: Bool, profile: String?)] = []

        var count: Int { values.count }

        func add(_ lease: String, _ active: Bool, _ profile: String?) {
            values.append((lease, active, profile))
        }
    }

    private actor Gate {
        private var opened = false
        private var waiting: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !opened else { return }
            await withCheckedContinuation { waiting = $0 }
        }

        func open() {
            opened = true
            waiting?.resume()
            waiting = nil
        }
    }

    private func waitForCalls(_ calls: Calls, count: Int) async {
        var spins = 0
        while await calls.count < count, spins < 20_000 {
            spins += 1
            await Task.yield()
        }
    }

    /// The old call's stop is still on its way when the next call asks for warmth: the stop goes
    /// first, and the gateway is left warm.
    @Test func aSlowStopDoesNotCoolTheNextStart() async {
        let calls = Calls()
        let gate = Gate()
        let lease = TTSWarmLease()
        lease.set("app:talk", active: false, profile: nil) { lease, active, profile in
            await gate.wait()
            await calls.add(lease, active, profile)
        }
        lease.set("app:talk", active: true, profile: "researcher") { lease, active, profile in
            await calls.add(lease, active, profile)
        }

        await gate.open()
        await waitForCalls(calls, count: 2)

        let values = await calls.values
        #expect(values.map(\.active) == [false, true])
        #expect(values.last?.profile == "researcher")
    }

    /// Requests for different leases still go out one at a time, so the order the app asked for
    /// them is the order the gateway sees.
    @Test func requestsReachTheGatewayInTheOrderAsked() async {
        let calls = Calls()
        let lease = TTSWarmLease()
        for active in [true, false, true] {
            lease.set("app:listen", active: active, profile: nil) { lease, active, profile in
                await calls.add(lease, active, profile)
            }
        }
        lease.set("app:talk", active: false, profile: nil) { lease, active, profile in
            await calls.add(lease, active, profile)
        }

        await waitForCalls(calls, count: 4)

        let values = await calls.values
        #expect(values.map(\.lease) == ["app:listen", "app:listen", "app:listen", "app:talk"])
        #expect(values.map(\.active) == [true, false, true, false])
    }
}
