import Foundation
import Testing
@testable import HermesKit

@Suite("Search")
struct SessionSearchTests {
    @Test func onlyCanonicalHitsOpenTheBotChat() {
        let chat = BotSessionRef(id: "root", resolvedID: "tip")
        let first = SessionSearchResult(sessionID: "analysis", profile: "demo")
        let second = SessionSearchResult(sessionID: "article", profile: "demo")
        #expect(!first.matchesBotChat(chat))
        #expect(!second.matchesBotChat(chat))
        #expect(first.session(home: "home").stableID != second.session(home: "home").stableID)
        #expect(!first.matchesBotChat(nil))
        #expect(SessionSearchResult(sessionID: "root").matchesBotChat(chat))
        #expect(SessionSearchResult(sessionID: "tip").matchesBotChat(chat))
        #expect(SessionSearchResult(sessionID: "older", lineageRoot: "root").matchesBotChat(chat))
    }

    @Test func markersBecomeHighlightsAndNeverShow() {
        let runs = SnippetRun.parse("…the socket now >>>reconnect<<<s with backoff when the Mac >>>wakes<<<")
        #expect(runs == [
            SnippetRun(text: "…the socket now ", isMatch: false), SnippetRun(text: "reconnect", isMatch: true),
            SnippetRun(text: "s with backoff when the Mac ", isMatch: false), SnippetRun(text: "wakes", isMatch: true),
        ])
        // Unbalanced or stray markers are dropped, never drawn.
        #expect(SnippetRun.plain("a >>>b c") == "a b c" && SnippetRun.parse("a >>>b c").last?.isMatch == true)
        #expect(SnippetRun.plain("x <<< y >>>z<<< >>>") == "x  y z ")
        #expect(!SnippetRun.plain(">>>>>><<<<<<").contains(">>>") && !SnippetRun.plain("a<<<b").contains("<<<"))
    }

    @Test func resultsReadEveryField() throws {
        let json = JSONValue.parse(#"""
        {"session_id": "s_tip", "lineage_root": "s_root", "title": "Fix the reconnect after sleep", "preview": "Fix the",
         "snippet": "…the socket now >>>reconnect<<<s", "role": "assistant", "source": "api_server", "model": "claude",
         "session_started": 1760531400.5, "last_active": null, "message_count": 12, "archived": false, "profile": "default"}
        """#)
        let result = try #require(json.flatMap(SessionSearchResult.init(json:)))
        #expect(result.sessionID == "s_tip" && result.lineageRoot == "s_root" && result.role == "assistant")
        #expect(result.time(row: nil) == Date(timeIntervalSince1970: 1760531400.5) && result.lastActive == nil)
        #expect(result.matchedWords == ["reconnect"] && !result.isTaskRun)
        let task = try #require(JSONValue.parse(#"{"id": "cron_1", "source": "cron", "snippet": "x"}"#).flatMap(SessionSearchResult.init(json:)))
        #expect(task.isTaskRun && task.sessionID == "cron_1")
    }

    @Test func aResultsTimeIsItsRowsNotHermesActivity() {
        let now = Date(timeIntervalSince1970: 1_760_600_000)
        // Last spoken in yesterday; a heartbeat (or a compaction) 7 minutes ago moved `last_active`.
        let line = LastLine(speaker: .hermes, text: "nvm loads lazily now.", at: now.addingTimeInterval(-86_400))
        let started = now.addingTimeInterval(-90_000)
        let titleHit = SessionSearchResult(sessionID: "s1", title: "zsh startup time", snippet: "zsh startup time",
                                           sessionStarted: started, lastActive: now.addingTimeInterval(-420))
        // A chat the list has: its row's time, so it never reads "7 min".
        let row = RowTime.of(line: line, activity: titleHit.lastActive, created: started)
        #expect(titleHit.time(row: row) == line.at)
        // One the app doesn't list: when it started, never the activity.
        #expect(titleHit.time(row: nil) == started)
        // Sorted by the time they show.
        let older = SessionSearchResult(sessionID: "s2", sessionStarted: now.addingTimeInterval(-3 * 86_400),
                                        lastActive: now.addingTimeInterval(-60))
        let fresh = SessionSearchResult(sessionID: "s3", sessionStarted: now.addingTimeInterval(-3600), lastActive: nil)
        let times = ["s1": titleHit.time(row: row), "s2": older.time(row: nil), "s3": fresh.time(row: nil)]
        #expect(RowTime.ordered([older, titleHit, fresh], pinned: { _ in false }) { times[$0.sessionID] ?? nil }
            .map(\.sessionID) == ["s3", "s1", "s2"])
    }

    @Test func offlineMatchesTitlesOnly() {
        var a = HermesSession(id: "a")
        a.title = "Fix the reconnect after sleep"
        var b = HermesSession(id: "b")
        b.title = "Release notes draft"
        b.preview = "reconnect" // previews aren't searched when there's a title
        let found = SessionSearch.titleMatches("reconn", in: [a, b])
        #expect(found.map(\.id) == ["a"])
        #expect(SessionSearch.titleMatches("release DRAFT", in: [a, b]).map(\.id) == ["b"])
        #expect(SessionSearch.titleMatches("  ", in: [a, b]).isEmpty)
    }

    @Test func toolOutputHitsAreDropped() {
        let said = SessionSearchResult(sessionID: "a", snippet: "刘博", role: "user")
        let reply = SessionSearchResult(sessionID: "b", snippet: "刘博", role: "assistant")
        let tool = SessionSearchResult(sessionID: "c", snippet: "wrote /u/people/刘博.md", role: "tool")
        let title = SessionSearchResult(sessionID: "d", snippet: "刘博") // ID and title hits carry no role
        #expect(SessionSearch.said([said, tool, reply, title]).map(\.sessionID) == ["a", "b", "d"])
        #expect(tool.isToolOutput && !said.isToolOutput && !title.isToolOutput)
    }

    @Test func allAndBotsSearchEveryVisibleBotOnce() {
        func bot(_ name: String, isDefault: Bool) -> BotProfile {
            BotProfile(json: .object(["name": .string(name), "is_default": .bool(isDefault)]))
        }
        let roster = [bot("default", isDefault: true), bot("work", isDefault: false),
                      bot("ops", isDefault: false), bot("work", isDefault: false)]
        let profiles = SessionSearch.botProfiles(in: roster, home: "default")
        #expect(profiles.map(\.name) == ["work", "ops"])
        // The gateway's own profile is home whichever address it serves, default marked or named.
        let homeNamed = [bot("hermes", isDefault: false), bot("default", isDefault: true), bot("research", isDefault: false)]
        #expect(SessionSearch.botProfiles(in: homeNamed, home: "hermes").map(\.name) == ["research"])
        // A home with only its own profile has no Bots filter to offer.
        #expect(SessionSearch.botProfiles(in: [bot("default", isDefault: true)], home: "default").isEmpty)
    }

    private struct SearchFailure: Error, Equatable {
        var message: String
    }

    private actor CallLog {
        private(set) var names: [String] = []
        func record(_ name: String) { names.append(name) }
    }

    private func profile(_ name: String, isDefault: Bool = false) -> BotProfile {
        BotProfile(json: .object(["name": .string(name), "is_default": .bool(isDefault)]))
    }

    @Test func everyBotIsSearchedOnceAndKeepsItsName() async throws {
        let log = CallLog()
        let bots = [profile("work"), profile("ops")]
        let found = try await SessionSearch.searchBots(bots) { name in
            await log.record(name)
            return [SessionSearchResult(sessionID: "s-\(name)", profile: name)]
        }
        let names = await log.names
        #expect(Set(names) == ["work", "ops"] && names.count == 2)
        #expect(Set(found.map(\.bot)) == ["work", "ops"])
        #expect(found.allSatisfy { part in part.results.map(\.profile) == [part.bot] })
        let none = try await SessionSearch.searchBots([]) { _ in [SessionSearchResult(sessionID: "unexpected")] }
        #expect(none.isEmpty)
    }

    @Test func aSearchWhereEveryBotFailsThrowsItsFailure() async {
        let bots = [profile("work"), profile("ops")]
        let thrown = await #expect(throws: SearchFailure.self) {
            _ = try await SessionSearch.searchBots(bots) { _ in throw SearchFailure(message: "offline") }
        }
        #expect(thrown?.message == "offline")
    }

    @Test func aBotThatFailsIsLeftOutWhenAnotherAnswers() async throws {
        let bots = [profile("work"), profile("ops")]
        let found = try await SessionSearch.searchBots(bots) { name in
            if name == "work" { throw SearchFailure(message: "offline") }
            return [SessionSearchResult(sessionID: "s-ops", profile: name)]
        }
        #expect(found.map(\.bot) == ["ops"])
        #expect(found.first?.results.map(\.sessionID) == ["s-ops"])
    }

    @Test func aCancelledBotSearchThrowsCancellation() async {
        await #expect(throws: CancellationError.self) {
            _ = try await SessionSearch.searchBots([profile("work")]) { _ in throw CancellationError() }
        }
    }

    @Test func cancellingAwaitedBotsThrowsCancellationInsteadOfPartialResults() async {
        let started = AsyncStream.makeStream(of: Void.self)
        let continuation = started.continuation
        let task = Task {
            try await SessionSearch.searchBots([profile("work"), profile("ops")]) { _ in
                continuation.yield()
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    // A search that swallows cancellation itself: the helper still has to notice.
                    return []
                }
                return []
            }
        }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private actor StartGate {
        private(set) var started: [String] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var released = false

        func start(_ name: String) async {
            started.append(name)
            guard !released else { return }
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
            }
        }

        func release() {
            released = true
            let waiters = waiting
            waiting = []
            for waiter in waiters { waiter.resume() }
        }
    }

    @Test func allKeepsHomeResultsWhenEveryBotFails() async throws {
        let found = try await SessionSearch.searchAll(
            home: { [SessionSearchResult(sessionID: "s-home", lineageRoot: "s-root")] },
            bots: [profile("work")],
            botSearch: { _ in throw SearchFailure(message: "offline") }
        )
        #expect(found.count == 1)
        #expect(found.first?.bot == nil)
        #expect(found.first?.results.map(\.sessionID) == ["s-home"])
    }

    @Test func allKeepsBotResultsWhenHomeFails() async throws {
        let found = try await SessionSearch.searchAll(
            home: { throw SearchFailure(message: "offline") },
            bots: [profile("work"), profile("ops")],
            botSearch: { name in
                if name == "work" { throw SearchFailure(message: "offline") }
                return [SessionSearchResult(sessionID: "s-\(name)", profile: name)]
            }
        )
        #expect(found.count == 1)
        #expect(found.first?.bot == "ops")
        #expect(found.first?.results.map(\.sessionID) == ["s-ops"])
    }

    @Test func allThrowsOnlyWhenHomeAndEveryBotFail() async {
        let thrown = await #expect(throws: SearchFailure.self) {
            _ = try await SessionSearch.searchAll(
                home: { throw SearchFailure(message: "home offline") },
                bots: [profile("work"), profile("ops")],
                botSearch: { _ in throw SearchFailure(message: "bot offline") }
            )
        }
        #expect(thrown?.message == "home offline" || thrown?.message == "bot offline")
        // With no other Bot, the home failure is All's failure.
        let alone = await #expect(throws: SearchFailure.self) {
            _ = try await SessionSearch.searchAll(
                home: { throw SearchFailure(message: "home offline") },
                bots: [],
                botSearch: { _ in [SessionSearchResult(sessionID: "unexpected")] }
            )
        }
        #expect(alone?.message == "home offline")
    }

    @Test func allSearchesHomeAndEveryBotInParallel() async throws {
        let gate = StartGate()
        let task = Task {
            try await SessionSearch.searchAll(
                home: {
                    await gate.start("home")
                    return [SessionSearchResult(sessionID: "s-home")]
                },
                bots: [profile("work"), profile("ops")],
                botSearch: { name in
                    await gate.start(name)
                    return [SessionSearchResult(sessionID: "s-\(name)", profile: name)]
                }
            )
        }
        // Every source holds until all three have started: a serial search never reaches three.
        var started: [String] = []
        for _ in 0..<100 {
            started = await gate.started
            if started.count == 3 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await gate.release()
        let found = try await task.value
        #expect(Set(started) == ["home", "work", "ops"])
        #expect(found.count == 3)
        #expect(found.compactMap(\.bot).sorted() == ["ops", "work"])
        #expect(found.first { $0.bot == nil }?.results.map(\.sessionID) == ["s-home"])
    }

    @Test func cancellingAllThrowsCancellationInsteadOfPartialResults() async {
        let started = AsyncStream.makeStream(of: Void.self)
        let continuation = started.continuation
        let task = Task {
            try await SessionSearch.searchAll(
                home: {
                    continuation.yield()
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        // A search that swallows cancellation itself: the helper still has to notice.
                        return [SessionSearchResult(sessionID: "s-home")]
                    }
                    return []
                },
                bots: [profile("work")],
                botSearch: { _ in
                    continuation.yield()
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        return [SessionSearchResult(sessionID: "s-work", profile: "work")]
                    }
                    return []
                }
            )
        }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()
        await iterator.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func anAllSearchThatHitsCancellationThrowsIt() async {
        await #expect(throws: CancellationError.self) {
            _ = try await SessionSearch.searchAll(
                home: { throw CancellationError() },
                bots: [profile("work")],
                botSearch: { _ in [SessionSearchResult(sessionID: "unexpected")] }
            )
        }
    }

    @Test func aCancelledSearchThatThrowsAFailureStillThrowsCancellation() async {
        let started = AsyncStream.makeStream(of: Void.self)
        let continuation = started.continuation
        let task = Task {
            try await SessionSearch.searchAll(
                home: {
                    continuation.yield()
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        throw SearchFailure(message: "offline")
                    }
                    return []
                },
                bots: [],
                botSearch: { _ in [] }
            )
        }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func resultsKeepTheirOwnProfileKeys() {
        let home = SessionSearchResult(sessionID: "s_live", lineageRoot: "s_root", profile: "default")
        #expect(home.foreignProfile(home: nil) == nil)
        #expect(home.rowKey(home: nil) == "s_root")
        #expect(home.rowKeys(home: nil) == ["s_root", "s_live"])
        let homeNamed = SessionSearchResult(sessionID: "s2", profile: "hermes")
        #expect(homeNamed.foreignProfile(home: "hermes") == nil)
        #expect(homeNamed.rowKey(home: "hermes") == "s2")

        let foreign = SessionSearchResult(sessionID: "s_live", lineageRoot: "s_root", title: "Billing",
                                          source: "api_server", sessionStarted: Date(timeIntervalSince1970: 100),
                                          archived: true, profile: "work")
        #expect(foreign.foreignProfile(home: "default") == "work")
        #expect(foreign.rowKey(home: "default") == "p:work:s_root")
        #expect(foreign.rowKeys(home: "default") == ["p:work:s_root", "p:work:s_live"])
        // Another profile's chat with the same id is a different row.
        #expect(!foreign.rowKeys(home: "default").contains("s_root"))
        #expect(!foreign.rowKeys(home: "default").contains("s_live"))

        let row = foreign.session(home: "default")
        #expect(row.id == "s_live" && row.lineageRootID == "s_root")
        #expect(row.stableID == "p:work:s_root")
        #expect(row.keyProfile == "work" && row.profile == "work")
        #expect(row.archived && row.title == "Billing" && row.source == "api_server")
        #expect(row.startedAt == Date(timeIntervalSince1970: 100) && row.lastActive == row.startedAt)

        let own = home.session(home: "default")
        #expect(own.stableID == "s_root" && own.keyProfile == nil)
    }

    @Test func foreignResultsMatchOnlyTheirOwnSelection() {
        let foreign = SessionSearchResult(sessionID: "s_live", lineageRoot: "s_root", profile: "work")
        let keys = foreign.rowKeys(home: "default")
        // Opening it selects the profile-tagged key; a home row with the same id never matches.
        #expect(keys.contains(ProfileRowKey.key(profile: "work", lineageID: "s_root")))
        #expect(!keys.contains(ProfileRowKey.key(profile: nil, lineageID: "s_root")))
        let home = SessionSearchResult(sessionID: "s_live", lineageRoot: "s_root", profile: "default")
        #expect(home.rowKeys(home: "default") == ["s_root", "s_live"])
    }

    @Test func aPlainSnippetNeedsTheQueryItWasFoundWith() {
        let plain = SessionSearchResult(sessionID: "s", snippet: "背景：2026-10-26 晚与刘博评审 v0.3")
        // A plain excerpt carries no markers: the palette's typed query is what the landing needs.
        #expect(SearchFocus(result: plain, query: "刘博").words == ["刘博"])
        #expect(SearchFocus(result: plain, query: "").words.isEmpty)
    }

    @Test func aPlainCJKSnippetMarksTheWordsTypedIn() {
        // Hermes' substring route (a one- or two-character word) sends the excerpt without markers.
        let plain = SessionSearchResult(sessionID: "s", snippet: "背景：2026-10-26 晚与刘博（技术负责人，17 级）评审 v0.3，刘博原话是「如果……")
        let runs = plain.runs(for: "刘博")
        #expect(runs.filter(\.isMatch).map(\.text) == ["刘博", "刘博"])
        #expect(runs.map(\.text).joined() == plain.snippet && !plain.snippetIsMarked)
        // Hermes' own marks win when it sent them.
        let marked = SessionSearchResult(sessionID: "s", snippet: "…the socket now >>>reconnect<<<s")
        #expect(marked.snippetIsMarked && marked.runs(for: "刘博").filter(\.isMatch).map(\.text) == ["reconnect"])
        // Nothing of the query in the excerpt: nothing marked, markers never shown.
        #expect(plain.runs(for: "无此词").allSatisfy { !$0.isMatch })
        #expect(SessionSearchResult(sessionID: "s", snippet: "x").runs(for: "").map(\.text) == ["x"])
        // Every typed word is marked once, however often it repeats.
        #expect(plain.runs(for: "\"评审\" v0.3").filter(\.isMatch).map(\.text) == ["评审", "v0.3"])
    }
}

@Suite("Search landing")
struct SearchLandingTests {
    @Test func landsOnTheMessageWithTheSnippet() {
        let result = SessionSearchResult(sessionID: "s", snippet: "…the socket now >>>reconnects<<< with backoff when")
        let focus = SearchFocus(result: result)
        #expect(focus.words == ["reconnects"] && focus.phrase == "socket now reconnects with backoff")
        let items: [TranscriptItem] = [
            .user(UserEntry(id: "u1", text: "Why does it not reconnect?")),
            .assistant(AssistantTurn(id: "t1", answer: "It reconnects too late.")),
            .user(UserEntry(id: "u2", text: "Fix it")),
            .assistant(AssistantTurn(id: "t2", answer: "Fixed. The socket now  reconnects with backoff when the Mac wakes.")),
        ]
        #expect(focus.target(in: items)?.id == "t2")
        // Without the phrase, the first message with every word.
        #expect(SearchFocus(words: ["reconnects"], phrase: "").target(in: items)?.id == "t1")
        #expect(SearchFocus(words: ["porto"], phrase: "").target(in: items) == nil)
    }

    @Test func aSnippetMarkingEveryWordStillGivesAPhrase() {
        let result = SessionSearchResult(sessionID: "s", snippet: ">>>Step<<< >>>38<<<: check the services on >>>node<<< >>>2<<< and fix what's broken.")
        #expect(SearchFocus(result: result).phrase == "Step 38: check")
        let inWord = SessionSearchResult(sessionID: "s", snippet: "…we re>>>connect<<<ed twice")
        #expect(SearchFocus(result: inWord).phrase == "we reconnected twice")
    }

    @Test func aPlainSnippetLandsOnTheWordsTypedIn() {
        // Two-character CJK words come back without markers: the words typed in are the anchor, and
        // no phrase is taken from an excerpt that may be tool output (it would send the app through
        // older pages for nothing).
        let result = SessionSearchResult(sessionID: "s", snippet: "背景：2026-10-26 晚与刘博（技术负责人，17 级）评审 v0.3")
        let focus = SearchFocus(result: result, query: "刘博")
        #expect(focus.words == ["刘博"] && focus.phrase.isEmpty)
        let items: [TranscriptItem] = [
            .user(UserEntry(id: "u1", text: "先跟刘博说一声")),
            .assistant(AssistantTurn(id: "t1", answer: "好的")),
            .user(UserEntry(id: "u2", text: "继续")),
        ]
        #expect(focus.match(in: items)?.id == "u1")
        // A marked snippet keeps its phrase, which tells its message from later ones with the words.
        let marked = SessionSearchResult(sessionID: "s", snippet: "…the socket now >>>reconnect<<<s with backoff")
        #expect(SearchFocus(result: marked, query: "reconn").phrase == "socket now reconnects with backoff")
    }

    @Test func aMatchIsTheResultsMessageNotOneWithItsWords() {
        let focus = SearchFocus(words: ["step", "38", "node", "2"], phrase: "Step 38: check the services on node 2")
        let latest: [TranscriptItem] = [
            .user(UserEntry(id: "u48", text: "Step 48: check the services on node 5 and fix what's broken.")),
            .assistant(AssistantTurn(id: "t48", answer: "Node 5 is healthy again; step 2 of 38 checks passed.")),
        ]
        // The latest rows have every word, but not the result's phrase: load earlier pages first.
        #expect(focus.match(in: latest) == nil)
        #expect(focus.target(in: latest)?.id == "t48")
        let earlier: [TranscriptItem] = [.user(UserEntry(id: "u38", text: "Step 38: check the services on node 2 and fix what's broken."))]
        #expect(focus.match(in: earlier + latest)?.id == "u38")
        // Without a phrase, every word is the match.
        #expect(SearchFocus(words: ["step", "38"], phrase: "").match(in: latest)?.id == "t48")
    }

    @Test func titleMatchesScopesToSelectedProfile() {
        var homeChat = HermesSession(id: "s1", title: "Deploy gateway")
        homeChat.profile = "default"
        var workChat = HermesSession(id: "s2", title: "Deploy billing")
        workChat.profile = "work"
        workChat.keyProfile = "work"
        var untaggedChat = HermesSession(id: "s3", title: "Deploy docs")
        untaggedChat.profile = nil

        let sessions = [homeChat, workChat, untaggedChat]
        let defaultHits = SessionSearch.titleMatches("deploy", in: sessions, profile: "default", home: nil)
        #expect(defaultHits.map(\.id) == ["s1", "s3"])

        let workHits = SessionSearch.titleMatches("deploy", in: sessions, profile: "work", home: nil)
        #expect(workHits.map(\.id) == ["s2"])

        let opsHits = SessionSearch.titleMatches("deploy", in: sessions, profile: "ops", home: nil)
        #expect(opsHits.isEmpty)
    }

    @Test func titleMatchesScopesAcrossAllAndBots() {
        var homeChat = HermesSession(id: "s1", title: "Deploy gateway")
        homeChat.profile = "hermes"
        var workChat = HermesSession(id: "s2", title: "Deploy billing")
        workChat.profile = "work"
        workChat.keyProfile = "work"
        var opsChat = HermesSession(id: "s3", title: "Deploy monitoring")
        opsChat.profile = "ops"
        opsChat.keyProfile = "ops"
        let untaggedChat = HermesSession(id: "s4", title: "Deploy notes")

        let sessions = [homeChat, workChat, opsChat, untaggedChat]
        // All matches the gateway's own profile (named or untagged) and every Bot.
        let all = SessionSearch.titleMatches("deploy", in: sessions, profiles: ["hermes", "work", "ops"], home: "hermes")
        #expect(all.map(\.id) == ["s1", "s2", "s3", "s4"])
        // Bots matches only the Bots' profiles.
        let bots = SessionSearch.titleMatches("deploy", in: sessions, profiles: ["work", "ops"], home: "hermes")
        #expect(bots.map(\.id) == ["s2", "s3"])
        let homeOnly = SessionSearch.titleMatches("deploy", in: sessions, profiles: ["hermes"], home: "hermes")
        #expect(homeOnly.map(\.id) == ["s1", "s4"])
        #expect(SessionSearch.titleMatches("deploy", in: sessions, profiles: [], home: "hermes").isEmpty)
    }
}
