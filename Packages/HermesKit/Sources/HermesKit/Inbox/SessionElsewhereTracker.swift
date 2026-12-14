import Foundation

/// Tracks ordinary detached sessions (`oneshot`, `cron`, `tool`, `kanban`) whose turns run outside
/// Hermes's `SessionAuthority` live entries and therefore never appear in `session.active_list`
/// (`docs/inbox.md` §2).
///
/// Mirrors `BotRoster.runningElsewhere` for regular sessions without creating `ConversationModel`s:
/// - Restricts candidate reads to recent, non-archived, un-ended detached-source sessions within
///   `activeWindow` (20 minutes), capped at `maxCandidates` newest-first so polling never bloats.
/// - Deduplicates idle candidates by tip (`id|messageCount|activityDate`) so unchanged sessions cost
///   zero repeat requests, while re-checking currently working sessions on the 5 s cadence so tool
///   steps and reply completion converge promptly even before the session list refreshes.
/// - Drops active state and clears the tip on read failure so a row never gets stuck in Working.
public struct SessionElsewhereTracker: Equatable, Sendable {
    /// One detached session currently inferred to be working from its stored tail rows.
    public struct ActiveEntry: Equatable, Sendable {
        public var turn: ElsewhereTurn
        /// When the transcript tail request was **sent**, paired with `ActiveSessionsRoster.mergeLine`
        /// so a locally finished turn never flickers back to Working from an older read.
        public var sentAt: Date
        /// When this inferred turn expires without a newer stored row (`ElsewhereTurn.expiresAt`).
        public var expiresAt: Date?

        public init(turn: ElsewhereTurn, sentAt: Date, expiresAt: Date? = nil) {
            self.turn = turn
            self.sentAt = sentAt
            self.expiresAt = expiresAt
        }
    }

    /// Upstream Hermes internal/detached session sources (`INTERNAL_LISTING_SOURCES` = `kanban`,
    /// `tool`, `oneshot`, plus scheduler `cron`) that run outside `session.active_list`.
    public static let detachedSources: Set<String> = ["oneshot", "cron", "tool", "kanban"]

    /// Maximum age of a candidate's latest activity: matches `TranscriptBuilder.midTurnStaleAfter`
    /// (20 minutes), beyond which `ElsewhereTurn.of` can never report an active turn.
    public static let activeWindow: TimeInterval = TranscriptBuilder.midTurnStaleAfter

    /// Hard upper bound on candidates inspected per poll sweep, newest first.
    public static let maxCandidates = 12

    /// Number of newest stored messages to fetch per candidate tail read (same as `BotRoster`).
    public static let tailLimit = 12

    public private(set) var active: [String: ActiveEntry] = [:]
    private var tips: [String: String] = [:]

    public init() {}

    public var hasActive: Bool { !active.isEmpty }

