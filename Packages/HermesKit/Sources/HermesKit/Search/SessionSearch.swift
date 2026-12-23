import Foundation

// Search (`docs/search.md`): chats found by what was said in them, not only by title.
// `GET /api/sessions/search` on the `hermes serve` dashboard (`hermes_cli/web_routers/sessions.py`,
// `hermes_state_search.py`). The API server has no search; without Bot Mode only titles can be
// matched (`TitleSearch`).

/// One chat a search found. Compressed segments are folded into one (`lineage_root`); branches
/// stay separate.
public struct SessionSearchResult: Identifiable, Hashable, Sendable {
    /// The live chat to open: the newest segment of a compressed chat.
    public var sessionID: String
    /// The first segment, which stays the same as the chat is compressed.
    public var lineageRoot: String?
    public var title: String?
    public var preview: String?
    /// About 40 tokens around the match, with matched words between `>>>` and `<<<`.
    public var snippet: String
    /// Who wrote the matched message: `user`, `assistant`, or nil for an ID or title match.
    public var role: String?
    /// Where the chat came from: `api_server`, `cli`, `telegram`, `cron`…
    public var source: String?
    public var model: String?
    public var sessionStarted: Date?
    /// Hermes' activity for the chat (its session row's `last_active`): it moves with heartbeats
    /// and compaction, so it's never the time a result shows (`time(row:)`).
    public var lastActive: Date?
    public var messageCount: Int
    public var archived: Bool
    /// The profile it was found in (a Bot's, or `default`).
    public var profile: String?

    public var id: String { "\(profile ?? "default")|\(lineageRoot ?? sessionID)" }

    /// The time a result shows and sorts by (`docs/search.md` §2): the chat's row time when the app
    /// lists the chat (`RowTime`), else when the chat started. Hermes' search doesn't say when the
    /// matched message was written, and its `last_active` moves for more than messages.
    public func time(row: Date?) -> Date? { row ?? sessionStarted }

    /// A scheduled task's run (`source == "cron"`, as Hermes stores them).
    public var isTaskRun: Bool { source == SessionSearch.taskSource }

    public init(sessionID: String, lineageRoot: String? = nil, title: String? = nil, preview: String? = nil, snippet: String = "",
                role: String? = nil, source: String? = nil, model: String? = nil, sessionStarted: Date? = nil,
                lastActive: Date? = nil, messageCount: Int = 0, archived: Bool = false, profile: String? = nil) {
        self.sessionID = sessionID
        self.lineageRoot = lineageRoot
        self.title = title
        self.preview = preview
        self.snippet = snippet
        self.role = role
        self.source = source
        self.model = model
        self.sessionStarted = sessionStarted
        self.lastActive = lastActive
        self.messageCount = messageCount
        self.archived = archived
        self.profile = profile
    }

