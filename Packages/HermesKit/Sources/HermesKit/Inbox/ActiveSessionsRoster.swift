import Foundation

/// Parsed payload of a gateway `sessions.changed` broadcast (`tui_gateway/contracts/events.py`).
/// Legacy gateways send `{}`; Hermes 1.0 names the affected profile(s) or sets `full_refresh: true`.
public struct SessionsChangedNotice: Equatable, Sendable {
    /// Profiles named in the broadcast (`profiles` and `changes[].profile`). Empty when
    /// `fullRefresh` is true (or on a legacy `{}` payload).
    public var profiles: Set<String>
    /// True when every known profile should be re-read (legacy `{}` payload or explicit
    /// `full_refresh: true`).
    public var fullRefresh: Bool

    public init(profiles: Set<String> = [], fullRefresh: Bool? = nil) {
        let normalized = Set(profiles.compactMap(LiveWorkRoster.normalizedProfile))
        let isFull = fullRefresh ?? normalized.isEmpty
        self.fullRefresh = isFull
        self.profiles = isFull ? [] : normalized
    }

    public init(payload: JSONValue) {
        if payload["full_refresh"]?.boolValue == true {
            self.fullRefresh = true
            self.profiles = []
            return
        }
        var names = Set<String>()
        if case .array(let list)? = payload["profiles"] {
            for item in list {
                if let name = LiveWorkRoster.normalizedProfile(item.stringValue) {
                    names.insert(name)
                }
            }
        }
        if case .array(let changes)? = payload["changes"] {
            for entry in changes {
                if entry["full_refresh"]?.boolValue == true {
                    self.fullRefresh = true
                    self.profiles = []
                    return
                }
                if let name = LiveWorkRoster.normalizedProfile(entry["profile"]?.stringValue) {
                    names.insert(name)
                }
            }
        }
        self.fullRefresh = names.isEmpty
        self.profiles = names
    }

    /// Combines two notices received before a coalesced refresh runs.
    public mutating func merge(_ other: SessionsChangedNotice) {
        if fullRefresh || other.fullRefresh {
            fullRefresh = true
            profiles.removeAll()
        } else {
            profiles.formUnion(other.profiles)
        }
    }
}

/// Workspace-wide `session.active_list` state across profiles (`docs/inbox.md` §2).
///
/// Under Hermes 1.0 Session Authority (`gateway/session_controls.py`), each profile owns its own
/// `SessionAuthority` and `session.active_list` returns only that profile's live sessions. On
/// legacy `tui_gateway`, one call returns every live session in the process. Storing snapshots per
/// profile bucket (or in a single shared bucket on legacy gateways) keeps unopened sessions across
/// every profile live in the sidebar without pre-creating `ConversationModel`s, survives cold
/// launches and brief socket drops, and avoids cross-profile key collisions.
public struct ActiveSessionsRoster: Equatable, Sendable {
    /// Lightweight Bot canonical-session identity for resolving `bot:<name>` inbox keys without
    /// coupling HermesKit to app-layer roster types.
    public struct BotIdentity: Equatable, Hashable, Sendable {
        public var name: String
        public var canonicalID: String?
        public var resolvedID: String?

        public init(name: String, canonicalID: String? = nil, resolvedID: String? = nil) {
            self.name = name
            self.canonicalID = canonicalID
            self.resolvedID = resolvedID
        }

        fileprivate func matches(_ storedID: String) -> Bool {
            canonicalID == storedID || resolvedID == storedID
        }
    }

    /// One profile's (or legacy shared) last successful `session.active_list` read.
    public struct Bucket: Equatable, Sendable {
        /// When the `session.active_list` request was **sent** (not when the response arrived).
        public var at: Date
        /// Raw active session rows returned by the gateway.
        public var sessions: [ActiveSession]
        /// False after a disconnect/reconnect until a fresh read replaces this bucket; last known
        /// rows stay visible meanwhile so brief drops never flicker Working rows back to idle.
        public var verified: Bool

        public init(at: Date, sessions: [ActiveSession], verified: Bool = true) {
            self.at = at
            self.sessions = sessions
            self.verified = verified
        }
    }

    /// One chat's resolved remote activity line paired with when its bucket read was sent.
    public struct ResolvedLine: Equatable, Sendable {
        public var line: ActivityLine
        public var sentAt: Date

        public init(line: ActivityLine, sentAt: Date) {
            self.line = line
            self.sentAt = sentAt
        }
    }

