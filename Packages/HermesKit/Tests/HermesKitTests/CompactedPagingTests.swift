import Foundation
import Testing
@testable import HermesKit

/// A chat as Hermes stores and pages it with `include_compacted=true`. A compaction writes the
/// messages it keeps again, under new ids, and each message shows once, under its newest id, in
/// the place of its first one (`_dedupe_display_generations`): ids don't ascend. A row's text is
/// its message's first id, so a transcript's texts say which messages it shows, and in what order.
/// Its time is the message's own, which every copy keeps.
private struct CompactedChat {
    /// Every message shown, oldest first: its first id, and the id it has now.
    private(set) var shown: [(first: Int, id: Int)] = []
    /// The messages the model still reads, by first id.
    private var active: [Int] = []
    private var newest = 0

    init(rows: Int) { add(rows) }

    var texts: [String] { shown.map { "\($0.first)" } }
    var ids: [Int] { shown.map(\.id) }

    mutating func add(_ count: Int) {
        for _ in 0..<count {
            newest += 1
            shown.append((newest, newest))
            active.append(newest)
        }
    }

    /// Keeps the first 3 messages and the last 20, with the summary stored between them.
    mutating func compact() {
        let head = active.prefix(3), tail = active.suffix(20)
        func store(_ first: Int) {
            newest += 1
            shown[shown.firstIndex { $0.first == first }!].id = newest
        }
        head.forEach(store)
        newest += 1
        let summary = newest
        shown.append((summary, summary))
        tail.forEach(store)
        active = head + [summary] + tail
    }

    /// `order=latest`: counted back from the newest row, given oldest first.
    func page(_ limit: Int, offset: Int = 0) -> SessionTranscript {
        let rows = shown.dropLast(offset).suffix(limit)
        return SessionTranscript(
            sessionID: "s",
            messages: rows.map {
                SessionMessage(
                    id: $0.id, role: "user", content: .text("\($0.first)"),
                    timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double($0.first))
                )
            },
            hasEarlier: rows.count >= limit
        )
    }
}

/// The rows a chat on screen holds, brought up to date as `ConversationModel` does it.
private struct HeldRows {
    var rows: [SessionMessage] = []
    var hasEarlier = false

    var texts: [String] { rows.map(\.content.text) }
    var ids: [Int] { rows.compactMap(\.id) }

    /// Opening the chat: the first page.
    mutating func open(_ chat: CompactedChat) {
        take(chat.page(SessionTranscript.firstPage))
    }

    /// The short page, followed by bigger ones until it reaches the rows held (`fetchLatest`).
    mutating func catchUp(_ chat: CompactedChat) async {
        let held = rows
        guard let page = await SessionTranscript.catchUp(
            holding: { held },
            fetch: { limit, offset in chat.page(limit, offset: offset) }
        ) else { return }
        take(page)
    }

    /// Scrolling up (`loadEarlier`).
    mutating func loadEarlier(_ chat: CompactedChat, limit: Int = 200) async {
        let page = await SessionTranscript.above(rows) { chat.page(limit, offset: $0) }
        guard page.status == .loaded else { return }
        rows = page.prepending(before: rows)
        hasEarlier = page.hasEarlier
    }

    private mutating func take(_ page: SessionTranscript) {
        let merged = page.caughtUp(with: rows, hasEarlier: hasEarlier)
        rows = merged.messages
        hasEarlier = merged.hasEarlier
    }
}

@Suite("Paging a compacted chat")
struct CompactedPagingTests {
    /// The order Hermes 1.0.3 gives a 120-row chat after a compaction, which the rest relies on.
    @Test func idsDoNotAscendAfterACompaction() {
        var chat = CompactedChat(rows: 120)
        chat.compact()
        chat.add(1)
        #expect(chat.ids == [121, 122, 123] + Array(4...100) + Array(125...144) + [124, 145])
    }

    /// Every reply after a compaction is caught up with 24 rows. The page starts in the rows before
    /// the kept ones, then in the kept ones, at the summary, and after it.
    @Test(arguments: [120, 240])
    func catchUpsKeepEveryMessageOnce(count: Int) async {
        var chat = CompactedChat(rows: count)
        var held = HeldRows()
        held.open(chat)
        await held.loadEarlier(chat)
        chat.compact()
        for step in 1...30 {
            chat.add(2)
            await held.catchUp(chat)
            #expect(held.texts == chat.texts, "catch-up \(step)")
            #expect(Set(held.ids).count == held.ids.count, "catch-up \(step)")
        }
        #expect(!held.hasEarlier)
    }

    /// The rows as they come, id by id: the summary once, and the kept messages after row 100.
    @Test func aPageThatStartsAtTheSummaryKeepsTheRowsAboveIt() {
        func rows(_ ids: [Int]) -> [SessionMessage] {
            ids.map { SessionMessage(id: $0, role: "user", content: .text("\($0)")) }
        }
        let held = rows([99, 100] + Array(125...144) + [124, 145])
        let atTheSummary = SessionTranscript(sessionID: "s", messages: rows([124] + Array(145...167)), hasEarlier: true)
        #expect(atTheSummary.appending(toEarlier: held).compactMap(\.id) == [99, 100] + Array(125...144) + [124] + Array(145...167))
        let inTheKeptRows = SessionTranscript(sessionID: "s", messages: rows(Array(125...144) + [124] + Array(145...147)), hasEarlier: true)
        #expect(inTheKeptRows.appending(toEarlier: held).compactMap(\.id) == [99, 100] + Array(125...144) + [124] + Array(145...147))
    }

    /// The rows held have the kept messages' old ids, and more arrived than a short page holds: the
    /// page starts in kept messages whose new ids the held rows don't have.
    @Test(arguments: [4, 12, 22, 23, 24, 60, 300])
    func aLateCatchUpReachesBackPastTheKeptMessages(arrived: Int) async {
        var chat = CompactedChat(rows: 400)
        var held = HeldRows()
        held.open(chat)
        let before = held.texts
        chat.compact()
        chat.add(arrived)
        await held.catchUp(chat)
        // Everything from some row on, without a gap, and no less than was held.
        #expect(held.texts == chat.texts.suffix(held.rows.count))
        #expect(Set(before).isSubset(of: held.texts))
        #expect(held.hasEarlier)
    }

    /// The first messages get new ids too, higher than the rows after them.
    @Test func aShortChatKeepsItsFirstMessages() async {
        var chat = CompactedChat(rows: 40)
        chat.compact()
        var held = HeldRows()
        held.open(chat)
        #expect(held.ids == [41, 42, 43] + Array(4...20) + Array(45...64) + [44])
        chat.add(1)
        await held.catchUp(chat)
        #expect(held.ids == [41, 42, 43] + Array(4...20) + Array(45...64) + [44, 65])
        #expect(!held.hasEarlier)
    }

    /// Scrolled to the start, compacted (Compact Chat catches up like a reply does), and all of it
    /// once more.
    @Test func aSecondCompactionKeepsTheStartOfTheChat() async {
        var chat = CompactedChat(rows: 200)
        var held = HeldRows()
        held.open(chat)
        #expect(held.hasEarlier)
        await held.loadEarlier(chat)
        #expect(!held.hasEarlier)
        for _ in 1...2 {
            chat.compact()
            await held.catchUp(chat)
            #expect(held.texts == chat.texts)
            #expect(!held.hasEarlier)
            chat.add(6)
            await held.catchUp(chat)
            #expect(held.texts == chat.texts)
            #expect(!held.hasEarlier)
        }
    }

