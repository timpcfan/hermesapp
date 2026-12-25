import Foundation
import Testing
@testable import HermesKit

@Suite("Live turn snapshots")
struct LiveTurnSnapshotTests {
    private func started(_ seq: Int, _ id: String, _ name: String = "write_file") -> SequencedTurnEvent {
        SequencedTurnEvent(seq: seq, event: .toolStarted(id: id, name: name, preview: nil, at: nil))
    }

    private func wrote(_ seq: Int, _ id: String, _ content: String) -> SequencedTurnEvent {
        SequencedTurnEvent(seq: seq, event: .toolArguments(id: id, name: "write_file", arguments: .object([
            "path": .string("/tmp/brief.md"), "content": .string(content),
        ])))
    }

    private func finished(_ seq: Int, _ id: String) -> SequencedTurnEvent {
        SequencedTurnEvent(seq: seq, event: .toolFinished(
            id: id, name: "write_file", failed: false, duration: nil, resultPreview: nil, at: nil))
    }

    /// A turn is asked for its snapshot on every token, and relating its rewrites builds the key
    /// of each rewritten file's diff again: that happens once per change of steps, not per snapshot.
    @Test func aSnapshotRelatesRewritesOnlyWhenTheStepsChange() {
        var live = LiveTurn(id: "t", sessionID: "s")
        for event in [started(1, "a"), wrote(2, "a", "one\ntwo\nthree"), finished(3, "a"),
                      started(4, "b"), wrote(5, "b", "one\ntwo\nchanged"), finished(6, "b")] {
            live.apply(event)
        }
        _ = live.snapshot
        #expect(live.relatedRuns == 1)

        // Words arriving change the turn, not its steps.
        for seq in 7...20 {
            live.apply(SequencedTurnEvent(seq: seq, event: .textDelta("word ")))
            _ = live.snapshot
        }
        #expect(live.relatedRuns == 1)

        live.apply(started(21, "c", "read_file"))
        _ = live.snapshot
        #expect(live.relatedRuns == 2)
    }

    /// What the snapshot shows is what relating the turn's own steps gives, with or without a
    /// snapshot read before it: the second write of a file shows what changed.
    @Test func aSnapshotShowsTheStepsRelated() {
        var live = LiveTurn(id: "t", sessionID: "s")
        for event in [started(1, "a"), wrote(2, "a", "one\ntwo\nthree"), finished(3, "a"),
                      started(4, "b"), wrote(5, "b", "one\ntwo\nchanged"), finished(6, "b")] {
            live.apply(event)
        }
        var expected = live.turn
        expected.relateRewrites()
        #expect(live.snapshot.steps == expected.steps)

        live.apply(SequencedTurnEvent(seq: 7, event: .textDelta("Done.")))
        #expect(live.snapshot.steps == expected.steps)
        guard case .tool(let second) = live.snapshot.steps[1] else {
            Issue.record("the second write isn't a tool step")
            return
        }
        #expect(second.diff?.contains("-three") == true)
        #expect(second.diff?.contains("+changed") == true)
        #expect(live.snapshot.answer == "Done.")
    }

    @Test func didChangeSessionTracksExplicitSessionRotationsOnly() {
        var live = LiveTurn(id: "t", sessionID: "sess-A")
        #expect(!live.didChangeSession)

        // Same-id event does not count as a rotation.
        live.apply(SequencedTurnEvent(seq: 1, event: .sessionChanged("sess-A")))
        #expect(!live.didChangeSession)
        #expect(live.sessionID == "sess-A")

        // Distinct session id marks an explicit rotation.
        live.apply(SequencedTurnEvent(seq: 2, event: .sessionChanged("sess-A2")))
        #expect(live.didChangeSession)
        #expect(live.sessionID == "sess-A2")
    }
}