    /// What an attached `ConversationModel` knows locally for one chat key.
    public struct AttachedState: Equatable, Sendable {
        /// The line built from the attached conversation (`LiveActivity.line(for:)`), or `nil`
        /// when idle with no pending approval/request/error.
        public var line: ActivityLine?
        /// True when the conversation currently holds a live socket subscription
        /// (`runtimeSessionID != nil && isSocketConnected`).
        public var isSubscribed: Bool
        /// When the attached conversation last transitioned out of a working turn locally.
        public var lastTurnEndedAt: Date?

        public init(line: ActivityLine?, isSubscribed: Bool = false, lastTurnEndedAt: Date? = nil) {
            self.line = line
            self.isSubscribed = isSubscribed
            self.lastTurnEndedAt = lastTurnEndedAt
        }
    }

    private struct TrackerKey: Hashable, Sendable {
        var bucket: String
        var sessionKey: String
    }

    /// Bucket key used for legacy `tui_gateway` shared `session.active_list` responses.
    public static let sharedBucketKey = ""

    public private(set) var buckets: [String: Bucket] = [:]
    private var trackers: [TrackerKey: ActivityTracker] = [:]

    public init() {}

    /// True when at least one bucket currently holds an active (non-idle) session line.
    public var hasActiveSessions: Bool {
        trackers.values.contains { $0.line != nil }
    }

    public func bucket(for profile: String) -> Bucket? {
        buckets[Self.bucketKey(profile)]
    }

    public var sharedBucket: Bucket? {
        buckets[Self.sharedBucketKey]
    }

    /// True when `profile` has never been read or awaits verification after disconnect/reconnect.
    public func needsRefresh(for profile: String) -> Bool {
        guard let bucket = buckets[Self.bucketKey(profile)] else { return true }
        return !bucket.verified
    }

    /// True when the legacy shared bucket has never been read or awaits verification.
    public func needsSharedRefresh() -> Bool {
        guard let bucket = buckets[Self.sharedBucketKey] else { return true }
        return !bucket.verified
    }

    /// Replaces one profile's bucket (Hermes 1.0 Session Authority per-profile mode).
    public mutating func set(profile: String, at: Date, sessions: [ActiveSession]) {
        if buckets.removeValue(forKey: Self.sharedBucketKey) != nil {
            trackers = trackers.filter { $0.key.bucket != Self.sharedBucketKey }
        }
        let key = Self.bucketKey(profile)
        updateBucket(key, at: at, sessions: sessions)
    }

    /// Replaces the single shared bucket (legacy `tui_gateway` mode).
    public mutating func setShared(at: Date, sessions: [ActiveSession]) {
        if buckets.keys.contains(where: { $0 != Self.sharedBucketKey }) {
            buckets = buckets.filter { $0.key == Self.sharedBucketKey }
            trackers = trackers.filter { $0.key.bucket == Self.sharedBucketKey }
        }
        updateBucket(Self.sharedBucketKey, at: at, sessions: sessions)
    }

    /// Marks every bucket unverified on disconnect/reconnect while preserving last known state.
    public mutating func markAllUnverified() {
        for key in buckets.keys {
            buckets[key]?.verified = false
        }
    }

    /// Drops one profile's bucket (e.g. authoritative `4064` or `4001 profile_mismatch`).
    public mutating func clear(profile: String) {
        let key = Self.bucketKey(profile)
        buckets.removeValue(forKey: key)
        trackers = trackers.filter { $0.key.bucket != key }
    }

    /// Drops every bucket and tracker (e.g. `-32601` unsupported method).
    public mutating func clearAll() {
        buckets.removeAll()
        trackers.removeAll()
    }

    /// Drops per-profile buckets for profiles no longer present in the workspace.
    public mutating func prune(keeping profiles: Set<String>) {
        guard buckets[Self.sharedBucketKey] == nil else { return }
        let kept = Set(profiles.map(Self.bucketKey))
        buckets = buckets.filter { kept.contains($0.key) }
        trackers = trackers.filter { kept.contains($0.key.bucket) }
    }

    /// Immediately clears a Bot's settled turn from cached buckets without waiting for the next
    /// `session.active_list` poll (`LiveActivity.botTurnSettled`).
    @discardableResult
    public mutating func clearSessions(matching storedIDs: Set<String>, profile: String) -> Bool {
        guard !storedIDs.isEmpty else { return false }
        let profileBucket = Self.bucketKey(profile)
        let candidateBuckets = [profileBucket, Self.sharedBucketKey]
        var changed = false
        for bucketKey in candidateBuckets {
            guard var bucket = buckets[bucketKey] else { continue }
            let beforeCount = bucket.sessions.count
            bucket.sessions.removeAll { storedIDs.contains($0.sessionKey) }
            if bucket.sessions.count != beforeCount {
                buckets[bucketKey] = bucket
                changed = true
            }
            for id in storedIDs {
                if trackers.removeValue(forKey: TrackerKey(bucket: bucketKey, sessionKey: id)) != nil {
                    changed = true
                }
            }
        }
        return changed
    }