    init?(json: JSONValue) {
        guard let id = json["session_id"]?.stringValue ?? json["id"]?.stringValue, !id.isEmpty else { return nil }
        self.init(
            sessionID: id,
            lineageRoot: json["lineage_root"]?.stringValue,
            title: json["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            // The first message as Hermes previews it, without its photos' lines (``StoredImages``).
            preview: json["preview"]?.stringValue.map(StoredImages.preview),
            snippet: json["snippet"]?.stringValue ?? "",
            role: json["role"]?.stringValue,
            source: json["source"]?.stringValue,
            model: json["model"]?.stringValue,
            sessionStarted: Self.date(json["session_started"] ?? json["started_at"]),
            lastActive: Self.date(json["last_active"]),
            messageCount: json["message_count"]?.truncatedIntValue ?? 0,
            archived: json["archived"]?.boolValue ?? false,
            profile: json["profile"]?.stringValue
        )
    }

    /// Epoch seconds, or an ISO string.
    static func date(_ value: JSONValue?) -> Date? {
        if let seconds = value?.doubleValue { return HermesDate.fromEpoch(seconds) }
        return HermesDate.fromISO(value?.stringValue)
    }

    /// The snippet as plain and matched runs, markers removed.
    public var snippetRuns: [SnippetRun] { SnippetRun.parse(snippet) }

    /// Whether the gateway marked the matched words itself (`>>>`/`<<<`).
    public var snippetIsMarked: Bool { snippet.contains(">>>") || snippet.contains("<<<") }

    /// The match is in tool output (a file a tool wrote, a command's log) rather than in something
    /// said: the chat never draws those rows (`docs/search.md` §2).
    public var isToolOutput: Bool { role == "tool" }

    /// The snippet as runs, with the words the search matched marked. The gateway marks them on
    /// its FTS and trigram routes; its CJK substring route (a one- or two-character word goes
    /// through a LIKE scan) sends a plain excerpt instead, so the words typed in are marked here and
    /// the result still reads as a match and lands on its message (`docs/search.md` §1).
    public func runs(for query: String) -> [SnippetRun] {
        if snippetIsMarked { return snippetRuns }
        return SnippetRun.marking(SnippetRun.plain(snippet), words: SessionSearch.words(of: query))
    }

    /// The words the search matched, for finding the message in the chat.
    public var matchedWords: [String] { SearchFocus.matchedWords(in: snippetRuns) }

    /// A profile can own many chats. Only its registered Bot Chat uses the Bot screen.
    public func matchesBotChat(_ chat: BotSessionRef?) -> Bool {
        guard let chat else { return false }
        return sessionID == chat.id || sessionID == chat.resolvedID || lineageRoot == chat.id
    }

    /// The result's profile with the gateway's own normalized to nil: the profile its row key
    /// carries (`ProfileRowKey`). A home result stays untagged, whichever name the gateway uses.
    public func foreignProfile(home: String?) -> String? {
        guard let profile, !profile.isEmpty, !ProfileRows.isHome(profile, home: home) else { return nil }
        return profile
    }

    /// The key of the row this result opens: its lineage root when it has one, else its live
    /// session, under the profile it was found in.
    public func rowKey(home: String?) -> String {
        ProfileRowKey.key(profile: foreignProfile(home: home), lineageID: lineageRoot ?? sessionID)
    }

    /// The row keys that can name this result in the chat list or the selection: its lineage
    /// root and its live session, both under the result's own profile. Never the bare ids, which
    /// another profile's chat with the same id could share.
    public func rowKeys(home: String?) -> [String] {
        let profile = foreignProfile(home: home)
        var keys: [String] = []
        for id in [lineageRoot, sessionID].compactMap({ $0 }) {
            let key = ProfileRowKey.key(profile: profile, lineageID: id)
            if !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// The row for a result the list doesn't have yet, keyed under the result's own profile so
    /// opening it lands on that profile's chat and keeps its settled state.
    public func session(home: String?) -> HermesSession {
        var session = HermesSession(
            id: sessionID,
            source: source,
            title: title,
            startedAt: sessionStarted,
            lastActive: lastActive ?? sessionStarted
        )
        session.lineageRootID = lineageRoot
        session.archived = archived
        session.profile = profile
        session.keyProfile = foreignProfile(home: home)
        return session
    }
}

/// Part of a snippet: matched words (between `>>>` and `<<<`) or the text around them.
public struct SnippetRun: Hashable, Sendable {
    public var text: String
    public var isMatch: Bool

    public init(text: String, isMatch: Bool) {
        self.text = text
        self.isMatch = isMatch
    }

    /// Splits on the markers and drops them; a marker left open runs to the end. Markers never
    /// survive, even unbalanced ones.
    public static func parse(_ snippet: String) -> [SnippetRun] {
        var runs: [SnippetRun] = []
        var rest = Substring(snippet)
        var matching = false
        while !rest.isEmpty {
            let marker = matching ? "<<<" : ">>>"
            if let range = rest.range(of: marker) {
                let text = String(rest[..<range.lowerBound])
                if !text.isEmpty { runs.append(SnippetRun(text: text, isMatch: matching)) }
                rest = rest[range.upperBound...]
                matching.toggle()
            } else {
                runs.append(SnippetRun(text: String(rest), isMatch: matching))
                rest = ""
            }
        }
        // A stray closing marker in plain text, or an opening one inside a match.
        return runs.compactMap { run in
            let text = run.text.replacingOccurrences(of: ">>>", with: "").replacingOccurrences(of: "<<<", with: "")
            return text.isEmpty ? nil : SnippetRun(text: text, isMatch: run.isMatch)
        }
    }

    /// The snippet with the markers removed.
    public static func plain(_ snippet: String) -> String {
        parse(snippet).map(\.text).joined()
    }

    /// `text` with each of `words` marked: how a snippet the gateway sent without markers (its CJK
    /// substring route) is drawn. Matches ignore case and accents, the longest word first so
    /// "reconnect" marks before "reconn" can; a word nowhere in the text marks nothing.
    public static func marking(_ text: String, words: [String]) -> [SnippetRun] {
        guard !text.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        for word in words.sorted(by: { $0.count > $1.count }) where !word.isEmpty {
            var search = text.startIndex..<text.endIndex
            while let found = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: search) {
                if !ranges.contains(where: { $0.overlaps(found) }) { ranges.append(found) }
                guard found.upperBound < text.endIndex else { break }
                search = found.upperBound..<text.endIndex
            }
        }
        guard !ranges.isEmpty else { return [SnippetRun(text: text, isMatch: false)] }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var runs: [SnippetRun] = []
        var cursor = text.startIndex
        for range in ranges {
            if range.lowerBound > cursor {
                runs.append(SnippetRun(text: String(text[cursor..<range.lowerBound]), isMatch: false))
            }
            runs.append(SnippetRun(text: String(text[range]), isMatch: true))
            cursor = range.upperBound
        }
        if cursor < text.endIndex { runs.append(SnippetRun(text: String(text[cursor...]), isMatch: false)) }
        return runs
    }
}

public enum SessionSearch {
    /// How Hermes marks a scheduled task's runs (`cron/scheduler_delivery.py`, and the live store).
    public static let taskSource = "cron"
    /// The API server's own default: at most this many results.
    public static let defaultLimit = 20

    /// The words a query searches: split on whitespace, quotes dropped, a quoted phrase kept whole
    /// (as the gateway matches it).
    public static func words(of query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            .filter { !$0.isEmpty }
    }

    /// What a search found, without the hits whose matched message is tool output. The chat never
    /// draws tool rows, so a result about a file a tool wrote reads as noise (`docs/search.md` §2).
    public static func said(_ results: [SessionSearchResult]) -> [SessionSearchResult] {
        results.filter { !$0.isToolOutput }
    }

    /// The Bots an All or Bots search looks in (`docs/search.md` §2): the roster's visible Bots
    /// except the gateway's own profile, once each in roster order. A home with no other Bot has
    /// nothing for the Bots filter to search.
    public static func botProfiles(in bots: [BotProfile], home: String?) -> [BotProfile] {
        var seen = Set<String>()
        return bots.filter { bot in
            !bot.name.isEmpty
                && !bot.isDefault
                && !ProfileRows.isHome(bot.name, isDefault: bot.isDefault, home: home)
                && seen.insert(bot.name).inserted
        }
    }

    /// One search per Bot in parallel (`docs/search.md` §2), keeping each Bot's name beside its
    /// results. A Bot that fails is left out when another answers; when every Bot fails the first
    /// error is thrown, so a failed search never looks like an empty one. Cancellation is always
    /// thrown, never turned into an empty result.
    public static func searchBots(
        _ bots: [BotProfile],
        using search: @escaping @Sendable (String) async throws -> [SessionSearchResult]
    ) async throws -> [(bot: String, results: [SessionSearchResult])] {
        let found = try await searchInParallel(bots.map(\.name), using: search)
        return found.map { (bot: $0.source, results: $0.results) }
    }

    /// All's search (`docs/search.md` §2): the gateway's own profile and every visible Bot, in
    /// parallel. Each source that answers is kept; a source that fails is left out while another
    /// answers, and the first error is thrown only when every source fails, so a failed search never
    /// looks like an empty one. Cancellation is always thrown, never turned into an empty result.
    public static func searchAll(
        home: @escaping @Sendable () async throws -> [SessionSearchResult],
        bots: [BotProfile],
        botSearch: @escaping @Sendable (String) async throws -> [SessionSearchResult]
    ) async throws -> [(bot: String?, results: [SessionSearchResult])] {
        enum Source: Sendable {
            case home
            case bot(String)
        }
        let sources: [Source] = [.home] + bots.map { .bot($0.name) }
        let found = try await searchInParallel(sources) { source in
            switch source {
            case .home: try await home()
            case .bot(let name): try await botSearch(name)
            }
        }
        return found.map { item in
            switch item.source {
            case .home: (bot: nil, results: item.results)
            case .bot(let name): (bot: name, results: item.results)
            }
        }
    }

    /// One search per source in parallel, keeping each source beside its results. A source that
    /// fails is left out when another answers; when every source fails the first error is thrown.
    /// Cancellation is always thrown, never turned into an empty result.
    private static func searchInParallel<Source: Sendable>(
        _ sources: [Source],
        using search: @escaping @Sendable (Source) async throws -> [SessionSearchResult]
    ) async throws -> [(source: Source, results: [SessionSearchResult])] {
        try Task.checkCancellation()
        guard !sources.isEmpty else { return [] }
        let found = try await withThrowingTaskGroup(of: (Source, Result<[SessionSearchResult], any Error>).self) { group in
            for source in sources {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let results = try await search(source)
                        try Task.checkCancellation()
                        return (source, .success(results))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        return (source, .failure(error))
                    }
                }
            }
            var found: [(Source, [SessionSearchResult])] = []
            var firstFailure: (any Error)?
            for try await (source, result) in group {
                switch result {
                case .success(let results):
                    found.append((source, results))
                case .failure(let error):
                    if firstFailure == nil { firstFailure = error }
                }
            }
            try Task.checkCancellation()
            if found.isEmpty, let firstFailure { throw firstFailure }
            return found
        }
        return found.map { (source: $0.0, results: $0.1) }
    }

