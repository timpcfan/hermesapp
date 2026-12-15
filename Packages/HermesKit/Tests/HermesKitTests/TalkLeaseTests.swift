import Foundation
import Testing
@testable import HermesKit

/// Talk's gateway warm-up lease (`docs/voice.md` §4.1): activations and deactivations are sent
/// in order, ending an old call never clears a newer call's lease, and a late activation after a
/// call ended is ignored.
@MainActor
struct TalkLeaseTests {
    @MainActor
    final class Recorder {
        struct Call: Equatable {
            var active: Bool
            var profile: String?
        }

        private(set) var calls: [Call] = []
        var holdsSends = true
        private var callWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func send(_ active: Bool, _ profile: String?) async {
            calls.append(Call(active: active, profile: profile))
            let waiters = callWaiters
            callWaiters = []
            waiters.forEach { $0.resume() }
            guard holdsSends else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                releaseWaiter = continuation
            }
        }

        func waitForCalls(_ count: Int) async {
            while calls.count < count {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    callWaiters.append(continuation)
                }
            }
        }

        func release() {
            let waiter = releaseWaiter
            releaseWaiter = nil
            waiter?.resume()
        }
    }

    @Test func activationWaitingOnTheGatewayIsFollowedByDeactivation() async {
        let lease = TalkTTsLease()
        let recorder = Recorder()
        let owner = UUID()
        lease.activate(owner: owner, profile: "research") { active, profile in
            await recorder.send(active, profile)
        }
        await recorder.waitForCalls(1)
        lease.deactivate(owner: owner)
        await Task.yield()
        #expect(recorder.calls.count == 1)
        recorder.holdsSends = false
        recorder.release()
        await recorder.waitForCalls(2)
        #expect(recorder.calls == [
            .init(active: true, profile: "research"),
            .init(active: false, profile: "research"),
        ])
    }

    @Test func endingAnOlderCallDoesNotClearANewerCallsLease() async {
        let lease = TalkTTsLease()
        let recorder = Recorder()
        let older = UUID()
        let newer = UUID()
        lease.activate(owner: older, profile: "older") { active, profile in
            await recorder.send(active, profile)
        }
        await recorder.waitForCalls(1)
        lease.activate(owner: newer, profile: "newer") { active, profile in
            await recorder.send(active, profile)
        }
        recorder.holdsSends = false
        recorder.release()
        await recorder.waitForCalls(2)
        lease.deactivate(owner: older)
        await Task.yield()
        #expect(recorder.calls == [
            .init(active: true, profile: "older"),
            .init(active: true, profile: "newer"),
        ])
        lease.deactivate(owner: newer)
        await recorder.waitForCalls(3)
        #expect(recorder.calls == [
            .init(active: true, profile: "older"),
            .init(active: true, profile: "newer"),
            .init(active: false, profile: "newer"),
        ])
    }

    @Test func aNewCallActivatingWhileTheOldDeactivationIsInFlightEndsActive() async {
        let lease = TalkTTsLease()
        let recorder = Recorder()
        let older = UUID()
        let newer = UUID()
        lease.activate(owner: older, profile: "older") { active, profile in
            await recorder.send(active, profile)
        }
        await recorder.waitForCalls(1)
        lease.deactivate(owner: older)
        recorder.release()
        await recorder.waitForCalls(2)
        lease.activate(owner: newer, profile: "newer") { active, profile in
            await recorder.send(active, profile)
        }
        recorder.holdsSends = false
        recorder.release()
        await recorder.waitForCalls(3)
        #expect(recorder.calls == [
            .init(active: true, profile: "older"),
            .init(active: false, profile: "older"),
            .init(active: true, profile: "newer"),
        ])
    }

    @Test func aLateActivationAfterEndIsIgnored() async {
        let lease = TalkTTsLease()
        let recorder = Recorder()
        recorder.holdsSends = false
        let owner = UUID()
        lease.activate(owner: owner, profile: "bot") { active, profile in
            await recorder.send(active, profile)
        }
        await recorder.waitForCalls(1)
        lease.deactivate(owner: owner)
        await recorder.waitForCalls(2)
        lease.activate(owner: owner, profile: "bot") { active, profile in
            await recorder.send(active, profile)
        }
        await Task.yield()
        #expect(recorder.calls == [
            .init(active: true, profile: "bot"),
            .init(active: false, profile: "bot"),
        ])
    }
}