    private mutating func updateBucket(_ bucketKey: String, at: Date, sessions: [ActiveSession]) {
        buckets[bucketKey] = Bucket(at: at, sessions: sessions, verified: true)
        var seen = Set<String>()
        for row in sessions {
            seen.insert(row.sessionKey)
            let trackerKey = TrackerKey(bucket: bucketKey, sessionKey: row.sessionKey)
            var tracker = trackers[trackerKey] ?? ActivityTracker()
            tracker.update(status: row.status, preview: row.preview)
            trackers[trackerKey] = tracker
        }
        trackers = trackers.filter { key, _ in
            key.bucket != bucketKey || seen.contains(key.sessionKey)
        }
    }

    // MARK: Resolution

    /// Resolves all non-idle remote activity lines keyed by inbox key (`HermesSession.stableID` or
    /// `bot:<name>`). Re-run whenever buckets, `allSessions`, or `roster.profiles` change so
    /// cold-launch rows and compressed sessions immediately match their `stableID`.
    public func resolveLines(
        homeProfile: String,
        sessions: [HermesSession],
        bots: [BotIdentity] = []
    ) -> [String: ResolvedLine] {
        var resolved: [String: ResolvedLine] = [:]
        for bucketKey in buckets.keys.sorted() {
            guard let bucket = buckets[bucketKey] else { continue }
            let queriedProfile = bucketKey == Self.sharedBucketKey ? nil : bucketKey
            for row in bucket.sessions {
                guard let line = trackers[TrackerKey(bucket: bucketKey, sessionKey: row.sessionKey)]?.line else {
                    continue
                }
                let inboxKey = Self.resolveKey(
                    sessionKey: row.sessionKey,
                    rowProfile: row.profile,
                    queriedProfile: queriedProfile,
                    homeProfile: homeProfile,
                    sessions: sessions,
                    bots: bots
                )
                let candidate = ResolvedLine(line: line, sentAt: bucket.at)
                if let existing = resolved[inboxKey] {
                    let candidateWaits: Bool = if case .waiting = candidate.line { true } else { false }
                    let existingWaits: Bool = if case .waiting = existing.line { true } else { false }
                    if candidate.sentAt > existing.sentAt
                        || (candidate.sentAt == existing.sentAt && candidateWaits && !existingWaits) {
                        resolved[inboxKey] = candidate
                    }
                } else {
                    resolved[inboxKey] = candidate
                }
            }
        }
        return resolved
    }

    /// Resolves one `session.active_list` row's stored session id into its inbox key.
    ///
    /// When the profile is known (Hermes 1.0 per-profile read, or row-supplied `profile`):
    /// 1. Matches that profile's canonical Bot Chat → `bot:<name>`.
    /// 2. Matches a known `HermesSession` in that profile by `id` or `lineageID` → `stableID`
    ///    (handles compressed sessions whose `lineageRootID != id`).
    /// 3. Falls back deterministically to `ProfileRowKey.key(storedID:profile:home:)` so cold-launch
    ///    reads arriving before `allSessions` still match cached and freshly fetched rows.
    ///
    /// When the profile is unknown (legacy shared `session.active_list`):
    /// 1. Matches any Bot canonical session → `bot:<name>`.
    /// 2. Prefers a home-profile session matching `id`/`lineageID`, else any matching session.
    /// 3. Falls back to `sessionKey`.
    public static func resolveKey(
        sessionKey: String,
        rowProfile: String?,
        queriedProfile: String?,
        homeProfile: String,
        sessions: [HermesSession],
        bots: [BotIdentity] = []
    ) -> String {
        let effectiveProfile = LiveWorkRoster.normalizedProfile(rowProfile)
            ?? LiveWorkRoster.normalizedProfile(queriedProfile)

        if let effectiveProfile {
            if let bot = bots.first(where: {
                LiveWorkRoster.normalizedProfile($0.name) == effectiveProfile && $0.matches(sessionKey)
            }) {
                return "bot:\(bot.name)"
            }
            if let match = sessions.first(where: {
                ProfileRows.profileName(of: $0, home: homeProfile) == effectiveProfile
                    && ($0.id == sessionKey || $0.lineageID == sessionKey)
            }) {
                return match.stableID
            }
            return ProfileRowKey.key(storedID: sessionKey, profile: effectiveProfile, home: homeProfile)
        }

        if let bot = bots.first(where: { $0.matches(sessionKey) }) {
            return "bot:\(bot.name)"
        }
        if let homeMatch = sessions.first(where: {
            ProfileRows.profileName(of: $0, home: homeProfile) == homeProfile
                && ($0.id == sessionKey || $0.lineageID == sessionKey || $0.stableID == sessionKey)
        }) {
            return homeMatch.stableID
        }
        if let anyMatch = sessions.first(where: {
            $0.id == sessionKey || $0.lineageID == sessionKey || $0.stableID == sessionKey
        }) {
            return anyMatch.stableID
        }
        return sessionKey
    }