    /// Chats whose title matches every word of `query` (prefix match, case and diacritics
    /// ignored), scoped to `profiles`.
    public static func titleMatches(
        _ query: String,
        in sessions: [HermesSession],
        profiles: Set<String>,
        home: String?
    ) -> [HermesSession] {
        let scoped = sessions.filter { profiles.contains(ProfileRows.profileName(of: $0, home: home)) }
        return titleMatches(query, in: scoped)
    }

    /// Chats whose title matches every word of `query` (prefix match, case and diacritics
    /// ignored), scoped to `profile`.
    public static func titleMatches(
        _ query: String,
        in sessions: [HermesSession],
        profile: String,
        home: String?
    ) -> [HermesSession] {
        titleMatches(query, in: sessions, profiles: [profile], home: home)
    }

    /// Chats whose title matches every word of `query` (prefix match, case and diacritics
    /// ignored). For offline and gateways without Bot Mode.
    public static func titleMatches(_ query: String, in sessions: [HermesSession]) -> [HermesSession] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        return sessions.filter { session in
            let title = (session.title ?? session.listPreview ?? "")
            let titleWords = title.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            return words.allSatisfy { word in
                titleWords.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil }
                    || title.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }
}

/// Where an opened search result lands: the first message with the snippet's words.
public struct SearchFocus: Equatable, Sendable {
    public let id = UUID()
    /// The matched words, as the snippet highlighted them.
    public let words: [String]
    /// A few words around the first match, to tell apart messages that share the words.
    public let phrase: String