    /// Not scrolled to the start: the chat still offers what's above, and gets all of it.
    @Test func twoCompactionsLeaveEarlierMessagesToLoad() async {
        var chat = CompactedChat(rows: 400)
        var held = HeldRows()
        held.open(chat)
        for _ in 1...2 {
            chat.compact()
            await held.catchUp(chat)
            #expect(held.hasEarlier)
            chat.add(6)
            await held.catchUp(chat)
            #expect(held.hasEarlier)
        }
        while held.hasEarlier { await held.loadEarlier(chat) }
        #expect(held.texts == chat.texts)
    }

    /// Scrolling up in a chat opened after a compaction: the rows held start in the rows before the
    /// kept ones, in the kept ones, at the summary or after it, and rows can arrive meanwhile.
    @Test(arguments: [100, 129, 130, 140, 149, 150, 160], [0, 5])
    func earlierPagesMeetACompactedChat(sinceCompaction: Int, meanwhile: Int) async {
        var chat = CompactedChat(rows: 240)
        chat.compact()
        chat.add(sinceCompaction)
        var held = HeldRows()
        held.open(chat)
        let shown = chat.texts
        chat.add(meanwhile)
        while held.hasEarlier { await held.loadEarlier(chat, limit: 40) }
        #expect(held.texts == shown)
    }

    /// Compact Chat in a chat too long for one page, scrolled to its start: the first messages stay.
    @Test func compactChatKeepsWhatWasScrolledTo() async {
        var chat = CompactedChat(rows: 700)
        var held = HeldRows()
        held.open(chat)
        while held.hasEarlier { await held.loadEarlier(chat) }
        chat.compact()
        await held.catchUp(chat)
        #expect(held.texts == chat.texts)
        #expect(!held.hasEarlier)
    }

    /// More rows arrived unseen than an earlier page holds (a long turn on another device): that
    /// page is below the first row held, and goes nowhere. The ones further back go above it.
    @Test(arguments: [199, 200, 201, 300, 650], [false, true])
    func earlierPagesGoAboveTheRowsHeldHoweverManyArrived(arrived: Int, compacted: Bool) async {
        var chat = CompactedChat(rows: 400)
        var held = HeldRows()
        held.open(chat)
        if compacted { chat.compact() }
        chat.add(arrived)
        while held.hasEarlier {
            let before = held.rows.count
            await held.loadEarlier(chat)
            #expect(held.texts == (401 - held.rows.count...400).map { "\($0)" })
            guard held.rows.count > before else { break }
        }
        #expect(held.rows.count == 400)
        await held.catchUp(chat)
        #expect(held.texts == chat.texts)
        #expect(!held.hasEarlier)
    }

    /// The same with the whole chat held, offering more only because its rows filled the page.
    @Test(arguments: [201, 300], [false, true])
    func aWholeChatHeldKeepsItsStart(arrived: Int, compacted: Bool) async {
        var chat = CompactedChat(rows: 150)
        var held = HeldRows()
        held.open(chat)
        #expect(held.hasEarlier)
        if compacted { chat.compact() }
        chat.add(arrived)
        await held.loadEarlier(chat)
        #expect(held.texts == (1...150).map { "\($0)" })
        #expect(!held.hasEarlier)
        await held.catchUp(chat)
        #expect(held.texts == chat.texts)
    }

    /// The first messages have new ids after a compaction. Rows held that start at one of them,
    /// under its old id, don't get it again from the page above.
    @Test(arguments: [150, 151, 152, 153, 154], [false, true])
    func theFirstMessagesDoNotRepeat(count: Int, caughtUpFirst: Bool) async {
        var chat = CompactedChat(rows: count)
        var held = HeldRows()
        held.open(chat)
        chat.compact()
        if caughtUpFirst { await held.catchUp(chat) }
        chat.add(2)
        while held.hasEarlier { await held.loadEarlier(chat) }
        await held.catchUp(chat)
        #expect(held.texts == chat.texts)
        #expect(!held.hasEarlier)
    }

    /// The first row held is no longer in the chat, or a server keeps returning the same full
    /// page: neither puts rows in a wrong place, and neither falsely marks the start of history.
    @Test func aRowThatIsGoneOrRepeatedFullPageNeverFalselyMarksStart() async {
        let gone = SessionMessage(id: 0, role: "user", content: .text("gone"))
        let chat = CompactedChat(rows: 500)
        let held = [gone] + chat.page(10).messages.dropFirst()
        var asked: [Int] = []
        let page = await SessionTranscript.above(held) { offset in
            asked.append(offset)
            return chat.page(200, offset: offset - 5)
        }
        #expect(page.messages.isEmpty)
        #expect(page.status == .anchorMissing)
        #expect(page.hasEarlier)
        #expect(asked == [10, 210, 410])

        var rounds = 0
        let stuck = await SessionTranscript.above(held) { _ in
            rounds += 1
            return chat.page(200)
        }
        #expect(stuck.messages.isEmpty)
        #expect(stuck.status == .incomplete)
        #expect(stuck.hasEarlier)
        #expect(rounds == 2)
    }

    /// What makes two rows the same message, as Hermes tells it.
    @Test func aCopyIsToldByTheMessage() {
        let time = Date(timeIntervalSince1970: 1_790_000_000.123456)
        func row(_ id: Int?, _ text: String = "ok", role: String = "user", at time: Date?, calls: [ToolCall] = [], result: String? = nil) -> SessionMessage {
            SessionMessage(id: id, role: role, content: .text(text), toolCalls: calls, toolCallID: result, timestamp: time)
        }
        let first = row(1, at: time)
        #expect(first.isSameMessage(as: row(9, at: time)))
        #expect(first.isSameMessage(as: row(1, "changed", at: nil)))
        #expect(!first.isSameMessage(as: row(9, at: time.addingTimeInterval(1))))
        #expect(!first.isSameMessage(as: row(9, "no", at: time)))
        #expect(!first.isSameMessage(as: row(9, role: "assistant", at: time)))
        #expect(!row(1, at: nil).isSameMessage(as: row(9, at: nil)))
        #expect(!row(nil, at: nil).isSameMessage(as: row(nil, at: nil)))
        #expect(!row(1, role: "tool", at: time, result: "a").isSameMessage(as: row(9, role: "tool", at: time, result: "b")))

        // Hermes shortens an old step's arguments, never its calls' ids.
        let step = row(2, role: "assistant", at: time, calls: [ToolCall(id: "a", name: "read", arguments: "{\"path\": \"long\"}")])
        #expect(step.isSameMessage(as: row(9, "", role: "assistant", at: time, calls: [ToolCall(id: "a", name: "read", arguments: "{}")])))
        #expect(!step.isSameMessage(as: row(9, role: "assistant", at: time, calls: [ToolCall(id: "b", name: "read", arguments: "{}")])))
    }