    /// Merges the remote `session.active_list` line with an attached `ConversationModel`'s local
    /// state.
    ///
    /// - Never-opened chats (`attached == nil`) use `remote` directly.
    /// - Attached chats with an active/waiting/failed local line prefer that richer local detail.
    /// - An idle attached chat suppresses a stale `remote` snapshot ONLY when the chat finished a
    ///   turn locally *after* that snapshot was sent (`lastTurnEndedAt > remoteSentAt`). An
    ///   unsubscribed or never-run loaded chat never suppresses a fresher gateway snapshot.
    public static func mergeLine(
        remote: ActivityLine?,
        remoteSentAt: Date?,
        attached: AttachedState?
    ) -> ActivityLine? {
        guard let attached else { return remote }
        if let localLine = attached.line { return localLine }
        if remote != nil, let endedAt = attached.lastTurnEndedAt,
           let remoteSentAt, endedAt > remoteSentAt {
            return nil
        }
        return remote
    }

    /// Ordered list of profiles to query for `session.active_list`, placing `selectedProfile`
    /// first so the currently visible sidebar updates before off-screen profiles, then `home`,
    /// then all remaining known profiles in sorted order.
    public static func targetProfiles(
        selectedProfile: String?,
        homeProfile: String,
        listedProfiles: [String],
        sessions: [HermesSession]
    ) -> [String] {
        let home = bucketKey(homeProfile)
        var all = Set<String>()
        if sessions.isEmpty { all.insert(home) }
        for session in sessions {
            all.insert(bucketKey(LiveWorkRoster.normalizedProfile(session.keyProfile) ?? home))
        }
        for name in listedProfiles {
            if let normalized = LiveWorkRoster.normalizedProfile(name) {
                all.insert(normalized)
            }
        }
        let selected = LiveWorkRoster.normalizedProfile(selectedProfile)
        if let selected { all.insert(selected) }

        var ordered: [String] = []
        if let selected, all.remove(selected) != nil {
            ordered.append(selected)
        }
        if all.remove(home) != nil {
            ordered.append(home)
        }
        ordered.append(contentsOf: all.sorted())
        return ordered
    }

    /// Returns the minimal profile subset to poll when a `sessions.changed` notice arrives.
    /// Uses `notice.profiles` when Hermes 1.0 scoped the broadcast; falls back to all
    /// `knownProfiles` on `fullRefresh` or legacy empty `{}` broadcasts.
    public static func affectedProfiles(
        notice: SessionsChangedNotice,
        knownProfiles: [String],
        skippedProfiles: Set<String> = []
    ) -> [String] {
        let activeKnown = knownProfiles.filter { !skippedProfiles.contains($0) }
        guard !notice.fullRefresh, !notice.profiles.isEmpty else {
            return activeKnown
        }
        var result = activeKnown.filter { notice.profiles.contains($0) }
        let existing = Set(result)
        let extra = notice.profiles
            .filter { !existing.contains($0) && !skippedProfiles.contains($0) }
            .sorted()
        result.append(contentsOf: extra)
        return result
    }

    /// The `profile` RPC param to send for `target`: omits `profile` for the home profile when the
    /// bot has no explicit `profileName` configured (so the gateway's own launch-profile authority
    /// answers), and passes the explicit profile name for every sibling profile.
    public static func requestProfileParam(
        for target: String,
        homeProfile: String,
        configuredProfileName: String?
    ) -> String? {
        let normalizedTarget = bucketKey(target)
        let normalizedHome = bucketKey(homeProfile)
        if normalizedTarget == normalizedHome {
            return LiveWorkRoster.normalizedProfile(configuredProfileName)
        }
        return normalizedTarget
    }

    private static func bucketKey(_ profile: String) -> String {
        LiveWorkRoster.normalizedProfile(profile) ?? "default"
    }
}