    public init(words: [String], phrase: String) {
        self.words = words
        self.phrase = phrase
    }

    public init(result: SessionSearchResult, query: String? = nil) {
        let runs = query.map { result.runs(for: $0) } ?? result.snippetRuns
        var phrase = ""
        // Only a snippet the gateway marked has its message's own words around the match. A plain
        // excerpt is a window into any row, tool output included, so its words (the query's) are the
        // anchor: a phrase from it would send the app through older pages for nothing.
        if result.snippetIsMarked, let index = runs.firstIndex(where: \.isMatch) {
            // Two words either side of the first match, in the snippet's plain text: across the
            // runs, so a snippet that marks every word ("Step", "38", …) still gives "Step 38: check",
            // not "Step" alone, which every message of the chat had.
            let text = runs.map(\.text).joined().replacingOccurrences(of: "…", with: " ")
            let before = runs[..<index].map(\.text).joined().replacingOccurrences(of: "…", with: " ")
            let words = text.split(whereSeparator: \.isWhitespace)
            let wordsBefore = before.split(whereSeparator: \.isWhitespace).count
            // A match inside a word (no space before it) is part of the last word before it.
            let match = before.last?.isWhitespace ?? true ? wordsBefore : max(0, wordsBefore - 1)
            phrase = words[max(0, match - 2)..<min(words.count, match + 3)].joined(separator: " ")
        }
        self.init(words: Self.matchedWords(in: runs), phrase: phrase.trimmingCharacters(in: .whitespaces))
    }