    /// A chat kept on the device finds its messages again: the time survives the file exactly.
    @Test func aKeptCopyIsStillTheSameMessage() throws {
        let sent = try JSONDecoder().decode(SessionMessage.self, from: Data(#"{"id": 7, "role": "user", "content": "hi", "timestamp": 1790000000.1234567}"#.utf8))
        var kept = try JSONDecoder().decode(SessionMessage.self, from: JSONEncoder().encode(sent))
        kept.id = 3
        #expect(kept.isSameMessage(as: sent))
    }

    /// A page that reaches further back than the rows held replaces them, with its own word on
    /// whether more is above it.
    @Test func aPageLongerThanTheRowsHeldReplacesThem() {
        var chat = CompactedChat(rows: 300)
        let held = Array(chat.page(10).messages)
        chat.add(2)
        let page = chat.page(SessionTranscript.catchUpPage)
        #expect(page.reaches(held))
        let merged = page.caughtUp(with: held, hasEarlier: false)
        #expect(merged.messages == page.messages)
        #expect(merged.hasEarlier)
    }

    /// Right after a compaction the last row is the summary, whose id is lower than the kept rows'.
    /// What a turn stores is told from the highest id, or the kept rows pass for the turn.
    @Test func theNewestIDIsTheHighest() {
        func row(_ id: Int, _ role: String) -> SessionMessage {
            SessionMessage(id: id, role: role, content: .text("\(id)"))
        }
        let rows = [row(100, "assistant")] + (125...144).map { row($0, $0.isMultiple(of: 2) ? "assistant" : "user") } + [row(124, "user")]
        #expect(SessionTranscript.newestID(rows) == 144)
        #expect(SessionTranscript.newestID([]) == nil)
        #expect(!TranscriptBuilder.holdsTurn(rows, after: SessionTranscript.newestID(rows)))

        let sent = rows + [row(145, "user")]
        #expect(TranscriptBuilder.newestBeforeTurn(sent, ask: "145", sentAt: nil) == 144)
        #expect(TranscriptBuilder.newestBeforeTurn(sent, ask: nil, sentAt: nil) == 144)
        #expect(TranscriptBuilder.newestBeforeTurn(rows, ask: "not stored yet", sentAt: nil) == 144)
    }

    /// Pilot history recovery: staleness checks respect post-compaction display order and highest
    /// id, so a stale page ending before the summary (even with a higher id than the summary) is
    /// dropped, while a fresh compaction or post-compaction reply still lands.
    @Test func stalePageDetectionRespectsCompactedNonMonotonicIDs() {
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        func row(_ id: Int, _ text: String, at offset: TimeInterval, role: String = "user") -> SessionMessage {
            SessionMessage(id: id, role: role, content: .text(text), timestamp: base.addingTimeInterval(offset))
        }
        let preCompaction = [row(119, "119", at: 119), row(120, "120", at: 120)]
        let compacted = [
            row(121, "1", at: 1),
            row(100, "100", at: 100),
            row(143, "119", at: 119),
            row(144, "120", at: 120),
            row(124, "CONTEXT COMPACTION", at: 124),
        ]
        let afterReply = compacted + [row(145, "145", at: 145), row(146, "reply", at: 146, role: "assistant")]

        // Stale page ending at kept row 144 (before summary 124) is behind even though 144 > 124.
        let missingSummary = SessionTranscript(sessionID: "s", messages: Array(compacted.dropLast()), hasEarlier: true)
        #expect(missingSummary.isStale(rowsChangedSinceFetch: true, held: compacted, heldSessionID: "s"))

        // Pre-compaction page ending at old id 120 is behind compacted rows (matched by content/time and id).
        let stalePre = SessionTranscript(sessionID: "s", messages: preCompaction, hasEarlier: true)
        #expect(stalePre.isStale(rowsChangedSinceFetch: true, held: compacted, heldSessionID: "s"))

        // Fresh post-compaction page landing over pre-compaction rows is not stale.
        let freshCompacted = SessionTranscript(sessionID: "s", messages: compacted, hasEarlier: true)
        #expect(!freshCompacted.isStale(rowsChangedSinceFetch: true, held: preCompaction, heldSessionID: "s"))

        // Fresh post-compaction reply is not stale; stale compaction page against reply is stale.
        let freshReply = SessionTranscript(sessionID: "s", messages: afterReply, hasEarlier: true)
        #expect(!freshReply.isStale(rowsChangedSinceFetch: true, held: compacted, heldSessionID: "s"))
        #expect(freshCompacted.isStale(rowsChangedSinceFetch: true, held: afterReply, heldSessionID: "s"))

        // Re-IDed same last row is not behind.
        let reIDed = SessionTranscript(sessionID: "s", messages: [row(200, "CONTEXT COMPACTION", at: 124)], hasEarlier: true)
        #expect(!reIDed.isBehind(held: compacted))
    }

    /// Pilot real-time dedup: after a compaction, `SubmitCheck` and `LostPrompt` seeded with
    /// `SessionTranscript.newestID` never mistake a re-IDed kept row (higher id than the summary)
    /// for a newly sent prompt, while a prompt stored after compaction still matches.
    @Test func realtimeDedupIgnoresReIDedKeptRowsAfterCompaction() {
        let sentAt = Date(timeIntervalSince1970: 1_790_000_500)
        let keptPrompt = SessionMessage(id: 144, role: "user", content: .text("deploy now"), timestamp: sentAt.addingTimeInterval(-30))
        let summary = SessionMessage(id: 124, role: "user", content: .text("CONTEXT COMPACTION"), timestamp: sentAt.addingTimeInterval(-10))
        let held = [keptPrompt, summary]
        let known = SessionTranscript.newestID(held)
        #expect(known == 144)

        #expect(!SubmitCheck.arrived("deploy now", sentAt: sentAt, knownNewestID: known, in: held))
        #expect(LostPrompt(knownNewestID: known, sentAt: sentAt).finding(running: false, turnStartedAt: nil, messages: held) == .nothingYet)

        let fresh = SessionMessage(id: 145, role: "user", content: .text("deploy now"), timestamp: sentAt.addingTimeInterval(1))
        let updated = held + [fresh]
        #expect(SubmitCheck.arrived("deploy now", sentAt: sentAt, knownNewestID: known, in: updated))
        #expect(LostPrompt(knownNewestID: known, sentAt: sentAt).finding(running: false, turnStartedAt: nil, messages: updated) == .stored)
    }

    /// Pilot search locate: paging upward with `SessionTranscript.above` in a compacted chat with
    /// unseen newer messages finds the matched earlier row without duplicating kept messages.
    @Test func searchFocusLocatesMatchAcrossCompactedEarlierPages() async {
        var chat = CompactedChat(rows: 300)
        var held = HeldRows()
        held.open(chat)
        chat.compact()
        chat.add(210) // pushes offset below the first row held

        let focus = SearchFocus(words: ["142"], phrase: "142")
        var items = TranscriptBuilder.build(held.rows)
        #expect(focus.match(in: items) == nil)
        while focus.match(in: items) == nil, held.hasEarlier {
            await held.loadEarlier(chat)
            items = TranscriptBuilder.build(held.rows)
        }
        let matched = focus.match(in: items)
        #expect(matched != nil)
        if case .user(let entry)? = matched {
            #expect(entry.text == "142")
        } else {
            Issue.record("expected matched user row 142")
        }
        #expect(Set(held.texts).count == held.texts.count)
    }

    /// P1-1: Independent messages with the same role, timestamp and text (both non-consecutive and
    /// consecutive across a page boundary) must never be dropped when exact IDs already establish
    /// the join boundary or when no compaction re-IDing happened.
    @Test func identicalTextAndTimestampMessagesWithDistinctIDsAreNeverDropped() {
        let sameTime = Date(timeIntervalSince1970: 1_790_000_999)
        func row(_ id: Int, _ text: String, at time: Date? = nil) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text(text), timestamp: time ?? Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        // Non-consecutive duplicate: 126 and 129 share role, timestamp and text; 127 & 128 are unrelated.
        let held = (1...150).map { id in
            (id == 126 || id == 129) ? row(id, "same", at: sameTime) : row(id, "m\(id)")
        }
        let catchUp = SessionTranscript(
            sessionID: "s",
            messages: (129...152).map { id in id == 129 ? row(id, "same", at: sameTime) : row(id, "m\(id)") },
            hasEarlier: true
        )
        let appended = catchUp.appending(toEarlier: held)
        #expect(appended.compactMap(\.id) == Array(1...152))

        // Direct merge with exact-ID boundary at 129 also keeps 126, 127, 128.
        let mergedExact = SessionTranscript.merge(earlier: Array(held.prefix(129)), before: catchUp.messages)
        #expect(mergedExact.compactMap(\.id) == Array(1...152))

        // Consecutive duplicates right across a disjoint page boundary (100 and 101 share time & text).
        let earlierPage = (1...100).map { id in id == 100 ? row(id, "ok", at: sameTime) : row(id, "m\(id)") }
        let laterPage = (101...150).map { id in id == 101 ? row(id, "ok", at: sameTime) : row(id, "m\(id)") }
        let mergedConsecutive = SessionTranscript.merge(earlier: earlierPage, before: laterPage)
        #expect(mergedConsecutive.compactMap(\.id) == Array(1...150))

        // Non-consecutive duplicates across disjoint pages (50 and 120 share time & text).
        let earlierDisjoint = (1...100).map { id in id == 50 ? row(id, "ping", at: sameTime) : row(id, "m\(id)") }
        let laterDisjoint = (101...200).map { id in id == 120 ? row(id, "ping", at: sameTime) : row(id, "m\(id)") }
        let mergedDisjoint = SessionTranscript.merge(earlier: earlierDisjoint, before: laterDisjoint)
        #expect(mergedDisjoint.compactMap(\.id) == Array(1...200))

        // Compaction copy disambiguation: msg 1 and msg 3 share text & time; held starts at old
        // msg 3 followed by msg 4. Compaction re-IDed msg 1..3 to 153..155; neighbor alignment
        // picks 155 (followed by 4) rather than 153 (followed by 2), preserving msg 1 and msg 2.
        let compactedEarlier = [
            row(153, "same", at: sameTime),
            row(154, "m2"),
            row(155, "same", at: sameTime),
            row(4, "m4"),
        ]
        let heldFromOld3 = [
            row(3, "same", at: sameTime),
            row(4, "m4"),
            row(5, "m5"),
        ]
        let mergedCompacted = SessionTranscript.merge(earlier: compactedEarlier, before: heldFromOld3)
        #expect(mergedCompacted.compactMap(\.id) == [153, 154, 3, 4, 5])
    }

    /// P1-2: When 199, 200, 201, or 400 new rows arrive between the initial catch-up fetch and
    /// its follow-up offset fetch (before or after compaction), forward drift is detected and
    /// catch-up restarts cleanly from offset 0 instead of placing newer rows above older ones.
    @Test(arguments: [199, 200, 201, 400], [false, true])
    func catchUpDetectsForwardDriftAndRestartsCleanly(burst: Int, compacted: Bool) async {
        var chat = CompactedChat(rows: 400)
        var held = HeldRows()
        held.open(chat) // holds 251...400
        if compacted { chat.compact() }
        chat.add(50) // server now at 450 (+ summary if compacted)

        var injected = false
        var calls = 0
        let page = await SessionTranscript.catchUp(
            holding: { held.rows },
            fetch: { limit, offset in
                calls += 1
                let result = chat.page(limit, offset: offset)
                if !injected {
                    injected = true
                    chat.add(burst)
                }
                return result
            }
        )
        #expect(page != nil)
        let merged = page!.caughtUp(with: held.rows, hasEarlier: held.hasEarlier)
        #expect(merged.messages.map(\.content.text) == chat.texts.suffix(merged.messages.count))
        #expect(Set(merged.messages.compactMap(\.id)).count == merged.messages.count)
        #expect(merged.messages.last?.content.text == chat.texts.last)
        #expect(calls >= 3)
    }

    /// P1-2: If concurrent writes drift every restart beyond budget, `catchUp` returns `nil` so
    /// the caller keeps its existing history instead of applying an out-of-order mix.
    @Test func persistentForwardDriftReturnsNilToPreserveHeldHistory() async {
        var chat = CompactedChat(rows: 400)
        var held = HeldRows()
        held.open(chat)
        chat.add(50)

        let result = await SessionTranscript.catchUp(
            holding: { held.rows },
            maxRounds: 4,
            maxRestarts: 2,
            fetch: { limit, offset in
                let page = chat.page(limit, offset: offset)
                chat.add(250) // every fetch is pushed forward by more than a page
                return page
            }
        )
        #expect(result == nil)
    }

    /// P1-3: Repeated full pages (200 unseen rows arriving between two fetches), continuously
    /// shifting windows (hitting `maxRounds`), and task cancellation all preserve `hasEarlier == true`
    /// and report `.incomplete` so scrolling up can retry and legacy branching never uses truncated history.
    @Test func abovePreservesHasEarlierOnNonProgressBudgetAndCancellation() async {
        // 1. Repeated full page (251...450 twice while 1...250 still exist above).
        var chat = CompactedChat(rows: 400)
        var held = HeldRows()
        held.open(chat) // holds 251...400, hasEarlier = true
        chat.add(200)   // server has 1...600; first fetch(offset: 150) returns 251...450
        var fetchCalls = 0
        let nonProgress = await SessionTranscript.above(held.rows) { offset in
            fetchCalls += 1
            let page = chat.page(200, offset: offset)
            if fetchCalls == 1 {
                chat.add(200) // shifts window so offset 350 returns 251...450 again
            }
            return page
        }
        #expect(nonProgress.status == .incomplete)
        #expect(nonProgress.hasEarlier)
        #expect(nonProgress.messages.isEmpty)

        // 2. Continuously moving window hits `maxRounds` budget without infinite loop.
        var movingChat = CompactedChat(rows: 400)
        let movingHeld = movingChat.page(SessionTranscript.firstPage).messages
        movingChat.add(400)
        var budgetCalls = 0
        let budgeted = await SessionTranscript.above(movingHeld, maxRounds: 3) { offset in
            budgetCalls += 1
            let page = movingChat.page(200, offset: offset)
            movingChat.add(180) // keeps shifting forward without matching `movingHeld.first`
            return page
        }
        #expect(budgeted.status == .incomplete)
        #expect(budgeted.hasEarlier)
        #expect(budgetCalls <= 3)

        // 3. Cancellation stops immediately and keeps `hasEarlier == true`.
        let snapshotRows = held.rows
        let snapshotChat = chat
        let cancelledTask = Task {
            await SessionTranscript.above(snapshotRows) { offset in
                snapshotChat.page(200, offset: offset)
            }
        }
        cancelledTask.cancel()
        let cancelled = await cancelledTask.value
        #expect(cancelled.status == .incomplete)
        #expect(cancelled.hasEarlier)
        #expect(cancelled.messages.isEmpty)

        // 4. Legacy branch `loadAllEarlier` must return false when `above` stops `.incomplete`.
        var simulatedHasEarlier = true
        var simulatedRows = held.rows
        var pages = 0
        while simulatedHasEarlier, pages < 50 {
            let before = simulatedRows.count
            let earlier = await SessionTranscript.above(simulatedRows) { _ in
                chat.page(200, offset: 350) // stuck full page with hasEarlier = true
            }
            if earlier.status == .loaded {
                simulatedRows = SessionTranscript.merge(earlier: earlier.messages, before: simulatedRows)
                simulatedHasEarlier = earlier.hasEarlier
            }
            pages += 1
            if simulatedRows.count == before { break }
        }
        #expect(simulatedHasEarlier) // refuses legacy branch count on incomplete history
        #expect(simulatedRows.count == held.rows.count)
    }

    /// P1-A: Exact ID position in `held` takes precedence over cross-ID `isSameMessage`. When
    /// independent rows 149 and 150 share role, timestamp, and content, a late page ending at 149
    /// is behind `held` (`1...150`) and must be rejected as stale instead of rolling back row 150.
    /// Genuine compaction copies with a higher id (`155 > 150`) are still accepted.
    @Test func isBehindRejectsLatePageAtIdenticalEarlierRowByExactID() {
        let sameTime = Date(timeIntervalSince1970: 1_790_000_777)
        func row(_ id: Int, _ text: String, at time: Date? = nil) -> SessionMessage {
            SessionMessage(
                id: id,
                role: "user",
                content: .text(text),
                timestamp: time ?? Date(timeIntervalSince1970: 1_790_000_000 + Double(id))
            )
        }
        let held = (1...148).map { row($0, "m\($0)") }
            + [row(149, "same", at: sameTime), row(150, "same", at: sameTime)]
        let latePage = SessionTranscript(
            sessionID: "s",
            messages: Array(held.prefix(149)),
            hasEarlier: false
        )
        #expect(latePage.isBehind(held: held))
        #expect(latePage.isBehind(held.last))
        #expect(latePage.isStale(rowsChangedSinceFetch: true, held: held, heldSessionID: "s"))

        // Even when row 149 is absent from `held` (only row 150 held), 149 < 150 is still behind.
        let heldOnly150 = [row(150, "same", at: sameTime)]
        #expect(latePage.isBehind(held: heldOnly150))
        #expect(latePage.isBehind(heldOnly150.last))

        // Genuine compaction copy of 150 with higher id 155 is NOT behind.
        let compactedCopy = SessionTranscript(
            sessionID: "s",
            messages: [row(155, "same", at: sameTime)],
            hasEarlier: true
        )
        #expect(!compactedCopy.isBehind(held: held))
        #expect(!compactedCopy.isBehind(held.last))
    }

    /// P1-3: A static 353-row compacted chat (`4...153` held, +199 rows then compacted so
    /// `offset=150` returns `4...203` and `offset=350` returns the 3 re-IDed head rows
    /// `[353, 354, 355]` with `hasEarlier == false`) must load cleanly in two fetches without
    /// misclassifying the compacted head as forward drift.
    @Test func static353RowCompactedChatLoadsHeadWithoutFalseDrift() async {
        var chat = CompactedChat(rows: 153)
        var held = HeldRows()
        held.open(chat) // holds 4...153, hasEarlier == true
        #expect(held.ids == Array(4...153))
        #expect(held.hasEarlier)

        chat.add(199)
        chat.compact() // 353 rows: [353, 354, 355, 4...332, 357...376, 356]
        #expect(chat.shown.count == 353)

        var offsets: [Int] = []
        let page = await SessionTranscript.above(held.rows) { offset in
            offsets.append(offset)
            return chat.page(200, offset: offset)
        }
        #expect(offsets == [150, 350])
        #expect(page.status == .loaded)
        #expect(!page.hasEarlier)
        #expect(page.messages.compactMap(\.id) == [353, 354, 355])
        #expect(page.messages.map(\.content.text) == ["1", "2", "3"])

        // Direct 153-row compacted head right above held (`offset=150` returns [154,155,156], hasEarlier=false).
        let directHead = SessionTranscript(
            sessionID: "s",
            messages: [
                SessionMessage(id: 154, role: "user", content: .text("1"), timestamp: Date(timeIntervalSince1970: 1_790_000_001)),
                SessionMessage(id: 155, role: "user", content: .text("2"), timestamp: Date(timeIntervalSince1970: 1_790_000_002)),
                SessionMessage(id: 156, role: "user", content: .text("3"), timestamp: Date(timeIntervalSince1970: 1_790_000_003)),
            ],
            hasEarlier: false
        )
        let directPage = await SessionTranscript.above(held.rows) { _ in directHead }
        #expect(directPage.status == .loaded)
        #expect(!directPage.hasEarlier)
        #expect(directPage.messages.compactMap(\.id) == [154, 155, 156])
    }

    /// P1-3 cancellation: Cancelling while the first or second upward `fetch` is in flight must
    /// immediately return `.incomplete` with `hasEarlier == true`, empty messages, and zero extra
    /// fetches. Uses explicit continuation handshakes so cancellation happens strictly mid-fetch
    /// without relying on wall-clock sleeps.
    @Test func aboveCancellationMidFetchStopsImmediatelyWithoutMarkingStart() async {
        actor Gate {
            var entered: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var didEnter = false
            var didRelease = false
            var calls = 0

            func recordCall() -> Int {
                calls += 1
                return calls
            }

            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { entered = $0 }
            }

            func markEnteredAndSuspend() async {
                didEnter = true
                entered?.resume()
                entered = nil
                if didRelease { return }
                await withCheckedContinuation { release = $0 }
            }

            func resumeSuspendedFetch() {
                didRelease = true
                release?.resume()
                release = nil
            }
        }

        var chat = CompactedChat(rows: 352)
        let held = chat.page(SessionTranscript.firstPage).messages
        chat.compact()
        let frozenChat = chat

        // Cancel while the very first fetch is suspended.
        let gate1 = Gate()
        let task1 = Task {
            await SessionTranscript.above(held) { offset in
                _ = await gate1.recordCall()
                await gate1.markEnteredAndSuspend()
                return frozenChat.page(200, offset: offset)
            }
        }
        await gate1.waitUntilEntered()
        task1.cancel()
        await gate1.resumeSuspendedFetch()
        let result1 = await task1.value
        #expect(result1.status == .incomplete)
        #expect(result1.hasEarlier)
        #expect(result1.messages.isEmpty)
        #expect(await gate1.calls == 1)

        // Cancel while the second fetch is suspended (first fetch returned empty prefix, hasEarlier=true).
        var chat2 = CompactedChat(rows: 153)
        let held2 = chat2.page(SessionTranscript.firstPage).messages
        chat2.add(199)
        chat2.compact()
        let frozenChat2 = chat2
        let gate2 = Gate()
        let task2 = Task {
            await SessionTranscript.above(held2) { offset in
                if await gate2.recordCall() == 2 {
                    await gate2.markEnteredAndSuspend()
                }
                return frozenChat2.page(200, offset: offset)
            }
        }
        await gate2.waitUntilEntered()
        task2.cancel()
        await gate2.resumeSuspendedFetch()
        let result2 = await task2.value
        #expect(result2.status == .incomplete)
        #expect(result2.hasEarlier)
        #expect(result2.messages.isEmpty)
        #expect(await gate2.calls == 2)
    }

    /// P1-1: When independent rows 3 (compacted to 155) and 4 share identical role, timestamp, and
    /// text, `above` trims `[153, 154, 155, 4]` at exact id 4 and `EarlierPage.prepending(before:)`
    /// preserves all three rows `[153, 154, 155]` above 4 with unique IDs, exact order, and legacy
    /// branch count 3.
    @Test func abovePrependingPreservesCompactedHeadDuplicateRightBeforeAnchorAndBranchCount() async {
        let sameTime = Date(timeIntervalSince1970: 1_790_000_999)
        func row(_ id: Int, _ text: String, at time: Date? = nil) -> SessionMessage {
            SessionMessage(
                id: id,
                role: "user",
                content: .text(text),
                timestamp: time ?? Date(timeIntervalSince1970: 1_790_000_000 + Double(id))
            )
        }
        let held = [row(4, "same", at: sameTime)] + (5...152).map { row($0, "m\($0)") }
        let earlierFromServer = SessionTranscript(
            sessionID: "s",
            messages: [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime), row(4, "same", at: sameTime)],
            hasEarlier: false
        )
        let page = await SessionTranscript.above(held) { _ in earlierFromServer }
        #expect(page.status == .loaded)
        #expect(!page.hasEarlier)
        #expect(page.messages.compactMap(\.id) == [153, 154, 155])

        let combined = page.prepending(before: held)
        let expectedIDs = [153, 154, 155] + Array(4...152)
        #expect(combined.compactMap(\.id) == expectedIDs)
        #expect(Set(combined.compactMap(\.id)).count == combined.count)
        #expect(combined.count == 152)

        let branch = SessionBranch.decide(at: .before("m4"), in: combined, authority: false, loadedAll: !page.hasEarlier)
        #expect(branch == .legacy(count: 3))
    }

