import Foundation
import Testing
@testable import HermesKit

@Suite("Detached ordinary session elsewhere-turn tracking")
struct SessionElsewhereTrackerTests {
    let now = Date(timeIntervalSince1970: 1_792_000_000)

    private func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    private func session(
        id: String,
        source: String? = "oneshot",
        lastActive: Date? = nil,
        startedAt: Date? = nil,
        endedAt: Date? = nil,
        archived: Bool = false,
        messageCount: Int? = 1,
        keyProfile: String? = nil
    ) -> HermesSession {
        var s = HermesSession(
            id: id,
            source: source,
            startedAt: startedAt ?? lastActive ?? at(-60),
            lastActive: lastActive ?? at(-60),
            messageCount: messageCount
        )
        s.endedAt = endedAt
        s.archived = archived
        s.keyProfile = keyProfile
        return s
    }

    @Test func unansweredPlainUserPromptIsWorkingUntilRepliedOrTimedOut() {
        let prompt = SessionMessage(
            id: 1,
            role: "user",
            content: .text("Handle notion comment #42"),
            timestamp: at(-30)
        )
        // Bot Chat default (`allowsPlainUserPrompt: false`) does not treat plain user prompts as elsewhere.
        #expect(ElsewhereTurn.of([prompt], now: now) == nil)
        // Detached internal session (`allowsPlainUserPrompt: true`) shows thinking.
        let turn = ElsewhereTurn.of([prompt], now: now, allowsPlainUserPrompt: true)
        #expect(turn == ElsewhereTurn())
        #expect(SessionElsewhereTracker.activityLine(for: turn!) == .thinking)

        // Open tool call shows that tool; tool result without assistant reply falls back to thinking.
        let toolCall = SessionMessage(
            id: 2,
            role: "assistant",
            content: .text(""),
            toolCalls: [ToolCall(id: "c1", name: "terminal", arguments: #"{"command":"ls"}"#)],
            timestamp: at(-20)
        )
        let runningTool = ElsewhereTurn.of([prompt, toolCall], now: now, allowsPlainUserPrompt: true)
        #expect(runningTool == ElsewhereTurn(runningTool: "terminal"))
        if case .tool(let symbol, _, _) = SessionElsewhereTracker.activityLine(for: runningTool!) {
            #expect(symbol == "terminal")
        } else {
            Issue.record("expected tool activity line")
        }

        let toolResult = SessionMessage(
            id: 3,
            role: "tool",
            content: .text("ok"),
            toolCallID: "c1",
            toolName: "terminal",
            timestamp: at(-10)
        )
        let afterTool = ElsewhereTurn.of([prompt, toolCall, toolResult], now: now, allowsPlainUserPrompt: true)
        #expect(afterTool == ElsewhereTurn(runningTool: nil))
        #expect(SessionElsewhereTracker.activityLine(for: afterTool!) == .thinking)

        // Final assistant reply ends Working.
        let reply = SessionMessage(
            id: 4,
            role: "assistant",
            content: .text("Updated Notion comment #42."),
            timestamp: at(-5)
        )
        #expect(ElsewhereTurn.of([prompt, toolCall, toolResult, reply], now: now, allowsPlainUserPrompt: true) == nil)
        #expect(ElsewhereTurn.of([prompt, reply], now: now, allowsPlainUserPrompt: true) == nil)

        // Timeout convergence: unanswered prompt expires after replyToBotStaleAfter (10 min).
        #expect(ElsewhereTurn.of([prompt], now: at(9 * 60), allowsPlainUserPrompt: true) != nil)
        #expect(ElsewhereTurn.of([prompt], now: at(10 * 60), allowsPlainUserPrompt: true) == nil)

        // Mid-turn tool call expires after midTurnStaleAfter (20 min).
        #expect(ElsewhereTurn.of([prompt, toolCall], now: at(19 * 60), allowsPlainUserPrompt: true) != nil)
        #expect(ElsewhereTurn.of([prompt, toolCall], now: at(20 * 60), allowsPlainUserPrompt: true) == nil)
    }

    @Test func settledAtSuppressesSameLastRowAndResumesOnNewRow() {
        let prompt = SessionMessage(id: 10, role: "user", content: .text("Run hook"), timestamp: at(-30))
        #expect(ElsewhereTurn.of([prompt], now: now, settledAt: 10, allowsPlainUserPrompt: true) == nil)
        #expect(ElsewhereTurn.of([prompt], now: now, settledAt: 9, allowsPlainUserPrompt: true) == ElsewhereTurn())

        // A new row stored after settledAt makes it show Working again.
        let step = SessionMessage(
            id: 11,
            role: "assistant",
            content: .text(""),
            toolCalls: [ToolCall(id: "c1", name: "web_search", arguments: "{}")],
            timestamp: at(-10)
        )
        #expect(ElsewhereTurn.of([prompt, step], now: now, settledAt: 10, allowsPlainUserPrompt: true) == ElsewhereTurn(runningTool: "web_search"))

        // Failed turn notice on a user row never reads as working.
        let failed = SessionMessage(id: 12, role: "user", content: .text("Stopped"), timestamp: at(-5), displayKind: "failed_turn")
        #expect(ElsewhereTurn.of([failed], now: now, allowsPlainUserPrompt: true) == nil)
    }

    @Test func candidateFilteringCoversInternalSourcesWindowAndCap() {
        let rows = [
            session(id: "s-oneshot", source: "oneshot", lastActive: at(-10)),
            session(id: "s-cron", source: "CRON ", lastActive: at(-20)),
            session(id: "s-tool", source: "tool", lastActive: at(-30)),
            session(id: "s-kanban", source: "kanban", lastActive: at(-40)),
            // Interactive sources excluded
            session(id: "s-api", source: "api_server", lastActive: at(-5)),
            session(id: "s-cli", source: "cli", lastActive: at(-5)),
            session(id: "s-tg", source: "telegram", lastActive: at(-5)),
            session(id: "s-nil", source: nil, lastActive: at(-5)),
            // Archived excluded
            session(id: "s-arch", source: "oneshot", lastActive: at(-5), archived: true),
            // Already ended excluded
            session(id: "s-ended", source: "oneshot", lastActive: at(-15), endedAt: at(-15)),
            // Ended earlier but moved again later: eligible
            session(id: "s-reopened", source: "oneshot", lastActive: at(-50), endedAt: at(-120)),
            // Stale (> 20 min) excluded
            session(id: "s-old", source: "oneshot", lastActive: at(-21 * 60)),
        ]
        let picked = SessionElsewhereTracker.candidates(from: rows, now: now)
        #expect(picked.map(\.id) == ["s-oneshot", "s-cron", "s-tool", "s-kanban", "s-reopened"])

        // Cap enforces newest-first maxCandidates bound.
        let burst = (0..<20).map { i in
            session(id: "burst-\(i)", source: "oneshot", lastActive: at(-Double(i * 10)))
        }
        let capped = SessionElsewhereTracker.candidates(from: burst, now: now)
        #expect(capped.count == SessionElsewhereTracker.maxCandidates)
        #expect(capped.first?.id == "burst-0")
        #expect(capped.last?.id == "burst-11")
    }

    @Test func tipDedupActiveRecheckFailureFallbackAndLocalExpiry() {
        var tracker = SessionElsewhereTracker()
        let s = session(id: "os-1", source: "oneshot", lastActive: at(-30), messageCount: 1, keyProfile: "work")
        let key = s.stableID
        let prompt = SessionMessage(id: 1, role: "user", content: .text("Sync comment"), timestamp: at(-30))
        let reply = SessionMessage(id: 2, role: "assistant", content: .text("Synced."), timestamp: at(-10))

        // First sight needs a read.
        #expect(tracker.needsRead(for: s))

        // Unanswered prompt -> active Working.
        let added = tracker.recordRead(for: s, messages: [prompt], sentAt: at(-1), now: now)
        #expect(added)
        #expect(tracker.resolvedLines(now: now)[key]?.line == .thinking)
        // Still working -> re-reads on next poll even if session list tip hasn't changed yet.
        #expect(tracker.needsRead(for: s))
        // Covered by active_list or attached local working -> skipped.
        #expect(!tracker.needsRead(for: s, coveredKeys: [key]))

        // Failure falls back out of Working and clears tip so the next poll retries.
        let fellBack = tracker.recordFailure(for: key)
        #expect(fellBack)
        #expect(tracker.resolvedLines(now: now)[key] == nil)
        #expect(tracker.needsRead(for: s))

        // Re-detect Working, then reply arrives -> exits Working and caches tip.
        let reAdded = tracker.recordRead(for: s, messages: [prompt], sentAt: at(-1), now: now)
        #expect(reAdded)
        let cleared = tracker.recordRead(for: s, messages: [prompt, reply], sentAt: now, now: now)
        #expect(cleared)
        #expect(tracker.resolvedLines(now: now)[key] == nil)
        // Unchanged idle tip -> zero repeat reads.
        #expect(!tracker.needsRead(for: s))

        // Tip changes (new messageCount or lastActive) -> reads again.
        let moved = session(id: "os-1", source: "oneshot", lastActive: at(5), messageCount: 3, keyProfile: "work")
        #expect(tracker.needsRead(for: moved))

        // Local expiration converges out of Working without needing another network read.
        let freshPrompt = SessionMessage(id: 3, role: "user", content: .text("Another hook"), timestamp: at(5))
        let addedAgain = tracker.recordRead(for: moved, messages: [prompt, reply, freshPrompt], sentAt: at(6), now: at(6))
        #expect(addedAgain)
        #expect(tracker.resolvedLines(now: at(6))[key]?.line == .thinking)
        #expect(tracker.resolvedLines(now: at(6 + 10 * 60))[key] == nil)
        let pruned = tracker.prune(keeping: [moved], now: at(6 + 10 * 60))
        #expect(pruned)
        #expect(!tracker.hasActive)
    }

    @Test func mergesWithAttachedStateUsingActiveSessionsRosterPrecedence() {
        var tracker = SessionElsewhereTracker()
        let s = session(id: "os-2", source: "oneshot", lastActive: at(-20), messageCount: 1)
        let prompt = SessionMessage(id: 1, role: "user", content: .text("Build report"), timestamp: at(-20))
        tracker.recordRead(for: s, messages: [prompt], sentAt: at(-5), now: now)
        let resolved = tracker.resolvedLines(now: now)[s.stableID]!

        // Unattached session uses elsewhere line directly.
        #expect(ActiveSessionsRoster.mergeLine(remote: resolved.line, remoteSentAt: resolved.sentAt, attached: nil) == .thinking)

        // Attached session with active local line prefers local detail.
        let localTool = ActivityLine.tool(symbol: "terminal", title: "Running make", progress: nil)
        let attachedWorking = ActiveSessionsRoster.AttachedState(line: localTool, isSubscribed: true)
        #expect(ActiveSessionsRoster.mergeLine(remote: resolved.line, remoteSentAt: resolved.sentAt, attached: attachedWorking) == localTool)

        // Attached session that finished a turn locally after the elsewhere read suppresses stale elsewhere.
        let attachedFinished = ActiveSessionsRoster.AttachedState(line: nil, isSubscribed: true, lastTurnEndedAt: at(-2))
        #expect(ActiveSessionsRoster.mergeLine(remote: resolved.line, remoteSentAt: resolved.sentAt, attached: attachedFinished) == nil)
    }
}
