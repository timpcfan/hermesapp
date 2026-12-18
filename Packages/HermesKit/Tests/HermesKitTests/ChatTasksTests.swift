import Foundation
import Testing
@testable import HermesKit

@Suite("Chat tasks")
struct ChatTasksTests {
    private let now = Date(timeIntervalSince1970: 1000)

    private func event(_ id: String, team: String = "a", status: String = "running", parent: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["subagent_id": .string(id), "delegation_id": .string(team),
                                           "goal": .string("Check"), "status": .string(status)]
        if let parent { fields["parent_id"] = .string(parent) }
        return .object(fields)
    }

    @Test func nestedAndReplayedMembersUseTheirOwnerAndActualIDs() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.start", payload: event("lead"))
        let nested = event("child", team: "other", parent: "lead")
        tracker.apply(type: "subagent.start", payload: nested)
        tracker.apply(type: "subagent.start", payload: nested)
        tracker.apply(type: "subagent.spawn_requested", payload: event("queued"))
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        let process = BackgroundProcess(id: "child")
        activity.updateProcesses([process, process, BackgroundProcess(id: "other")])
        #expect(activity.runningHelpers == 2)
        #expect(activity.runningProcesses == 2)
        #expect(activity.waiting == 1)
        #expect(activity.helpers.map(\.id) == [.helper(team: "a", id: "lead"), .helper(team: "a", id: "child"), .helper(team: "a", id: "queued")])
        #expect(activity.processes.map(\.id) == [.process("child"), .process("other")])
        #expect(ChatTaskActivity().isEmpty)
    }

    @Test func waitingAloneKeepsTheListReachable() {
        var tracker = HelperTracker()
        tracker.delegationReturned(callID: "call", result: .string(#"{"delegation_id":"d","subagent_ids":["real"],"goals":["Check"],"count":6}"#), sessionID: "rt")
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        #expect(!activity.isEmpty && activity.waiting == 1 && activity.runningHelpers == 0)
        #expect(activity.nextExpiry == nil)
    }

    @Test func staggeredSuccessExpiresIndependentlyWhileOthersRun() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.complete", payload: event("h", status: "completed"))
        tracker.apply(type: "subagent.start", payload: event("live"))
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker, now: now)
        activity.updateProcesses([BackgroundProcess(id: "p")], now: now)
        activity.updateProcesses([BackgroundProcess(id: "p", state: .finished)], now: now + 2)
        activity.updateHelpers(from: tracker, to: tracker, now: now + 3)
        #expect(activity.nextExpiry == now + 4)
        activity.expire(at: now + 4)
        #expect(activity.helpers.count == 1 && activity.runningHelpers == 1)
        #expect(activity.nextExpiry == now + 6)
        activity.expire(at: now + 6)
        #expect(activity.processes.isEmpty && activity.nextExpiry == nil)
        activity.updateHelpers(from: tracker, to: tracker, now: now + 7)
        #expect(activity.nextExpiry == nil)
    }

    @Test func unseenEndAndPastLogsDoNotShowSuccess() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.start", payload: event("h"))
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        activity.updateProcesses([BackgroundProcess(id: "p")])
        activity.expire(at: now + 300)
        #expect(activity.runningHelpers == 1 && activity.runningProcesses == 1)
        let old = tracker
        tracker.settleAllLive()
        activity.updateHelpers(from: old, to: tracker)
        activity.updateProcesses([BackgroundProcess(id: "p", state: .ended), BackgroundProcess(id: "old", state: .finished)])
        #expect(activity.isEmpty)
    }

    @Test func clearHelperAlertPreservesWaitingAndRunningMembers() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.complete", payload: event("h", status: "timeout"))
        tracker.apply(type: "subagent.start", payload: event("live"))
        tracker.apply(type: "subagent.spawn_requested", payload: event("queued"))
        var activity = ChatTaskActivity()
        var processes = ProcessTracker()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        #expect(activity.failures == 1)
        activity.clearFailures([.helper(team: "a", id: "h")], tracker: &processes)
        activity.updateHelpers(from: tracker, to: tracker)
        #expect(activity.failures == 0 && activity.runningHelpers == 1 && activity.waiting == 1)
    }

    @Test func failuresWaitForTheirOwnDetailAndDoNotReplaceRunningCounts() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.complete", payload: event("h", status: "timeout"))
        tracker.apply(type: "subagent.start", payload: event("live"))
        var activity = ChatTaskActivity()
        var failed = BackgroundProcess(id: "bad", state: .failed)
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        activity.updateProcesses([failed, BackgroundProcess(id: "running")])
        activity.expire(at: now + 1000)
        #expect(activity.failures == 2 && activity.runningProcesses == 1 && activity.runningHelpers == 1)
        activity.viewedHelper("h", in: "other")
        #expect(activity.failures == 2)
        activity.viewedHelper("h", in: "a")
        activity.updateHelpers(from: tracker, to: tracker)
        #expect(activity.failures == 1)
        failed.seenFailure = true
        activity.updateProcesses([failed])
        #expect(activity.failures == 0 && activity.processes.isEmpty)
    }

    private var stored: AssistantTurn {
        let tool = ToolActivity(id: "s1", callID: "call", name: "delegate_task",
                                result: #"{"delegation_id":"d","goals":["Check","Check"],"count":2}"#, status: .succeeded)
        let process = ToolActivity(id: "s2", name: "terminal", result: #"{"session_id":"proc_1"}"#, status: .succeeded)
        return AssistantTurn(id: "stored", steps: [.tool(tool), .tool(tool), .tool(process)], answer: "Ready")
    }

    @Test func workTitlesAreBoundToTheirOwnDelegationsAndIgnoreProgress() {
        let empty = HelperHeadlines()
        #expect(empty.headline(for: stored)?.count == 2)
        var tracker = HelperTracker()
        tracker.delegationStarted(callID: "call")
        tracker.apply(type: "subagent.start", payload: event("h", team: "d"))
        let titles = HelperHeadlines(teams: tracker.orderedTeams)
        #expect(titles.headline(for: stored)?.isWorking == true)
        #expect(titles.headline(for: AssistantTurn(id: "another")) == nil)
        tracker.apply(type: "subagent.tool", payload: event("h", team: "d"))
        #expect(titles == HelperHeadlines(teams: tracker.orderedTeams))
    }

    @Test func archiveIsSessionScopedAndDoesNotAnnounceFinishedWork() {
        func entry(_ key: String, _ path: String, _ count: Int, _ offset: TimeInterval) -> SpawnTreeEntry {
            SpawnTreeEntry(path: path, sessionID: key, label: "d", startedAt: nil, finishedAt: now + offset, count: count)
        }
        let trees = ChatTaskHistory.index([entry("other", "wrong", 10, 0), entry("chat", "small", 1, 10),
                                           entry("chat", "older", 2, 1), entry("chat", "best", 2, 2)], sessionID: "chat")
        #expect(trees["d"]?.path == "best")
        var tracker = HelperTracker()
        tracker.load(tree: SpawnTree.team(from: .object(["subagents": .array([
            .object(["id": .string("past"), "status": .string("failed")])
        ])]), id: "d", path: "best"))
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        #expect(activity.isEmpty)
        let history = ChatTaskHistory(items: [.assistant(stored)], teams: tracker.orderedTeams, trees: trees, processes: [])
        #expect(history.runs.map(\.id) == ["d"])
        #expect(history.runs.first?.count == 2)
    }

    @Test func historyRetainsOriginalIDsAfterClearAndWhenNoTreeExists() {
        let chat = [TranscriptItem.assistant(stored)]
        let history = ChatTaskHistory(items: chat, teams: [], trees: [:], processes: [BackgroundProcess(id: "proc_2", state: .finished)])
        #expect(history.runs.first?.goals == ["Check", "Check"])
        #expect(history.runs.map(\.id) == ["d"])
        #expect(Set(history.commands.map(\.id)) == ["proc_1", "proc_2"])
        let live = ChatTaskHistory(items: chat, teams: [], trees: [:], processes: [BackgroundProcess(id: "proc_1")])
        #expect(live.commands.isEmpty)
    }

    @Test func dispatchAfterAnEarlyStartKeepsTheLiveMemberAndItsChildren() {
        var tracker = HelperTracker()
        tracker.delegationStarted(callID: "call")
        tracker.apply(type: "subagent.start", payload: event("lead", team: ""))
        tracker.apply(type: "subagent.start", payload: event("nested", team: "child", parent: "lead"))
        tracker.delegationReturned(callID: "call", result: .string(#"{"delegation_id":"real","subagent_ids":["lead","next"],"goals":["Check","Check"]}"#), sessionID: "rt")
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        #expect(tracker.teamOrder == ["real"])
        #expect(tracker.team(containing: "nested")?.id == "real")
        #expect(activity.runningHelpers == 2 && activity.waiting == 1)
        #expect(activity.helpers.first?.id == .helper(team: "real", id: "lead"))
    }

    @Test func noSnapshotCannotSettleLiveOrWaitingMembers() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.start", payload: event("h"))
        tracker.apply(type: "subagent.spawn_requested", payload: event("q"))
        let before = tracker
        tracker.reconcile(list: .null, sessionID: "rt")
        tracker.reconcile(list: .object(["subagents": .null]), sessionID: "rt")
        #expect(tracker == before)
    }

    @Test func loadingAnotherTeamCannotStealAnActiveMember() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.start", payload: event("live"))
        tracker.load(tree: SpawnTree.team(from: .object(["subagents": .array([
            .object(["id": .string("live"), "status": .string("completed")])
        ])]), id: "unrelated", path: "past"))
        #expect(tracker.team(containing: "live")?.id == "a")
        #expect(tracker.helper("live")?.status == .running)
        #expect(tracker.archivedTeamIDs.isEmpty)
    }

    @Test func partialFailuresKeepTheirOriginalNumberAndSeparateTeams() throws {
        let rows = ["first", "second"].map { team in
            JSONValue.object(["delegation_id": .string(team), "task_index": .number(2),
                              "goal": .string("Same task"), "status": .string("timeout")])
        }
        var tracker = HelperTracker()
        tracker.reconcile(list: .object(["subagents": .array([]), "delegations": .array(rows)]), sessionID: "rt")
        var activity = ChatTaskActivity()
        activity.updateHelpers(from: HelperTracker(), to: tracker)
        #expect(activity.failures == 2)
        let team = try #require(tracker.team(id: "first"))
        let helper = try #require(team.topLevel.first)
        #expect(team.number(of: helper) == "3")
        #expect(team.displayCount(for: helper) == nil)
        activity.viewedHelper(helper.id, in: team.id)
        #expect(activity.failures == 1)
        #expect(activity.helpers.first?.id == .helper(team: "second", id: "second-2"))
    }

    @Test func anEmptyArchiveCannotEraseKnownFailures() {
        var tracker = HelperTracker()
        let failure = JSONValue.object(["delegation_id": .string("a"), "task_index": .number(0), "status": .string("timeout")])
        tracker.reconcile(list: .object(["subagents": .array([]), "delegations": .array([failure])]), sessionID: "rt")
        tracker.load(tree: HelperTeam(id: "a"))
        #expect(tracker.team(id: "a")?.failedCount == 1)
        #expect(tracker.team(id: "a")?.isPartial == true)
    }

    @Test func equalNamesRemainDistinctAndAStoppedTaskDoesNotFlash() {
        var activity = ChatTaskActivity()
        activity.updateProcesses([BackgroundProcess(id: "one", command: "make"), BackgroundProcess(id: "two", command: "make")])
        #expect(activity.runningProcesses == 2)
        activity.updateProcesses([BackgroundProcess(id: "one", command: "make", state: .stopped)])
        #expect(activity.isEmpty)
        #expect(activity.nextExpiry == nil)
    }

    @Test func archiveFillsAnUnseenEndWithoutLosingObservedResults() {
        var tracker = HelperTracker()
        tracker.apply(type: "subagent.complete", payload: event("watched", status: "failed"))
        tracker.apply(type: "subagent.start", payload: event("away"))
        #expect(tracker.team(id: "a")?.needsArchive == false)
        tracker.settleAllLive()
        #expect(tracker.team(id: "a")?.needsArchive == true)
        let saved = JSONValue.object(["subagents": .array([
            .object(["id": .string("away"), "status": .string("completed"), "summary": .string("Result")])
        ])])
        tracker.load(tree: SpawnTree.team(from: saved, id: "a", path: "saved"))
        #expect(tracker.helper("watched")?.status == .failed)
        #expect(tracker.helper("away")?.summary == "Result")
        #expect(tracker.team(id: "a")?.needsArchive == false)
        #expect(tracker.archivedTeamIDs == ["a"])
    }
}