    /// R3-3: Independent messages with identical role, timestamp, and content sitting directly
    /// across a page boundary AFTER compaction must never be dropped during `catchUp`, `above`,
    /// `stitchEarlier`, or `merge`, while genuine compaction copies are still deduplicated.
    @Test func crossPageIdenticalMessagesAfterCompactionArePreservedWhileCompactionCopiesDeduplicate() async {
        let sameTime = Date(timeIntervalSince1970: 1_790_000_888)
        func row(_ id: Int, _ text: String, at time: Date? = nil) -> SessionMessage {
            SessionMessage(
                id: id,
                role: "user",
                content: .text(text),
                timestamp: time ?? Date(timeIntervalSince1970: 1_790_000_000 + Double(id))
            )
        }

        // 3A-1: `catchUp` when held ends at 120("ok", t) and compacted catch-up page starts at
        // independent row 121("ok", t) followed by compacted tail + summary (nonMonotonic == true).
        do {
            let held = (1...119).map { row($0, "m\($0)") } + [row(120, "ok", at: sameTime)]
            // Chat has 1...120("ok",t), 121("ok",t), compacted tail 146...165, summary 145, + 2 rows 166,167.
            let fullChat: [SessionMessage] =
                [row(142, "m1"), row(143, "m2"), row(144, "m3")]
                + (4...119).map { row($0, "m\($0)") }
                + [row(120, "ok", at: sameTime), row(121, "ok", at: sameTime)]
                + (146...165).map { row($0, "m\($0 - 24)") }
                + [row(145, "summary"), row(166, "m166"), row(167, "m167")]
            let page = await SessionTranscript.catchUp(
                holding: { held },
                fetch: { limit, offset in
                    let slice = Array(fullChat.dropLast(offset).suffix(limit))
                    return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
                }
            )
            #expect(page != nil)
            let merged = page!.caughtUp(with: held, hasEarlier: false)
            #expect(merged.messages.contains { $0.id == 120 })
            #expect(merged.messages.contains { $0.id == 121 })
            #expect(merged.messages.count == fullChat.count)
        }

        // 3A-2: `catchUp` when BOTH 120("ok", t) and independent 121("ok", t) were re-IDed into
        // the compacted tail (120 -> 144, 121 -> 145, summary 125) and the 24-row catchUpPage starts
        // right at 145("ok", t) (copy of 121, NOT 120). Must keep BOTH 120/144 and 121/145!
        do {
            let held = (1...119).map { row($0, "m\($0)") } + [row(120, "ok", at: sameTime)]
            let fullChat: [SessionMessage] =
                [row(122, "m1"), row(123, "m2"), row(124, "m3")]
                + (4...101).map { row($0, "m\($0)") }
                + (126...143).map { row($0, "m\($0 - 24)") } // copies of 102...119
                + [row(144, "ok", at: sameTime), row(145, "ok", at: sameTime), row(125, "summary")]
                + (146...167).map { row($0, "m\($0)") } // 22 rows after summary -> 24-row page starts at 145!
            let page = await SessionTranscript.catchUp(
                holding: { held },
                fetch: { limit, offset in
                    let slice = Array(fullChat.dropLast(offset).suffix(limit))
                    return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
                }
            )
            #expect(page != nil)
            let merged = page!.caughtUp(with: held, hasEarlier: false)
            let okCount = merged.messages.filter { $0.content.text == "ok" }.count
            #expect(okCount == 2)
            #expect(merged.messages.map(\.content.text) == fullChat.map(\.content.text))
            #expect(Set(merged.messages.compactMap(\.id)).count == merged.messages.count)
        }

        // 3B: Static 353-row compacted chat where independent rows 3 (compacted to 355) and 4
        // share identical role/time/content and land right across the page boundary (`offset=150`
        // returns `[4("same",t)...203]`, `offset=350` returns `[353, 354, 355("same",t)]`).
        do {
            let held = [row(4, "same", at: sameTime)] + (5...153).map { row($0, "m\($0)") }
            let fullChat: [SessionMessage] =
                [row(353, "m1"), row(354, "m2"), row(355, "same", at: sameTime), row(4, "same", at: sameTime)]
                + (5...332).map { row($0, "m\($0)") }
                + (357...376).map { row($0, "m\($0 - 24)") }
                + [row(356, "summary")]
            #expect(fullChat.count == 353)
            let page = await SessionTranscript.above(held) { offset in
                let slice = Array(fullChat.dropLast(offset).suffix(200))
                return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
            }
            #expect(page.status == .loaded)
            #expect(!page.hasEarlier)
            #expect(page.messages.compactMap(\.id) == [353, 354, 355])
            let combined = page.prepending(before: held)
            #expect(combined.prefix(4).compactMap(\.id) == [353, 354, 355, 4])
        }

        // 3C: Direct `merge(earlier:before:)` preserves independent duplicate `[153,154,155("same",t)]`
        // before `[4("same",t), 5]`, while still deduplicating genuine >=2-row compaction overlap.
        do {
            let independent = SessionTranscript.merge(
                earlier: [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime)],
                before: [row(4, "same", at: sameTime), row(5, "m5")]
            )
            #expect(independent.compactMap(\.id) == [153, 154, 155, 4, 5])

            let compactionOverlap = SessionTranscript.merge(
                earlier: [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime), row(4, "m4")],
                before: [row(3, "same", at: sameTime), row(4, "m4"), row(5, "m5")]
            )
            #expect(compactionOverlap.compactMap(\.id) == [153, 154, 3, 4, 5])
        }

        // 3D: 152-row chat compacted with 0 new rows (`held = [3...152]`, `offset=150` returns
        // `[153(1), 154(2), 155(3)]` with `hasEarlier = false`): disambiguates via 1 overlap fetch
        // so genuine compaction copy 155 of row 3 is still deduplicated without duplicating row 3.
        do {
            var chat = CompactedChat(rows: 152)
            var held = HeldRows()
            held.open(chat) // holds 3...152
            chat.compact()  // 153 rows, 0 new rows added
            await held.loadEarlier(chat)
            #expect(!held.hasEarlier)
            #expect(held.texts == (1...152).map { "\($0)" })
            #expect(Set(held.ids).count == held.ids.count)
        }

        // B1-1 exact scenario: 152-row chat compacted to 153 rows where held (150 rows) starts at
        // ID 4 and upward page returns `[153, 154, 155]` with 155 identical to 4. Disambiguation
        // confirms ID 4 sits right after 155, preserving all 3 rows `[153, 154, 155]` and legacy
        // branch count 3. If disambiguation cannot confirm, `above` returns `.incomplete` instead
        // of falsely marking history complete.
        do {
            let fullChat: [SessionMessage] =
                [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime), row(4, "same", at: sameTime)]
                + (5...132).map { row($0, "m\($0)") }
                + (157...176).map { row($0, "m\($0 - 24)") }
                + [row(156, "summary")]
            #expect(fullChat.count == 153)
            let held = Array(fullChat.dropFirst(3)) // 150 rows starting at ID 4
            #expect(held.count == 150 && held.first?.id == 4)

            let page = await SessionTranscript.above(held) { offset in
                let slice = Array(fullChat.dropLast(offset).suffix(200))
                return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
            }
            #expect(page.status == .loaded)
            #expect(!page.hasEarlier)
            #expect(page.messages.compactMap(\.id) == [153, 154, 155])
            let combined = page.prepending(before: held)
            #expect(combined.compactMap(\.id) == fullChat.compactMap(\.id))
            #expect(Set(combined.compactMap(\.id)).count == combined.count)
            #expect(SessionBranch.decide(at: .before("m4"), in: combined, authority: false, loadedAll: !page.hasEarlier) == .legacy(count: 3))

            // Unconfirmed disambiguation (overlap fetch returns shifted rows without anchor 4):
            // must return `.incomplete` and keep `hasEarlier == true`.
            var calls = 0
            let unconfirmed = await SessionTranscript.above(held) { _ in
                calls += 1
                if calls == 1 {
                    return SessionTranscript(sessionID: "s", messages: [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime)], hasEarlier: false)
                }
                return SessionTranscript(sessionID: "s", messages: [row(153, "m1"), row(154, "m2"), row(155, "same", at: sameTime)], hasEarlier: false)
            }
            #expect(unconfirmed.status == .incomplete)
            #expect(unconfirmed.hasEarlier)
            #expect(unconfirmed.messages.isEmpty)
        }
    }

    /// B2: Partial-overlap drift (`+20`, then `+179`, then static) that stalls progress to 1 row
    /// per round must restart cleanly and reach `held` (including row 401), persistent partial
    /// overlap must return `nil` rather than fake success, and an ultra-long static gap (> 10
    /// disjoint full pages) returns `reachedHeld == false` so callers display newest rows without
    /// falsely settling outbox against unread rows.
    @Test func catchUpHandlesPartialOverlapStallPersistentDriftAndUltraLongStaticGap() async {
        func row(_ id: Int) -> SessionMessage {
            SessionMessage(id: id, role: "user", content: .text("m\(id)"), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(id)))
        }

        // 1. Codex B2 exact counterexample: held 251...400, server 1...625, +20 after fetch 1,
        // +179 after fetch 2, then static. Must restart on partial-overlap round exhaustion and
        // reach row 400 (bringing row 401 cleanly).
        do {
            let held = (251...400).map(row)
            var serverCount = 625
            var calls = 0
            let page = await SessionTranscript.catchUp(
                holding: { held },
                maxRounds: 10,
                maxRestarts: 3,
                fetch: { limit, offset in
                    calls += 1
                    let end = max(0, serverCount - offset)
                    let start = max(1, end - limit + 1)
                    let msgs = start <= end ? (start...end).map(row) : []
                    let result = SessionTranscript(sessionID: "s", messages: msgs, hasEarlier: start > 1)
                    if calls == 1 { serverCount += 20 }
                    else if calls == 2 { serverCount += 179 }
                    return result
                }
            )
            #expect(page != nil)
            #expect(page!.reachedHeld)
            #expect(page!.reaches(held))
            #expect(page!.messages.contains { $0.id == 401 })
            let merged = page!.caughtUp(with: held, hasEarlier: true)
            #expect(merged.messages.contains { $0.id == 401 })
            #expect(merged.messages.last?.id == 824)
        }

        // 2. Persistent partial-overlap stall across all restarts must return `nil` (never fake success).
        do {
            let held = (251...400).map(row)
            var serverCount = 625
            let page = await SessionTranscript.catchUp(
                holding: { held },
                maxRounds: 3,
                maxRestarts: 2,
                fetch: { limit, offset in
                    let end = max(0, serverCount - offset)
                    let start = max(1, end - limit + 1)
                    let msgs = start <= end ? (start...end).map(row) : []
                    serverCount += 199 // 1 row net progress per round -> partial overlap every round
                    return SessionTranscript(sessionID: "s", messages: msgs, hasEarlier: start > 1)
                }
            )
            #expect(page == nil)
        }

        // 3. Ultra-long static chat (3000 rows, zero drift/overlap): finite fallback returns the
        // newest pages with `reachedHeld == false` so UI displays latest rows without infinite retry
        // while callers know not to settle outbox or clear needsReconcile.
        do {
            let held = (1...150).map(row)
            let serverCount = 3000
            let page = await SessionTranscript.catchUp(
                holding: { held },
                maxRounds: 5,
                maxRestarts: 2,
                fetch: { limit, offset in
                    let end = max(0, serverCount - offset)
                    let start = max(1, end - limit + 1)
                    let msgs = start <= end ? (start...end).map(row) : []
                    return SessionTranscript(sessionID: "s", messages: msgs, hasEarlier: start > 1)
                }
            )
            #expect(page != nil)
            #expect(!page!.reachedHeld)
            #expect(page!.hasEarlier)
            #expect(page!.messages.last?.id == 3000)
        }
    }

    /// R4 Finding 1: Never deduplicate independent messages on arbitrary N consecutive content
    /// matches across a page boundary — neither on catch-up (299/300 vs 301/302 with no compaction),
    /// nor on upward paging of a 152-row compacted chat (`[153,154,155]` where 154/155 match 4/5),
    /// nor on the 353-row compacted chat with matching pairs across the page boundary (`isolate-r3` /
    /// `boundary.log`). Genuine compaction copies remain deduplicated via exact-ID overlap proof.
    @Test func consecutiveDuplicatePairsAcrossPageBoundariesAreNeverDropped() async {
        let sameTime = Date(timeIntervalSince1970: 1_790_000_888)
        func row(_ id: Int, _ text: String, at time: Date? = nil) -> SessionMessage {
            SessionMessage(
                id: id,
                role: "user",
                content: .text(text),
                timestamp: time ?? Date(timeIntervalSince1970: 1_790_000_000 + Double(id))
            )
        }

        // 1A: Uncompacted catchUp — held 151...300, server adds 301...324 where 299/300 and
        // 301/302 share identical role/time/content. Must keep all 4 rows (299, 300, 301, 302).
        do {
            let fullChat = (1...298).map { row($0, "m\($0)") }
                + [row(299, "dupA", at: sameTime), row(300, "dupB", at: sameTime),
                   row(301, "dupA", at: sameTime), row(302, "dupB", at: sameTime)]
                + (303...324).map { row($0, "m\($0)") }
            let held = Array(fullChat[150..<300]) // 151...300
            #expect(held.first?.id == 151 && held.last?.id == 300)

            let page = await SessionTranscript.catchUp(
                holding: { held },
                fetch: { limit, offset in
                    let slice = Array(fullChat.dropLast(offset).suffix(limit))
                    return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
                }
            )
            #expect(page != nil)
            let merged = page!.caughtUp(with: held, hasEarlier: true)
            let ids = merged.messages.compactMap(\.id)
            #expect(ids.contains(299))
            #expect(ids.contains(300))
            #expect(ids.contains(301))
            #expect(ids.contains(302))
            #expect(Set(ids).count == ids.count)
            #expect(ids.suffix(26) == Array(299...324))
        }

        // 1B: 152-row compacted chat (153 total) — held starts at 4/5 matching 154/155 in earlier
        // page `[153, 154, 155]`. Server overlap confirms exact ID 4 sits after 155, preserving
        // all three head rows `[153, 154, 155]` and legacy branch count == 3.
        do {
            let fullChat: [SessionMessage] =
                [row(153, "m1"), row(154, "same", at: sameTime), row(155, "same", at: sameTime),
                 row(4, "same", at: sameTime), row(5, "same", at: sameTime)]
                + (6...132).map { row($0, "m\($0)") }
                + (157...176).map { row($0, "m\($0 - 24)") }
                + [row(156, "summary")]
            #expect(fullChat.count == 153)
            let held = Array(fullChat.dropFirst(3)) // 150 rows starting at 4, 5

            let page = await SessionTranscript.above(held) { offset in
                let slice = Array(fullChat.dropLast(offset).suffix(200))
                return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
            }
            #expect(page.status == .loaded)
            #expect(!page.hasEarlier)
            #expect(page.messages.compactMap(\.id) == [153, 154, 155])
            let combined = page.prepending(before: held)
            #expect(combined.compactMap(\.id) == fullChat.compactMap(\.id))
            #expect(Set(combined.compactMap(\.id)).count == combined.count)
            #expect(SessionBranch.decide(at: .before("m4"), in: combined, authority: false, loadedAll: !page.hasEarlier) == .legacy(count: 3))
        }

        // 1C: Verified failing 353-row compacted chat from isolate-r3 / boundary.log — held starts
        // at 4/5 ("same") and compacted head `[353, 354, 355]` ends with 354/355 ("same").
        // Separate regression preserving the existing 353-row single-duplicate test above.
        do {
            let held = [row(4, "same", at: sameTime), row(5, "same", at: sameTime)] + (6...153).map { row($0, "m\($0)") }
            let fullChat: [SessionMessage] =
                [row(353, "m1"), row(354, "same", at: sameTime), row(355, "same", at: sameTime),
                 row(4, "same", at: sameTime), row(5, "same", at: sameTime)]
                + (6...332).map { row($0, "m\($0)") }
                + (357...376).map { row($0, "m\($0 - 24)") }
                + [row(356, "summary")]
            #expect(fullChat.count == 353)
            let page = await SessionTranscript.above(held) { offset in
                let slice = Array(fullChat.dropLast(offset).suffix(200))
                return SessionTranscript(sessionID: "s", messages: slice, hasEarlier: offset + slice.count < fullChat.count)
            }
            #expect(page.status == .loaded)
            #expect(!page.hasEarlier)
            #expect(page.messages.compactMap(\.id) == [353, 354, 355])
            let combined = page.prepending(before: held)
            #expect(combined.prefix(5).compactMap(\.id) == [353, 354, 355, 4, 5])
            #expect(SessionBranch.decide(at: .before("m4"), in: combined, authority: false, loadedAll: !page.hasEarlier) == .legacy(count: 3))
        }
    }

    /// R4 Finding 2: Static 551-row and 552-row compacted chats scrolled up twice in a row must
    /// keep exact display order, unique IDs, and legacy branch count == 3 without misclassifying
    /// newer uncompacted rows (`200...399` < re-IDed head `553`) as earlier history.
    @Test(arguments: [551, 552])
    func staticCompactedChatConsecutiveScrollUpsNeverReorder(targetCount: Int) async {
        var chat = CompactedChat(rows: 153)
        var held = HeldRows()
        held.open(chat) // holds 4...153, hasEarlier == true
        #expect(held.ids == Array(4...153))
        #expect(held.hasEarlier)

        // Add enough rows so after compact (+1 summary) total shown count is 551 or 552.
        chat.add(targetCount - 1 - 153)
        chat.compact()
        #expect(chat.shown.count == targetCount)

        // First scroll up brings part of the re-IDed head (e.g. [552, 553] or [554]) with hasEarlier == true.
        await held.loadEarlier(chat)
        #expect(held.hasEarlier)

        // Second scroll up brings the remaining head row(s) cleanly in front without inserting 200...399!
        while held.hasEarlier {
            let before = held.rows.count
            await held.loadEarlier(chat)
            if held.rows.count == before { break }
        }
        #expect(!held.hasEarlier)
        #expect(held.texts == (1...153).map { "\($0)" })
        #expect(Set(held.ids).count == held.ids.count)
        #expect(Array(held.ids.prefix(4)) == Array(chat.ids.prefix(4)))
        #expect(SessionBranch.decide(at: .before("m4"), in: held.rows, authority: false, loadedAll: !held.hasEarlier) == .legacy(count: 3))
    }

    /// R5 P1-1: Compaction occurring between multi-page upward fetches must never stitch re-IDed
    /// head rows (`[352,353,354]` = original `1,2,3`) in front of pre-compaction `[2,3,...]` as
    /// `1,2,3,2,3,4...` or falsely mark history complete (`hasEarlier == false`). Rejecting the
    /// inconsistent mixed snapshot lets a retry cleanly resolve `[352]` (`1,2,3,4...151`) with
    /// unique IDs; mid-catchUp compaction likewise restarts cleanly instead of duplicating rows.
    @Test func midPagingCompactionNeverDuplicatesRowsOrFalselyMarksStart() async {
        // 1A: Exact R5 P1-1 upward paging scenario:
        // Held = 2...151 (150 rows). Server grows to 351 rows (1...351).
        // Round 1 (`offset = 150`) returns 2...201 (`hasEarlier = true`).
        // Before Round 2: server compacts (re-IDs 1,2,3 -> 352,353,354) and adds 1 row (353 total),
        // so `offset = 350` returns `[352,353,354]` (`hasEarlier = false`, messages 1,2,3).
        do {
            var chat = CompactedChat(rows: 151)
            var held = HeldRows()
            held.open(chat)
            #expect(held.ids == Array(2...151))
            #expect(held.hasEarlier)

            chat.add(200) // 1...351 (351 rows)
            #expect(chat.shown.count == 351)

            var fetchCount = 0
            let mixed = await SessionTranscript.above(held.rows) { offset in
                fetchCount += 1
                let page = chat.page(200, offset: offset)
                if fetchCount == 1 {
                    // Compaction + 1 new row occurs between Round 1 and Round 2!
                    chat.compact()
                    chat.add(1) // 353 rows: [352, 353, 354, 4...331, 356...375, 355, 376]
                }
                return page
            }
            #expect(chat.shown.count == 353)
            // Must reject the inconsistent mixed snapshot instead of producing 1,2,3,2,3,4...
            #expect(mixed.status == .incomplete)
            #expect(mixed.hasEarlier)
            #expect(mixed.messages.isEmpty)

            // Retry against the now-static compacted server cleanly prepends only message 1!
            let retry = await SessionTranscript.above(held.rows) { offset in
                chat.page(200, offset: offset)
            }
            #expect(retry.status == .loaded)
            #expect(!retry.hasEarlier)
            #expect(retry.messages.map(\.content.text) == ["1"])
            let combined = retry.prepending(before: held.rows)
            #expect(combined.map(\.content.text) == (1...151).map { "\($0)" })
            #expect(Set(combined.compactMap(\.id)).count == combined.count)
        }

        // 1B: Mid-catchUp compaction between Round 1 and Round 2:
        // Held = [1]. Server has 225 rows (1...225). Round 0 (`limit=24, offset=0`) returns 202...225,
        // Round 1 (`limit=200, offset=24`) returns 2...201, then server compacts + adds 1 row so
        // Round 2 (`offset=224`) returns `[226,227,228]` (messages 1,2,3). Must detect drift and
        // restart from offset 0 cleanly without duplicating messages 2 and 3.
        do {
            var chat = CompactedChat(rows: 225)
            let held = chat.page(1, offset: 224).messages // row 1 only
            var fetchCount = 0
            let caught = await SessionTranscript.catchUp(holding: { held }) { limit, offset in
                fetchCount += 1
                let page = chat.page(limit, offset: offset)
                if fetchCount == 2 {
                    chat.compact()
                    chat.add(1) // 227 rows: [226, 227, 228, 4...205, 230...249, 229, 250]
                }
                return page
            }
            #expect(caught != nil)
            let texts = caught!.messages.map(\.content.text)
            #expect(texts.prefix(5) == ["1", "2", "3", "4", "5"])
            #expect(Set(caught!.messages.compactMap(\.id)).count == caught!.messages.count)
        }
    }
}
