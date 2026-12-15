import HermesKit
import SwiftUI

/// Search (`docs/search.md`): chats found by what was said in them, for the chat list (iPhone), the
/// sidebar (iPad, Mac ⌥⌘F) and the ⌘K palette (Mac). One per gateway workspace.
///
/// Full text needs Bot Mode: `GET /api/sessions/search` lives on the `hermes serve` dashboard, not
/// on the API server the chat list comes from. Without it, and offline, chats match by title only.
@MainActor
@Observable
final class ChatSearch {
    enum Filter: String, CaseIterable, Identifiable {
        case all, chats, bots, tasks
        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: String(localized: "All")
            case .chats: String(localized: "Chats")
            case .bots: String(localized: "Bots")
            case .tasks: String(localized: "Tasks")
            }
        }
    }

    /// Where results came from.
    enum Reach: Equatable {
        /// What was said, on the gateway.
        case fullText
        /// Offline: the chats saved on this device, by title.
        case savedTitles
        /// No Bot Mode: the gateway's chats, by title.
        case titlesOnly
        /// Titles that match, shown while the gateway searches what was said.
        case titlesFirst
    }

    /// One chat found.
    struct Hit: Identifiable, Hashable {
        let result: SessionSearchResult
        /// The Bot whose chats it was found in (the face shown under it).
        var botName: String?
        var id: String { result.id }
    }

    @ObservationIgnored private weak var workspace: BotWorkspace?

    /// What's typed. Each change waits 250 ms, then searches; the request before it is cancelled.
    var query = "" {
        didSet { if query != oldValue { schedule() } }
    }

    var filter: Filter = .all {
        didSet { if filter != oldValue { schedule(after: .zero) } }
    }

    private(set) var hits: [Hit] = []
    /// The query the shown results are for. While the next ones load, these stay, dimmed.
    private(set) var shownQuery = ""
    private(set) var isLoading = false
    private(set) var reach: Reach = .fullText
    private(set) var failure: String?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastAnnouncement = Date.distantPast

    init(workspace: BotWorkspace) {
        self.workspace = workspace
    }

    var isActive: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// "4 chats mention “reconnect”".
    var countLine: String? {
        guard !shownQuery.isEmpty, !hits.isEmpty else { return nil }
        let quoted = "“\(shownQuery)”"
        if reach != .fullText {
            return hits.count == 1 ? String(localized: "1 chat title has \(quoted)") : String(localized: "\(hits.count) chat titles have \(quoted)")
        }
        return hits.count == 1 ? String(localized: "1 chat mentions \(quoted)") : String(localized: "\(hits.count) chats mention \(quoted)")
    }

    /// What's shown is for another query than the one typed (dimmed while the search for it runs).
    var showsEarlierQuery: Bool {
        !shownQuery.isEmpty && shownQuery != query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The most the gateway returns in one search (`min(limit, 100)`). It over-fetches five messages
    /// per result before folding them, so this makes it look as deep as it can: at 40 a common word
    /// only reached back two weeks (`docs/search.md` §1).
    static let resultLimit = 100

    /// The snippet as the row draws it: marked by the gateway, or, when it sent a plain excerpt (its
    /// CJK substring route), the words typed in (`docs/search.md` §1).
    func runs(of hit: Hit) -> [SnippetRun] {
        hit.result.runs(for: shownQuery)
    }

    /// Nothing found for a finished search.
    var isEmpty: Bool { !isLoading && !shownQuery.isEmpty && hits.isEmpty && failure == nil }

    func clear() {
        query = ""
        filter = .all
    }

    // MARK: Searching

    private func schedule(after delay: Duration = .milliseconds(250)) {
        task?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            hits = []
            shownQuery = ""
            isLoading = false
            failure = nil
            return
        }
        isLoading = true
        task = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            await self?.run(text)
        }
    }

    /// Searches again now (pull to refresh, the gateway came back).
    func refresh() {
        schedule(after: .zero)
    }

    /// Selected profile switched (`F-P1-5`): immediately re-run an active search against the new
    /// profile and discard any in-flight results for the previous profile.
    func profileChanged() {
        if filter == .bots, !searchesSelectedBot {
            filter = .all
            return
        }
        if isActive {
            schedule(after: .zero)
        } else {
            task?.cancel()
            hits = []
            shownQuery = ""
            isLoading = false
            failure = nil
        }
    }

    /// Whether the selected profile is a visible, non-default Bot the Bots filter can search.
    private var searchesSelectedBot: Bool {
        guard let workspace, let roster = workspace.roster else { return false }
        return SessionSearch.botProfile(named: workspace.selectedProfile, in: roster.visibleBots, home: workspace.bot.profileName) != nil
    }

    private func run(_ text: String) async {
        guard let workspace else { return }
        let filter = filter
        let selectedProfile = workspace.selectedProfile
        var found: [Hit] = []
        var reach = Reach.fullText
        var failure: String?
        if let roster = workspace.roster, roster.isConnected, workspace.connection.isOnline {
            // Titles that match show while the gateway searches what was said, from the list this
            // device has: only if it hasn't answered in 0.4 s (a busy Mac takes its time), so a
            // quick search doesn't show one list and then another.
            let titles = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled,
                      text == self.query.trimmingCharacters(in: .whitespacesAndNewlines),
                      workspace.selectedProfile == selectedProfile else { return }
                let matches = Self.titleHits(text, filter: filter, profile: selectedProfile, in: workspace)
                guard !matches.isEmpty else { return }
                withAnimation(.smooth(duration: 0.2)) {
                    self.hits = matches
                    self.shownQuery = text
                    self.reach = .titlesFirst
                    self.failure = nil
                }
            }
            defer { titles.cancel() }
            do {
                found = try await fullText(text, filter: filter, selectedProfile: selectedProfile, roster: roster, workspace: workspace)
                titles.cancel()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, workspace.selectedProfile == selectedProfile else { return }
                // Titles still match: show them, and say why that's all (`docs/setup.md` §4.7).
                failure = String(localized: "Couldn't search what was said (\(error.localizedDescription)). Showing titles that match.")
                found = Self.titleHits(text, filter: filter, profile: selectedProfile, in: workspace)
            }
        } else {
            reach = workspace.connection.isOnline ? .titlesOnly : .savedTitles
            found = Self.titleHits(text, filter: filter, profile: selectedProfile, in: workspace)
        }
        guard !Task.isCancelled,
              text == query.trimmingCharacters(in: .whitespacesAndNewlines),
              workspace.selectedProfile == selectedProfile else { return }
        withAnimation(.smooth(duration: 0.2)) {
            hits = found
            shownQuery = text
            self.reach = reach
            self.failure = failure
            isLoading = false
        }
        announce()
    }

    /// Chats whose title matches within `profile`, from the list the app has: the selected profile
    /// for every filter, and the selected Bot only for Bots (`docs/search.md` §2). Scheduled runs
    /// are found only under Tasks: they aren't chats, and the list keeps them apart (`docs/inbox.md` §5).
    private static func titleHits(_ text: String, filter: Filter, profile: String, in workspace: BotWorkspace) -> [Hit] {
        let home = workspace.bot.profileName
        let botName: String?
        switch filter {
        case .bots:
            guard let roster = workspace.roster,
                  let bot = SessionSearch.botProfile(named: profile, in: roster.visibleBots, home: home) else { return [] }
            botName = bot.name
        default:
            botName = nil
        }
        let listed = filter == .tasks ? workspace.allSessions.filter(\.isScheduledRun) : workspace.sessions
        return SessionSearch.titleMatches(text, in: listed, profile: profile, home: home)
            .map { session in
                Hit(result: SessionSearchResult(
                    sessionID: session.id, lineageRoot: session.lineageRootID, title: session.title, preview: session.listPreview,
                    snippet: session.listPreview ?? "", source: session.source, model: session.model,
                    sessionStarted: session.startedAt, lastActive: session.lastActive, archived: session.archived,
                    profile: ProfileRows.profileName(of: session, home: home)
                ), botName: botName)
            }
    }

    /// The gateway's search, scoped to `selectedProfile` (`F-P1-5`): every filter asks for one
    /// profile, never across profiles. Bots searches the selected profile only when it is a
    /// visible, non-default Bot, and then only that Bot (`docs/search.md` §2). Only Tasks finds
    /// scheduled runs; every other filter leaves them out.
    ///
    /// The gateway over-fetches five messages per result and stops at the newest ones, so its window
    /// (500 messages at 100, 200 at 40) decides how far back a common word can be found: a chat that
    /// says it many times eats the window and older chats never appear (`docs/search.md` §2). Ask
    /// for the gateway's maximum, then show what it returns.
    private func fullText(_ text: String, filter: Filter, selectedProfile: String, roster: BotRoster, workspace: BotWorkspace) async throws -> [Hit] {
        let home = workspace.bot.profileName
        let profile: String? = workspace.isHomeProfile(named: selectedProfile) ? home : selectedProfile
        let limit = Self.resultLimit
        var found: [Hit] = []
        switch filter {
        case .chats:
            found = SessionSearch.said(try await roster.searchSessions(text, limit: limit, profile: profile, sources: [], excludeSources: [SessionSearch.taskSource]))
                .map { Hit(result: $0) }
        case .tasks:
            found = ScheduledRuns.shown(SessionSearch.said(try await roster.searchSessions(text, limit: limit, profile: profile, sources: [SessionSearch.taskSource], excludeSources: [])))
                .map { Hit(result: $0) }
        case .bots:
            if let bot = SessionSearch.botProfile(named: selectedProfile, in: roster.visibleBots, home: home) {
                let results = try await roster.searchSessions(text, limit: limit, profile: bot.name, sources: [],
                                                              excludeSources: [SessionSearch.taskSource])
                found = SessionSearch.said(results).map { Hit(result: $0, botName: bot.name) }
            }
        case .all:
            found = SessionSearch.said(try await roster.searchSessions(text, limit: limit, profile: profile, sources: [], excludeSources: [SessionSearch.taskSource]))
                .map { Hit(result: $0) }
            found = RowTime.ordered(found, pinned: { _ in false }) { self.time(of: $0) }
        }
        return found
    }

    /// The count line, read out when results change, at most once a second.
    private func announce() {
        guard let line = isEmpty ? String(localized: "No chats mention “\(shownQuery)”") : countLine,
              Date.now.timeIntervalSince(lastAnnouncement) >= 1 else { return }
        lastAnnouncement = .now
        AccessibilityNotification.Announcement(line).post()
    }

    // MARK: Its time

    /// The time a result shows and sorts by (`docs/search.md` §2): the row's time for a chat the
    /// app lists (the chat list, a Bot's chat), else when the chat started.
    func time(of hit: Hit) -> Date? {
        hit.result.time(row: workspace.flatMap { rowTime(of: hit, in: $0) })
    }

    private func rowTime(of hit: Hit, in workspace: BotWorkspace) -> Date? {
        let result = hit.result
        if let botName = hit.botName {
            // A Bot's result opens its Bot Chat, but only the Bot Chat itself has the Bot's row time.
            guard let roster = workspace.roster, let bot = roster.bot(named: botName), let chat = bot.canonicalSession,
                  [chat.id, chat.resolvedID].contains(result.sessionID) || result.lineageRoot == chat.id else { return nil }
            return roster.rowTime(for: bot)
        }
        let keys = result.rowKeys(home: workspace.bot.profileName)
        if let session = keys.lazy.compactMap(workspace.session(forKey:)).first {
            return workspace.rowTime(session)
        }
        return nil
    }

    // MARK: Where a chat lives

    enum Place {
        case bot(BotProfile, BotAppearance)
        case task(name: String)
        /// Settled (Hermes' archived): the row is a shade quieter (`docs/inbox.md` §2a).
        case settled

        var isSettled: Bool {
            if case .settled = self { true } else { false }
        }
    }

    /// The Bot's face, the task it ran for, or Settled.
    func place(of hit: Hit) -> Place? {
        guard let workspace else { return nil }
        if let botName = hit.botName, let roster = workspace.roster, let bot = roster.bot(named: botName) {
            return .bot(bot, roster.appearance(for: bot))
        }
        if hit.result.isTaskRun {
            return .task(name: hit.result.title ?? String(localized: "Task"))
        }
        // Hermes says archived, unless the list here already has it back (un-settled since).
        let key = hit.result.rowKey(home: workspace.bot.profileName)
        if workspace.isSettled(key)
            || (hit.result.archived && workspace.session(forKey: key)?.archived != false) {
            return .settled
        }
        return nil
    }
}
