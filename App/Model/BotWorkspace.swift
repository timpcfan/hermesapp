import Foundation
import HermesKit
import Observation
#if os(iOS)
import UIKit
#endif

/// Everything the app knows about one Hermes gateway.
@MainActor
@Observable
final class BotWorkspace: Identifiable {
    enum Connection: Equatable {
        case idle
        case connecting
        case online(version: String?)
        case failed(HermesError)

        var isOnline: Bool {
            if case .online = self { true } else { false }
        }

        var isFailed: Bool {
            if case .failed = self { true } else { false }
        }
    }

    let id: UUID
    private(set) var bot: BotConfiguration
    private(set) var client: HermesClient?
    let imageStore: SentImageStore

    // Ignore replies from a previous sign-in, including failures delivered after reconnect.
    @ObservationIgnored private var prefetchTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sessionsAccess = UUID() {
        didSet {
            for task in prefetchTasks.values { task.cancel() }
            prefetchTasks.removeAll()
            prefetched.removeAll()
        }
    }

    #if os(macOS)
    /// All windows share this generation, even when a sign-in keeps the same chat mounted.
    var transcriptAccessGeneration: UUID { sessionsAccess }

    @ObservationIgnored private var projectingSessionsRoute = false
    @ObservationIgnored private var transcriptRefusal: TranscriptRefusal?

    // A failed first roster read or replacement handshake can leave the old socket open.
    // In that state isConnected is false until the same socket answers profiles.list.
    private enum TranscriptSocketState { case disconnected, online, interrupted }
    @ObservationIgnored private var transcriptSocket = TranscriptSocketState.disconnected

    private var transcriptMayHaveSocket: Bool {
        hasBackendSession || (roster != nil && transcriptSocket == .interrupted)
    }

    // An authenticated replacement can keep the same state and version throughout.
    // An ordinary roster refresh on the old socket cannot lift a denial.
    func transcriptSocketInstalled() {
        sessionsAccess = UUID()
        transcriptRefusal?.end()
        transcriptRefusal = nil
    }

    func noteTranscriptRefusal(_ error: HermesError) {
        switch error {
        case .unauthorized, .accessRefused, .missingAPIKey, .server(401, _, _), .server(403, _, _):
            // Quiet retries keep the failed state. Even an identical refusal supersedes
            // a capabilities request already in flight.
            sessionsAccess = UUID()
            let alreadyBlocked = transcriptRefusal != nil
            transcriptRefusal = TranscriptRefusal(workspace: id, connected: transcriptMayHaveSocket)
            if !alreadyBlocked { TranscriptWarmStore.revoke(workspaceID: id) }
        default: break
        }
    }
    #endif

    private(set) var connection: Connection = .idle {
        didSet {
            #if os(macOS)
            // A busy refresh can already have set online(nil). Only a connected roster
            // after the refusal confirms backend access, even if the version didn't change.
            if let refusal = transcriptRefusal {
                if !transcriptMayHaveSocket {
                    refusal.sawDisconnect = true
                } else if connection.isOnline, refusal.sawDisconnect, hasBackendSession, roster?.isPaused == false {
                    refusal.end()
                    transcriptRefusal = nil
                }
            }
            if !projectingSessionsRoute, case .failed(let error) = connection { noteTranscriptRefusal(error) }
            #endif
            guard connection != oldValue else { return }
            ConnectionLog.logger.notice("gateway \(self.bot.name, privacy: .private): \(String(describing: self.connection), privacy: .private)")
            // What another version's deliveries showed doesn't hold for this one.
            if case .online(let version?) = connection, let record = deliveryProtection, record.version != version {
                noteDeliveries([])
            }
        }
    }
    private(set) var capabilities: ServerCapabilities?
    /// The gateway answers its health check but takes ages over everything else (its Mac is
    /// overloaded): still connected, and the status line says why things are slow.
    private(set) var isBusy = false {
        didSet {
            guard isBusy != oldValue else { return }
            ConnectionLog.logger.notice("gateway \(self.bot.name, privacy: .private): \(self.isBusy ? "busy" : "no longer busy", privacy: .public)")
        }
    }
    /// What the access gateway in front said when it turned the app away (a sign-in that expired,
    /// a token it refused), `docs/connecting-and-voice.md` §11.5. It turns Bot Mode away too, so
    /// chats of every kind offer its fix rather than a retry (`chatAccessExpired`, §11.10).
    var accessRefusal: AccessRefusal? {
        if case .failed(let error) = connection { return error.accessRefusal }
        return nil
    }
    /// Decides `isBusy` from the signs and answers this workspace sees
    /// (`docs/connecting-and-voice.md` §3): the person's own turns are no sign, and busy clears by
    /// itself once answers are quick.
    @ObservationIgnored private var busySignal = BusySignal()
    /// Wakes at `BusySignal.clearsAt`, so busy clears with nothing else going on.
    @ObservationIgnored private var busyClearing: Task<Void, Never>?
    @ObservationIgnored private var busyRetry: Task<Void, Never>?
    /// Every session the list keeps: the chats and the scheduled runs with output, which only
    /// Show → Scheduled Tasks lists (`ScheduledRuns`, `docs/inbox.md` §5). Empty runs never come in.
    private(set) var allSessions: [HermesSession] = [] {
        didSet {
            // Unchanged chats redraw nothing that reads only them (a run's row changing, say).
            let chats = ScheduledRuns.chats(allSessions)
            if chats != sessions { sessions = chats }
            sessionsByKey = Dictionary(allSessions.map { ($0.stableID, $0) }, uniquingKeysWith: { first, _ in first })
            sessionsRevision &+= 1
            unread.update()
            activity.sessionsListUpdated()
            keepSessions()
            #if os(iOS)
            shareSnapshotChanged()
            #endif
        }
    }
    /// The chats: everything that lists or counts chats reads these (the list's counts, unread
    /// badges, Quick Open, search by title, the push plugin's lists), never a scheduled run.
    private(set) var sessions: [HermesSession] = []
    /// Bumped with each change to `allSessions`: what the inbox's regions are cached against.
    private(set) var sessionsRevision = 0
    /// Chats currently running one-shot auto-naming (`autoName(_:)`), keyed by `stableID`.
    private(set) var autoNamingIDs: Set<String> = []
    @ObservationIgnored private var sessionsSave: Task<Void, Never>?

    #if os(iOS)
    /// The share extension's snapshot follows what this gateway says: its profiles, in the order
    /// the New Chat menu shows them, which follows how many chats each profile has
    /// (`docs/share.md` §3). A chat list refresh touches many rows in a row, so the write waits a
    /// moment and only the last one goes.
    @ObservationIgnored private var shareSnapshotWrite: Task<Void, Never>?

    /// The roster's profiles changed: the snapshot the share extension reads follows.
    func rosterProfilesChanged() {
        shareSnapshotChanged()
    }