    /// The words highlighted in `runs`, in order, each once.
    public static func matchedWords(in runs: [SnippetRun]) -> [String] {
        var seen: [String] = []
        for run in runs where run.isMatch {
            let word = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !word.isEmpty, !seen.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { seen.append(word) }
        }
        return seen
    }

    /// What a row says: the person's message, or the reply and what Hermes said between steps.
    public static func text(of item: TranscriptItem) -> String? {
        switch item {
        case .user(let entry): entry.text
        case .assistant(let turn):
            ([turn.answer] + turn.steps.compactMap { step in
                if case .narration(_, let text) = step { text } else { nil }
            }).joined(separator: "\n")
        default: nil
        }
    }

    /// The rows that say `text` (in-chat find), oldest first.
    public static func rows(saying text: String, in items: [TranscriptItem]) -> [TranscriptItem] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return items.filter { item in
            Self.text(of: item)?.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// The first message (oldest first) that has the phrase, or every word when there's no
    /// phrase: the message the result is about. Looked for in earlier pages before settling for
    /// `target(in:)`'s looser matches, which a chat's latest rows often have (a search for "step 38
    /// on node 2" landed on step 48, which says "step", "on", "node" and "2" too).
    public func match(in items: [TranscriptItem]) -> TranscriptItem? {
        let texts = items.compactMap { item in Self.text(of: item).map { (item, $0) } }
        func has(_ needle: String, _ text: String) -> Bool {
            text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        if !phrase.isEmpty {
            return texts.first { has(phrase, $0.1.split(whereSeparator: \.isWhitespace).joined(separator: " ")) }?.0
        }
        guard !words.isEmpty else { return nil }
        return texts.first { text in words.allSatisfy { has($0, text.1) } }?.0
    }

    /// The first message (oldest first) that has the phrase, else all the words, else any of them.
    public func target(in items: [TranscriptItem]) -> TranscriptItem? {
        let texts = items.compactMap { item in Self.text(of: item).map { (item, $0) } }
        func has(_ needle: String, _ text: String) -> Bool {
            text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        if !phrase.isEmpty, let hit = texts.first(where: { has(phrase, normalized($0.1)) }) { return hit.0 }
        guard !words.isEmpty else { return nil }
        if let hit = texts.first(where: { text in words.allSatisfy { has($0, text.1) } }) { return hit.0 }
        return texts.first(where: { text in words.contains { has($0, text.1) } })?.0
    }
}
