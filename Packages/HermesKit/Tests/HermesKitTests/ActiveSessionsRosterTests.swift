import Foundation
import HermesKit
import Testing

@Suite("Active sessions roster")
struct ActiveSessionsRosterTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(
        id: String,
        lineageRootID: String? = nil,
        profile: String? = nil,
        keyProfile: String? = nil,
        pinned: Bool = false,
        archived: Bool = false
    ) -> HermesSession {
        var row = HermesSession(id: id)
        row.lineageRootID = lineageRootID
        row.profile = profile ?? keyProfile ?? "default"
        row.keyProfile = keyProfile
        row.pinned = pinned
        row.archived = archived
        return row
    }

    private func inboxActivity(from lines: [String: ActiveSessionsRoster.ResolvedLine]) -> InboxActivity {
        InboxActivity(
            live: Set(lines.compactMap { key, value in value.line.isLive ? key : nil }),
            needsYou: Set(lines.compactMap { key, value in
                if case .waiting = value.line { return key }
                return nil
            })
        )
    }

    @Test func unopenedNonHomeSessionEnteringLiveIsClassifiedAsWorking() {
        var roster = ActiveSessionsRoster()
        let homeChat = session(id: "home_1", profile: "default")
        let researcherChat = session(id: "res_1", profile: "researcher", keyProfile: "researcher")
        let all = [homeChat, researcherChat]

        // Initially idle: both sit in Main, neither in Working.
        roster.set(profile: "default", at: t0, sessions: [])
        roster.set(profile: "researcher", at: t0, sessions: [])
        let idleActivity = inboxActivity(from: roster.resolveLines(homeProfile: "default", sessions: all))
        #expect(!idleActivity.isWorking(researcherChat.stableID))
        #expect(InboxSections<HermesSession>.region(
            archived: false, pinned: false, key: researcherChat.stableID, activity: idleActivity
        ) == .main)

        // Unopened researcher session starts working on the gateway (no ConversationModel created).
        roster.set(profile: "researcher", at: t0.addingTimeInterval(2), sessions: [
            ActiveSession(sessionKey: "res_1", status: "working", preview: "Reading papers"),
        ])
        let liveLines = roster.resolveLines(homeProfile: "default", sessions: all)
        let liveActivity = inboxActivity(from: liveLines)
        #expect(liveLines[researcherChat.stableID]?.line == .thinking)
        #expect(liveActivity.isWorking(researcherChat.stableID))
        #expect(!liveActivity.isWorking(homeChat.stableID))
        #expect(InboxSections<HermesSession>.region(
            archived: false, pinned: false, key: researcherChat.stableID, activity: liveActivity
        ) == .working)

        // Same session transitions to waiting for approval: stays live but leaves Working for Main.
        roster.set(profile: "researcher", at: t0.addingTimeInterval(5), sessions: [
            ActiveSession(sessionKey: "res_1", status: "waiting", preview: "rm -rf /tmp/cache"),
        ])
        let waitingLines = roster.resolveLines(homeProfile: "default", sessions: all)
        let waitingActivity = inboxActivity(from: waitingLines)
        #expect(waitingLines[researcherChat.stableID]?.line == .waiting(.approval))
        #expect(!waitingActivity.isWorking(researcherChat.stableID))
        #expect(waitingActivity.needsYou.contains(researcherChat.stableID))
        #expect(InboxSections<HermesSession>.region(
            archived: false, pinned: false, key: researcherChat.stableID, activity: waitingActivity
        ) == .main)

        // Leaves live (idle / absent from active_list): falls back cleanly out of Working & NeedsYou.
        roster.set(profile: "researcher", at: t0.addingTimeInterval(10), sessions: [])
        let doneActivity = inboxActivity(from: roster.resolveLines(homeProfile: "default", sessions: all))
        #expect(!doneActivity.isWorking(researcherChat.stableID))
        #expect(!doneActivity.live.contains(researcherChat.stableID))
        #expect(InboxSections<HermesSession>.region(
            archived: false, pinned: false, key: researcherChat.stableID, activity: doneActivity
        ) == .main)
    }

    @Test func coldLaunchInitialSnapshotRestoresWorkingBeforeAndAfterSessionsLoad() {
        var roster = ActiveSessionsRoster()

        // Cold launch: active_list returns BEFORE allSessions finishes fetching.
        // Includes a non-home session, a home session, and a compressed non-home session.
        roster.set(profile: "default", at: t0, sessions: [
            ActiveSession(sessionKey: "home_live", status: "working", preview: "Drafting release"),
        ])
        roster.set(profile: "ops", at: t0, sessions: [
            ActiveSession(sessionKey: "ops_live", status: "starting", preview: "Rotating certs"),
            ActiveSession(sessionKey: "ops_tip_2", status: "working", preview: "Checking cluster"),
        ])

        // Before allSessions arrives, non-home keys already resolve deterministically via ProfileRowKey.
        let earlyLines = roster.resolveLines(homeProfile: "default", sessions: [])
        #expect(earlyLines["home_live"]?.line == .thinking)
        #expect(earlyLines["p:ops:ops_live"]?.line == .starting)
        #expect(earlyLines["p:ops:ops_tip_2"]?.line == .thinking)

        // Once allSessions arrives, compressed session ops_tip_2 re-resolves to its lineage stableID.
        let loaded = [
            session(id: "home_live", profile: "default"),
            session(id: "ops_live", profile: "ops", keyProfile: "ops"),
            session(id: "ops_tip_2", lineageRootID: "ops_root_1", profile: "ops", keyProfile: "ops"),
        ]
        let resolved = roster.resolveLines(homeProfile: "default", sessions: loaded)
        let activity = inboxActivity(from: resolved)
        #expect(activity.isWorking("home_live"))
        #expect(activity.isWorking("p:ops:ops_live"))
        #expect(activity.isWorking("p:ops:ops_root_1"))
        #expect(!activity.live.contains("p:ops:ops_tip_2"))

        // Partition puts all three in Working without creating any ConversationModel.
        let sections = InboxSections.partition(
            loaded,
            key: \.stableID,
            pinned: \.pinned,
            archived: \.archived,
            activity: activity,
            returns: [:],
            rowTime: { $0.lastActive },
            workingSince: { _ in t0 }
        )
        #expect(Set(sections.working.map(\.stableID)) == Set(["home_live", "p:ops:ops_live", "p:ops:ops_root_1"]))
        #expect(sections.main.isEmpty)
    }

    @Test func collidingSessionIDsAcrossProfilesStaySeparate() {
        var roster = ActiveSessionsRoster()
        let homeRow = session(id: "api_1760_welcome", profile: "default")
        let researcherRow = session(id: "api_1760_welcome", profile: "researcher", keyProfile: "researcher")
        let all = [homeRow, researcherRow]

        // Only researcher's session with the shared id is running.
        roster.set(profile: "default", at: t0, sessions: [])
        roster.set(profile: "researcher", at: t0, sessions: [
            ActiveSession(sessionKey: "api_1760_welcome", status: "working", preview: "Working in researcher"),
        ])

        let lines = roster.resolveLines(homeProfile: "default", sessions: all)
        #expect(lines[researcherRow.stableID]?.line == .thinking)
        #expect(lines[homeRow.stableID] == nil)
    }

    @Test func botCanonicalSessionResolvesWithinItsOwnProfile() {
        var roster = ActiveSessionsRoster()
        let bots = [
            ActiveSessionsRoster.BotIdentity(name: "default", canonicalID: "canon_shared"),
            ActiveSessionsRoster.BotIdentity(name: "researcher", canonicalID: "canon_shared", resolvedID: "canon_tip"),
        ]

        roster.set(profile: "researcher", at: t0, sessions: [
            ActiveSession(sessionKey: "canon_tip", status: "working", preview: "Synthesizing"),
        ])
        let lines = roster.resolveLines(homeProfile: "default", sessions: [], bots: bots)
        #expect(lines["bot:researcher"]?.line == .thinking)
        #expect(lines["bot:default"] == nil)

        // Settling the bot immediately clears its cached active entry.
        let cleared = roster.clearSessions(matching: ["canon_shared", "canon_tip"], profile: "researcher")
        #expect(cleared)
        #expect(roster.resolveLines(homeProfile: "default", sessions: [], bots: bots).isEmpty)
    }

    @Test func legacySharedModeResolvesWithoutPerProfileFanOut() {
        var roster = ActiveSessionsRoster()
        let homeRow = session(id: "s_home", profile: "default")
        let writerRow = session(id: "s_writer", profile: "writer", keyProfile: "writer")
        let all = [homeRow, writerRow]

        #expect(roster.needsSharedRefresh())
        roster.setShared(at: t0, sessions: [
            ActiveSession(sessionKey: "s_home", status: "working", preview: "Prompt"),
            ActiveSession(sessionKey: "s_writer", status: "working", preview: "Drafting"),
        ])
        #expect(!roster.needsSharedRefresh())

        let lines = roster.resolveLines(homeProfile: "default", sessions: all)
        #expect(lines[homeRow.stableID]?.line == .thinking)
        #expect(lines[writerRow.stableID]?.line == .thinking)

        // Next poll with moved preview advances tracker to writing.
        roster.setShared(at: t0.addingTimeInterval(3), sessions: [
            ActiveSession(sessionKey: "s_home", status: "working", preview: "Reply words streaming now"),
        ])
        let nextLines = roster.resolveLines(homeProfile: "default", sessions: all)
        #expect(nextLines[homeRow.stableID]?.line == .writing("Reply words streaming now"))
        #expect(nextLines[writerRow.stableID] == nil)
    }

    @Test func disconnectPreservesUnverifiedStateUntilFreshReadReplacesIt() {
        var roster = ActiveSessionsRoster()
        let opsRow = session(id: "ops_1", profile: "ops", keyProfile: "ops")
        roster.set(profile: "ops", at: t0, sessions: [
            ActiveSession(sessionKey: "ops_1", status: "working", preview: "Deploying"),
        ])
        #expect(!roster.needsRefresh(for: "ops"))

        roster.markAllUnverified()
        #expect(roster.needsRefresh(for: "ops"))
        // Still visible while reconnecting so the row doesn't flicker to Done/ended.
        #expect(roster.resolveLines(homeProfile: "default", sessions: [opsRow])[opsRow.stableID]?.line == .thinking)

        // Authoritative refusal clears only that profile.
        roster.clear(profile: "ops")
        #expect(roster.resolveLines(homeProfile: "default", sessions: [opsRow]).isEmpty)
    }

    @Test func mergeLineProtectsFreshRemoteAndAvoidsPostFinishFlicker() {
        let tPollOld = t0
        let tEnded = t0.addingTimeInterval(2)
        let tPollFresh = t0.addingTimeInterval(4)

        // 1. Unopened chat (attached == nil): remote wins directly.
        #expect(ActiveSessionsRoster.mergeLine(remote: .thinking, remoteSentAt: tPollOld, attached: nil) == .thinking)

        // 2. Attached chat working: richer local line wins over remote.
        let attachedWorking = ActiveSessionsRoster.AttachedState(
            line: .tool(symbol: "terminal", title: "Running swift test", progress: nil),
            isSubscribed: true
        )
        #expect(ActiveSessionsRoster.mergeLine(remote: .thinking, remoteSentAt: tPollFresh, attached: attachedWorking) == attachedWorking.line)

        // 3. Attached chat finished locally AFTER stale poll was sent: suppresses stale remote (no flicker).
        let justFinished = ActiveSessionsRoster.AttachedState(
            line: nil,
            isSubscribed: true,
            lastTurnEndedAt: tEnded
        )
        #expect(ActiveSessionsRoster.mergeLine(remote: .thinking, remoteSentAt: tPollOld, attached: justFinished) == nil)

        // 4. Fresh poll sent AFTER local finish says working again (new remote turn): remote wins!
        #expect(ActiveSessionsRoster.mergeLine(remote: .thinking, remoteSentAt: tPollFresh, attached: justFinished) == .thinking)

        // 5. Loaded chat that was opened earlier (never ran/ended a turn here, or unsubscribed): remote wins!
        let loadedIdle = ActiveSessionsRoster.AttachedState(line: nil, isSubscribed: false, lastTurnEndedAt: nil)
        #expect(ActiveSessionsRoster.mergeLine(remote: .thinking, remoteSentAt: tPollOld, attached: loadedIdle) == .thinking)
    }

    @Test func targetProfilesPrioritizesSelectedThenHomeThenSortedRest() {
        let sessions = [
            session(id: "1", profile: "writer", keyProfile: "writer"),
            session(id: "2", profile: "default"),
            session(id: "3", profile: "ops", keyProfile: "ops"),
        ]
        let targets = ActiveSessionsRoster.targetProfiles(
            selectedProfile: "ops",
            homeProfile: "default",
            listedProfiles: ["default", "researcher", "writer", "ops"],
            sessions: sessions
        )
        #expect(targets == ["ops", "default", "researcher", "writer"])

        #expect(ActiveSessionsRoster.requestProfileParam(for: "default", homeProfile: "default", configuredProfileName: nil) == nil)
        #expect(ActiveSessionsRoster.requestProfileParam(for: "paimon", homeProfile: "paimon", configuredProfileName: "paimon") == "paimon")
        #expect(ActiveSessionsRoster.requestProfileParam(for: "ops", homeProfile: "default", configuredProfileName: nil) == "ops")
    }

    @Test func sessionsChangedNoticeScopesAffectedProfilesAndMergesCleanly() {
        let legacy = SessionsChangedNotice(payload: .object([:]))
        #expect(legacy.fullRefresh)
        #expect(legacy.profiles.isEmpty)

        let scoped = SessionsChangedNotice(payload: .object([
            "profiles": .array([.string("researcher")]),
            "changes": .array([.object(["profile": .string("writer"), "seq": .number(4)])]),
        ]))
        #expect(!scoped.fullRefresh)
        #expect(scoped.profiles == Set(["researcher", "writer"]))

        let affected = ActiveSessionsRoster.affectedProfiles(
            notice: scoped,
            knownProfiles: ["ops", "default", "researcher", "writer"],
            skippedProfiles: ["writer"]
        )
        #expect(affected == ["researcher"])

        var merged = scoped
        merged.merge(SessionsChangedNotice(payload: .object(["profiles": .array([.string("ops")])])))
        #expect(!merged.fullRefresh)
        #expect(merged.profiles == Set(["researcher", "writer", "ops"]))

        merged.merge(legacy)
        #expect(merged.fullRefresh)
        #expect(merged.profiles.isEmpty)

        let fullAffected = ActiveSessionsRoster.affectedProfiles(
            notice: merged,
            knownProfiles: ["ops", "default", "researcher"],
            skippedProfiles: ["ops"]
        )
        #expect(fullAffected == ["default", "researcher"])
    }
}