    public static func isDetachedSource(_ source: String?) -> Bool {
        guard let normalized = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return false }
        return detachedSources.contains(normalized)
    }

    /// Whether `session` is eligible for detached elsewhere-turn inspection at `now`.
    public static func isEligible(_ session: HermesSession, now: Date = .now) -> Bool {
        guard isDetachedSource(session.source), !session.archived else { return false }
        guard let activeDate = session.lastActive ?? session.startedAt else { return false }
        if let endedAt = session.endedAt, endedAt >= activeDate.addingTimeInterval(-1) {
            return false
        }
        return now.timeIntervalSince(activeDate) < activeWindow
    }

    /// Bounded, newest-first candidate list for one poll sweep.
    public static func candidates(
        from sessions: [HermesSession],
        now: Date = .now,
        limit: Int = maxCandidates
    ) -> [HermesSession] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var eligible: [HermesSession] = []
        for session in sessions where isEligible(session, now: now) {
            if seen.insert(session.stableID).inserted {
                eligible.append(session)
            }
        }
        eligible.sort { lhs, rhs in
            if lhs.activityDate != rhs.activityDate { return lhs.activityDate > rhs.activityDate }
            return lhs.stableID < rhs.stableID
        }
        if eligible.count > limit {
            return Array(eligible.prefix(limit))
        }
        return eligible
    }

    /// Deduplication fingerprint for an idle candidate's list row.
    public static func tip(for session: HermesSession) -> String {
        let stamp = (session.lastActive ?? session.startedAt)?.timeIntervalSince1970 ?? 0
        return "\(session.id)|\(session.messageCount ?? -1)|\(stamp)"
    }

    /// Whether `session` should have its tail fetched on this poll.
    ///
    /// - Skips sessions already covered by `session.active_list` or an attached locally working chat.
    /// - Always re-reads sessions currently marked Working so tool progress, reply landing, and
    ///   timeout converge within one poll cycle even before the session list refreshes.
    /// - Deduplicates idle candidates by `tip(for:)`.
    public func needsRead(for session: HermesSession, coveredKeys: Set<String> = []) -> Bool {
        let key = session.stableID
        if coveredKeys.contains(key) { return false }
        if active[key] != nil { return true }
        return tips[key] != Self.tip(for: session)
    }

    /// Records a completed tail read for `session`. Returns whether `active` changed.
    @discardableResult
    public mutating func recordRead(
        for session: HermesSession,
        messages: [SessionMessage],
        sentAt: Date,
        now: Date = .now,
        settledAt: Int? = nil
    ) -> Bool {
        let key = session.stableID
        tips[key] = Self.tip(for: session)
        let before = active[key]
        if let turn = ElsewhereTurn.of(messages, now: now, settledAt: settledAt, allowsPlainUserPrompt: true) {
            let expiresAt = ElsewhereTurn.expiresAt(for: messages, now: now, allowsPlainUserPrompt: true)
            let next = ActiveEntry(turn: turn, sentAt: sentAt, expiresAt: expiresAt)
            active[key] = next
            return before != next
        } else {
            active.removeValue(forKey: key)
            return before != nil
        }
    }

    /// Falls back on a failed tail read: clears any active Working state so the row never stays
    /// stuck in Working, and drops its cached tip so the next poll retries cleanly.
    @discardableResult
    public mutating func recordFailure(for key: String) -> Bool {
        tips.removeValue(forKey: key)
        return active.removeValue(forKey: key) != nil
    }

    /// Prunes entries for sessions that aged out, archived, ended, disappeared, expired locally, or
    /// are now covered by `session.active_list` / local attached turns. Returns whether `active` changed.
    @discardableResult
    public mutating func prune(
        keeping sessions: [HermesSession],
        coveredKeys: Set<String> = [],
        now: Date = .now
    ) -> Bool {
        let kept = Set(Self.candidates(from: sessions, now: now).map(\.stableID))
        tips = tips.filter { kept.contains($0.key) }
        let before = active
        active = active.filter { key, entry in
            guard kept.contains(key), !coveredKeys.contains(key) else { return false }
            if let expiresAt = entry.expiresAt, now >= expiresAt { return false }
            return true
        }
        return active != before
    }

    /// Clears all tracked entries and tips (e.g. workspace reset).
    @discardableResult
    public mutating func clearAll() -> Bool {
        let hadActive = !active.isEmpty
        active.removeAll()
        tips.removeAll()
        return hadActive
    }

    /// Resolves currently non-expired detached turns into `ActiveSessionsRoster.ResolvedLine` entries.
    public func resolvedLines(now: Date = .now) -> [String: ActiveSessionsRoster.ResolvedLine] {
        var out: [String: ActiveSessionsRoster.ResolvedLine] = [:]
        for (key, entry) in active {
            if let expiresAt = entry.expiresAt, now >= expiresAt { continue }
            out[key] = ActiveSessionsRoster.ResolvedLine(
                line: Self.activityLine(for: entry.turn),
                sentAt: entry.sentAt
            )
        }
        return out
    }

    /// Converts an inferred `ElsewhereTurn` into its sidebar `ActivityLine`: open tool call when
    /// one is running, otherwise `.thinking`.
    public static func activityLine(for turn: ElsewhereTurn) -> ActivityLine {
        if let tool = turn.runningTool {
            let descriptor = ToolDescriptor.describe(tool)
            return .tool(symbol: descriptor.symbol, title: descriptor.activeTitle, progress: nil)
        }
        return .thinking
    }
}