    private func shareSnapshotChanged() {
        shareSnapshotWrite?.cancel()
        shareSnapshotWrite = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let app = self?.app else { return }
            app.share.writeSnapshot()
        }
    }
    #endif

    /// The list as it stands goes on the device a moment after it changes (a deleted, archived or
    /// renamed chat as well as a fresh read), so a cold launch never brings back what's gone.
    private func keepSessions() {
        guard hasFetchedSessions else { return }
        sessionsSave?.cancel()
        sessionsSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            if self.allSessions.isEmpty {
                SessionsCache.remove(self.id)
            } else {
                SessionsCache.save(self.id, sessions: self.allSessions)
            }
        }
    }
    /// `allSessions` by stable key: rows ask for theirs as they draw, and a walk through a few
    /// hundred chats per row added up.
    @ObservationIgnored private(set) var sessionsByKey: [String: HermesSession] = [:]
    /// What's new in this gateway's chats and Bots (`docs/inbox.md` §1).
    let unread: UnreadStore
    /// What they're doing right now (`docs/inbox.md` §2).
    let activity = LiveActivity()
    /// Agent widgets in this gateway's chats (`docs/widgets.md` §4).
    let widgets: WidgetStore
    /// Whether this Hermes keeps a Bot's message to another Bot going when the sender's chat
    /// closes, as its deliveries showed (`DeliveryProtection`, Settings → Setup): nil until a
    /// delivery has been seen on the current version. Kept per gateway on the device.
    private(set) var deliveryProtection: DeliveryProtection?
    /// Working is open until folded, on this device (`docs/inbox.md` §2a). Not `@AppStorage` in
    /// the sidebar: that redrew the whole list at every defaults write, several a second while a
    /// reply streams.
    var workingExpanded = UserDefaults.standard.object(forKey: "inbox.workingExpanded") as? Bool ?? true {
        didSet { if workingExpanded != oldValue { UserDefaults.standard.set(workingExpanded, forKey: "inbox.workingExpanded") } }
    }
    /// The inbox's filter (`docs/inbox.md` §5): which sources it holds, empty chats, and the
    /// states that narrow Main. Kept per gateway on the device.
    var inboxScope: InboxScope {
        didSet {
            guard inboxScope != oldValue else { return }
            inboxScope.store(for: id)
            // The profile filter holds every region: Settled reads its pages again under it,
            // and Snoozed reads that profile's plugin (`docs/inbox.md` §9).
            if inboxScope.profile != oldValue.profile {
                if let profile = inboxScope.profile?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !profile.isEmpty,
                   storedSelectedProfile != profile {
                    storedSelectedProfile = profile
                    UserDefaults.standard.set(profile, forKey: Self.selectedProfileKey(id))
                    skillsGeneration += 1
                }
                settled.refresh()
                snoozed.refresh()
            }
        }
    }
    /// The single profile picked in the rail for this gateway, persisted under
    /// `selectedProfile.<uuid>`. Read via `selectedProfile` so a missing profile falls back cleanly.
    private var storedSelectedProfile: String?
    /// Custom profile rail order for this gateway, persisted under `profileRailOrder.<uuid>`.
    private var savedProfileRailOrder: [String] = []
    /// When each chat came back to the top of Main (`InboxReturns`, `docs/inbox.md` §2a). Changes
    /// only when a chat starts waiting on the person, stops or finishes.
    var inboxReturns: [String: Date] = [:]
    @ObservationIgnored var returnTracker = InboxReturns()
    @ObservationIgnored var returnGrace: Task<Void, Never>?
    @ObservationIgnored var returnsSave: Task<Void, Never>?
    /// When the person last sent in each chat on this device: an empty chat stays listed.
    @ObservationIgnored var lastSentAt: [String: Date] = [:]
    /// When each chat started working: Working's order, the turn under way longest on top
    /// (`docs/inbox.md` §2a). Kept while the chat works, so a streamed reply or tool call never
    /// moves its row; a chat leaving Working drops out.
    var workingSince: [String: Date] = [:]
    /// What each chat was doing at the last look (`noteActivity`), for `workingSince`.
    @ObservationIgnored var workingPhases: [String: InboxReturns.Phase] = [:]
    /// Whether `workingSince` has seen its first look with the list in hand: only that look reads
    /// the chats' own last activity for a start, later ones take the moment a chat enters Working.
    @ObservationIgnored var hasWorkingBaseline = false
    /// The regions as last built, with what they were built from (`inboxSections`).
    @ObservationIgnored var sectionsCache: InboxSectionsCache?
    /// A chat just archived, for Undo.
    var recentlyArchived: HermesSession?
    /// Archive calls on their way, by chat: Undo goes after its archive, never alongside it.
    @ObservationIgnored private var archiving: [String: Task<Void, any Error>] = [:]
    /// Settle and Un-settle calls on their way, by chat (`PendingSettles`, `docs/inbox.md` §5): a
    /// list read from before the gateway has the change can't put the row back on either side.
    @ObservationIgnored private(set) var settlePending = PendingSettles()
    private(set) var isLoadingSessions = false
    private(set) var hasMoreSessions = false
    /// The list holds every profile's chats (`docs/inbox.md` §9): Bot Mode is connected and Hermes
    /// answered the profiles list. The rows' profile marks and the profile filter show only while
    /// it does; otherwise the list is the gateway's own, as before.
    private(set) var listsEveryProfile = false
    /// The chat list's paging generation (`ChatListPaging`): a refresh starts a new one, so a page
    /// asked for before it lands on nothing (`docs/inbox.md` §5 Paging).
    @ObservationIgnored private var listPaging = ChatListPaging()
    /// The roster whose Hermes answered 404 for the profiles list (an older one): the gateway's own
    /// list is read instead, without asking again each refresh. A new roster asks once more.
    @ObservationIgnored private var profilesRouteMissing: ObjectIdentifier?
    /// Server-side paging position. Pinned rows are back-filled outside the page, so
    /// `allSessions.count` can't be used as the next offset. Observed: the loading rows at the end of
    /// the list load again each time it moves (`docs/inbox.md` §5).
    private(set) var nextSessionOffset = 0
    /// The gateway's chat list arrived this launch: the device's copy never goes over it, and a
    /// tap on a notice that launched the app waits for it (`PushCenter.show`).
    @ObservationIgnored private(set) var hasFetchedSessions = false
    private(set) var modelOptions: ModelOptions?
    /// Another profile's model list, read over the gateway when a chat runs in it
    /// (`model.options` with its profile, `docs/inbox.md` §9): profiles keep their own providers
    /// and defaults, so the gateway's own list would offer models that profile can't run.
    private(set) var profileModelOptions: [String: ModelOptions] = [:]
    /// Why another profile's model list didn't load, while there's none to show.
    private(set) var profileModelOptionsError: [String: String] = [:]
    @ObservationIgnored private var profileModelLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var profileModelLoadTokens: [String: UUID] = [:]
    /// The "/" menu's skills and commands, per profile.
    @ObservationIgnored private var slashCatalogs: [String: SlashCatalog] = [:]

    /// A chat's processes were listed: a delivery to another Bot among them says whether this
    /// Hermes's deliveries outlive the sender's chat. A new Hermes version starts over.
    func noteDeliveries(_ processes: [BackgroundProcess]) {
        guard case .online(let version?) = connection else { return }
        let next = DeliveryProtection.updated(deliveryProtection, seen: DeliveryProtection.seen(in: processes, version: version), version: version)
        guard next != deliveryProtection else { return }
        deliveryProtection = next
        let defaults = UserDefaults.standard
        if let next, let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: Self.deliveryProtectionKey(id))
        } else {
            defaults.removeObject(forKey: Self.deliveryProtectionKey(id))
        }
    }

    private static func deliveryProtectionKey(_ id: UUID) -> String { "deliveryProtection.\(id.uuidString)" }

    func slashCatalog(profile: String?) -> SlashCatalog {
        let key = profile ?? "default"
        if let catalog = slashCatalogs[key] { return catalog }
        let catalog = SlashCatalog()
        slashCatalogs[key] = catalog
        return catalog
    }
    private(set) var isRefreshingModels = false

    /// `nil` shows the new-chat draft.
    var selection: SidebarItem? {
        willSet {
            // How far the chat was read, before opening it marks anything read (`docs/inbox.md` §4).
            let key: String? = switch newValue {
            case .session(let key): key
            case .bot(let name): UnreadStore.botKey(name)
            default: nil
            }
            if let key, newValue != selection { unread.noteOpening(key) }
        }
        didSet {
            if case .session(let key) = selection { lastChatKey = key }
            if selection == nil { lastChatKey = nil }
            // A settled chat opened from search shows in Settled only while it's the one open;
            // a snoozed one, in Snoozed the same way.
            if let revealed = settled?.revealed, selection != .session(revealed.stableID) { settled.revealed = nil }
            if let revealed = snoozed?.revealed, selection != .session(revealed.stableID) { snoozed.revealed = nil }
            navigation.selectionChanged(to: selection, keepsPlace: keepsPlace)
            openSelection()
        }
    }
    /// Whether the selected screen is on screen and when a compact window pushes it
    /// (`docs/design-to-swiftui.md` §6).
    private(set) var navigation = CompactNavigation()
    /// The next selection change keeps a compact window where it is (`CompactNavigation`).
    @ObservationIgnored private var keepsPlace = false

    /// Selects without pushing: the other mode's selection coming back under its list, or the
    /// screen on show getting a new name.
    private func reselect(_ item: SidebarItem?) {
        keepsPlace = true
        selection = item
        keepsPlace = false
    }

    /// The window shows the selected screen, or went back to the list over it (iPhone). A chat
    /// that was backed out of stays selected but isn't open: replies to it count as unread.
    func setShowsDetail(_ shows: Bool) {
        guard navigation.showsDetail != shows else { return }
        navigation.showsDetail = shows
        if shows, isReadingDetail, let key = selectionUnreadKey { unread.noteOpening(key) }
        openSelection()
    }

    /// Asks a compact window to push the selected screen, which may be the one already selected.
    func showSelection() {
        navigation.show()
    }

    private var selectionUnreadKey: String? {
        switch selection {
        case .session(let key): key
        case .bot(let name): UnreadStore.botKey(name)
        default: nil
        }
    }

    /// The selected chat, Bot Chat or group chat, as far as it is on screen, is open: it never
    /// counts as unread and opening it clears a dot.
    var isReadingDetail: Bool {
        navigation.showsDetail && (app?.isWorkspaceUncovered(id) ?? true)
    }

    func monitoringCoverageChanged() { openSelection() }

    private func openSelection() {
        let bot: String? = if isReadingDetail, case .bot(let name) = selection { name } else { nil }
        if roster?.openBot != bot { roster?.openBot = bot }
        if let key = unread.openKey {
            activity.opened(key)
            // Marked unread by hand: opening it clears the dot (`docs/inbox.md` §4).
            if unread.badge(for: key) == .dot || unread.readMark(for: key) == .markedUnread { unread.markRead(key) }
        }
        unread.update()
    }
    /// The chat open last (Skills' Use adds to its tray; `nil`: the new-chat draft).
    @ObservationIgnored private(set) var lastChatKey: String?
    /// The detail reads it, so it resolves its screen again when the selection stays the same
    /// (`DetailPass`, `docs/bots-groups-skills.md` §1.2).
    private(set) var detailPass = DetailPass()

    /// The screen the main area shows for the selection. `compact` is kept for the callers that
    /// pass their width; with no project homes it no longer changes the route (`docs/projects.md`).
    func detailRoute(compact: Bool) -> DetailRoute {
        DetailRoute(selection: selection, mode: sidebarMode, hasBotMode: roster != nil)
    }

    /// A row picked in the sidebar: the row that is already selected shows its screen again.
    func pick(_ item: SidebarItem?) {
        if detailPass.pick(item, current: selection) { selection = item }
        navigation.show()
    }

    /// What the window opens on: restored from when it last closed, before the gateway answers.
    /// An iPhone that was back on the list keeps the item selected under it, unpushed.
    func openAtLaunch(_ item: SidebarItem, pushed: Bool = true) {
        guard !item.isProjectScreen else { return }
        detailPass.open(item)
        if pushed {
            selection = item
            navigation.show()
        } else {
            reselect(item)
        }
    }

    /// The gateway answered (or gave up): the detail resolves what the window opened on again,
    /// in case its first frame was built before the selection arrived.
    func settleLaunchSelection() {
        detailPass.settle(current: selection)
    }

    /// Use on a skill (`docs/bots-groups-skills.md`): the skill goes in the tray of the chat that
    /// was open, or of a new chat.
    func use(_ skill: Skill) {
        sidebarMode = .chats
        let target: ConversationModel
        if let key = lastChatKey, conversations[key] != nil {
            selection = .session(key)
            target = conversation(forKey: key)
        } else {
            startNewChat()
            target = draft
        }
        attach(skill, to: target)
    }

    /// Use on a skill from View Agent's locked profile: a profile still in the rail is selected
    /// first; a hidden profile keeps the rail where it is and uses its own remembered chat or
    /// draft, so the skill never lands in another profile's conversation.
    func use(_ skill: Skill, in profile: String?) {
        guard let requested = Self.normalizedProfileName(profile) else {
            use(skill)
            return
        }
        let targetProfile = ProfileRows.profileName(requested, home: bot.profileName)
        let destination = ViewAgentSkillUse.destination(
            profile: requested,
            home: bot.profileName,
            visibleProfiles: visibleProfiles,
            remembered: profileSessions.entry(for: targetProfile),
            sessionExists: { [weak self] key in
                guard let self else { return false }
                return session(forKey: key) != nil || settled.session(forKey: key) != nil || conversations[key] != nil
            }
        )
        switch destination {
        case .rail(let name):
            selectProfile(name)
            use(skill)
        case .session(let key):
            sidebarMode = .chats
            selection = .session(key)
            attach(skill, to: conversation(forKey: key))
            navigation.show()
        case .draft(let name):
            sidebarMode = .chats
            let conversation = hiddenDraft(in: name)
            reselect(nil)
            attach(skill, to: conversation)
            navigation.show()
        }
    }

    /// The profile's new-chat draft when it is hidden from the rail: the one it already owns, or
    /// a fresh draft. A draft still waiting to be filed stays under its own profile before the
    /// hidden profile's draft takes the screen.
    private func hiddenDraft(in profile: String) -> ConversationModel {
        if draft.pendingUser == nil {
            openDraft(in: profile)
            return draft
        }
        let visibleProfile = ProfileRows.profileName(draft.newChatProfile, home: bot.profileName)
        if visibleProfile == profile { return draft }
        draftsByProfile[visibleProfile] = draft
        let conversation: ConversationModel
        if let existing = draftsByProfile[profile], existing.sessionID == nil {
            conversation = existing
        } else {
            conversation = ConversationModel(workspace: self)
            setStartsIn(profile, on: conversation)
            keepDraft(conversation, for: profile)
        }
        draft = conversation
        return conversation
    }

    private func attach(_ skill: Skill, to target: ConversationModel) {
        if target.usesGateway {
            if !target.skills.contains(skill.name), target.skills.count < MessageParts.maxSkills {
                target.skills.append(skill.name)
            }
        } else if target.draft.isEmpty {
            target.draft = "Use the \(skill.name) skill to "
        }
    }
    var searchText = ""
    /// What Hermes Learned is open over Skills (iPhone, iPad), or chosen in Skills → Library |
    /// Learned (Mac).
    var showsLearned = false {
        didSet {
            guard !showsLearned else { return }
            learnedScope = .hermes
            pendingLearnedRoute = nil
        }
    }
    /// Whose learning it shows: Hermes's, or a Bot's when a notification was about one.
    var learnedScope = MemoryModel.Scope.hermes
    /// The page What Hermes Learned opens on once it has loaded (a tidy's notification → Tidying).
    var pendingLearnedRoute: LearnedRoute?
    /// Skills opens filtered to this skill (Show Skill on a skill chip).
    var pendingSkillQuery: String?
    /// Tasks or Skills requested from model code, a notification, a chip or setup.
    enum PendingPanel: Equatable {
        case tasks
        case skills
    }

    struct PanelRequest: Equatable {
        var panel: PendingPanel
        var id = UUID()
    }

    /// Consumed by `MainView`: opens a sheet on iPad and Mac without changing the selected chat,
    /// or selects the destination in the compact iPhone tab stack.
    var pendingPanel: PanelRequest?

    func openPanel(_ panel: PendingPanel) {
        pendingPanel = PanelRequest(panel: panel)
    }
    /// A gateway file opened from its pill.
    var openedFile: GatewayFile?
    /// Bot Mode, when this gateway has a Hermes backend linked.
    private(set) var roster: BotRoster?
    /// In-memory prompt history cache isolated by connection identity and profile.
    let promptHistory = PromptHistoryController()
    var sidebarMode: SidebarMode {
        didSet {
            guard sidebarMode != oldValue else { return }
            guard !isShowingMode else { return }
            UserDefaults.standard.set(sidebarMode.rawValue, forKey: "sidebarMode.\(id.uuidString)")
            // Each mode remembers what it last showed.
            selectionByMode[oldValue] = selection
            reselect(selectionByMode[sidebarMode] ?? nil)
            searchText = ""
        }
    }
    @ObservationIgnored private var selectionByMode: [SidebarMode: SidebarItem?] = [:]
    /// Set while `show(mode:)` puts a mode on screen for a screen opened from elsewhere.
    @ObservationIgnored private var isShowingMode = false

    /// Puts `mode` on screen for a screen that opens from elsewhere rather than from the sidebar
    /// (a share landing in a composer, `docs/share.md` §4). It isn't the person switching: the
    /// mode they chose stays saved for the next launch, and the other mode's remembered
    /// selection isn't restored under the screen about to open.
    func show(mode: SidebarMode) {
        guard sidebarMode != mode else { return }
        // The mode it leaves still remembers what it was showing.
        selectionByMode[sidebarMode] = selection
        isShowingMode = true
        sidebarMode = mode
        isShowingMode = false
        searchText = ""
    }
    /// A conversation waiting for its first message.
    private(set) var draft: ConversationModel!
    /// What each profile's chat window last showed (`docs/inbox.md` §9): switching profile in the
    /// rail brings that profile's chat back, where it was left.
    @ObservationIgnored private var profileSessions: ProfileSessionMemory
    /// The profiles this device keeps out of the rail and the iPhone's strip (`docs/inbox.md` §9).
    /// A device preference, never the gateway's own hidden flag (`BotMeta.isHidden`), which folds
    /// a Bot away in the Bots list and changes what unread counts.
    @ObservationIgnored private var railHiddenProfiles: HiddenProfiles
    /// Each profile's new-chat draft, so a half-written message survives a switch. `draft` is the
    /// one the profile on screen uses.
    private var draftsByProfile: [String: ConversationModel] = [:]
    /// Talk was asked for before its chat was on screen.
    @ObservationIgnored var voiceModeRequested = false
    /// Bumped by Chat → Talk (⌥⌘V): the open chat starts or ends a call.
    var voiceToggleRequests = 0
    /// What runs elsewhere on this gateway and its default folder (Bot Mode backends only,
    /// `ProjectsModel`).
    private(set) var projects: ProjectsModel!
    /// The inbox's Settled region: Hermes' archived chats (`docs/inbox.md` §2a).
    private(set) var settled: SettledChats!
    /// The inbox's Snoozed region: chats set aside with the gateway's `hermes-snooze` plugin,
    /// above Settled and out of Main (`docs/inbox.md` §2a Snoozed).
    private(set) var snoozed: SnoozedChats!
    @ObservationIgnored private var pinStore: InspectorPins?
    /// Inspector tabs pinned across this gateway's chats (`docs/inspector.md` §1).
    var inspectorPins: InspectorPins {
        if let pinStore { return pinStore }
        let pins = InspectorPins(workspaceID: id)
        pinStore = pins
        return pins
    }
    /// A card's notification or link: this build has no Board screen (`docs/projects.md`), so it
    /// opens the chat list.
    func openCard(_ cardID: String, board slug: String?, projectID: String?) {
        sidebarMode = .chats
    }

    /// Opens What Hermes Learned (a notification after a tidy): Skills → Learned, on `route`, for
    /// a Bot's skills when it names one.
    func openLearned(_ route: LearnedRoute?, bot: String?) {
        showsLearned = true
        learnedScope = bot.map { .bot($0) } ?? .hermes
        pendingLearnedRoute = route
        openPanel(.skills)
    }

    /// Per-profile Skills caches, keyed by resolved profile name so switching the rail or opening
    /// View Agent for another profile never leaks or overwrites another profile's skills.
    private var skillCatalogsByProfile: [String: SkillCatalog] = [:]
    /// Profiles with an in-flight Skills read, so concurrent loads for different profiles do not
    /// block each other.
    private var loadingSkillsProfiles: Set<String> = []
    @ObservationIgnored private var skillLoadTokens: [String: UUID] = [:]
    /// Counts turns that wrote a skill or rail profile switches, so an open Skills page reads the
    /// active profile's list when needed.
    private(set) var skillsGeneration = 0

    /// The Skills list for the currently selected profile (`selectedProfile`), kept while the app
    /// runs so Skills opens on it at once.
    var skillCatalog: SkillCatalog {
        skillCatalog(for: selectedProfile)
    }

    /// Whether Skills is currently loading for `selectedProfile`.
    var isLoadingSkills: Bool {
        isLoadingSkills(for: selectedProfile)
    }

    /// Returns the cached Skills list for `profile` (defaulting to `selectedProfile`).
    func skillCatalog(for profile: String?) -> SkillCatalog {
        skillCatalogsByProfile[resolvedSkillsProfile(profile)] ?? SkillCatalog()
    }

    /// Whether Skills is currently loading for `profile` (defaulting to `selectedProfile`).
    func isLoadingSkills(for profile: String?) -> Bool {
        loadingSkillsProfiles.contains(resolvedSkillsProfile(profile))
    }

    /// Cache key address for `skillCatalog` (prefers backend URL, falls back to legacy URL).
    var skillsAddress: URL {
        bot.primaryURL ?? URL(string: "hermes://\(bot.id.uuidString)")!
    }

    /// Reads the skills for `profile` (defaulting to `selectedProfile`, never hardcoded to
    /// `backendProfile`) when that profile's cache hasn't been read yet, failed, or went stale,
    /// or always with `force` (pull to refresh).
    func loadSkills(for profile: String? = nil, force: Bool = false) async {
        let targetProfile = resolvedSkillsProfile(profile)
        let address = skillsAddress
        let isOnline = connection.isOnline || hasBackendSession
        let current = skillCatalogsByProfile[targetProfile] ?? SkillCatalog()
        guard !loadingSkillsProfiles.contains(targetProfile),
              force || current.needsLoad(from: address, isOnline: isOnline) else { return }
        switch route(.skills) {
        case .backend:
            guard let backend = roster?.backendClient else { return }
            let token = UUID()
            skillLoadTokens[targetProfile] = token
            loadingSkillsProfiles.insert(targetProfile)
            defer {
                if skillLoadTokens[targetProfile] == token {
                    skillLoadTokens[targetProfile] = nil
                    loadingSkillsProfiles.remove(targetProfile)
                }
            }
            do {
                let skills = try await backend.skills(profile: targetProfile)
                guard !Task.isCancelled, skillLoadTokens[targetProfile] == token else { return }
                recordBackendSuccess(for: .skills)
                var catalog = skillCatalogsByProfile[targetProfile] ?? SkillCatalog()
                catalog.received(skills, from: address)
                skillCatalogsByProfile[targetProfile] = catalog
            } catch {
                guard !Task.isCancelled, skillLoadTokens[targetProfile] == token else { return }
                var catalog = skillCatalogsByProfile[targetProfile] ?? SkillCatalog()
                switch recordBackendFailure(error, for: .skills) {
                case .legacy where hasLegacyAPIKey:
                    if let client {
                        await loadSkillsFromLegacy(client, address: address, profile: targetProfile)
                        return
                    } else {
                        catalog.failed(error as? HermesError ?? .invalidResponse(error.localizedDescription), from: address)
                    }
                case .missing:
                    let failure = BackendCapabilities.Failure.backendUpgradeRequired(
                        domain: .skills,
                        detail: missingDetail(for: .skills)
                    )
                    catalog.failed(.invalidResponse(failure.localizedDescription), from: address)
                case .needsSignIn:
                    let failure = BackendCapabilities.Failure.needsSignIn(domain: .skills)
                    catalog.failed(.invalidResponse(failure.localizedDescription), from: address)
                case .backend, .legacy:
                    catalog.failed(error as? HermesError ?? .invalidResponse(error.localizedDescription), from: address)
                }
                skillCatalogsByProfile[targetProfile] = catalog
            }
        case .legacy:
            guard let client else { return }
            let token = UUID()
            skillLoadTokens[targetProfile] = token
            loadingSkillsProfiles.insert(targetProfile)
            defer {
                if skillLoadTokens[targetProfile] == token {
                    skillLoadTokens[targetProfile] = nil
                    loadingSkillsProfiles.remove(targetProfile)
                }
            }
            await loadSkillsFromLegacy(client, address: address, profile: targetProfile)
        case .missing:
            var catalog = skillCatalogsByProfile[targetProfile] ?? SkillCatalog()
            let failure = BackendCapabilities.Failure.backendUpgradeRequired(
                domain: .skills,
                detail: missingDetail(for: .skills)
            )
            catalog.failed(.invalidResponse(failure.localizedDescription), from: address)
            skillCatalogsByProfile[targetProfile] = catalog
        case .needsSignIn:
            if roster != nil {
                var catalog = skillCatalogsByProfile[targetProfile] ?? SkillCatalog()
                let failure = BackendCapabilities.Failure.needsSignIn(domain: .skills)
                catalog.failed(.invalidResponse(failure.localizedDescription), from: address)
                skillCatalogsByProfile[targetProfile] = catalog
            }
        }
    }

    /// Enables or disables `name` in `profile` (defaulting to `selectedProfile`, never
    /// `backendProfile`), updating that profile's cached catalog on success.
    func setSkillEnabled(_ enabled: Bool, name: String, for profile: String? = nil) async throws {
        guard route(.skills) == .backend, let backend = roster?.backendClient else {
            throw BackendCapabilities.Failure.needsSignIn(domain: .skills)
        }
        let targetProfile = resolvedSkillsProfile(profile)
        try await backend.setSkillEnabled(enabled, name: name, profile: targetProfile)
        recordBackendSuccess(for: .skills)
        if var catalog = skillCatalogsByProfile[targetProfile] {
            var updated = catalog.skills
            if let index = updated.firstIndex(where: { $0.name == name }) {
                updated[index].enabled = enabled
                catalog.received(updated, from: skillsAddress)
            } else {
                catalog.markStale()
            }
            skillCatalogsByProfile[targetProfile] = catalog
        }
        skillsGeneration += 1
    }

    private func loadSkillsFromLegacy(_ client: HermesClient, address: URL, profile: String) async {
        guard let token = skillLoadTokens[profile] else { return }
        var catalog = skillCatalogsByProfile[profile] ?? SkillCatalog()
        do {
            let skills = try await client.skills()
            guard !Task.isCancelled, skillLoadTokens[profile] == token else { return }
            catalog.received(skills, from: address)
            skillCatalogsByProfile[profile] = catalog
        } catch {
            // Skills closed before the answer: the next open asks again.
            guard !Task.isCancelled, skillLoadTokens[profile] == token else { return }
            catalog.failed(error as? HermesError ?? .invalidResponse(error.localizedDescription), from: address)
            skillCatalogsByProfile[profile] = catalog
        }
    }

    private func resolvedSkillsProfile(_ profile: String?) -> String {
        Self.normalizedProfileName(profile) ?? selectedProfile
    }

    /// The line under What Hermes Learned on Skills ("2 new skills this week · tidied today"),
    /// read once per gateway like the list: it takes six Bot Mode calls.
    private(set) var learnedSkillsSubtitle: String?
    @ObservationIgnored private var hasLearnedSkillsSubtitle = false
    @ObservationIgnored private var isLoadingLearnedSkillsSubtitle = false

    /// Reads the line when Bot Mode is up and it hasn't been read yet, or always with `force`.
    /// The model notes the line itself once the learning graph arrives, so a failed read leaves
    /// it unread and the next open tries again.
    func loadLearnedSkillsSubtitle(force: Bool = false) async {
        guard roster?.isConnected == true, !isLoadingLearnedSkillsSubtitle,
              force || !hasLearnedSkillsSubtitle else { return }
        isLoadingLearnedSkillsSubtitle = true
        defer { isLoadingLearnedSkillsSubtitle = false }
        await LearnedModel(workspace: self).load()
    }

    /// A turn wrote a skill: the list and the line are read again the next time Skills opens,
    /// or now when it shows. The Mac has no pull to refresh, so this is how a new skill shows
    /// there without a relaunch.
    func skillsChanged(for profile: String? = nil) {
        if let target = Self.normalizedProfileName(profile) {
            skillCatalogsByProfile[target]?.markStale()
        } else {
            for key in skillCatalogsByProfile.keys {
                skillCatalogsByProfile[key]?.markStale()
            }
        }
        hasLearnedSkillsSubtitle = false
        skillsGeneration += 1
    }

    /// What Hermes Learned read its page: the row shows the same, with no read of its own.
    func noteLearnedSkillsSubtitle(_ subtitle: String?) {
        learnedSkillsSubtitle = subtitle
        hasLearnedSkillsSubtitle = true
    }

    @ObservationIgnored private var appsAndToolsModel: AppsAndToolsModel?
    /// What Hermes on this gateway can reach: Settings → Apps and Tools.
    var appsAndTools: AppsAndToolsModel {
        if let appsAndToolsModel { return appsAndToolsModel }
        let model = AppsAndToolsModel(workspace: self)
        appsAndToolsModel = model
        return model
    }
    @ObservationIgnored private var appPluginsModel: AppPluginsModel?
    /// The app's own Hermes plugins on this gateway (`docs/plugins.md` §2).
    var plugins: AppPluginsModel {
        if let appPluginsModel { return appPluginsModel }
        let model = AppPluginsModel(workspace: self)
        appPluginsModel = model
        return model
    }
    @ObservationIgnored private var pluginHubModel: PluginHubModel?
    /// Apps and Tools → Plugins: offers, the catalog and catalog installs (`docs/plugins.md` §4).
    var pluginHub: PluginHubModel {
        if let pluginHubModel { return pluginHubModel }
        let model = PluginHubModel(workspace: self)
        pluginHubModel = model
        return model
    }
    @ObservationIgnored private var inAppBrowserModel: InAppBrowser?
    /// Whether this app is Hermes's browser here (`docs/web.md` §6).
    var inAppBrowser: InAppBrowser {
        if let inAppBrowserModel { return inAppBrowserModel }
        let model = InAppBrowser(workspace: self)
        inAppBrowserModel = model
        return model
    }
    @ObservationIgnored private var setupCenter: SetupCenter?
    /// What on this gateway needs setting up: Settings → Setup (`docs/setup.md` §3).
    var setup: SetupCenter {
        if let setupCenter { return setupCenter }
        let model = SetupCenter(workspace: self)
        setupCenter = model
        return model
    }
    @ObservationIgnored private var chatSearchModel: ChatSearch?
    /// Searching this gateway's chats by what was said (`docs/search.md`).
    var search: ChatSearch {
        if let chatSearchModel { return chatSearchModel }
        let model = ChatSearch(workspace: self)
        chatSearchModel = model
        return model
    }

    private(set) var preferredModel: ModelSelection?
    private(set) var preferredEffort: ReasoningEffort?
    /// The profile the last new chat started in on this device (`docs/inbox.md` §9), nil for the
    /// gateway's own: each fresh draft starts there until the person picks another.
    private(set) var preferredNewChatProfile: String?

    @ObservationIgnored private var conversations: [String: ConversationModel] = [:]
    /// When each chat was last asked for here, so the one asked for longest ago is the first to go.
    @ObservationIgnored private var conversationAskedAt: [String: Date] = [:]
    /// The chats let go this launch, by key: what they kept on the device is still there, and
    /// goes with the gateway's when it's removed (`forgetLocalData`).
    @ObservationIgnored private var releasedConversationKeys: Set<String> = []
    /// The iOS memory warning's observer, and the Mac's memory pressure source.
    @ObservationIgnored private var memoryWarningObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    /// Chats with the person's own turn running (`ownTurnChanged`, `ownTurnCutOff`).
    @ObservationIgnored private var ownTurns = BusySignal.OwnTurns<ConversationModel>()
    @ObservationIgnored private var titleRefreshTasks: [String: Task<Void, Never>] = [:]

    @ObservationIgnored private let store: BotStore
    /// Reads this gateway's key and Bot Mode sign-in later, for the addresses they were saved for.
    @ObservationIgnored weak var app: AppModel?

    init(bot: BotConfiguration, apiKey: String?, backendCredential: BackendCredential? = nil, store: BotStore) {
        self.id = bot.id
        self.bot = bot
        self.store = store
        self.imageStore = SentImageStore(botID: bot.id)
        self.unread = UnreadStore(gatewayID: bot.id)
        let home = (bot.profileName?.isEmpty == false ? bot.profileName : nil) ?? "default"
        let storedScope = InboxScope.stored(for: bot.id)
        let savedSelected = UserDefaults.standard.string(forKey: Self.selectedProfileKey(bot.id))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        #if DEBUG
        let debugProfile = UserDefaults.standard.string(forKey: "HERMES_INBOX_SCOPE") != nil ? storedScope.profile : nil
        let initialProfile = debugProfile ?? savedSelected ?? storedScope.profile ?? home
        #else
        let initialProfile = savedSelected ?? storedScope.profile ?? home
        #endif
        var syncedScope = storedScope
        syncedScope.profile = initialProfile
        inboxScope = syncedScope
        storedSelectedProfile = initialProfile
        savedProfileRailOrder = UserDefaults.standard.stringArray(forKey: Self.profileRailOrderKey(bot.id)) ?? []
        self.widgets = WidgetStore(gatewayID: bot.id)
        if let baseURL = bot.baseURL, let apiKey, !apiKey.isEmpty {
            client = HermesClient(baseURL: baseURL, apiKey: apiKey)
        }
        deliveryProtection = UserDefaults.standard.data(forKey: Self.deliveryProtectionKey(bot.id))
            .flatMap { try? JSONDecoder().decode(DeliveryProtection.self, from: $0) }
        let savedMode = UserDefaults.standard.string(forKey: "sidebarMode.\(bot.id.uuidString)").flatMap(SidebarMode.init(rawValue:))
        sidebarMode = bot.backend == nil ? .chats : (savedMode ?? .bots)
        if let link = bot.backend {
            roster = BotRoster(botID: bot.id, link: link, credential: backendCredential, store: store)
        }
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "model.\(bot.id.uuidString)") {
            preferredModel = try? JSONDecoder().decode(ModelSelection.self, from: data)
        }
        preferredEffort = defaults.string(forKey: "effort.\(bot.id.uuidString)").flatMap(ReasoningEffort.init(rawValue:))
        preferredNewChatProfile = defaults.string(forKey: "newChatProfile.\(bot.id.uuidString)")
        profileSessions = ProfileSessionMemory.load(gatewayID: bot.id)
        railHiddenProfiles = HiddenProfiles.load(gatewayID: bot.id)
        draft = ConversationModel(workspace: self)
        draftsByProfile[ProfileRows.profileName(draft.newChatProfile, home: bot.profileName)] = draft
        projects = ProjectsModel(workspace: self)
        settled = SettledChats(workspace: self)
        snoozed = SnoozedChats(workspace: self)
        roster?.workspace = self
        unread.workspace = self
        activity.workspace = self
        widgets.workspace = self
        restoreCachedSessions()
        restoreCachedModels()
        restoreWaitingChats()
        restoreReturns()
        observeMemoryPressure()
    }

    /// The model list this device saw last: the model picker opens on it instead of "Loading
    /// models…" while a busy Mac reads its providers (`ModelOptionsCache`).
    private func restoreCachedModels() {
        let endpoint = bot.primaryURL
        Task { [weak self, id] in
            guard let data = await ModelOptionsCache.load(id), let options = try? ModelOptions.read(data), let self,
                  self.modelOptions == nil, self.bot.primaryURL == endpoint else { return }
            self.modelOptions = options
        }
    }

    /// The chat list this device saw last, shown until the gateway's arrives: a busy Mac can take
    /// minutes over it, and a cold launch meanwhile showed an empty sidebar (`SessionsCache`). It's
    /// read here, before the first frame, so the rows are in the window when it shows rather than
    /// sliding in after it as one animated insert.
    private func restoreCachedSessions() {
        guard let cached = SessionsCache.load(id) else { return }
        allSessions = ScheduledRuns.kept(cached).filter { !$0.archived }
        nextSessionOffset = cached.count
        LaunchTrace.mark("cached chats shown (\(cached.count))", id: "cached chats")
    }

    /// Applies edited settings; reconnects when the address, key, sign-in or profile changed.
    /// New access settings reconnect too, but keep the chats: the gateway is the same one
    /// (`docs/connecting-and-voice.md` §11.1).
    func update(
        bot: BotConfiguration, apiKey: String?, keyChanged: Bool, backendSignInChanged: Bool = false,
        profileChanged: Bool = false, accessChanged: Bool = false, botModeStop: BotModeStop? = nil
    ) {
        let previous = self.bot
        let legacyEndpointChanged = bot.baseURL != previous.baseURL || keyChanged
        let backendChanged = bot.backend != previous.backend || backendSignInChanged || profileChanged
        // First, so Bot Mode reads its sign-in for the addresses it's now saved for.
        self.bot = bot
        if let baseURL = bot.baseURL, let apiKey, !apiKey.isEmpty {
            client = HermesClient(baseURL: baseURL, apiKey: apiKey)
        } else {
            client = nil
        }
        updateBackend(
            bot.backend,
            signInChanged: backendSignInChanged || accessChanged,
            profileChanged: profileChanged,
            stopped: botModeStop
        )
        let resetsChats = bot.primaryURL != previous.primaryURL || profileChanged || (bot.backend == nil && legacyEndpointChanged)
        // A new sign-in can keep the chats and drafts, but not the previous account's render state.
        // A backend-only save reports keyChanged even when there was no legacy key to clear.
        let legacyChanged = legacyEndpointChanged && (previous.baseURL != nil || bot.baseURL != nil)
        if resetsChats || backendChanged || accessChanged || legacyChanged {
            sessionsAccess = UUID()
        }
        #if os(macOS)
        // A capabilities reply already in flight belongs to the previous access settings.
        if transcriptRefusal != nil, legacyChanged || accessChanged || backendChanged {
            transcriptRefusal = TranscriptRefusal(workspace: id, connected: transcriptMayHaveSocket)
        }
        if !resetsChats && (backendChanged || accessChanged || legacyChanged) {
            TranscriptWarmStore.revoke(workspaceID: id)
        }
        #endif
        guard legacyEndpointChanged || backendChanged else {
            // Same gateway: a sign-in or a token fixed in Edit Gateway wakes the replies that
            // waited for it, the same as the chat's Sign In… (§11.10).
            if accessChanged { signedIn() }
            return
        }
        if resetsChats {
            conversations.values.forEach { $0.cancelAll() }
            conversations = [:]
            conversationAskedAt = [:]
            releasedConversationKeys = []
            #if os(macOS)
            TranscriptWarmStore.revoke(workspaceID: id)
            #endif
            closeSelection()
            // Another gateway's chats: what each profile showed there means nothing here.
            profileSessions = ProfileSessionMemory()
            profileSessions.save(gatewayID: id)
            draftsByProfile = [:]
            draft = ConversationModel(workspace: self)
            draftsByProfile[ProfileRows.profileName(draft.newChatProfile, home: bot.profileName)] = draft
            hasFetchedSessions = false
            allSessions = []
            workingSince = [:]
            workingPhases = [:]
            hasWorkingBaseline = false
            snoozed.reset()
            SessionsCache.remove(id)
            ModelOptionsCache.remove(id)
            LastLinesCache.remove(id)
            nextSessionOffset = 0
            modelOptions = nil
            profileModelOptions = [:]
            profileModelOptionsError = [:]
            profileModelLoads.values.forEach { $0.cancel() }
            profileModelLoads = [:]
            profileModelLoadTokens = [:]
            skillCatalogsByProfile = [:]
            loadingSkillsProfiles = []
            skillLoadTokens = [:]
            connection = .idle
            reconcileSelectedProfile()
        }
        Task { await connect() }
    }

    /// `stopped` when Edit Gateway saved a Bot Mode address or sign-in that can't work: the
    /// roster starts stopped, rather than asking again (`docs/setup.md` §4.1).
    private func updateBackend(
        _ link: BackendLink?, signInChanged: Bool, profileChanged: Bool = false, stopped: BotModeStop? = nil
    ) {
        switch (roster, link) {
        case (nil, let link?):
            resetDomainProbes()
            promptHistory.clear()
            let roster = BotRoster(botID: id, link: link, credential: app?.backendCredential(for: bot), store: store)
            roster.workspace = self
            self.roster = roster
            sidebarMode = .bots
            if let stopped {
                roster.stayStopped(stopped)
            } else {
                roster.connectIfNeeded()
            }
        case (let roster?, nil):
            resetDomainProbes()
            promptHistory.clear()
            roster.tearDown()
            self.roster = nil
            sidebarMode = .chats
            // The gateway's own chats are listed again: what this device kept for another
            // profile's rows (unread marks, cached transcripts, return times) goes, keyed apart.
            if listsEveryProfile {
                listsEveryProfile = false
                allSessions.removeAll { $0.keyProfile != nil }
                unread.forgetProfiled()
                returnTracker.prune(keeping: Set(allSessions.map(\.stableID)))
                publishReturns()
                reconcileSelectedProfile()
                Task { await refreshSessions() }
            }
            if case .bot = selection { closeSelection() }
        case (let roster?, let link?):
            if link != roster.link || stopped != nil {
                resetDomainProbes()
                promptHistory.clear()
                roster.update(link: link, stopped: stopped)
            } else if signInChanged || profileChanged {
                resetDomainProbes()
                promptHistory.clear()
                Task { await roster.reconnectNow(refreshCredential: signInChanged) }
            }
        case (nil, nil):
            break
        }
    }

    // MARK: - Backend domain routing

    /// Cached per-domain probes for the current backend connection. An unrouted 404 records
    /// `.missing` so the entire domain moves atomically (dual-configured records fall back to
    /// legacy; pure-backend records require upgrading the backend). Cleared when the backend
    /// link or sign-in changes.
    @ObservationIgnored private var domainProbes: [BackendDomain: BackendDomainProbe] = [:]

    var hasBackendSession: Bool { roster?.isConnected == true }
    var hasLegacyAPIKey: Bool { client != nil }

    /// The connection record's default profile (`bot.profileName`), if explicitly configured.
    ///
    /// Represents only which profile this connection defaults to on the server (used for
    /// `homeProfileName` fallback and home-profile session routing when a session has no
    /// `keyProfile`). Never use `backendProfile` as the data source for profile-scoped assets
    /// (Skills, Tasks, Memory, View Agent); pass the caller's target profile, `selectedProfile`,
    /// or `lockedAgentProfile()` instead.
    var backendProfile: String? { bot.profileName }

    /// Atomic route for a feature domain, delegating to `BackendCapabilities.decide`.
    /// When `probe` is `.unprobed`, any cached probe recorded for `domain` is used.
    func route(_ domain: BackendDomain, probe: BackendDomainProbe = .unprobed) -> BackendRouteDecision {
        let effectiveProbe = probe == .unprobed ? (domainProbes[domain] ?? .unprobed) : probe
        return BackendCapabilities.decide(
            domain: domain,
            probe: effectiveProbe,
            hasBackendSession: hasBackendSession,
            hasLegacyAPIKey: hasLegacyAPIKey
        )
    }

    /// Marks `domain` available on the current backend connection.
    func recordBackendSuccess(for domain: BackendDomain) {
        domainProbes[domain] = .available
    }

    /// Classifies a backend error and re-decides the route for `domain`.
    ///
    /// Unrouted 404s (`BackendClient.isUnroutedPath`) and `-32601` RPC errors cache `.missing`
    /// so the entire domain falls back atomically on dual-configured records (or reports an
    /// upgrade requirement on pure-backend records). 401 never falls back to legacy.
    @discardableResult
    func recordBackendFailure(_ error: any Error, for domain: BackendDomain) -> BackendRouteDecision {
        let probe = BackendCapabilities.classifyProbe(from: error)
        if case .missing = probe {
            domainProbes[domain] = probe
        }
        return route(domain, probe: probe)
    }

    /// Detail text from a cached `.missing` probe for `domain`, if any.
    func missingDetail(for domain: BackendDomain) -> String? {
        if case .missing(let detail)? = domainProbes[domain] { return detail }
        return nil
    }

    /// Clears cached per-domain probes when the backend connection changes.
    func resetDomainProbes() {
        domainProbes.removeAll()
    }

    // MARK: - Conversations

    /// The conversation the main area shows.
    var currentConversation: ConversationModel {
        switch selection {
        case .session(let key):
            return conversation(forKey: key)
        case .bot(let name):
            if let roster { return roster.conversation(for: name) }
            return draft
        default:
            return draft
        }
    }

    /// A chat this window already has open, by its id (an Inspector tab's own window).
    /// A chat's conversation if this launch opened it (never creates one).
    func loadedConversation(forKey key: String) -> ConversationModel? {
        conversations[key]
    }

    func loadedConversation(id: UUID) -> ConversationModel? {
        if draft?.id == id { return draft }
        if let found = conversations.values.first(where: { $0.id == id }) { return found }
        return roster?.loadedConversation(id: id)
    }

    /// The gateway is there, answering its health check or too busy to (`GatewayLiveness`): its
    /// machine is up and reachable (`BotRoster` keeps a quiet Bot Mode socket open meanwhile,
    /// since the dashboard on it is only frozen).
    func gatewayAnswers() async -> Bool {
        guard let client else { return false }
        return (try? await client.liveness())?.isThere ?? false
    }

    func conversation(forKey key: String) -> ConversationModel {
        if let existing = conversations[key] {
            conversationAskedAt[key] = .now
            return existing
        }
        // A waiting chat that's gone (sent, or deleted) has no chat to load under its key.
        if WaitingChat.isKey(key) { return draft }
        let session = allSessions.first { $0.stableID == key } ?? settled.session(forKey: key)
            ?? snoozed.session(forKey: key) ?? HermesSession.placeholder(forKey: key)
        let conversation = ConversationModel(workspace: self, session: session)
        hold(conversation, forKey: key)
        return conversation
    }

    /// The chats to keep current while the app is away: the one on screen, the Bots' own chats and
    /// the most recent chats in the list, at most 20 (`docs/notifications.md` §2).
    func chatsToKeepCurrent(showing: Bool) -> [String] {
        var chats: [String] = []
        if showing, let chat = currentConversation.sessionID { chats.append(chat) }
        for bot in roster?.visibleBots ?? [] {
            if let chat = bot.canonicalSession?.resolvedID { chats.append(chat) }
        }
        chats += sessions.prefix(5).map(\.id)
        var seen: Set<String> = []
        return Array(chats.filter { seen.insert($0).inserted }.prefix(20))
    }

    /// Chats a background push said changed (`sync`): each is read over HTTP and kept on the device,
    /// with the chat list, so the app shows them as they are when the person comes back. Gives up
    /// after `limit`, inside the time iOS allows (`docs/notifications.md` §2).
    func keepCurrent(chats: [String], within limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.read(chats: chats) }
            group.addTask { try? await Task.sleep(for: limit) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func read(chats: [String]) async {
        await roster?.readyForHTTP()
        // Woken from scratch: the Bots come from the device's copy, the chat list from the gateway.
        for _ in 0..<10 where roster?.profiles.isEmpty == true {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let listed = !allSessions.isEmpty
        if !listed { await refreshSessions() }
        var seen: Set<ObjectIdentifier> = []
        let models = chats.compactMap(conversationToKeepCurrent).filter { seen.insert(ObjectIdentifier($0)).inserted }
        await withTaskGroup(of: Void.self) { group in
            for model in models {
                group.addTask { await model.readForSync() }
            }
            if listed { group.addTask { await self.refreshSessions() } }
            // The badge is counted again from the list: with Hermes' read marks as they are now.
            group.addTask { await self.unread.catchUpMarks() }
        }
    }

    /// A Bot's own chat, a chat open here, or one in the list; never a new one for an id it can't place.
    private func conversationToKeepCurrent(_ chat: String) -> ConversationModel? {
        if let roster, let bot = roster.botChats[chat] { return roster.conversation(for: bot) }
        if let open = conversations.values.first(where: { $0.sessionID == chat }) { return open }
        guard let session = allSessions.first(where: { $0.id == chat || $0.stableID == chat }) else { return nil }
        return conversation(forKey: session.stableID)
    }

    // MARK: Letting chats go

    /// How many chats stay held at once. Each keeps its transcript, its images and its folded
    /// rows in memory for as long as it's held, so one more than this lets the longest unopened
    /// go.
    private static let conversationsKept = 10

    /// Holds a chat under its key. The one held last is the last let go.
    private func hold(_ conversation: ConversationModel, forKey key: String) {
        #if os(macOS)
        // Publish the new owner before removing pages can notify observers.
        if let previous = conversations.updateValue(conversation, forKey: key), previous !== conversation {
            app?.invalidateWarmTranscript(workspaceID: id, conversationKey: key)
        }
        #else
        conversations[key] = conversation
        #endif
        conversationAskedAt[key] = .now
        releasedConversationKeys.remove(key)
        // The check that follows reads every other chat's rows and state. Whoever asked for this
        // chat may be drawing right now, and would then redraw for each of their changes, so the
        // check waits for the next turn of the main actor.
        Task { @MainActor [weak self] in self?.releaseIdleConversations() }
    }

    /// Whether a chat that isn't the one on screen can be let go: nothing of the person's is in
    /// it and nothing is running in it. A chat with anything under way keeps its rows, because
    /// it's about to show them again.
    private func canRelease(_ conversation: ConversationModel) -> Bool {
        // A tab of it in its own window (Mac) is showing it.
        var windowed = false
        #if os(macOS)
        windowed = conversation.inspectorIfLoaded?.detachedTabs.isEmpty == false
        #endif
        return !windowed
            && !conversation.isBotChat
            // Nothing running in it and nothing waiting on the person: no turn, no approval, no
            // request, no queue, no helper, no process.
            && conversation.isQuiet
            && !conversation.isStopping
            && conversation.deliveryNote == nil && !conversation.waitsForChat && conversation.waitingChat == nil
            && conversation.loadState != .loading
            // Nothing of the person's is in the composer.
            && !conversation.hasDraftText && conversation.draftReferences.isEmpty && conversation.draftCommand == nil
            && conversation.attachments.isEmpty && conversation.files.isEmpty && conversation.skills.isEmpty
            && conversation.replyingTo.isEmpty && conversation.editing == nil
            && !conversation.isDictating && !conversation.isRecordingVoice
    }

    /// Whether a chat's rows hold what only this launch has: command cards, notes and receipts are
    /// made here and put back whenever its transcript is rebuilt, never fetched with it. Letting
    /// such a chat go would show it with less when it's opened again, so the count alone leaves
    /// it; under memory pressure it goes too.
    private func holdsLocalRows(_ conversation: ConversationModel) -> Bool {
        conversation.items.contains { item in
            switch item {
            case .command, .notice: true
            default: false
            }
        }
    }

    /// Lets the chats that are idle and out of sight go, the one asked for longest ago first,
    /// while more than `conversationsKept` are held; `all` (the device is short of memory) lets
    /// every one of them go. The chat on screen, the Bots' own chats, and anything with
    /// something of the person's in it (a draft, a message on its way, a turn running or waiting
    /// for an answer) stay, and so do the chats with rows only this launch has, unless memory is
    /// short. A chat that goes is read again from the copy this device kept when it's next opened
    /// (`loadIfNeeded`).
    private func releaseIdleConversations(all: Bool = false) {
        var selected: String?
        if case .session(let key) = selection { selected = key }
        let idle = conversations.keys
            .filter { key in
                guard key != selected, let conversation = conversations[key], canRelease(conversation) else { return false }
                return all || !holdsLocalRows(conversation)
            }
            .sorted { conversationAskedAt[$0, default: .distantPast] < conversationAskedAt[$1, default: .distantPast] }
        let going = all ? idle.count : max(0, conversations.count - Self.conversationsKept)
        for key in idle.prefix(going) {
            conversations[key]?.cancelAll()
            conversations[key] = nil
            conversationAskedAt[key] = nil
            releasedConversationKeys.insert(key)
            #if os(macOS)
            app?.invalidateWarmTranscript(workspaceID: id, conversationKey: key)
            #endif
        }
    }

    /// The device is short of memory: the chats that are idle and out of sight go, with their
    /// transcripts, their images and their folded rows (`releaseIdleConversations`). Those rows
    /// are private to each chat, so trimming a chat while keeping the chat itself would mean
    /// teaching it to let its rows go; letting the chat go does the same job for now. What only
    /// this launch had goes with it: the alternative is the app being killed, which loses the
    /// chat on screen as well.
    private func observeMemoryPressure() {
        #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseIdleConversations(all: true) }
        }
        #else
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.releaseIdleConversations(all: true) }
        }
        source.resume()
        memoryPressureSource = source
        #endif
    }

    func session(forKey key: String) -> HermesSession? {
        _ = allSessions // whoever asks follows the list, as before
        return sessionsByKey[key] ?? waitingChats.first { $0.rowKey == key }?.row ?? snoozed.session(forKey: key)
    }

    func isWorking(sessionKey key: String) -> Bool {
        conversations[key]?.isWorking ?? false
    }

    /// Chats the app follows live, by inbox key (`UnreadStore`): opened chats and Bot Chats.
    var attachedConversations: [(String, ConversationModel)] {
        var all = conversations.map { ($0.key, $0.value) }
        if let roster {
            all += roster.botConversations.map { (UnreadStore.botKey($0.key), $0.value) }
        }
        return all
    }

    /// The inbox key of a stored session Hermes names (`session.active_list`): a Bot's chat, or
    /// one of this gateway's chats (by its stable key, which survives compression and scopes
    /// non-home profiles via `ProfileRowKey`).
    func unreadKey(forStoredSession id: String, profile: String? = nil) -> String {
        let home = LiveWorkRoster.resolveHomeProfile(
            configured: bot.profileName,
            firstHomeSessionProfile: allSessions.first(where: { LiveWorkRoster.normalizedProfile($0.keyProfile) == nil })?.profile,
            defaultRosterProfile: roster?.profiles.first(where: \.isDefault)?.name
        )
        let bots = (roster?.profiles ?? []).map {
            ActiveSessionsRoster.BotIdentity(
                name: $0.name,
                canonicalID: $0.canonicalSession?.id,
                resolvedID: $0.canonicalSession?.resolvedID
            )
        }
        return ActiveSessionsRoster.resolveKey(
            sessionKey: id,
            rowProfile: nil,
            queriedProfile: profile,
            homeProfile: home,
            sessions: allSessions,
            bots: bots
        )
    }

    /// The sidebar's rows in order: the group chats and Bots in Bots mode, else the chats.
    var sidebarOrder: [SidebarItem] {
        if sidebarMode == .bots, let roster {
            return roster.groupRooms.rooms.map { .group($0.id) } + roster.visibleBots.map { .bot($0.name) }
        }
        return inboxSessions.map { .session($0.stableID) }
    }

    /// Next / Previous Conversation: moves the selection along the sidebar.
    func selectAdjacent(_ step: Int) {
        let order = sidebarOrder
        guard !order.isEmpty else { return }
        if let selection, let index = order.firstIndex(of: selection) {
            self.selection = order[min(max(index + step, 0), order.count - 1)]
        } else {
            self.selection = step > 0 ? order.first : order.last
        }
    }

    /// Tell Hermes Something to Remember… (`docs/memory.md` §1): a new chat, or the Bot's chat,
    /// with "Remember that " typed. Hermes saves it with its memory tool.
    func startRememberChat(bot name: String?) {
        let prompt = String(localized: "Remember that ")
        if let name, let roster, roster.bot(named: name)?.isDefault != true {
            sidebarMode = .bots
            selection = .bot(name)
            let chat = roster.conversation(for: name)
            if chat.draft.isEmpty { chat.draft = prompt }
        } else {
            sidebarMode = .chats
            startNewChat()
            draft.draft = prompt
        }
    }

    /// A new chat with `prompt` typed, not sent (setup's "Ask about Studio Mac", the checklist).
    func startChat(typing prompt: String) {
        sidebarMode = .chats
        startNewChat()
        draft.draft = prompt
    }

    /// Chats sent from elsewhere that nobody is looking at (setup's About You). Held until the
    /// gateway files them under their session (`adopt`).
    @ObservationIgnored private var backgroundChats: [ConversationModel] = []

    /// Sends `text` as the first message of a new chat, without opening it.
    func sendInBackground(_ text: String) {
        let chat = ConversationModel(workspace: self)
        chat.sentInBackground = true
        chat.savesOneMemory = true
        backgroundChats.append(chat)
        chat.sendMessage(text)
    }

    /// New Task opens with these filled in (setup's morning briefing).
    var pendingNewTask: TaskPrefill?

    // MARK: - Profile rail

    private static func selectedProfileKey(_ id: UUID) -> String { "selectedProfile.\(id.uuidString)" }
    private static func profileRailOrderKey(_ id: UUID) -> String { "profileRailOrder.\(id.uuidString)" }

    /// The gateway's own profile name (fallback when no saved profile is valid).
    var homeProfileName: String {
        if let name = bot.profileName, !name.isEmpty { return name }
        return "default"
    }

    /// Available profiles for this gateway in the user's custom rail order (`home` first by
    /// default, then alphabetical for newly discovered profiles).
    var orderedProfiles: [String] {
        let home = homeProfileName
        var available: [String] = [home]
        if let roster {
            available.append(contentsOf: roster.profiles.map(\.name))
        }
        available.append(contentsOf: allSessions.map { ProfileRows.profileName(of: $0, home: bot.profileName) })
        return ProfileRailOrder.ordered(available: available, saved: savedProfileRailOrder, home: home)
    }

    /// The single selected profile for the rail and chat list. Never empty; falls back to the
    /// gateway's home profile — or the first profile still showing — when unset, no longer
    /// available, or hidden on this device.
    ///
    /// Strictly distinct from `backendProfile` (the connection record's default profile):
    /// - Existing session reads/writes/deletes must use the session's own profile, never `selectedProfile`.
    /// - New chat drafts, Skills, and Tasks may read `selectedProfile`.
    /// - View Agent must lock its target profile on open via `lockedAgentProfile()` (or
    ///   `lockedAgentProfile(for:)`) so rail switches do not drift an open View Agent sheet.
    var selectedProfile: String {
        get {
            let available = visibleProfiles
            if let stored = storedSelectedProfile, !stored.isEmpty, available.contains(stored) {
                return stored
            }
            return available.contains(homeProfileName) ? homeProfileName : (available.first ?? homeProfileName)
        }
        set {
            selectProfile(newValue)
        }
    }

    /// Captures the target profile for View Agent at the moment it opens.
    /// The returned value is an immutable snapshot of `selectedProfile`: subsequent rail switches
    /// update `selectedProfile` without changing what View Agent locked onto, preventing a panel
    /// showing profile A from saving into profile B.
    func lockedAgentProfile() -> String? {
        Self.normalizedProfileName(selectedProfile)
    }

    /// Captures an explicit target profile for View Agent (for example when opened from a rail or
    /// strip context menu for a profile other than `selectedProfile`), falling back to
    /// `selectedProfile` when `profile` is nil or blank.
    func lockedAgentProfile(for profile: String?) -> String? {
        Self.normalizedProfileName(profile) ?? lockedAgentProfile()
    }

    private static func normalizedProfileName(_ profile: String?) -> String? {
        guard let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The profiles the rail shows: `orderedProfiles` without the ones hidden on this device. The
    /// order, and the numbers of the profiles still shown, come from `orderedProfiles`.
    var visibleProfiles: [String] {
        railHiddenProfiles.visible(in: orderedProfiles)
    }

    /// Whether this device keeps `profile` out of the rail (`docs/inbox.md` §9).
    func isProfileHidden(_ profile: String) -> Bool {
        railHiddenProfiles.contains(profile)
    }

    /// Whether `profile` may be hidden: the rail always keeps one profile, so the last one
    /// showing can't go.
    func canHideProfile(_ profile: String) -> Bool {
        railHiddenProfiles.canHide(profile, in: orderedProfiles)
    }

    /// Keeps `profile` out of the rail, the iPhone's strip and the New Chat menu. On this device
    /// only; the gateway isn't told (`BotMeta.isHidden` is a different thing).
    func hideProfile(_ profile: String) {
        guard canHideProfile(profile), railHiddenProfiles.hide(profile) else { return }
        railHiddenProfiles.save(gatewayID: id)
        // The rail keeps a row selected: move to one still showing, with its chat.
        if storedSelectedProfile == profile {
            selectProfile(selectedProfile)
        } else {
            reconcileSelectedProfile()
        }
    }

    /// Shows `profile` in the rail again.
    func showProfile(_ profile: String) {
        guard railHiddenProfiles.show(profile) else { return }
        railHiddenProfiles.save(gatewayID: id)
    }

    /// Switches the selected profile in the rail, updates persistence and `inboxScope.profile`,
    /// and refreshes Settled/Snoozed as needed. The chat window follows: the profile being left
    /// keeps what it showed, and the one switching to brings back its last chat, where it was left
    /// (`docs/inbox.md` §9). Screens that run in no profile — Tasks, Skills, a group chat, a
    /// Project — stay where they are.
    func selectProfile(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let available = visibleProfiles
        let target = (!trimmed.isEmpty && available.contains(trimmed)) ? trimmed : selectedProfile
        // The screen on show belongs to the profile it runs in, which isn't always the rail's
        // selection: a chat opened from search or a notice runs in its own profile.
        let showing = selectionOwner
        if let showing, showing != target {
            rememberScreen(under: showing)
        }
        let changed = storedSelectedProfile != target || inboxScope.profile != target
        let profileSwitched = storedSelectedProfile != target
        storedSelectedProfile = target
        UserDefaults.standard.set(target, forKey: Self.selectedProfileKey(id))
        if inboxScope.profile != target {
            inboxScope.profile = target
        } else if changed {
            settled.refresh()
            snoozed.refresh()
        }
        if profileSwitched {
            skillsGeneration += 1
            activity.selectedProfileChanged()
        }
        if isForeign(target) {
            Task { await loadModelOptions(for: target) }
        }
        guard let showing, showing != target else { return }
        restoreScreen(for: target)
    }

    /// The profile the screen on show runs in (`ProfileSessionOwner`); nil for screens that run in
    /// none. The draft runs in the profile it would start in.
    private var selectionOwner: String? {
        if let selection {
            return ProfileSessionOwner.profile(of: selection, home: bot.profileName)
        }
        return ProfileRows.profileName(draft.newChatProfile, home: bot.profileName)
    }

    /// Keeps what the profile being left showed, so coming back to it lands there.
    private func rememberScreen(under profile: String) {
        if selection == nil { draftsByProfile[profile] = draft }
        profileSessions.remember(selection, for: profile)
        profileSessions.save(gatewayID: id)
    }

    /// Brings back what `profile` showed, or a new chat in it when it was never opened here (or
    /// its chat is gone: a row deleted, archived on another device, its Bot removed).
    private func restoreScreen(for profile: String) {
        guard let entry = profileSessions.entry(for: profile), screenExists(entry) else {
            openDraft(in: profile)
            reselect(nil)
            return
        }
        switch entry {
        case .draft:
            openDraft(in: profile)
            reselect(nil)
        case .item(let item):
            reselect(item)
        }
    }

    /// Whether a remembered screen is still there to open. `conversation(forKey:)` makes a
    /// placeholder for a key it doesn't know, so the list is asked first: a chat that went away
    /// opens as a new one in its profile instead of an empty shell.
    private func screenExists(_ entry: ProfileSessionMemory.Entry) -> Bool {
        switch entry {
        case .draft:
            return true
        case .item(.session(let key)):
            return session(forKey: key) != nil || settled.session(forKey: key) != nil || conversations[key] != nil
        case .item(.bot(let name)):
            return roster?.bot(named: name) != nil
        case .item:
            return false
        }
    }

    /// The profile's own new-chat draft, with anything typed in it still there.
    private func openDraft(in profile: String) {
        // A draft whose first message is on its way stays on screen: swapping it away would hide
        // the message waiting to be filed (`pendingUser`), and the chat would open nowhere when
        // the gateway answers.
        guard draft.pendingUser == nil else { return }
        if let existing = draftsByProfile[profile], existing.sessionID == nil,
           ProfileRows.profileName(existing.newChatProfile, home: bot.profileName) == profile {
            if draft !== existing { draft = existing }
            return
        }
        let fresh = ConversationModel(workspace: self)
        setStartsIn(profile, on: fresh)
        draftsByProfile[profile] = fresh
        draft = fresh
    }

    /// Points a profile's draft at the profile it starts in, without making that this device's
    /// choice for the next New Chat (`newChatProfile`'s own setter remembers it).
    private func setStartsIn(_ profile: String, on conversation: ConversationModel) {
        let preferred = preferredNewChatProfile
        conversation.newChatProfile = isHomeProfile(named: profile) ? nil : profile
        if preferredNewChatProfile != preferred { rememberNewChatProfile(preferred) }
    }

    /// Keeps `conversation` as the draft of `profile`, for when that profile comes back.
    private func keepDraft(_ conversation: ConversationModel, for profile: String) {
        draftsByProfile[profile] = conversation
    }

    /// Switches to the `index`-th profile (1...9) the rail shows: a hidden profile takes no slot.
    func selectProfile(atShortcut index: Int) {
        guard let target = ProfileRailOrder.profile(atShortcut: index, in: visibleProfiles) else { return }
        selectProfile(target)
    }

    /// Moves `profile` to `target`'s position in `orderedProfiles` and persists the custom order.
    func moveProfile(_ profile: String, to target: String) {
        let current = orderedProfiles
        let updated = ProfileRailOrder.moving(current, profile: profile, to: target)
        guard updated != current else { return }
        saveProfileRailOrder(updated)
    }

    /// Moves the profile at `sourceIndex` to `destinationIndex` among the profiles the rail shows,
    /// keeping the hidden ones in their places in the saved order.
    func moveProfile(from sourceIndex: Int, to destinationIndex: Int) {
        let visible = visibleProfiles
        let updated = ProfileRailOrder.moving(visible, from: sourceIndex, to: destinationIndex)
        guard updated != visible else { return }
        var next = updated.makeIterator()
        let merged = orderedProfiles.map { profile -> String in
            guard !railHiddenProfiles.contains(profile) else { return profile }
            return next.next() ?? profile
        }
        saveProfileRailOrder(merged)
    }

    /// Whether this gateway has a user-customized profile rail order persisted.
    var hasCustomProfileRailOrder: Bool { !savedProfileRailOrder.isEmpty }

    /// Clears the saved custom order for this gateway so profiles return to the default order.
    func resetProfileRailOrder() {
        guard !savedProfileRailOrder.isEmpty else { return }
        saveProfileRailOrder([])
    }

    private func saveProfileRailOrder(_ order: [String]) {
        savedProfileRailOrder = order
        if order.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.profileRailOrderKey(id))
        } else {
            UserDefaults.standard.set(order, forKey: Self.profileRailOrderKey(id))
        }
    }

    /// Keeps `inboxScope.profile` synced with `selectedProfile` if a previously selected profile
    /// disappeared after a fresh list or gateway change.
    func reconcileSelectedProfile() {
        let resolved = selectedProfile
        if storedSelectedProfile != resolved {
            storedSelectedProfile = resolved
            UserDefaults.standard.set(resolved, forKey: Self.selectedProfileKey(id))
        }
        if inboxScope.profile != resolved {
            inboxScope.profile = resolved
        }
    }

    /// Dual-corner avatar status for `profile`: aggregates unsettled, unsnoozed chats in `profile`
    /// plus its Bot main chat when `showsBotMainChat` is enabled.
    func profileAvatarState(for profile: String) -> ProfileAvatarState {
        let home = bot.profileName
        let openKey = unread.openKey
        let liveKeys = activity.inbox.live
        let needsYouKeys = activity.inbox.needsYou
        var signals: [ProfileSessionSignal] = []

        var seenKeys = Set<String>()
        for session in sessions {
            guard ProfileRows.profileName(of: session, home: home) == profile else { continue }
            let key = session.stableID
            guard !session.archived, !settled.contains(key), !snoozed.contains(key) else { continue }
            seenKeys.insert(key)

            let isNeedsYou = needsYouKeys.contains(key)
            let isLive = liveKeys.contains(key)
            let isWorking = isLive && !isNeedsYou
            let isFailedUnread: Bool
            if !isLive, openKey != key, case .failed = activity.line(for: key) {
                isFailedUnread = true
            } else {
                isFailedUnread = false
            }
            let hasLiveWork = !(activity.liveWork(for: key)?.isEmpty ?? true)
            let rowBadge = BadgeScope.rowBadge(unread.badge(for: key), key: key, open: openKey)
            signals.append(ProfileSessionSignal(
                isUnread: rowBadge.isUnread && !isLive,
                isMuted: unread.isMuted(key),
                isNeedsYou: isNeedsYou,
                isFailedUnread: isFailedUnread,
                isWorking: isWorking,
                hasLiveWork: hasLiveWork
            ))
        }

        for waiting in waitingChats {
            let key = waiting.rowKey
            guard !seenKeys.contains(key),
                  ProfileRows.profileName(waiting.profile, home: home) == profile else { continue }
            if conversations[key]?.isWorking == true || liveKeys.contains(key) {
                signals.append(ProfileSessionSignal(isWorking: true))
            }
        }

        let showsBotMainChat = UserDefaults.standard.object(forKey: PreferenceKey.showsBotMainChat) as? Bool ?? true
        var botChatUnreadCount = 0
        var botChatNeedsYou = false
        var botChatWorking = false

        if showsBotMainChat, let roster, roster.bot(named: profile) != nil {
            let botKey = UnreadStore.botKey(profile)
            let botBadge = BadgeScope.rowBadge(unread.badge(for: botKey), key: botKey, open: openKey)
            let botMuted = unread.isMuted(botKey)
            botChatNeedsYou = needsYouKeys.contains(botKey)
            let botLive = liveKeys.contains(botKey) && !botChatNeedsYou
            botChatWorking = botLive || roster.chatIsWorking(profile) || roster.runningElsewhere[profile] != nil
            if botBadge.isUnread && !botChatWorking {
                if botMuted {
                    signals.append(ProfileSessionSignal(isUnread: true, isMuted: true))
                } else {
                    botChatUnreadCount = 1
                }
            }
            if !liveKeys.contains(botKey), openKey != botKey, case .failed = activity.line(for: botKey) {
                signals.append(ProfileSessionSignal(isFailedUnread: true))
            }
            if roster.workingNames.contains(profile) || !(activity.liveWork(for: botKey)?.isEmpty ?? true) {
                signals.append(ProfileSessionSignal(hasLiveWork: true))
            }
        }

        return ProfileAvatarState.compute(
            profile: profile,
            rows: signals,
            botChatUnreadCount: botChatUnreadCount,
            botChatNeedsYou: botChatNeedsYou,
            botChatWorking: botChatWorking,
            isOffline: isProfileGatewayOffline
        )
    }

    /// Whether the gateway is disconnected (neither online nor connecting/idle), matching
    /// `ConnectionStatus`.
    private var isProfileGatewayOffline: Bool {
        switch connection {
        case .online, .connecting, .idle: false
        case .failed: true
        }
    }

    /// Whether `profile` is the gateway's own profile name.
    func isHomeProfile(named profile: String?) -> Bool {
        ProfileRows.isHome(profile, home: bot.profileName)
    }

    /// Starts a fresh chat in the currently selected profile, reusing the current draft if it is
    /// still untouched. It runs in the gateway's default folder (`docs/projects.md`).
    func startNewChat(title: String? = nil) {
        let target = selectedProfile
        startNewChat(in: isHomeProfile(named: target) ? nil : target, title: title)
    }

    /// Open an editable reconstruction, replacing that profile's new-chat draft.
    /// The person edits the text, picks the model and sends it themselves.
    func startReconstruction(profile: String?, prompt: String) {
        guard draft.pendingUser == nil else { return }
        let target = ProfileRows.profileName(profile, home: bot.profileName)
        let conversation: ConversationModel
        if draft.sessionID == nil,
           ProfileRows.profileName(draft.newChatProfile, home: bot.profileName) == target {
            // The draft on screen is this profile's: write over it, keeping its model choice.
            conversation = draft
        } else if let existing = draftsByProfile[target], existing.sessionID == nil, existing.pendingUser == nil {
            // This profile's unsent draft is off screen: write over it too.
            conversation = existing
        } else {
            conversation = ConversationModel(workspace: self)
            setStartsIn(target, on: conversation)
        }
        conversation.replaceDraft(with: prompt)
        keepDraft(conversation, for: target)
        draft = conversation
        selection = nil
        navigation.show()
        Task { await loadModelOptions(for: target) }
    }

    /// New Chat from the profile menu (`docs/inbox.md` §9): the draft starts in `profile` (nil is
    /// the gateway's own), with that profile's model choice and list, before the chat opens.
    func startNewChat(in profile: String?, title: String? = nil) {
        let profile = isForeign(profile) ? profile : nil
        let target = ProfileRows.profileName(profile, home: bot.profileName)
        // A half-written draft stays with the profile it belongs to: New Chat here starts a fresh
        // one unless this profile's own draft is still untouched.
        let reuse = draft.newChatProfile == profile && draft.sessionID == nil
        if !reuse || !draft.isEmpty {
            draft = ConversationModel(workspace: self)
        }
        // `/new <name>`: the chat is created with that name. A plain New Chat clears an earlier one.
        draft.newChatTitle = title
        draft.newChatProfile = profile
        keepDraft(draft, for: target)
        selection = nil
        navigation.show()
        Task { await loadModelOptions(for: profile ?? bot.profileName) }
    }

    /// The profiles New Chat offers, top to bottom, the most used last (nearest the thumb under
    /// the compose button): every profile Bot Mode lists, the gateway's own included. Empty when
    /// the list holds only the gateway's own chats, where New Chat starts there as it always did.
    var newChatProfiles: [BotProfile] {
        guard listsEveryProfile, let roster, roster.isConnected else { return [] }
        let home = bot.profileName
        let isOwn = { (profile: BotProfile) in ProfileRows.isHome(profile.name, isDefault: profile.isDefault, home: home) }
        // The gateway's own first, so with no chats yet it sits at the bottom of the menu.
        var own = roster.visibleBots.filter(isOwn)
        if own.isEmpty {
            own = [BotProfile(json: .object(["name": .string(home ?? "default"), "is_default": .bool(true)]))]
        }
        let bots = own + roster.visibleBots.filter { !isOwn($0) }
        guard bots.count > 1 else { return [] }
        let shown = bots.filter { !railHiddenProfiles.contains($0.name) }
        let order = ProfileRows.newChatMenuOrder(bots.map(\.name), rows: allSessions, home: home)
        return order.compactMap { name in shown.first { $0.name == name } }
    }

    /// Whether `profile` is the gateway's own (nil, its address's profile, or the main one).
    func isHomeProfile(_ profile: BotProfile) -> Bool {
        ProfileRows.isHome(profile.name, isDefault: profile.isDefault, home: bot.profileName)
    }

    /// The open screen went away under the person (deleted, archived, its Bot or gateway gone):
    /// nothing is selected, and on iPhone the chat list comes back rather than an empty screen.
    private func closeSelection() {
        selection = nil
        navigation.dismiss()
    }

    /// Bumped when a link asks for the chat list: a window whose sidebar is put away (an iPad in
    /// portrait, a narrow Mac window, one the person hid) brings it out.
    private(set) var chatListRequests = 0

    /// The chat list, for a link to a chat the app doesn't know (`docs/notifications.md` §4): on
    /// iPhone the list comes back over what was open, which stays selected under it; on iPad and
    /// Mac the sidebar comes out beside it.
    func showChatList() {
        sidebarMode = .chats
        navigation.dismiss()
        chatListRequests += 1
    }

    /// Opens a chat that may not be in the loaded history page (a link, a notification).
    func open(_ session: HermesSession) {
        list(session)
        selection = .session(session.stableID)
    }

    /// Puts a chat opened from elsewhere in the list, in its place by time, unless it's there.
    private func list(_ session: HermesSession) {
        guard !allSessions.contains(where: { $0.stableID == session.stableID }) else { return }
        let index = allSessions.firstIndex { ($0.lastActive ?? .distantPast) < (session.lastActive ?? .distantPast) && !$0.pinned }
        allSessions.insert(session, at: index ?? allSessions.endIndex)
    }

    /// Opens a search result at the message that matched (`docs/search.md`). Only a canonical
    /// Bot Chat opens the Bot screen. It picks like a sidebar row, so the result already selected shows its
    /// screen again. `query` is the search the result's snippet was highlighted with (the ⌘K
    /// palette's own search); nil uses the sidebar's.
    func open(_ hit: ChatSearch.Hit, query: String? = nil) {
        let result = hit.result
        let home = bot.profileName
        LoadTrace.mark(result.rowKey(home: home), "search result opened")
        let focus = SearchFocus(result: result, query: query ?? search.shownQuery)
        if let botName = hit.canonicalBot(in: roster), let roster {
            sidebarMode = .bots
            pick(.bot(botName))
            roster.conversation(for: botName).searchFocus = focus
            return
        }
        sidebarMode = .chats
        let keys = result.rowKeys(home: home)
        let known = allSessions.first { keys.contains($0.stableID) }
        let session = known ?? result.session(home: home)
        if session.archived {
            // A settled chat stays settled: it shows in Settled while it's open, never in Main
            // (`docs/inbox.md` §2a S5). A snoozed one shows in Snoozed the same way.
            if snoozed.contains(session.stableID) || snoozed.entry(forKey: session.stableID) != nil {
                snoozed.revealed = snoozed.session(forKey: session.stableID) ?? session
            } else {
                settled.revealed = settled.session(forKey: session.stableID) ?? session
            }
        } else {
            list(session)
        }
        pick(.session(session.stableID))
        let conversation = conversation(forKey: session.stableID)
        conversation.loadIfNeeded()
        conversation.searchFocus = focus
    }

    /// Checkpoints… from a chat's menu: opens the chat with its checkpoints on top.
    func showCheckpoints(for session: HermesSession) {
        open(session)
        let conversation = conversation(forKey: session.stableID)
        conversation.loadIfNeeded()
        conversation.checkpoints.showTimeline()
    }

    /// The draft got its server session on first send: file it under that session.
    func adopt(_ conversation: ConversationModel, session: HermesSession) {
        // Listed as a waiting chat until now (`keepWaiting`): its row becomes the chat's.
        if case .session(let key)? = selection, key != session.stableID, WaitingChat.isKey(key), conversations[key] === conversation {
            reselect(.session(session.stableID))
        }
        #if os(macOS)
        let promotedWaitingKeys = conversations.keys.filter { WaitingChat.isKey($0) && conversations[$0] === conversation }
        #endif
        conversations = conversations.filter { !WaitingChat.isKey($0.key) || $0.value !== conversation }
        conversationAskedAt = conversationAskedAt.filter { conversations[$0.key] != nil }
        #if os(macOS)
        for waitingKey in promotedWaitingKeys {
            app?.invalidateWarmTranscript(workspaceID: id, conversationKey: waitingKey)
        }
        #endif
        hold(conversation, forKey: session.stableID)
        // Filed under its session now: the background list no longer needs to hold it.
        backgroundChats.removeAll { $0 === conversation }
        if !allSessions.contains(where: { $0.stableID == session.stableID }) {
            var row = session
            row.lastActive = .now
            allSessions.insert(row, at: 0)
        }
        let sent = ProfileRows.profileName(conversation.newChatProfile, home: bot.profileName)
        if draftsByProfile[sent] === conversation { draftsByProfile[sent] = nil }
        if conversation === draft {
            if let existing = draftsByProfile[sent] {
                draft = existing
            } else {
                draft = ConversationModel(workspace: self)
                keepDraft(draft, for: sent)
            }
            if selection == nil {
                reselect(.session(session.stableID))
            }
        }
    }

    // MARK: Waiting chats (`docs/chat.md` §4)

    /// Brand-new chats whose first message waits for the gateway, kept on the device
    /// (`WaitingChat`): listed above the chats until Hermes makes them, and sent again after a
    /// relaunch.
    private(set) var waitingChats: [WaitingChat] = []

    /// A new chat's first message waits: it's kept and listed under its own row from now on, and
    /// the new-chat draft gives way to a fresh one, as when Hermes makes the chat (`adopt`).
    func keepWaiting(_ chat: WaitingChat, in conversation: ConversationModel) {
        if let index = waitingChats.firstIndex(where: { $0.key == chat.key }) {
            guard waitingChats[index] != chat else { return }
            waitingChats[index] = chat
        } else {
            waitingChats.append(chat)
        }
        WaitingChatStore.save(waitingChats, gateway: id)
        if conversations[chat.rowKey] !== conversation { hold(conversation, forKey: chat.rowKey) }
        backgroundChats.removeAll { $0 === conversation }
        let sent = ProfileRows.profileName(conversation.newChatProfile, home: bot.profileName)
        if draftsByProfile[sent] === conversation { draftsByProfile[sent] = nil }
        if conversation === draft {
            if let existing = draftsByProfile[sent] {
                draft = existing
            } else {
                draft = ConversationModel(workspace: self)
                keepDraft(draft, for: sent)
            }
            if selection == nil { reselect(.session(chat.rowKey)) }
        }
    }

    /// Hermes has the message, or it went back to the person.
    func forgetWaiting(_ chat: WaitingChat) {
        guard waitingChats.contains(where: { $0.key == chat.key }) else { return }
        waitingChats.removeAll { $0.key == chat.key }
        WaitingChatStore.save(waitingChats, gateway: id)
    }

    func waitingChat(forKey key: String) -> WaitingChat? {
        waitingChats.first { $0.rowKey == key }
    }

    /// What a waiting chat's row says: "Waiting for <Mac>…" while its message is on its way.
    func waitingNote(forKey key: String) -> String? {
        guard waitingChat(forKey: key) != nil else { return nil }
        guard conversations[key]?.isWorking == true else { return nil }
        return String(localized: "Waiting for \(bot.name)…")
    }

    /// The chats a previous run of the app kept waiting. One whose message never left goes again
    /// by itself; one whose message went out is looked for in the chat Hermes made, and a message
    /// that isn't there waits in Up Next for a Send.
    private func restoreWaitingChats() {
        let kept = WaitingChatStore.load(gateway: id)
        guard !kept.isEmpty else { return }
        var restored: [WaitingChat] = []
        var sends: [(ConversationModel, QueuedFollowUp)] = []
        for chat in kept {
            switch chat.resume {
            case .send:
                guard let message = FollowUpQueueStore.loadOutbox(key: chat.outboxKey).first?.message else { continue }
                let queue = FollowUpQueueStore.load(key: chat.outboxKey)
                let resent = chat.resent
                if chat.outboxKey != resent.key {
                    // Kept under its own key again: the chat Hermes made over the socket was never
                    // stored, and one made over the API server is asked for under the same id.
                    FollowUpQueueStore.saveOutbox([OutboxItem(message: message, sentAt: chat.sentAt)], key: resent.key)
                    FollowUpQueueStore.save(queue, key: resent.key)
                    FollowUpQueueStore.saveOutbox([], key: chat.outboxKey)
                    FollowUpQueueStore.save([], key: chat.outboxKey)
                }
                let conversation = ConversationModel(workspace: self, waiting: resent, queue: queue)
                hold(conversation, forKey: resent.rowKey)
                restored.append(resent)
                sends.append((conversation, message))
            case .lookFor:
                // Under its profile's key (`docs/inbox.md` §9), so the chat reads the store the
                // create ran in, not the gateway's own.
                var row = HermesSession.placeholder(forKey: chat.rowKey)
                row.profile = chat.profile ?? row.profile
                let conversation = conversations[chat.rowKey] ?? ConversationModel(workspace: self, session: row)
                conversation.restoreWaiting(chat)
                hold(conversation, forKey: chat.rowKey)
                restored.append(chat)
                conversation.loadIfNeeded()
            }
        }
        waitingChats = restored
        WaitingChatStore.save(restored, gateway: id)
        ConnectionLog.logger.notice("chat: \(restored.count) new chat(s) kept from before a relaunch, \(sends.count) sent again")
        // Once the workspace is set up: the sends wait for the gateway like any other.
        Task { @MainActor in
            for (conversation, message) in sends { conversation.sendWaiting(message) }
        }
    }

    /// Deletes a chat that waits: nothing more of it goes. One whose message may have reached Hermes
    /// is deleted there too, if Hermes made it.
    private func discardWaiting(_ chat: WaitingChat) async {
        conversations[chat.rowKey]?.discardWaiting()
        conversations[chat.rowKey] = nil
        conversationAskedAt[chat.rowKey] = nil
        #if os(macOS)
        app?.invalidateWarmTranscript(workspaceID: id, conversationKey: chat.rowKey)
        #endif
        forgetWaiting(chat)
        if selection == .session(chat.rowKey) { closeSelection() }
        if let sessionID = chat.sessionID {
            let targetProfile = chat.profile ?? self.backendProfile
            _ = try? await performSessionRoute(
                backend: { try await $0.deleteSession(storedSessionID: sessionID, profile: targetProfile) },
                legacy: { try await $0.deleteSession(id: sessionID) }
            )
            allSessions.removeAll { $0.stableID == sessionID || $0.stableID == chat.rowKey }
        }
    }

    func turnFinished(in conversation: ConversationModel) {
        guard let key = conversation.stableKey else { return }
        if let index = allSessions.firstIndex(where: { $0.stableID == key }) {
            allSessions[index].lastActive = .now
            if let id = conversation.sessionID, id != allSessions[index].id {
                // Compression moved the conversation to a new session id; keep the row's identity.
                if allSessions[index].lineageRootID == nil { allSessions[index].lineageRootID = key }
                allSessions[index].id = id
            }
            let session = allSessions.remove(at: index)
            allSessions.insert(session, at: allSessions.firstIndex { !$0.pinned || session.pinned } ?? 0)
        }
        scheduleTitleRefresh(forKey: key)
    }

    /// The gateway announced a new title for this chat (`session.title`).
    func titleChanged(in conversation: ConversationModel) {
        guard let key = conversation.stableKey else { return }
        Task { await refreshSession(forKey: key) }
    }

    /// Hermes writes a quick title at turn start and a better one a few seconds later,
    /// without announcing either; fetch it twice.
    private func scheduleTitleRefresh(forKey key: String) {
        titleRefreshTasks[key]?.cancel()
        titleRefreshTasks[key] = Task { [weak self] in
            for delay in [0.3, 6.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                await self.refreshSession(forKey: key)
            }
        }
    }

    private func refreshSession(forKey key: String) async {
        guard let current = session(forKey: key) else { return }
        let fresh: HermesSession?
        if let keyProfile = current.keyProfile {
            fresh = try? await roster?.backendClient.session(id: current.id, profile: keyProfile)
        } else {
            fresh = try? await performSessionRoute(
                backend: { try await $0.session(id: current.id, profile: self.backendProfile) },
                legacy: { try await $0.session(id: current.id) }
            )
        }
        guard let fresh else { return }
        guard let index = allSessions.firstIndex(where: { $0.stableID == key }) else { return }
        var merged = allSessions[index]
        merged.title = fresh.title
        if let model = fresh.model { merged.model = model }
        if let messageCount = fresh.messageCount { merged.messageCount = messageCount }
        if let toolCallCount = fresh.toolCallCount { merged.toolCallCount = toolCallCount }
        if let estimatedCostUSD = fresh.estimatedCostUSD { merged.estimatedCostUSD = estimatedCostUSD }
        if merged.preview?.isEmpty ?? true, let text = conversations[key]?.items.firstUserText {
            merged.preview = String(text.prefix(60))
        }
        allSessions[index] = merged
    }

    func rememberModelChoice(_ model: ModelSelection?, effort: ReasoningEffort?) {
        preferredModel = model
        preferredEffort = effort
        let defaults = UserDefaults.standard
        if let model, let data = try? JSONEncoder().encode(model) {
            defaults.set(data, forKey: "model.\(bot.id.uuidString)")
        } else {
            defaults.removeObject(forKey: "model.\(bot.id.uuidString)")
        }
        defaults.set(effort?.rawValue, forKey: "effort.\(bot.id.uuidString)")
    }

    /// The model choice a new chat in `profile` starts with (`docs/inbox.md` §9). The gateway's own
    /// profile keeps the device's usual choice; another profile its own, since a model picked for
    /// one profile's providers may not exist in another's. Nil follows that profile's default.
    func preferredModel(for profile: String?) -> ModelSelection? {
        guard isForeign(profile), let profile else { return preferredModel }
        guard let data = UserDefaults.standard.data(forKey: "model.\(bot.id.uuidString).p.\(profile)") else { return nil }
        return try? JSONDecoder().decode(ModelSelection.self, from: data)
    }

    /// Keeps a model choice for new chats in `profile`; the gateway's own goes to the usual place.
    func rememberModelChoice(_ model: ModelSelection?, effort: ReasoningEffort?, profile: String?) {
        guard isForeign(profile), let profile else {
            rememberModelChoice(model, effort: effort)
            return
        }
        preferredEffort = effort
        let defaults = UserDefaults.standard
        let key = "model.\(bot.id.uuidString).p.\(profile)"
        if let model, let data = try? JSONEncoder().encode(model) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        defaults.set(effort?.rawValue, forKey: "effort.\(bot.id.uuidString)")
    }

    /// A new chat's chosen profile, kept for the next one as the model choice is. Nil is the
    /// gateway's own, so nothing is stored for it.
    func rememberNewChatProfile(_ profile: String?) {
        preferredNewChatProfile = profile
        let key = "newChatProfile.\(bot.id.uuidString)"
        if let profile, !profile.isEmpty, profile != bot.profileName {
            UserDefaults.standard.set(profile, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Connection

    /// One connect at a time: the keeper, a Retry and the app coming to the front can all ask.
    @ObservationIgnored private var connectTask: Task<Void, Never>?

    /// - Parameter quietly: a retry in the background (`keepConnected`): an offline gateway
    ///   stays "Offline" until it's back, rather than flickering to "Connecting…" every few seconds.
    func connect(quietly: Bool = false) async {
        if let connectTask {
            await connectTask.value
            return
        }
        let task = Task { await performConnect(quietly: quietly) }
        connectTask = task
        await task.value
        connectTask = nil
    }

    private func performConnect(quietly: Bool) async {
        if client == nil, let baseURL = bot.baseURL, let key = app?.apiKey(for: bot), !key.isEmpty {
            // Unreadable as the app started (a locked Keychain), and readable now.
            client = HermesClient(baseURL: baseURL, apiKey: key)
        }
        if bot.isAwaitingBackendMigration {
            connection = .idle
            return
        }
        // Backend-first: `roster` drives `connection` and initial data loading.
        if bot.backend != nil, let roster {
            if !quietly, roster.state.isFailed || roster.isSignInRequired {
                roster.retryNow()
            } else {
                roster.connectIfNeeded(quietly: quietly)
            }
            rosterStateChanged(roster.state)
            return
        }
        guard let endpoint = bot.baseURL, let client else {
            connection = .failed(store.missingKey(for: bot))
            return
        }
        if !connection.isOnline, !(quietly && connection.isFailed) { connection = .connecting }
        #if os(macOS)
        let refusalID = transcriptRefusal?.id
        #endif
        let requestAccess = sessionsAccess
        do {
            let (status, features) = try await watchingForBusy {
                async let health = client.health()
                async let capabilities = client.capabilities()
                return try await (health, capabilities)
            }
            guard requestAccess == sessionsAccess else { return }
            self.capabilities = features
            guard features.supportsNativeClient else {
                connection = .failed(.unsupportedServer)
                return
            }
            #if os(macOS)
            // Unlike health alone, the capabilities request used the gateway key.
            if let refusalID, transcriptRefusal?.id == refusalID, bot.baseURL == endpoint, bot.backend == nil {
                // Ignore pages and prefetches started while this sign-in was refused.
                sessionsAccess = UUID()
                transcriptRefusal?.end()
                transcriptRefusal = nil
            }
            #endif
            connection = .online(version: status.version)
            LaunchTrace.mark("gateway answered")
            // Side by side: the model list and widget answers don't wait behind a chat list that a
            // busy Mac takes minutes over.
            async let sessions: Void = refreshSessions()
            async let models: Void = loadModelOptions()
            // Widgets are on when the gateway has the plugin's tool (`docs/widgets.md` §11); batches
            // that waited for the gateway go now.
            await widgets.checkSupport(client: client, roster: roster)
            widgets.flushWaiting()
            _ = await (sessions, models)
        } catch is CancellationError {
        } catch is TooSlow {
            guard requestAccess == sessionsAccess, bot.baseURL == endpoint else { return }
            // Alive but too slow to finish connecting: keep at it (the keeper connects again in a
            // few seconds), rather than calling it offline.
            connection = .connecting
        } catch {
            let failure = error as? HermesError ?? .invalidResponse(error.localizedDescription)
            let explained = await explained(failure, endpoint: endpoint)
            // The gateway's address changed meanwhile (`update(bot:)`): this failure is the old one's.
            guard requestAccess == sessionsAccess, bot.baseURL == endpoint else { return }
            updateBusy { $0.reset() }
            connection = .failed(explained)
        }
    }

    /// Projects backend socket lifecycle onto `connection` for backend-first connections and runs
    /// initial session/model/widget fetches once the backend comes online.
    func rosterStateChanged(_ state: BotRoster.State) {
        guard bot.backend != nil else { return }
        #if os(macOS)
        // A reconnect may keep the workspace's online label throughout. Observe the
        // socket boundary even when the switch below won't assign connection.
        switch state {
        case .idle, .connecting:
            transcriptSocket = .disconnected
            transcriptRefusal?.sawDisconnect = true
        case .failed, .signInRequired:
            if transcriptSocket == .online { transcriptSocket = .interrupted }
        case .online:
            if hasBackendSession {
                transcriptSocket = .online
                // pause() released the socket. Wait for an unpaused session to lift the refusal.
                if roster?.isPaused == true { transcriptRefusal?.sawDisconnect = true }
            }
        }
        #endif
        switch state {
        case .idle:
            promptHistory.clear()
            if !connection.isOnline { connection = .idle }
        case .connecting:
            promptHistory.clear()
            if !connection.isOnline { connection = .connecting }
        case .online(let version):
            // A stale online state from before a reconnect must not outrun the socket.
            guard roster?.isConnected == true else { return }
            let wasOnline = connection.isOnline
            connection = .online(version: version)
            updateBusy { $0.reset() }
            if !wasOnline {
                LaunchTrace.mark("backend connected")
                #if os(iOS)
                shareSnapshotChanged()
                #endif
                Task { [weak self] in
                    await self?.loadInitialBackendData()
                }
            }
        case .signInRequired(let reason):
            promptHistory.clear()
            updateBusy { $0.reset() }
            connection = .failed(.server(
                status: 401,
                code: "needs_sign_in",
                message: reason ?? String(localized: "Sign in to \(bot.name) again.")
            ))
        case .failed(let message):
            promptHistory.clear()
            updateBusy { $0.reset() }
            if !store.isVerified(bot) {
                connection = .failed(.keychainUnavailable)
            } else {
                let host = bot.backend?.url.host() ?? bot.displayAddress
                let text = message.isEmpty ? HermesError.unreachable(host: host, reason: .cannotConnect).errorDescription : message
                connection = .failed(.server(status: 503, code: "backend_offline", message: text))
            }
        }
    }

    private func loadInitialBackendData() async {
        async let sessions: Void = refreshSessions()
        async let models: Void = loadModelOptions()
        await widgets.checkSupport(client: client, roster: roster)
        widgets.flushWaiting()
        _ = await (sessions, models)
    }

    /// What this device says about a failure to reach the gateway: Mobile Data or Wi-Fi off for
    /// the app, or no local network access for a gateway on the local network (TN3179). Each
    /// looks like an unreachable host otherwise, or like a name that can't be found (a `.local`
    /// name is looked up on the local network).
    private func explained(_ failure: HermesError, endpoint: URL) async -> HermesError {
        guard case .unreachable(let host, let reason) = failure else { return failure }
        switch reason {
        case .offline, .cannotConnect, .nameNotFound, .timedOut, .other:
            if let blocked = networkRoute?.blocked { return .unreachable(host: host, reason: blocked.reason) }
            if await LocalNetworkAccess.isDenied(for: endpoint) { return .unreachable(host: host, reason: .localNetworkDenied) }
            return failure
        default:
            return failure
        }
    }

    /// Whether this workspace currently has an active transport capable of reading `session`'s
    /// stored transcript rows without creating a `ConversationModel`.
    func canFetchSessionTranscript(for session: HermesSession) -> Bool {
        if session.keyProfile != nil {
            return roster?.isConnected == true && (roster?.boardClient != nil || roster?.backendClient != nil)
        }
        switch route(.sessions) {
        case .backend:
            return roster?.isConnected == true
        case .legacy:
            return client != nil
        case .missing, .needsSignIn:
            return false
        }
    }

    /// Reads stored transcript rows for an ordinary session across profiles and routes
    /// (dashboard backend or legacy API server) without creating a `ConversationModel`.
    func fetchSessionTranscript(for session: HermesSession, profile: String? = nil, limit: Int) async throws -> SessionTranscript {
        if let keyProfile = session.keyProfile {
            // Another profile's chat: its rows come from its profile's dashboard (`docs/inbox.md` §9).
            guard let backend = roster?.boardClient ?? roster?.backendClient else {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            return try await backend.transcript(storedSessionID: session.id, profile: keyProfile, limit: limit)
        }
        let profileName = profile ?? backendProfile ?? "default"
        switch route(.sessions) {
        case .backend:
            guard let roster else { throw BackendCapabilities.Failure.needsSignIn(domain: .sessions) }
            do {
                let transcript = try await roster.transcript(storedSessionID: session.id, profile: profileName, limit: limit)
                recordBackendSuccess(for: .sessions)
                return transcript
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if case .legacy = recordBackendFailure(error, for: .sessions),
                   hasLegacyAPIKey, let client {
                    return try await client.transcript(sessionID: session.id, limit: limit)
                }
                throw error
            }
        case .legacy:
            guard let client else { throw HermesError.missingAPIKey }
            return try await client.transcript(sessionID: session.id, limit: limit)
        case .missing:
            throw BackendCapabilities.Failure.backendUpgradeRequired(
                domain: .sessions,
                detail: missingDetail(for: .sessions)
            )
        case .needsSignIn:
            throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
        }
    }

    func refreshSessions() async {
        let limit = min(200, max(50, nextSessionOffset))
        let requestAccess = sessionsAccess
        let generation = listPaging.beginRefresh()
        switch route(.sessions) {
        case .backend:
            guard let roster, let backend = Optional(roster.backendClient) else { return }
            isLoadingSessions = true
            defer { isLoadingSessions = false }
            do {
                let page: SessionPage
                let fetchedLimit: Int
                if roster.isConnected, profilesRouteMissing != ObjectIdentifier(roster) {
                    // Every profile's chats in one list (`docs/inbox.md` §9). A Hermes without the
                    // route answers 404: the connection's own session list is read instead, quietly.
                    do {
                        let merged = try await watchingForBusy(checkLegacyLiveness: false) {
                            try await roster.boardClient.profileSessions(archived: .exclude, limit: limit, offset: 0)
                        }
                        guard requestAccess == sessionsAccess else { return }
                        let rows = ProfileRows.tagged(merged.sessions, home: bot.profileName)
                        page = SessionPage(sessions: rows, hasMore: merged.hasMore(offset: 0, limit: limit))
                        fetchedLimit = limit
                        listsEveryProfile = true
                    } catch {
                        guard requestAccess == sessionsAccess else { return }
                        guard BackendClient.isMissingRoute(error) else { throw error }
                        profilesRouteMissing = ObjectIdentifier(roster)
                        if listsEveryProfile {
                            listsEveryProfile = false
                            unread.forgetProfiled()
                        }
                        page = try await watchingForBusy(checkLegacyLiveness: false) {
                            try await backend.sessionPage(limit: limit, offset: 0, profile: backendProfile)
                        }
                        fetchedLimit = min(100, limit)
                    }
                } else {
                    if listsEveryProfile {
                        listsEveryProfile = false
                        unread.forgetProfiled()
                    }
                    page = try await watchingForBusy(checkLegacyLiveness: false) {
                        try await backend.sessionPage(limit: limit, offset: 0, profile: backendProfile)
                    }
                    fetchedLimit = min(100, limit)
                }
                guard requestAccess == sessionsAccess else { return }
                recordBackendSuccess(for: .sessions)
                applyRefreshedSessions(page, fetchedLimit: fetchedLimit, generation: generation)
            } catch is CancellationError {
            } catch is TooSlow {
                guard requestAccess == sessionsAccess else { return }
                if !connection.isOnline { connection = .online(version: nil) }
                retrySessionsWhileBusy()
            } catch {
                guard requestAccess == sessionsAccess else { return }
                switch recordBackendFailure(error, for: .sessions) {
                case .legacy where hasLegacyAPIKey:
                    if let client {
                        await refreshSessionsFromLegacy(client, limit: limit, generation: generation)
                    } else {
                        failSessionsRefresh(with: sessionsError(from: error), rawError: error)
                    }
                case .missing:
                    updateBusy { $0.reset() }
                    connection = .failed(sessionsRouteError(.missing))
                case .needsSignIn:
                    updateBusy { $0.reset() }
                    connection = .failed(sessionsRouteError(.needsSignIn))
                case .backend, .legacy:
                    failSessionsRefresh(with: sessionsError(from: error), rawError: error)
                }
            }
        case .legacy:
            guard let client else { return }
            isLoadingSessions = true
            defer { isLoadingSessions = false }
            if listsEveryProfile {
                listsEveryProfile = false
                unread.forgetProfiled()
            }
            await refreshSessionsFromLegacy(client, limit: limit, generation: generation)
        case .missing:
            updateBusy { $0.reset() }
            connection = .failed(sessionsRouteError(.missing))
        case .needsSignIn:
            updateBusy { $0.reset() }
            showUnavailableSessionsRoute()
        }
    }

    private func refreshSessionsFromLegacy(_ client: HermesClient, limit: Int, generation: Int) async {
        let requestAccess = sessionsAccess
        do {
            let page = try await watchingForBusy { try await client.sessions(limit: limit) }
            guard requestAccess == sessionsAccess else { return }
            applyRefreshedSessions(page, fetchedLimit: limit, generation: generation)
        } catch is CancellationError {
        } catch is TooSlow {
            guard requestAccess == sessionsAccess else { return }
            // Too slow, but alive: a busy Mac, not an offline one. Try again shortly.
            if !connection.isOnline { connection = .online(version: nil) }
            retrySessionsWhileBusy()
        } catch {
            guard requestAccess == sessionsAccess else { return }
            let failure = error as? HermesError ?? .invalidResponse(error.localizedDescription)
            failSessionsRefresh(with: failure, rawError: error)
        }
    }

    private func applyRefreshedSessions(_ page: SessionPage, fetchedLimit: Int, generation: Int) {
        // A refresh started while this read was out: its answer is the list now.
        guard listPaging.accepts(generation) else { return }
        let localOnly = allSessions.filter { local in
            // Keep rows this device just created if the list hasn't caught up yet.
            conversations[local.stableID]?.isWorking == true && !page.sessions.contains { $0.stableID == local.stableID }
        }
        // Most refreshes bring nothing new: an unchanged list redraws nothing and recounts
        // nothing (the sidebar, the open chat's title and the unread counts all read it).
        // Hermes back-fills pinned chats whatever their `archived`: a settled one lists in
        // Settled, never here (`docs/inbox.md` §2a). A settle still on its way to the gateway
        // isn't undone by a page read before the gateway had it (`PendingSettles`).
        let fresh = settlePending.main(localOnly + ScheduledRuns.kept(page.sessions.filter { !$0.isInternalChild && !$0.archived }))
        // A waiting chat Hermes lists now got its message (Hermes stores a chat with its first).
        let stillWaiting = WaitingChat.remaining(waitingChats, gatewayListed: Set(page.sessions.map(\.stableID)))
        if stillWaiting != waitingChats {
            for chat in waitingChats where !stillWaiting.contains(chat) {
                conversations[chat.rowKey]?.restoreWaiting(nil)
            }
            waitingChats = stillWaiting
            WaitingChatStore.save(stillWaiting, gateway: id)
        }
        if !hasFetchedSessions {
            hasFetchedSessions = true
            if fresh == allSessions { keepSessions() }
        }
        if fresh != allSessions {
            allSessions = fresh
            widgets.markKnownChats()
        }
        // The list is in hand: the chats already running can say when their turns began
        // (`workingSince`, `docs/inbox.md` §2a).
        if !hasWorkingBaseline { noteWorkingStarted() }
        LaunchTrace.mark("chat list fetched (\(fresh.count))", id: "chat list fetched")
        #if HERMES_PUSH
        // Reads waiting for the push plugin are judged against this list (`PushReadQueue`).
        PushCenter.shared.chatListFetched(self)
        #endif
        hasMoreSessions = page.hasMore
        nextSessionOffset = fetchedLimit
        listPaging.nextOffset = fetchedLimit
        listPaging.hasMore = page.hasMore
        for session in allSessions {
            conversations[session.stableID]?.adoptSessionID(session.id)
            // A model picked on another device follows into the open chat (`docs/sessions-and-models.md` §4).
            conversations[session.stableID]?.sessionRowReported(model: session.model)
        }
        if case .failed = connection { connection = .online(version: nil) }
        if roster == nil || roster?.hasLiveList == true {
            reconcileSelectedProfile()
        }
        prefetchRecent()
        // The list moved: Settled's count and its rows while it's open, and Snoozed's records.
        settled.refresh()
        snoozed.refresh()
    }

    private func failSessionsRefresh(with failure: HermesError, rawError: any Error) {
        // It answered (an error, not a timeout or a proxy giving up): not busy. Kept rows don't
        // hide a first read that failed.
        if !BackendClient.isSlowAnswer(rawError) { updateBusy { $0.reset() } }
        #if os(macOS)
        // After the first list, refresh failures leave the connection label unchanged.
        if hasFetchedSessions { noteTranscriptRefusal(failure) }
        #endif
        if !hasFetchedSessions { connection = .failed(failure) }
    }

    private func showUnavailableSessionsRoute() {
        // No request was made. Keep the normal connection label while the socket reconnects.
        #if os(macOS)
        projectingSessionsRoute = roster != nil && roster?.isSignInRequired != true
        defer { projectingSessionsRoute = false }
        #endif
        connection = .failed(roster != nil ? sessionsRouteError(.needsSignIn) : store.missingKey(for: bot))
    }

    private func sessionsRouteError(_ decision: BackendRouteDecision) -> HermesError {
        switch decision {
        case .missing:
            let failure = BackendCapabilities.Failure.backendUpgradeRequired(
                domain: .sessions,
                detail: missingDetail(for: .sessions)
            )
            return .server(status: 404, code: "backend_upgrade_required", message: failure.localizedDescription)
        case .needsSignIn:
            let failure = BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            return .server(status: 401, code: "needs_sign_in", message: failure.localizedDescription)
        case .backend, .legacy:
            return .invalidResponse("Unable to load sessions.")
        }
    }

    private func sessionsError(from error: any Error) -> HermesError {
        if let error = error as? HermesError { return error }
        if let failure = error as? BackendClient.Failure {
            switch failure {
            case .http(let status, _):
                return .server(status: status, code: nil, message: failure.localizedDescription)
            case .rateLimited:
                return .rateLimited
            case .signInRequired, .invalidCredentials, .tokenNotFound:
                return .server(status: 401, code: "needs_sign_in", message: failure.localizedDescription)
            case .notHermes:
                return .invalidResponse(failure.localizedDescription)
            }
        }
        return .invalidResponse(error.localizedDescription)
    }

    /// A request that timed out while the gateway was there (`GatewayLiveness`): its Mac is slow,
    /// not gone.
    private struct TooSlow: Error {}

    /// Runs `work`, timed by `busySignal`: still going after 8 s while the gateway is there, back
    /// slowly, or timed out while it's there, the Mac is busy (unless the person's own turn
    /// explains it); back quickly, it may not be any more. A timeout with the gateway there
    /// throws `TooSlow`.
    private func watchingForBusy<T>(checkLegacyLiveness: Bool = true, _ work: () async throws -> T) async throws -> T {
        let ticket = busySignal.began()
        let watcher: Task<Void, Never>? = if checkLegacyLiveness {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let client = self?.client else { return }
                if (try? await client.liveness())?.isThere == true, !Task.isCancelled {
                    self?.updateBusy { $0.stillRunning(ticket) }
                }
            }
        } else {
            nil
        }
        defer { watcher?.cancel() }
        do {
            let result = try await work()
            updateBusy { $0.answered(ticket) }
            return result
        } catch {
            if checkLegacyLiveness, (error as? HermesError)?.isTimeout == true, let client,
               (try? await client.liveness())?.isThere == true {
                updateBusy { $0.timedOut(ticket) }
                throw TooSlow()
            }
            updateBusy { $0.ended(ticket) }
            throw error
        }
    }

    /// Changes `busySignal`, shows what it decides, and wakes when busy would clear by itself.
    private func updateBusy(_ change: (inout BusySignal) -> Void) {
        change(&busySignal)
        busySignal.settle()
        if busySignal.isBusy != isBusy { isBusy = busySignal.isBusy }
        busyClearing?.cancel()
        busyClearing = nil
        guard let clearsAt = busySignal.clearsAt else { return }
        busyClearing = Task { [weak self] in
            try? await Task.sleep(until: clearsAt, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.updateBusy { _ in }
        }
    }

    /// One of the person's own turns, here or in a Bot Chat, started or ended. What a turn holds
    /// up on the gateway (a chat list waits for its token counts) says nothing about the Mac. Each
    /// chat says so itself: a new chat's first turn runs before it's filed under its session.
    func ownTurnChanged(_ conversation: ConversationModel) {
        ownTurns.set(conversation, running: conversation.isWorking)
        ownTurnsCounted()
    }

    /// The chat stopped all its work (deleted, discarded, disconnected). Its `isWorking` never
    /// comes back down, so a turn it was running stops excusing slow answers here.
    func ownTurnCutOff(_ conversation: ConversationModel) {
        ownTurns.forget(conversation)
        ownTurnsCounted()
    }

    private func ownTurnsCounted() {
        let running = ownTurns.anyRunning
        updateBusy { $0.ownTurn(running: running) }
        roster?.ownTurn(running: running)
    }

    /// Another go at the chat list once a busy Mac has had a moment.
    private func retrySessionsWhileBusy() {
        guard busyRetry == nil else { return }
        busyRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled else { return }
            self.busyRetry = nil
            await self.refreshSessions()
        }
    }

    /// Chats whose transcript this launch fetched ahead.
    @ObservationIgnored private var prefetched: Set<String> = []

    /// The few most recent chats are fetched ahead into the transcript cache, so opening one
    /// shows it at once. Once per chat per launch, after a pause (never competing with the chat
    /// being opened), and not in Low Power Mode.
    private func prefetchRecent() {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        switch route(.sessions) {
        case .backend:
            guard roster != nil else { return }
        case .legacy:
            guard client != nil else { return }
        case .missing, .needsSignIn:
            return
        }
        let recent = sessions.sorted { $0.activityDate > $1.activityDate }.prefix(3)
            .filter { !prefetched.contains($0.stableID) && conversations[$0.stableID]?.isEmpty != false }
        guard !recent.isEmpty else { return }
        prefetched.formUnion(recent.map(\.stableID))
        let gateway = bot.id
        let profile = backendProfile ?? "default"
        // A chat may open or disappear even during the initial pause.
        let requests = recent.map { session in
            (session, TranscriptCache.Prefetch("\(gateway.uuidString)-\(session.stableID)", sessionID: session.id))
        }
        let requestAccess = sessionsAccess
        let job = UUID()
        prefetchTasks[job] = Task(priority: .utility) { [weak self] in
            defer { self?.prefetchTasks[job] = nil }
            try? await Task.sleep(for: .seconds(2))

            @MainActor func handleFailure(_ error: any Error) {
                #if os(macOS)
                guard !Task.isCancelled, let self, self.sessionsAccess == requestAccess else { return }
                let failure = self.sessionsError(from: error)
                // An individual chat can be forbidden even with a valid sign-in.
                if case .server(403, _, _) = failure { return }
                self.noteTranscriptRefusal(failure)
                #endif
            }
            @MainActor func legacyTranscript(_ client: HermesClient, id: String) async -> SessionTranscript? {
                do {
                    return try await client.transcript(sessionID: id)
                } catch HermesError.unauthorized {
                    #if os(macOS)
                    // The legacy client folds 401 and 403 together. Confirm with a keyed
                    // gateway request before revoking every chat on this connection.
                    guard !Task.isCancelled, self?.sessionsAccess == requestAccess else { return nil }
                    do { _ = try await client.capabilities() }
                    catch {
                        guard !Task.isCancelled, let self, self.sessionsAccess == requestAccess else { return nil }
                        self.noteTranscriptRefusal(self.sessionsError(from: error))
                    }
                    #endif
                } catch {
                    handleFailure(error)
                }
                return nil
            }
            for (session, request) in requests {
                guard !Task.isCancelled, self?.sessionsAccess == requestAccess,
                      let route = self?.route(.sessions) else { return }
                guard request.isCurrent else { continue }
                let transcript: SessionTranscript?
                if let keyProfile = session.keyProfile, let roster = self?.roster {
                    // Another profile's chat reads over the dashboard, under its profile.
                    do {
                        transcript = try await roster.boardClient.transcript(storedSessionID: session.id, profile: keyProfile)
                    } catch {
                        handleFailure(error)
                        continue
                    }
                } else {
                    switch route {
                    case .backend:
                        guard let roster = self?.roster else { continue }
                        do {
                            transcript = try await roster.transcript(
                                storedSessionID: session.id,
                                profile: profile,
                                limit: SessionTranscript.firstPage
                            )
                            guard !Task.isCancelled, self?.sessionsAccess == requestAccess else { return }
                            self?.recordBackendSuccess(for: .sessions)
                        } catch is CancellationError {
                            return
                        } catch {
                            handleFailure(error)
                            guard !Task.isCancelled, self?.sessionsAccess == requestAccess else { return }
                            guard case .legacy = self?.recordBackendFailure(error, for: .sessions),
                                  self?.hasLegacyAPIKey == true, let client = self?.client else { continue }
                            transcript = await legacyTranscript(client, id: session.id)
                        }
                    case .legacy:
                        guard let client = self?.client else { continue }
                        transcript = await legacyTranscript(client, id: session.id)
                    case .missing, .needsSignIn:
                        return
                    }
                }
                guard let self, !Task.isCancelled, self.sessionsAccess == requestAccess else { return }
                // A foreground read can confirm the kept rows without saving them again.
                guard let transcript, self.sessionsByKey[session.stableID]?.id == session.id,
                      self.conversations[session.stableID]?.isEmpty != false else { continue }
                request.save(transcript, gateway: gateway)
            }
        }
    }

    func loadMoreSessions() async {
        guard hasMoreSessions, !isLoadingSessions else { return }
        let requestAccess = sessionsAccess
        let generation = listPaging.generation
        let offset = listPaging.nextOffset
        func loadLegacyPage(_ client: HermesClient) async {
            do {
                let page = try await client.sessions(limit: 50, offset: offset)
                guard !Task.isCancelled, requestAccess == sessionsAccess else { return }
                appendSessionsPage(page, pageSize: 50, generation: generation, offset: offset)
            } catch {
                #if os(macOS)
                guard !Task.isCancelled, requestAccess == sessionsAccess else { return }
                noteTranscriptRefusal(sessionsError(from: error))
                #endif
            }
        }
        switch route(.sessions) {
        case .backend:
            guard let roster, let backend = Optional(roster.backendClient) else { return }
            isLoadingSessions = true
            defer { isLoadingSessions = false }
            do {
                let page: SessionPage
                if listsEveryProfile, roster.isConnected {
                    let merged = try await roster.boardClient.profileSessions(archived: .exclude, limit: 50, offset: offset)
                    page = SessionPage(
                        sessions: ProfileRows.tagged(merged.sessions, home: bot.profileName),
                        hasMore: merged.hasMore(offset: offset, limit: 50)
                    )
                } else {
                    page = try await backend.sessionPage(limit: 50, offset: offset, profile: backendProfile)
                }
                guard !Task.isCancelled, requestAccess == sessionsAccess else { return }
                recordBackendSuccess(for: .sessions)
                appendSessionsPage(page, pageSize: 50, generation: generation, offset: offset)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, requestAccess == sessionsAccess else { return }
                let decision = recordBackendFailure(error, for: .sessions)
                #if os(macOS)
                // A disconnected socket can project needsSignIn even for a 503. Only
                // an actual authentication failure should reach the 401 branch below.
                if BackendCapabilities.classifyProbe(from: error) != .unauthorized {
                    noteTranscriptRefusal(sessionsError(from: error))
                    guard requestAccess == sessionsAccess, decision != .needsSignIn else { return }
                }
                #endif
                switch decision {
                case .legacy where hasLegacyAPIKey:
                    if let client { await loadLegacyPage(client) }
                case .missing:
                    connection = .failed(sessionsRouteError(.missing))
                case .needsSignIn:
                    connection = .failed(sessionsRouteError(.needsSignIn))
                case .backend, .legacy:
                    break
                }
            }
        case .legacy:
            guard let client else { return }
            isLoadingSessions = true
            defer { isLoadingSessions = false }
            await loadLegacyPage(client)
        case .missing:
            connection = .failed(sessionsRouteError(.missing))
        case .needsSignIn:
            showUnavailableSessionsRoute()
        }
    }

    private func appendSessionsPage(_ page: SessionPage, pageSize: Int, generation: Int, offset: Int) {
        // A refresh landed while this page was out: its rows replace the list, so this page's
        // rows, read against the old one, would come back after the fresh ones.
        guard listPaging.accepts(generation) else { return }
        let known = Set(allSessions.map(\.stableID))
        // A settle still on its way isn't undone by a page read before the gateway had it.
        allSessions += settlePending.kept(ScheduledRuns.kept(page.sessions.filter { !known.contains($0.stableID) && !$0.isInternalChild && !$0.archived }))
        hasMoreSessions = page.hasMore
        nextSessionOffset = offset + pageSize
        listPaging.nextOffset = offset + pageSize
        listPaging.hasMore = page.hasMore
    }

    func loadModelOptions(refresh: Bool = false) async {
        switch route(.models) {
        case .backend:
            guard let backend = roster?.backendClient else { return }
            isRefreshingModels = true
            defer { isRefreshingModels = false }
            do {
                let data = try await backend.modelOptionsJSON(refresh: refresh, profile: backendProfile)
                modelOptions = try ModelOptions.read(data)
                recordBackendSuccess(for: .models)
                modelOptionsError = nil
                ModelOptionsCache.save(id, data: data)
            } catch is CancellationError {
            } catch {
                switch recordBackendFailure(error, for: .models) {
                case .legacy where hasLegacyAPIKey:
                    if let client, capabilities?.features.modelOptions != false {
                        await loadModelOptionsFromLegacy(client, refresh: refresh)
                    } else {
                        modelOptionsError = BackendCapabilities.Failure.backendUpgradeRequired(
                            domain: .models,
                            detail: missingDetail(for: .models)
                        ).localizedDescription
                    }
                case .missing:
                    modelOptionsError = BackendCapabilities.Failure.backendUpgradeRequired(
                        domain: .models,
                        detail: missingDetail(for: .models)
                    ).localizedDescription
                case .needsSignIn:
                    modelOptionsError = BackendCapabilities.Failure.needsSignIn(domain: .models).localizedDescription
                case .backend, .legacy:
                    // The picker says so with Try Again, instead of "Loading models…" for ever.
                    modelOptionsError = error.localizedDescription
                }
            }
        case .legacy:
            guard let client, capabilities?.features.modelOptions != false else { return }
            isRefreshingModels = true
            defer { isRefreshingModels = false }
            await loadModelOptionsFromLegacy(client, refresh: refresh)
        case .missing:
            modelOptionsError = BackendCapabilities.Failure.backendUpgradeRequired(
                domain: .models,
                detail: missingDetail(for: .models)
            ).localizedDescription
        case .needsSignIn:
            modelOptionsError = BackendCapabilities.Failure.needsSignIn(domain: .models).localizedDescription
        }
    }

    private func loadModelOptionsFromLegacy(_ client: HermesClient, refresh: Bool) async {
        do {
            let data = try await client.modelOptionsJSON(refresh: refresh)
            modelOptions = try ModelOptions.read(data)
            modelOptionsError = nil
            ModelOptionsCache.save(id, data: data)
        } catch is CancellationError {
        } catch {
            // The picker says so with Try Again, instead of "Loading models…" for ever.
            modelOptionsError = error.localizedDescription
        }
    }

    /// Why the last model list didn't load, while there's none to show.
    private(set) var modelOptionsError: String?

    /// Whether `profile` is another profile than the one this gateway's address serves.
    private func isForeign(_ profile: String?) -> Bool {
        guard let profile, !profile.isEmpty else { return false }
        return !ProfileRows.isHome(profile, home: bot.profileName)
    }

    /// The model list a chat in `profile` picks from: the gateway's own for its own profile (and
    /// when no profile is named), else that profile's once read. Nil while it loads.
    func modelOptions(for profile: String?) -> ModelOptions? {
        guard isForeign(profile), let profile else { return modelOptions }
        return profileModelOptions[profile]
    }

    /// Why the last model list for `profile` didn't load, while there's none to show.
    func modelOptionsError(for profile: String?) -> String? {
        guard isForeign(profile), let profile else { return modelOptionsError }
        return profileModelOptionsError[profile]
    }

    /// The model new turns use in `profile` when the person hasn't picked one.
    func defaultModelName(for profile: String?) -> String? {
        modelOptions(for: profile)?.model.map(Formatting.modelShortName)
    }

    /// Reads `profile`'s model list over the gateway (`model.options`, profile-scoped), once per
    /// connection unless `refresh`. The gateway's own profile reads the usual list instead.
    func loadModelOptions(for profile: String?, refresh: Bool = false) async {
        guard isForeign(profile), let profile else {
            if refresh || modelOptions == nil { await loadModelOptions(refresh: refresh) }
            return
        }
        if !refresh, profileModelOptions[profile] != nil { return }
        if let running = profileModelLoads[profile] {
            guard refresh else { return await running.value }
            running.cancel()
            profileModelLoads[profile] = nil
            profileModelLoadTokens[profile] = nil
        }
        guard let roster, roster.isConnected else {
            profileModelOptionsError[profile] = self.roster?.isSignInRequired == true
                ? BackendCapabilities.Failure.needsSignIn(domain: .models).localizedDescription
                : String(localized: "\(bot.name) isn't connected.")
            return
        }
        let token = UUID()
        profileModelLoadTokens[profile] = token
        profileModelOptionsError[profile] = nil
        let task = Task { [weak self] in
            var params: [String: JSONValue] = ["profile": .string(profile)]
            if refresh { params["refresh"] = .bool(true) }
            do {
                let reply = try await roster.request("model.options", params, timeout: .seconds(60))
                guard !Task.isCancelled else { return }
                let data = try JSONEncoder().encode(reply)
                let options = try ModelOptions.read(data)
                guard let self, self.profileModelLoadTokens[profile] == token else { return }
                self.profileModelOptions[profile] = options
                self.profileModelOptionsError[profile] = nil
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, let self, self.profileModelLoadTokens[profile] == token else { return }
                self.profileModelOptionsError[profile] = error.localizedDescription
            }
        }
        profileModelLoads[profile] = task
        await task.value
        if profileModelLoadTokens[profile] == token {
            profileModelLoads[profile] = nil
            profileModelLoadTokens[profile] = nil
        }
    }

    /// Add Key… for a provider without one (`model.save_key`, over Bot Mode), then the models again.
    func saveProviderKey(_ key: String, slug: String) async throws {
        guard let roster, roster.isConnected else {
            throw HermesError.invalidResponse(String(localized: "\(bot.name) isn't connected, so the key can't be saved there from here."))
        }
        var params: [String: JSONValue] = ["slug": .string(slug), "api_key": .string(key)]
        if let profile = bot.profileName { params["profile"] = .string(profile) }
        _ = try await roster.request("model.save_key", params, timeout: .seconds(30))
        await loadModelOptions(refresh: true)
    }

    /// The model new turns will use when the user hasn't picked one.
    var defaultModelName: String? {
        modelOptions?.model.map(Formatting.modelShortName)
    }

    // MARK: - Session actions

    /// Routes an operation in the `.sessions` domain atomically: backend-first when signed in,
    /// falling back once to legacy on unrouted 404 / `-32601` for dual-configured records,
    /// surfacing `.needsSignIn` on 401 (never falling back), and `.backendUpgradeRequired` when
    /// a pure-backend record lacks the route.
    private func performSessionRoute<T>(
        backend backendWork: (BackendClient) async throws -> T,
        legacy legacyWork: (HermesClient) async throws -> T
    ) async throws -> T? {
        switch route(.sessions) {
        case .backend:
            guard let backend = roster?.backendClient else {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            do {
                let result = try await backendWork(backend)
                recordBackendSuccess(for: .sessions)
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                switch recordBackendFailure(error, for: .sessions) {
                case .legacy where hasLegacyAPIKey:
                    guard let client else {
                        throw BackendCapabilities.Failure.backendUpgradeRequired(
                            domain: .sessions,
                            detail: missingDetail(for: .sessions)
                        )
                    }
                    return try await legacyWork(client)
                case .missing:
                    throw BackendCapabilities.Failure.backendUpgradeRequired(
                        domain: .sessions,
                        detail: missingDetail(for: .sessions)
                    )
                case .needsSignIn:
                    throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
                case .backend, .legacy:
                    throw sessionsError(from: error)
                }
            }
        case .legacy:
            guard let client else { return nil }
            return try await legacyWork(client)
        case .missing:
            throw BackendCapabilities.Failure.backendUpgradeRequired(
                domain: .sessions,
                detail: missingDetail(for: .sessions)
            )
        case .needsSignIn:
            if roster != nil {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            return nil
        }
    }

    func rename(_ session: HermesSession, to title: String) async throws {
        guard roster != nil || client != nil else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = trimmed.isEmpty ? nil : String(trimmed.prefix(100))
        if let keyProfile = session.keyProfile {
            guard let backend = roster?.boardClient ?? roster?.backendClient else {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            try await backend.editSession(
                storedSessionID: session.id,
                profile: keyProfile,
                fields: ["title": newTitle.map(JSONValue.string) ?? .null]
            )
            var updated = self.session(forKey: session.stableID) ?? session
            updated.title = newTitle
            replace(session, with: updated)
            return
        }
        let updated = try await performSessionRoute(
            backend: { backend -> HermesSession in
                let receipt = try await backend.fencedPatchSession(
                    id: session.id,
                    title: newTitle ?? "",
                    profile: self.backendProfile
                )
                var patched = self.session(forKey: session.stableID) ?? session
                if let echoed = receipt["title"]?.stringValue {
                    patched.title = echoed.isEmpty ? nil : echoed
                } else {
                    patched.title = newTitle
                }
                return patched
            },
            legacy: { try await $0.renameSession(id: session.id, title: newTitle) }
        )
        if let updated { replace(session, with: updated) }
    }

    func isAutoNaming(_ session: HermesSession) -> Bool {
        autoNamingIDs.contains(session.stableID)
    }

    /// Auto-naming calls `llm.oneshot` on the Bot Mode socket, so it requires a connected roster
    /// and is disabled while a request for the same chat is already in flight (`docs/inbox.md` §5).
    func canAutoName(_ session: HermesSession) -> Bool {
        roster?.isConnected == true && !isAutoNaming(session)
    }

    /// Names the chat from its opening user message and recent turns using `llm.oneshot`
    /// (`task: "title_generation"`), then writes the title back via `rename(_:to:)`
    /// (`docs/inbox.md` §5).
    func autoName(_ session: HermesSession) async throws {
        let key = session.stableID
        guard !autoNamingIDs.contains(key) else { return }
        guard let roster, roster.isConnected else {
            throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
        }
        autoNamingIDs.insert(key)
        defer { autoNamingIDs.remove(key) }

        let targetProfile = session.keyProfile ?? session.profile ?? backendProfile

        let recent = try await fetchAutoTitleTranscript(for: session, limit: 60, order: "latest")
        let opening: [SessionMessage]
        if recent.hasEarlier {
            opening = (try? await fetchAutoTitleTranscript(for: session, limit: 12, order: "oldest"))?.messages ?? []
        } else {
            opening = []
        }
        let messages = AutoTitle.mergeMessages(opening: opening, recent: recent.messages)
        guard let excerpt = AutoTitle.excerpt(from: messages) else {
            throw HermesError.invalidResponse(
                String(localized: "There aren't enough messages in this chat to name it.")
            )
        }

        let language = try? await roster.boardClient.titleGenerationLanguage(profile: targetProfile)
        let params = AutoTitle.oneshotParams(excerpt: excerpt, language: language, profile: targetProfile)
        let result = try await roster.request("llm.oneshot", params, timeout: .seconds(60))
        guard let rawTitle = result["text"]?.stringValue,
              let cleaned = AutoTitle.cleanTitle(rawTitle)
        else {
            throw HermesError.invalidResponse(
                String(localized: "Hermes couldn't come up with a title for this chat.")
            )
        }

        try await rename(session, to: cleaned)
    }

    private func fetchAutoTitleTranscript(
        for session: HermesSession,
        limit: Int,
        order: String
    ) async throws -> SessionTranscript {
        if let keyProfile = session.keyProfile {
            guard let backend = roster?.boardClient ?? roster?.backendClient else {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            return try await backend.transcript(
                storedSessionID: session.id,
                profile: keyProfile,
                limit: limit,
                order: order
            )
        }
        let profile = session.profile ?? backendProfile ?? "default"
        let transcript = try await performSessionRoute(
            backend: { backend in
                try await backend.transcript(
                    storedSessionID: session.id,
                    profile: profile,
                    limit: limit,
                    order: order
                )
            },
            legacy: { client in
                try await client.transcript(sessionID: session.id, limit: limit, order: order)
            }
        )
        guard let transcript else {
            throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
        }
        return transcript
    }

    func setPinned(_ session: HermesSession, _ pinned: Bool) async throws {
        guard roster != nil || client != nil else { return }
        // A project chat older than the loaded pages joins the list as it's pinned: Hermes lists
        // every pinned chat, so the next read would bring it anyway.
        let joined = pinned && !allSessions.contains { $0.stableID == session.stableID }
        if joined {
            var row = session
            row.pinned = true
            allSessions.append(row)
        } else if let index = allSessions.firstIndex(where: { $0.stableID == session.stableID }) {
            allSessions[index].pinned = pinned
        }
        do {
            if let keyProfile = session.keyProfile {
                guard let backend = roster?.boardClient ?? roster?.backendClient else {
                    throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
                }
                try await backend.editSession(
                    storedSessionID: session.id,
                    profile: keyProfile,
                    fields: ["pinned": .bool(pinned)]
                )
                var updated = self.session(forKey: session.stableID) ?? session
                updated.pinned = pinned
                replace(session, with: updated)
            } else {
                let updated = try await performSessionRoute(
                    backend: { backend -> HermesSession in
                        let receipt = try await backend.fencedPatchSession(
                            id: session.id,
                            pinned: pinned,
                            profile: self.backendProfile
                        )
                        var patched = self.session(forKey: session.stableID) ?? session
                        patched.pinned = receipt["pinned"]?.boolValue ?? pinned
                        return patched
                    },
                    legacy: { try await $0.setSessionFlags(id: session.id, pinned: pinned) }
                )
                if let updated { replace(session, with: updated) }
            }
        } catch {
            if joined {
                allSessions.removeAll { $0.stableID == session.stableID }
            } else if let index = allSessions.firstIndex(where: { $0.stableID == session.stableID }) {
                allSessions[index].pinned = !pinned
            }
            throw error
        }
    }

    /// Settle (`docs/inbox.md` §5): Hermes archives the chat, and it moves to Settled. Settling the
    /// open chat opens the next one in Main (the one above it if it was last; nothing if Main is
    /// empty); on iPhone, settled from the list, the list stays.
    func archive(_ session: HermesSession) async throws {
        guard roster != nil || client != nil else { return }
        let key = session.stableID
        let index = allSessions.firstIndex { $0.stableID == key }
        let next = InboxNext.after(key, in: inboxSections.main.map(\.stableID))
        // A list read from before the gateway has it can't put the row back in Main, or take it
        // out of Settled (`PendingSettles`).
        let token = settlePending.begin(.settling, row: session)
        allSessions.removeAll { $0.stableID == key }
        settled.settledHere(session)
        if selection == .session(key) {
            if navigation.showsDetail, let next {
                selection = .session(next)
            } else {
                closeSelection()
            }
        }
        // Undo is offered at once, not once a busy Mac has answered.
        recentlyArchived = session
        let call = Task {
            if let keyProfile = session.keyProfile {
                guard let backend = self.roster?.boardClient ?? self.roster?.backendClient else {
                    throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
                }
                try await backend.editSession(
                    storedSessionID: session.id,
                    profile: keyProfile,
                    fields: ["archived": .bool(true)]
                )
            } else {
                _ = try await self.performSessionRoute(
                    backend: { _ = try await $0.fencedPatchSession(id: session.id, archived: true, profile: self.backendProfile) },
                    legacy: { _ = try await $0.setSessionFlags(id: session.id, archived: true) }
                )
            }
        }
        archiving[session.stableID] = call
        defer { if archiving[session.stableID] == call { archiving[session.stableID] = nil } }
        do {
            try await call.value
            // A newer change (Undo, or a second Settle) owns the row now, and puts it where it goes.
            guard settlePending.settle(token, for: key) else { return }
            // A list read between Settle and here (the gateway didn't have it yet) took the row.
            if let back = allSessions.firstIndex(where: { $0.stableID == key }) {
                allSessions.remove(at: back)
            }
        } catch {
            // A newer change owns the row now: it put it back, or settled it again.
            guard settlePending.settle(token, for: key) else { return }
            // Undone meanwhile: the row is back and the chat was never archived; nothing to say.
            let undone = recentlyArchived?.stableID != key && allSessions.contains { $0.stableID == key }
            if recentlyArchived?.stableID == key { recentlyArchived = nil }
            settled.unsettledHere(key)
            if !allSessions.contains(where: { $0.stableID == key }) {
                allSessions.insert(session, at: min(index ?? 0, allSessions.count))
            }
            if !undone { throw error }
        }
    }

    /// Un-settle (or Undo a settle): back at the top of Main at once; the gateway's row replaces
    /// it when it answers.
    func unarchive(_ session: HermesSession) async throws {
        guard roster != nil || client != nil else { return }
        let key = session.stableID
        if recentlyArchived?.stableID == key { recentlyArchived = nil }
        settled.unsettledHere(key)
        var row = session
        row.archived = false
        if !allSessions.contains(where: { $0.stableID == key }) {
            allSessions.append(row)
        }
        // Listed first: return times are kept only for listed chats.
        noteReturned(key)
        // This supersedes the settle still on its way, and a list read from before the gateway has
        // this one can't take the row out of Main or put it back in Settled (`PendingSettles`).
        let token = settlePending.begin(.unsettling, row: row)
        defer { settlePending.settle(token, for: key) }
        // After the archive still on its way: two calls in flight could land in either order.
        if case .failure? = await archiving[key]?.result {
            return // it never was archived
        }
        do {
            let updated: HermesSession?
            if let keyProfile = session.keyProfile {
                guard let backend = roster?.boardClient ?? roster?.backendClient else {
                    throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
                }
                try await backend.editSession(
                    storedSessionID: session.id,
                    profile: keyProfile,
                    fields: ["archived": .bool(false)]
                )
                var patched = self.session(forKey: session.stableID) ?? session
                patched.archived = false
                updated = patched
            } else {
                updated = try await performSessionRoute(
                    backend: { backend -> HermesSession in
                        let receipt = try await backend.fencedPatchSession(
                            id: session.id,
                            archived: false,
                            profile: self.backendProfile
                        )
                        var patched = self.session(forKey: session.stableID) ?? session
                        patched.archived = receipt["archived"]?.boolValue ?? false
                        return patched
                    },
                    legacy: { try await $0.setSessionFlags(id: session.id, archived: false) }
                )
            }
            if let updated {
                // A list read between Undo and here (the gateway still had it archived) took the row.
                if let index = allSessions.firstIndex(where: { $0.stableID == session.stableID }) {
                    allSessions[index] = updated
                } else {
                    allSessions.append(updated)
                }
            }
        } catch {
            allSessions.removeAll { $0.stableID == session.stableID }
            throw error
        }
    }

    // MARK: - Snoozed (`docs/inbox.md` §2a Snoozed)

    /// Sets a chat aside until `until` (nil: until the person brings it back). The plugin's record
    /// and Hermes' archive are written by `SnoozeWriter`; the row leaves the list only once both
    /// landed, so a plugin that can't be reached changes nothing.
    func snooze(_ session: HermesSession, until: Date?) async throws {
        guard roster != nil || client != nil else { return }
        try await snoozed.snooze(session, until: until)
    }

    /// Brings a snoozed chat back to Main: `archived: false`, then the plugin's record.
    func unSnooze(_ session: HermesSession) async throws {
        guard roster != nil || client != nil else { return }
        try await snoozed.unsnooze(session)
    }

    /// Changes how long a snoozed chat stays aside, leaving it snoozed.
    func changeSnoozeDuration(_ session: HermesSession, until: Date?) async throws {
        guard roster != nil || client != nil else { return }
        try await snoozed.changeDuration(session, until: until)
    }

    /// The record and its archive landed: the chat leaves the list, like a settle.
    func noteSnoozed(_ session: HermesSession) {
        allSessions.removeAll { $0.stableID == session.stableID }
    }

    /// A snoozed chat's time came (or Un-snooze landed): back at the top of Main.
    func noteSnoozeRestored(_ session: HermesSession) {
        var row = session
        row.archived = false
        if let index = allSessions.firstIndex(where: { $0.stableID == session.stableID }) {
            allSessions[index] = row
        } else {
            list(row)
        }
        noteReturned(row.stableID)
    }

    /// The `archived` half of a snooze write, through the same revision fence as every sidebar
    /// edit. The error keeps its 404: a session Hermes no longer holds is not retried.
    func setArchivedForSnooze(_ session: HermesSession, archived: Bool) async throws {
        do {
            if let keyProfile = session.keyProfile {
                guard let backend = roster?.boardClient ?? roster?.backendClient else {
                    throw SnoozeEffectError.unavailable
                }
                try await backend.editSession(storedSessionID: session.id, profile: keyProfile,
                                              fields: ["archived": .bool(archived)])
            } else {
                _ = try await performSessionRoute(
                    backend: { _ = try await $0.fencedPatchSession(id: session.id, archived: archived,
                                                                   profile: self.backendProfile) },
                    legacy: { _ = try await $0.setSessionFlags(id: session.id, archived: archived) }
                )
            }
        } catch {
            throw SnoozeEffectError.from(error)
        }
    }

    func delete(_ session: HermesSession) async throws {
        if let waiting = waitingChat(forKey: session.stableID) {
            await discardWaiting(waiting)
            return
        }
        guard roster != nil || client != nil else { return }
        if let keyProfile = session.keyProfile {
            guard let backend = roster?.boardClient ?? roster?.backendClient else {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            try await backend.deleteSession(storedSessionID: session.id, profile: keyProfile)
        } else {
            _ = try await performSessionRoute(
                backend: { try await $0.deleteSession(storedSessionID: session.id, profile: self.backendProfile) },
                legacy: { try await $0.deleteSession(id: session.id) }
            )
        }
        allSessions.removeAll { $0.stableID == session.stableID }
        // A snoozed chat's record goes with it, without waiting for reconciliation to find it.
        snoozed.forget(session)
        // Its widgets' sort, filter and step go with the chat (`docs/widgets.md` §4).
        if let shown = conversations[session.stableID]?.widgetFacts.shown { widgets.forgetViews(shown) }
        conversations[session.stableID]?.cancelAll()
        conversations[session.stableID] = nil
        conversationAskedAt[session.stableID] = nil
        #if os(macOS)
        app?.invalidateWarmTranscript(workspaceID: id, conversationKey: session.stableID)
        #endif
        TranscriptCache.remove("\(bot.id.uuidString)-\(session.stableID)")
        KeptTurns().set(KeptTurn(), for: "\(bot.id.uuidString)-\(session.stableID)")
        // What waited to go in it goes with it.
        FollowUpQueueStore.save([], key: session.stableID)
        FollowUpQueueStore.saveOutbox([], key: session.stableID)
        if selection == .session(session.stableID) {
            closeSelection()
        }
    }

    /// Opens a branch the gateway made (`session.branch`); `text` is sent in it once it loads
    /// (Edit and Resend).
    func openBranch(storedID: String, title: String?, from parent: HermesSession?, thenSend text: String?) {
        // Made now, holding the parent's messages: its row's time is its newest message's
        // (`RowTime`), the parent's until something is sent in it.
        var row = HermesSession(id: storedID, lastActive: parent?.lastActive ?? .now)
        row.title = title
        row.source = parent?.source ?? PreviewBridge.sessionSource
        row.preview = parent?.preview
        row.profile = parent?.profile
        row.keyProfile = parent?.keyProfile
        row.gitRepoRoot = parent?.gitRepoRoot
        if !allSessions.contains(where: { $0.stableID == row.stableID }) {
            allSessions.insert(row, at: 0)
        }
        let branch = conversation(forKey: row.stableID)
        if let text { branch.sendWhenLoaded(text) }
        selection = .session(row.stableID)
    }

    /// Branches a conversation and opens the branch.
    func fork(_ session: HermesSession) async throws {
        guard roster != nil || client != nil else { return }
        let outcome: (row: HermesSession, endedParent: Bool)?
        if let keyProfile = session.keyProfile {
            // Another profile's chat forks over the dashboard (`session.branch`): the gateway's
            // own fork only knows its profile. The stored id goes with the row's profile, and
            // Hermes resolves the chat under it (`docs/inbox.md` §9).
            guard let roster else {
                throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
            }
            var params: [String: JSONValue] = [
                "session_id": .string(conversations[session.stableID]?.runtimeSessionID ?? session.id),
                "idempotency_key": .string(UUID().uuidString),
            ]
            if let profile = session.profile ?? Optional(keyProfile), !profile.isEmpty {
                params["profile"] = .string(profile)
            }
            let branch = try await roster.request("session.branch", params)
            guard let stored = branch["stored_session_id"]?.stringValue else {
                throw HermesError.invalidResponse("session.branch")
            }
            var row = HermesSession(id: stored)
            row.title = branch["title"]?.stringValue
            row.profile = session.profile
            row.keyProfile = session.keyProfile
            row.gitRepoRoot = session.gitRepoRoot
            outcome = (row, true)
        } else {
            outcome = try await performSessionRoute(
                backend: { _ -> (HermesSession, Bool) in
                    guard let roster = self.roster else {
                        throw BackendCapabilities.Failure.needsSignIn(domain: .sessions)
                    }
                    var params: [String: JSONValue] = [
                        "parent_session_id": .string(session.id),
                        "idempotency_key": .string(UUID().uuidString),
                    ]
                    if let profile = self.backendProfile, !profile.isEmpty {
                        params["profile"] = .string(profile)
                    }
                    let result = try await roster.request("session.branch_stored", params)
                    guard let stored = result["stored_session_id"]?.stringValue ?? result["session_id"]?.stringValue else {
                        throw HermesError.invalidResponse("session.branch_stored")
                    }
                    var row = HermesSession(id: stored, lastActive: session.lastActive ?? .now)
                    row.title = result["title"]?.stringValue
                    row.source = session.source ?? PreviewBridge.sessionSource
                    row.model = session.model
                    row.parentSessionID = session.id
                    row.preview = session.preview
                    row.profile = session.profile
                    row.keyProfile = session.keyProfile
                    row.gitRepoRoot = session.gitRepoRoot
                    return (row, false)
                },
                legacy: { client -> (HermesSession, Bool) in
                    let branch = try await client.forkSession(id: session.id)
                    return (branch, true)
                }
            )
        }
        guard let outcome else { return }
        var row = outcome.row
        // Hermes' answer has the copied messages' activity; the row's time is theirs (`RowTime`).
        row.lastActive = row.lastActive ?? session.lastActive
        row.preview = row.preview ?? session.preview
        row.source = row.source ?? session.source
        if !allSessions.contains(where: { $0.stableID == row.stableID }) {
            allSessions.insert(row, at: 0)
        }
        if outcome.endedParent, let index = allSessions.firstIndex(where: { $0.stableID == session.stableID }) {
            allSessions[index].endReason = "branched"
        }
        selection = .session(row.stableID)
    }

    private func replace(_ session: HermesSession, with updated: HermesSession) {
        if let index = allSessions.firstIndex(where: { $0.stableID == session.stableID }) {
            allSessions[index] = SettledList.merged(existing: allSessions[index], updated: updated)
        }
        settled?.update(updated)
        snoozed?.update(updated)
    }

    // MARK: - Staying connected

    /// While the app is in front the connection looks after itself, so a gateway that restarts
    /// (or a Mac that slept, or Tailscale coming back) needs no Retry: offline, it tries again
    /// after 2, 4, 8, 16, then every 30 s; online, a health check every 30 s notices a gateway
    /// that went away, so the app says so and comes back by itself. A Mac app behind other apps
    /// checks every 2 minutes, and again as it comes to the front (`cameToFront`).
    @ObservationIgnored private var keeper: Task<Void, Never>?
    private static let healthInterval: Double = 30
    private static let healthIntervalInBack: Double = 120
    @ObservationIgnored private var lastHealthCheck = Date.distantPast
    /// The device's route: coming back reconnects at once, changing proves the connection.
    @ObservationIgnored private var networkRoute: RouteWatcher?

    func keepConnected() {
        // Backend connections rely on `BotRoster`'s WebSocket heartbeat and RouteWatcher.
        if bot.backend != nil || bot.isAwaitingBackendMigration {
            roster?.connectIfNeeded(quietly: true)
            return
        }
        if networkRoute == nil {
            networkRoute = RouteWatcher(label: "hermes.gateway.network") { [weak self] cameBack in
                self?.routeChanged(cameBack: cameBack)
            }
        }
        guard keeper == nil else { return }
        keeper = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                guard let delay = self?.nextCheck(after: misses) else { return }
                try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay * 0.1))
                guard !Task.isCancelled, let self else { return }
                switch self.connection {
                case .online:
                    misses = await self.isStillOnline() ? 0 : 1
                case .failed(let error) where !error.keepsChecking:
                    continue // a missing or rejected key, a gateway too old: the person fixes it
                case .connecting where self.connectTask != nil:
                    continue
                case .idle, .failed, .connecting:
                    // `.connecting` with no connect under way: the last one found the gateway too
                    // busy to finish (`performConnect`), so it goes again.
                    await self.connect(quietly: true)
                    guard self.connection.isOnline else {
                        misses += 1
                        continue
                    }
                    misses = 0
                    // Replies that lost their stream while the gateway was away pick up again.
                    for conversation in self.conversations.values {
                        conversation.resumeIfNeeded()
                    }
                }
            }
        }
    }

    /// The network came back, or now goes another way (Wi-Fi ↔ cellular, a VPN): offline, connect
    /// now instead of after the backoff; online, look now (an address that only the old route
    /// reached is offline as of this moment). Only while the connection is being kept.
    private func routeChanged(cameBack: Bool) {
        guard keeper != nil else { return }
        switch connection {
        case .online:
            checkConnectionNow()
        case .failed(let error) where !error.keepsChecking:
            break // a missing or rejected key, a gateway too old: the person fixes it
        case .connecting:
            break
        case .idle, .failed:
            // The keeper's backoff (built up while there was no route) starts over, and a connect
            // goes now. One already under way began before the route was back; if it fails, the
            // fresh keeper tries again in 2 s.
            stopKeepingConnected()
            keepConnected()
            Task { await connect(quietly: true) }
        }
    }

    /// Something else on the gateway's machine just went quiet (Bot Mode's socket): look now,
    /// rather than at the next health check, so the app says "Offline" before a send fails.
    func checkConnectionNow() {
        guard keeper != nil, connection.isOnline else { return }
        Task { _ = await isStillOnline() }
    }

    func stopKeepingConnected() {
        keeper?.cancel()
        keeper = nil
    }

    /// Seconds until the next look: online or waiting on the person, the health interval; a
    /// connect under way, a moment; offline, backing off from 2 s.
    private func nextCheck(after misses: Int) -> Double {
        switch connection {
        case .online: AppPresence.isInBack ? Self.healthIntervalInBack : Self.healthInterval
        case .failed(let error) where !error.keepsChecking: Self.healthInterval
        case .connecting: 5
        // No route at all: nothing to try until there is one (`routeChanged` connects then).
        case .idle, .failed:
            networkRoute?.isUp == false ? Self.healthInterval : misses == 0 ? 2 : min(Self.healthInterval, 2 * pow(2, Double(min(misses, 4))))
        }
    }

    /// The Mac app came to the front: a health check that's due (put off while it was behind)
    /// goes now, so "Connected" is current when it's read.
    func cameToFront() {
        guard Date.now.timeIntervalSince(lastHealthCheck) >= Self.healthInterval else { return }
        checkConnectionNow()
    }

    /// Two misses a few seconds apart count, so one slow answer from a busy machine doesn't
    /// flash "Offline". A health check that the gateway took and didn't answer in time is no miss:
    /// the gateway is there and busy (`GatewayLiveness`), and the status line says so.
    private func isStillOnline() async -> Bool {
        if bot.backend != nil {
            return roster?.state.isOnline ?? true
        }
        guard let endpoint = bot.baseURL, let client else { return true }
        lastHealthCheck = .now
        var failure: HermesError?
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(3)) }
            let ticket = busySignal.began()
            // Every way out ends the ticket; once answered, ending it again does nothing.
            defer { updateBusy { $0.ended(ticket) } }
            guard !Task.isCancelled, let liveness = try? await client.liveness() else { return true }
            switch liveness {
            case .answering:
                updateBusy { $0.answered(ticket) }
                return true
            case .busy:
                // A health check left unanswered: no turn of the person's holds that up.
                updateBusy {
                    $0.ended(ticket)
                    $0.sign()
                }
                return true
            case .unreachable(let error) where error.accessRefusal?.isSignIn == true:
                // The access gateway turned the app away (a sign-in that ran out or was revoked):
                // nothing gets through until the person signs in again, so the gateway shows it
                // now and the checks wait for them (`docs/connecting-and-voice.md` §11.10).
                guard connection.isOnline else { return false }
                connection = .failed(error)
                return false
            case .unreachable(let error):
                guard error.keepsChecking else { return true } // not a connection problem
                failure = error
            }
        }
        guard !Task.isCancelled, connection.isOnline, let failure else { return true }
        let explained = await explained(failure, endpoint: endpoint)
        guard connection.isOnline, bot.baseURL == endpoint else { return false }
        connection = .failed(explained)
        return false
    }

    /// The person signed in to the access gateway again: connect, then the replies that lost
    /// their stream when it turned the app away pick up where they stopped.
    func signedIn() {
        keepConnected()
        Task {
            await connect()
            guard connection.isOnline else { return }
            for conversation in conversations.values {
                conversation.resumeIfNeeded()
            }
        }
    }

    // MARK: - Foreground

    #if os(macOS)
    /// The Mac woke: the connection looks after itself again, the Bots' socket comes back, and
    /// replies that lost their stream while it slept pick up. Not "active": nothing counts as read.
    func didWake() {
        keepConnected()
        roster?.didWake()
        for conversation in conversations.values {
            conversation.resumeIfNeeded()
        }
        snoozed.refresh(forceHydration: true)
        Task {
            if connection.isOnline {
                await refreshSessions()
            } else {
                await connect(quietly: true)
            }
        }
    }
    #endif

    func didBecomeActive() {
        keepConnected()
        roster?.didBecomeActive()
        activity.appBecameActive()
        for conversation in conversations.values {
            conversation.resumeIfNeeded()
        }
        snoozed.refresh(forceHydration: true)
        Task {
            if connection.isOnline {
                await refreshSessions()
            } else {
                await connect()
            }
        }
    }

    /// The gateway was removed: its chats' drafts, goals and waiting messages on this device.
    func forgetLocalData() {
        widgets.forgetDevice()
        WidgetCache.removeAll(gateway: id)
        let held = Array(conversations.values) + backgroundChats + [draft].compactMap { $0 }
        for conversation in held { conversation.forgetLocalData() }
        var botNames = Set((roster?.profiles ?? []).map(\.name))
        if let roster { botNames.formUnion(roster.botConversations.keys) }
        // Every chat it listed, not only those held in memory: a chat never opened this launch
        // keeps its goal, its message parts and its Up Next queue all the same. A Bot Chat's queue
        // and goal are under its Bot's keys (`ChatLocalData`).
        let keys = ChatLocalData.keys(
            gateway: id,
            sessions: allSessions.map(\.stableID),
            waiting: waitingChats,
            bots: Array(botNames),
            extras: Array(releasedConversationKeys) + held.compactMap(\.stableKey)
        )
        ChatLocalData.forget(keys) { key in
            FollowUpQueueStore.save([], key: key)
            FollowUpQueueStore.saveOutbox([], key: key)
        }
        // The chats let go this launch kept theirs on the device all the same (`ConversationModel`).
        for key in releasedConversationKeys {
            KeptTurns().set(KeptTurn(), for: "\(id.uuidString)-\(key)")
        }
        releasedConversationKeys = []
        waitingChats = []
        WaitingChatStore.save([], gateway: id)
        UserDefaults.standard.removeObject(forKey: Self.selectedProfileKey(id))
        UserDefaults.standard.removeObject(forKey: Self.profileRailOrderKey(id))
        backgroundChats.removeAll()
    }

    /// The gateway is being removed: every page its chats show closes, the Preview's and the
    /// browser's, before its web data is touched (`docs/connecting-and-voice.md` §7).
    func closeWebViews() {
        let chats = Array(conversations.values) + backgroundChats + [draft].compactMap { $0 }
        for chat in chats { chat.inspectorIfLoaded?.closeWebViews() }
        roster?.closeWebViews()
    }

    func tearDown() {
        sessionsAccess = UUID()
        stopKeepingConnected()
        appPluginsModel?.tearDown()
        networkRoute?.cancel()
        networkRoute = nil
        roster?.tearDown()
        for conversation in conversations.values {
            conversation.cancelAll()
        }
        #if os(macOS)
        TranscriptWarmStore.revoke(workspaceID: id)
        #endif
        if let memoryWarningObserver { NotificationCenter.default.removeObserver(memoryWarningObserver) }
        memoryWarningObserver = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        // Chats not filed under a session yet: the draft, project drafts, background sends.
        draft.cancelAll()
        backgroundChats.forEach { $0.cancelAll() }
        // Kept until `forgetLocalData` has cleared their keys after the connection is down.
        projects.disconnected()
        settled.tearDown()
        snoozed.tearDown()
        unread.tearDown()
        activity.tearDown()
        widgets.tearDown()
        setupCenter?.tearDown()
        titleRefreshTasks.values.forEach { $0.cancel() }
        // Last, after the chats' `cancelAll` recounts that may have started it again.
        busyClearing?.cancel()
        busyClearing = nil
    }
}

extension Array where Element == TranscriptItem {
    var firstUserText: String? {
        for item in self {
            if case .user(let entry) = item, !entry.text.isEmpty { return entry.text }
        }
        return nil
    }
}
