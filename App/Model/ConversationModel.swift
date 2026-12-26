import CoreGraphics
import Foundation
import HermesKit
import Observation
import SwiftUI

/// One conversation: its transcript, the turn in flight and the composer draft.
@MainActor
@Observable
final class ConversationModel: Identifiable {
    enum LoadState: Equatable {
        case idle, loading, loaded
        case failed(HermesError)
    }

    let id = UUID()
    /// Identity that survives compression rotations (lineage root, or the first session id).
    private(set) var stableKey: String?
    /// The chat's key in the inbox (`UnreadStore`): its Bot, or its session.
    var inboxKey: String? { botName.map(UnreadStore.botKey) ?? stableKey }
    /// ⌘↓ (Jump to Latest): bumped, the transcript goes to the end.
    var jumpToLatestRequests = 0
    /// The transcript is scrolled up from the end (⌘↓ is offered only then, so at the end it still
    /// moves the composer's cursor).
    var isReadingBack = false
    /// The live session id used for API calls; compression can change it.
    private(set) var sessionID: String? {
        didSet { if oldValue != sessionID { checkpointGeneration &+= 1 } }
    }
    @ObservationIgnored private var checkpointGeneration = 0

    private(set) var items: [TranscriptItem] = [] {
        didSet {
            lastLineVersion &+= 1
            syncDerivedState()
            refreshWidgetFacts()
        }
    }
    /// Counts changes to what the chat list's last line is read from (`rowLastLine`): the rows,
    /// the message on its way and a turn that ended. It's worked out again only when they moved.
    @ObservationIgnored private(set) var lastLineVersion = 0
    @ObservationIgnored private var announcedLineVersion = 0
    @ObservationIgnored private var lineSawFinishedTurn = false
    private(set) var loadState: LoadState = .idle
    /// The user message of the turn in flight, shown until the server transcript has it.
    private(set) var pendingUser: UserEntry? { didSet { lastLineVersion &+= 1; syncDerivedState(); refreshWidgetFacts() } }
    /// What the chat's rows say about its widgets: answers, questions moved past (`docs/widgets.md` §5).
    private(set) var widgetFacts = WidgetChatFacts()
    @ObservationIgnored fileprivate var widgetHostStorage: WidgetHost?
    /// The turn in flight. Changes with every streamed token: only the transcript reads it
    /// directly; everything else reads the mirrors below. Observed by hand, so streamed words
    /// can go in without redrawing the transcript for each one (`applyToLive`).
    private(set) var live: LiveTurn? {
        get {
            access(keyPath: \.live)
            return liveStorage
        }
        set {
            withMutation(keyPath: \.live) {
                liveStorage = newValue
                liveVersion &+= 1
                liveSnapshot = nil
            }
            // Cleared outside a turn's finish (a refusal, a send given back): the next turn's
            // events held meanwhile never wait for a finish that won't come.
            if newValue == nil, nextTurn.isHolding, !isFinishing {
                Task { @MainActor [weak self] in self?.releaseNextTurn() }
            }
            wordsRedraw?.cancel()
            wordsRedraw = nil
            syncDerivedState()
        }
    }
    @ObservationIgnored private var liveStorage: LiveTurn?
    /// Words that went into the turn since the transcript last heard of it.
    @ObservationIgnored private var wordsRedraw: Task<Void, Never>?
    @ObservationIgnored private var liveVersion = 0
    @ObservationIgnored private var liveSnapshot: (version: Int, row: AssistantTurn?)?
    /// Keeps an already-readable streaming reply visible for the same turn if a live row's
    /// snapshot is transiently unavailable or regresses to an empty working state (`docs/chat.md` §2).
    @ObservationIgnored private var readingContinuity = LiveReadingContinuity()
    @ObservationIgnored private var lastReadingAnomaly: (turnID: String, anomaly: LiveReadingContinuity.Anomaly)?

    private func resetReadingContinuity() {
        readingContinuity.reset()
        lastReadingAnomaly = nil
    }

    /// The live turn as drawn. Its snapshot cleans the whole streamed text and relates its edits:
    /// made at most once per change to the turn, when something reads it, rather than on each of
    /// the many reads of `rows` (several events can change the turn between two frames, so it
    /// isn't made on every change either). Reading `live` keeps whoever reads this observing it.
    private var liveRow: AssistantTurn? {
        let current = live
        if let liveSnapshot, liveSnapshot.version == liveVersion { return liveSnapshot.row }
        let row = current?.snapshot
        liveSnapshot = (liveVersion, row)
        return row
    }
    /// A message whose answer was lost and that Hermes hasn't shown yet (`LostPrompt`): its card
    /// offers Send Again until the stored chat has it.
    @ObservationIgnored private var unconfirmed: LostPrompt?
    /// When the turn running at the last attach started (`turn_started_at`), to tell a turn Hermes
    /// took for a lost send from an older one.
    @ObservationIgnored private var attachedTurnStartedAt: Date?
    /// A turn `session.resume` found running while this chat still finished the last one
    /// (`RemoteTurnAttach`): it shows as soon as that finish hands over.
    @ObservationIgnored private var pendingRemoteTurn: (startedAt: Date?, continuingStored: Bool)?
    /// This connection's hold on the chat's session under Hermes 1.0 (`subscription_id` from
    /// `session.resume`), which `session.detach` names.
    @ObservationIgnored private var attachedSubscriptionID: String?
    /// Why the last turn didn't finish, shown under the transcript.
    private(set) var turnError: TurnFailure? {
        didSet { if turnError != oldValue { workspace?.activity.conversationChanged() } }
    }
    private(set) var isStopping = false {
        didSet { if isStopping != oldValue { watchStuckTurn() } }
    }
    /// The turn has ended and its transcript is being fetched; sending waits for it.
    private(set) var isFinishing = false {
        didSet { if isFinishing != oldValue { watchStuckTurn() } }
    }
    /// The turn `finishTurn` is reading the stored rows of: only that call clears `isFinishing`,
    /// not one a stuck-turn settle already gave up on (`settleStuckTurn`).
    @ObservationIgnored private var finishingTurn: UUID?
    /// The message going out hasn't been taken by the gateway yet (`docs/chat.md` §4): its bubble
    /// says "Sending…", then after a moment "Waiting for <Mac>…", until Hermes has it. A busy or
    /// away Mac only makes it wait; it's never given back for that.
    enum Delivery: Equatable { case sending, waiting }
    @ObservationIgnored private var delivery: Delivery?
    /// What the bubble says of it: nothing for a quick gateway (its answer comes first), "Sending…"
    /// after half a second, "Waiting for <Mac>…" once it's away, busy or 10 s have gone.
    private(set) var deliveryNote: Delivery? {
        didSet { if deliveryNote != oldValue { syncDerivedState() } }
    }
    @ObservationIgnored private var deliveryWatch: Task<Void, Never>?
    /// The message going out, kept on the device once it waits (`OutboxItem`).
    @ObservationIgnored private var outgoing: OutboxItem?
    /// The message going out is kept on the device before it waits: a voice message while the
    /// gateway transcribes it.
    @ObservationIgnored private var outgoingIsKept = false
    /// The gateway is transcribing the voice message going out (`docs/voice.md` §2): the live line
    /// says so.
    private(set) var isTranscribingVoice = false
    /// Messages a previous run of the app kept and never saw taken: looked for in the stored chat
    /// once it loads (`settleOutbox`).
    @ObservationIgnored private var keptFromBefore: [OutboxItem] = []
    /// A brand-new chat's first message on its way (`WaitingChat`): once it waits, kept on the
    /// device with the chat, listed meanwhile, and sent again after a relaunch (`docs/chat.md` §4).
    @ObservationIgnored private(set) var waitingChat: WaitingChat?
    /// The id a new chat is asked for under over the API server, and the key it's created with over
    /// the socket: the same on every try, so Hermes makes it once.
    @ObservationIgnored private var newChatID: String?
    @ObservationIgnored private var newChatCreateKey = UUID().uuidString
    /// The name `/new <name>` gave this chat before it has a session: its create stores it.
    @ObservationIgnored var newChatTitle: String?
    /// "Reconnecting…" while a detached run's event stream is down.
    private(set) var connectionNote: String? { didSet { syncDerivedState() } }
    /// Increments whenever a turn completes, for haptics and scroll anchoring.
    private(set) var completedTurns = 0
    private(set) var sentTurns = 0

    var draft = "" {
        didSet {
            let has = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if has != hasDraftText {
                hasDraftText = has
                if has, isWorking { Task { await SteerTip.typedWhileWorking.donate() } }
            }
            // A pill whose text was edited away goes with it.
            if !draftReferences.isEmpty {
                let valid = MessageParts.valid(draftReferences, in: draft)
                if valid != draftReferences { draftReferences = valid }
            }
        }
    }
    /// Bots and gateway files picked into the draft, where their plain form sits in it
    /// (`composerReferences`). The composer draws each as one atomic pill.
    var draftReferences: [MessageReference] = []
    /// A command waiting for its argument (`composerCommand`): the pill starts the field and
    /// the draft is the argument.
    var draftCommand: String?
    /// Changes only when the draft goes from empty to not, so views can react cheaply.
    private(set) var hasDraftText = false
    /// The person is dictating into the composer (its face listens).
    var isDictating = false
    /// A voice message recording or review is open in the composer (blocks composer collapse).
    var isRecordingVoice = false
    /// What the running turn is doing, for its Bot's face: thinking (`message.start`, reasoning),
    /// working while a tool runs, idle once it's done. Changes only when the mood does.
    private(set) var turnMood: BotMood = .idle
    /// The running turn's reply has words: what VoiceOver says once ("Replying"), never per word.
    private(set) var isReplying = false
    /// The gateway put this chat to sleep (`session.reclaimed`); the next message wakes it.
    private(set) var isResting = false
    var attachments: [ImageAttachment] = []
    /// Documents going with the next message.
    var files: [FileAttachment] = []
    /// A selection can still be downloading when the person presses Send.
    var pendingAttachmentImports = 0
    /// Skills chosen from the "/" menu for the next message, up to five (`composerSkills`).
    var skills: [String] = []
    /// The standing goal set with `/goal`, pinned above the composer until cleared.
    var goal: String? {
        didSet {
            guard goal != oldValue, let key = stableKey else { return }
            UserDefaults.standard.set(goal, forKey: "goal.\(key)")
        }
    }
    /// Command cards and notes made here: the server doesn't keep them, so they're put back
    /// after the item they followed (by its id, which stays when older pages load) whenever the
    /// transcript reloads. An answered question goes into its turn's reply instead
    /// (`QuestionPlacement`), until the stored one takes its place.
    @ObservationIgnored private var localItems: [(after: String?, item: TranscriptItem)] = []
    /// The `delegate_task` calls the rows and the running turn claim, read by
    /// `TranscriptView.unclaimedTeams`: worked out when the rows are built or a delegation
    /// starts, not on every redraw of the transcript.
    @ObservationIgnored private(set) var teamClaims: Set<String> = []
    @ObservationIgnored private var teamClaimIndex = TeamClaims()
    /// ⌥⌘T can reopen the latest delegation after a relaunch without fetching any trees.
    private(set) var lastStoredDelegation: StoredDelegation?
    /// Receipts from the running turn: shown between its message and its reply.
    private var turnReceipts: [TranscriptItem] = []
    /// Receipts from a turn held on screen (`heldOver`) before Hermes stored its message: they
    /// stay after that turn, and go after its message once that is stored, by the turn's ids
    /// (`TurnPlacement.answersAnchor`). The newest stored message can be an older turn's then.
    @ObservationIgnored private var heldReceipts: [TranscriptItem] = []
    /// The stored rows behind `items` (the newest pages; see `hasEarlierMessages`).
    @ObservationIgnored private var rawMessages: [SessionMessage] = []
    /// Older messages exist on the gateway beyond `rawMessages`; scrolling up fetches them
    /// (`loadEarlier`). Chats open on their newest page only.
    private(set) var hasEarlierMessages = false
    private(set) var isLoadingEarlier = false
    /// When the transcript last arrived from the gateway: a reconnect right after needn't fetch it again.
    @ObservationIgnored private var lastFetchedAt: Date?
    /// Session whose latest transcript page was actually fetched and applied in this run, so
    /// `settleOutbox()` never settles pre-relaunch items against disk cache or cached scroll-ups.
    @ObservationIgnored private var latestFetchedSessionID: String?
    /// Session ID that `rawMessages` currently belong to, preventing cross-session upward paging,
    /// transcript merging, or cache poisoning during a Bot Chat canonical switch.
    @ObservationIgnored private var rowsSessionID: String?
    /// Target canonical session ID while `reloadBotChat` is switching away from an already-loaded
    /// session before async `prepare` commits.
    @ObservationIgnored private var switchingToSessionID: String?
    /// The transcript load under way, if any.
    @ObservationIgnored private var fetchToken: UUID?
    /// Whether the active `loadTask` is a foreground load (`attaching: true`) rather than a
    /// read-only background sync (`readForSync`).
    @ObservationIgnored private var fetchIsAttaching = true
    /// Bounded inline retry delays for background `readForSync()` loads on slow/503 or drift errors.
    @ObservationIgnored var backgroundSyncRetryDelays: [Duration] = [.seconds(2), .seconds(4)]
    /// Shared remaining attempt budget carried across follow-up `reload(attaching: false)` calls
    /// within one `readForSync()` chain so follow-up tasks never reset the retry count.
    @ObservationIgnored private var remainingBackgroundSyncAttempts: Int?
    /// Identity of the active background `readForSync()` chain across its follow-up hops.
    @ObservationIgnored private var backgroundSyncChainID: UUID?
    /// Active `readForSync()` waiters keyed by `backgroundSyncChainID` so cancelling one waiter
    /// never aborts a shared read still needed by another waiter or a newer generation.
    @ObservationIgnored private var backgroundSyncWaiters: [UUID: Set<UUID>] = [:]
    /// The in-flight upward pagination task (`loadEarlier`), cancelled on teardown.
    @ObservationIgnored private var loadEarlierTask: Task<Bool, Never>?
    private var isFetching: Bool { fetchToken != nil }
    /// Whether an initial or refresh transcript load is currently in flight (`TranscriptView` search).
    var isFetchingTranscript: Bool { isFetching }
    /// The roster said the Bot Chat moved while a fetch was out: fetch once more after it, rather
    /// than throw away a fetch a busy Mac may be nearly done with (`botRosterChanged`).
    @ObservationIgnored private var fetchAgain = false
    /// Sent once the transcript has loaded (a branch made by Edit and Resend).
    @ObservationIgnored private var sendOnLoad: String?
    /// Editing an earlier message (`composerEditing`): sending branches from just before it.
    var editing: UserEntry?
    /// Reply with quotes (`replyBar`, `replyQuotes`, `docs/inbox.md` §4): up to three passages and
    /// who said each, until the message goes, by any Send (`docs/follow-ups.md` §1), or each is
    /// removed.
    var replyingTo = QuotedReply.Draft()
    struct QuoteEdit: Identifiable {
        let passage: QuotedReply.Passage
        let isNew: Bool
        #if os(macOS)
        var selectionAnchor: CGRect? = nil
        #endif
        var id: String { passage.id }
    }
    var quoteEdit: QuoteEdit?
    #if os(macOS)
    /// Words selected in one of this chat's finished replies, for Reply beside them and Chat →
    /// Quote Selection (`docs/inbox.md` §4).
    let selectedWords = SelectedReplyWords()
    #endif
    /// A row to flash in the transcript (the passage just quoted, or a quote's source): bumped
    /// each time.
    private(set) var flashRequest: FlashRequest?

    struct FlashRequest: Equatable {
        var rowID: String
        var count: Int
        /// A passage just quoted flashes where it is; any other row is scrolled to first when it
        /// isn't on screen.
        var why: QuotedReply.Flash = .shown
    }
    /// Emoji Hermes put on messages (`message.reaction`), by row id.
    private(set) var reactions: [String: [String]] = [:]
    /// Background processes Hermes started in this chat (`docs/background-processes.md`): output
    /// as it streams, the gateway's list for how each one is (exits come only from there), and the
    /// call that started each. The Terminal reads this one, live.
    private(set) var processTracker = ProcessTracker()
    /// What the steps and the composer chip show of them: the tracker, with output caught up at
    /// most twice a second (§4).
    private(set) var processes: [BackgroundProcess] = []
    /// Only changes to the rows or counts reach the composer. Output stays in the tracker.
    private(set) var taskActivity = ChatTaskActivity()
    private(set) var showsTaskChip = false
    private var taskSessionAttached = false

    var tasksConnected: Bool {
        taskSessionAttached && gatewayRoster?.isConnected == true && gatewayRoster?.isPaused == false
    }

    @ObservationIgnored private var taskExpiry: Task<Void, Never>?
    /// What the chip's long-press offers to stop, set when it changes.
    private(set) var stoppableProcesses: [StoppableProcess] = []

    struct StoppableProcess: Identifiable, Equatable {
        let id: String
        let name: String
        let isStopping: Bool
    }
    @ObservationIgnored private var processesPublishedAt = Date.distantPast
    @ObservationIgnored private var processesPublish: Task<Void, Never>?
    /// Looks for exits while something runs: every 5 s with the chat on screen, every 30 s
    /// otherwise (§1).
    @ObservationIgnored private var processWatch: Task<Void, Never>?
    @ObservationIgnored private var isOnScreen = false
    /// The person has opened this chat since the app launched (`UpNext.Chat.opened`).
    @ObservationIgnored private var openedSinceLaunch = false
    /// A new chat kept from before a relaunch, set up by the app itself (`WaitingChat`): until the
    /// person opens it, its Up Next waits, even after the turn of the message that went again.
    @ObservationIgnored private var keptFromRelaunch = false
    @ObservationIgnored private var processWatchID = 0
    /// Fetches the chat again while its stored rows stop mid-turn (`watchMidTurn`).
    @ObservationIgnored private var midTurnWatch: Task<Void, Never>?
    /// Finding out whether a stored turn that stops mid-work, with nothing running, died there
    /// (`recoverStoredMidTurn`).
    @ObservationIgnored private var midTurnRecovery: Task<Void, Never>?
    /// The last stored row of a turn that died mid-work: it shows as stopped there, not working
    /// (`TranscriptBuilder.settleMidTurn`), until a row is stored after it. Kept on the device, so
    /// the next launch shows it stopped at once (`KeptTurn`).
    private var midTurnEndedAt: Int? {
        get { keptTurn.stoppedAt }
        set { keptTurn.stoppedAt = newValue }
    }
    /// Asking the run this device started over the API server, whose end it never heard, how it
    /// stands (`askUnheardRun`).
    @ObservationIgnored private var unheardRunCheck: Task<Void, Never>?
    /// The stored turn whose run couldn't be asked within the recovery's minute: it says so, with
    /// Reload, which asks again (`TranscriptBuilder.loseMidTurn`).
    @ObservationIgnored private var midTurnLost: (row: Int, reason: LostTurn)?
    @ObservationIgnored private let keptTurns = KeptTurns()
    @ObservationIgnored private var keptTurnRead: (chat: String, turn: KeptTurn)?
    /// What the device keeps of this chat's last turn across launches (`KeptTurn`, `docs/chat.md` §2).
    private var keptTurn: KeptTurn {
        get {
            guard let chat = cacheKey else { return KeptTurn() }
            if let keptTurnRead, keptTurnRead.chat == chat { return keptTurnRead.turn }
            let turn = keptTurns.turn(for: chat)
            keptTurnRead = (chat, turn)
            return turn
        }
        set {
            guard let chat = cacheKey, newValue != keptTurn else { return }
            keptTurnRead = (chat, newValue)
            keptTurns.set(newValue, for: chat)
        }
    }
    /// Bumped by `cancelAll`: a look still on its way doesn't start watching again.
    @ObservationIgnored private var processGeneration = 0
    @ObservationIgnored private var processRefreshing = false
    @ObservationIgnored private var processRefreshAgain = false
    /// Consecutive transient `process.list` failures (for bounded backoff without giving up).
    @ObservationIgnored private var processListFailures = 0
    /// The gateway answered `-32601` for `process.list`: stop polling until reconnect.
    @ObservationIgnored private var processListUnsupported = false
    /// Short follow-up look when a `process.list` response omitted an event-only unconfirmed
    /// process once, so bounded convergence doesn't wait out a 30 s off-screen cycle.
    @ObservationIgnored private var processConfirmTask: Task<Void, Never>?
    /// The stored chat has process steps the gateway hasn't been asked about yet.
    @ObservationIgnored private var needsProcessList = false
    /// Background prompts (`/bg`) by task id, for their result cards.
    @ObservationIgnored private var backgroundPrompts: [String: String] = [:]
    /// Finished background prompts by notice id: what was asked and the full answer.
    private(set) var backgroundResults: [String: (prompt: String, answer: String)] = [:]

    /// Terminal output not yet shown: chunks arrive tens of times a second, the Terminal redraws
    /// for them at most ten.
    @ObservationIgnored private var pendingOutput: [String: String] = [:]
    @ObservationIgnored private var outputFlush: Task<Void, Never>?
    /// When `process.list` or a background-starting `tool.complete` last updated `processTracker`,
    /// for `LiveWorkRoster.merge`.
    @ObservationIgnored private var lastProcessListAt: Date?
    @ObservationIgnored private var lastNotifiedProcessCount = 0

    /// Running background processes known to this chat (`process.list` / `tool.complete`).
    var runningProcessCount: Int {
        processTracker.processes.filter(\.isRunning).count
    }

    /// Event-fed background process count and when Hermes last confirmed it, for `LiveWorkRoster.merge`.
    var liveWorkProcessEventState: (count: Int, at: Date)? {
        guard let lastProcessListAt else { return nil }
        return (runningProcessCount, lastProcessListAt)
    }

    private func flushOutput() {
        outputFlush?.cancel()
        outputFlush = nil
        guard !pendingOutput.isEmpty else { return }
        let pending = pendingOutput
        pendingOutput = [:]
        var tracker = processTracker
        var revivedEnded = false
        for (id, text) in pending {
            if tracker[id]?.state == .ended { revivedEnded = true }
            tracker.receiveOutput(text, for: id)
        }
        processTracker = tracker
        publishProcesses()
        for id in pending.keys { inspector.processOutput(id) }
        // Output for a process a list had missed (`ended` → `running`) revives it: look at once
        // even when `processWatch` is already running for another process, and resume the 5 s watch
        // if it had stopped (§1).
        if tracker.processes.contains(where: { $0.isRunning && pending[$0.id] != nil }) {
            if processWatch == nil {
                watchProcesses(lookingNow: true)
            } else if revivedEnded {
                Task { await refreshProcesses() }
            }
        }
    }

    /// What the running turn sends besides its text: skills, or the model-facing message a
    /// command produced.
    @ObservationIgnored private var turnSkills: [String] = []
    @ObservationIgnored private var turnPrompt: String?
    /// What the turn's message was made of, kept with it once the gateway has it.
    @ObservationIgnored private var turnParts: MessageParts?
    /// The turn being sent was spoken in Talk (`docs/voice.md` §4.1).
    @ObservationIgnored private var turnVoice: VoiceTurn?
    /// The running turn was sent by a live page in a reply (`sendFromPage`): its message goes as
    /// Hermes' `hidden` kind.
    @ObservationIgnored private var turnHidden = false
    /// `nil` means the gateway's configured default model.
    var model: ModelSelection?
    var reasoningEffort: ReasoningEffort?
    /// The profile a new chat starts in (`docs/inbox.md` §9): nil follows the last choice this
    /// device remembered for the gateway. Only a chat with no session of its own reads it.
    var newChatProfile: String? {
        didSet {
            guard newChatProfile != oldValue, sessionID == nil else { return }
            workspace?.rememberNewChatProfile(newChatProfile)
            // The model follows the profile: its own last choice there, else its default. A pick
            // made for another profile's providers may not exist in this one (`docs/inbox.md` §9).
            if let workspace {
                model = workspace.preferredModel(for: newChatProfile ?? workspace.bot.profileName)
                modelFollow.picked()
            }
        }
    }

    /// The profile this chat runs in, for its model list and choices (`gatewayProfile`).
    var modelProfile: String? { gatewayProfile }
    /// It runs in another profile than the gateway's own, whose list is read over Bot Mode.
    var runsInAnotherProfile: Bool {
        guard !isBotChat, let profile = gatewayProfile, let workspace else { return false }
        return !ProfileRows.isHome(profile, home: workspace.bot.profileName)
    }

    /// The model list this chat picks from: its own profile's (`docs/inbox.md` §9).
    var modelOptions: ModelOptions? { workspace?.modelOptions(for: gatewayProfile) }

    /// The levels Think offers for this chat's model: Off plus what the model declares, or the
    /// whole ladder (docs/sessions-and-models.md §4).
    var offeredEfforts: [ReasoningEffort] {
        ReasoningEffort.offered(declared: modelOptions?.declaredEfforts(for: model))
    }

    /// The level Hermes runs for this chat: the one asked for, brought down to the nearest
    /// level the model declares, as Hermes does.
    var effectiveEffort: ReasoningEffort? {
        reasoningEffort?.clamped(to: modelOptions?.declaredEfforts(for: model))
    }
    /// Hermes asked before switching to an expensive model (`confirm_required`): the chat keeps its
    /// model until the person confirms, and the message that asked waits for the answer
    /// (`docs/sessions-and-models.md` §4.1).
    var modelConfirmation: ModelConfirmation?
    /// The question `modelConfirmation` shows, which the message's turn waits on.
    @ObservationIgnored private var modelConfirmGate: ModelConfirmationGate?
    /// The message waits on the person's answer, not on the gateway: the delivery watch leaves it
    /// as sending for as long as the alert is up.
    @ObservationIgnored private var isAwaitingModelConfirmation = false

    struct ModelConfirmation: Identifiable, Equatable {
        let selection: ModelSelection
        let message: String
        var id: String { selection.model + "|" + selection.provider }
    }

    /// Where the gateway says the chat runs (`session.info`): folder, branch and project. A new
    /// chat starts in the gateway's default folder (`docs/projects.md`).
    private(set) var liveWorkspace: LiveWorkspace?
    /// A transient error shown above the composer.
    var banner: HermesError?

    // MARK: Sending while Hermes works (docs/follow-ups.md)

    /// This message's mode, picked on the chip; `nil` uses the default from Settings. It applies
    /// to one message: sending resets it.
    var followUpPick: FollowUpMode?

    /// Messages waiting for the turn to end (Send Next), oldest first. Kept on the device per chat.
    private(set) var queue: [QueuedFollowUp] = [] {
        didSet {
            guard queue != oldValue, let queueKey else { return }
            FollowUpQueueStore.save(queue, key: queueKey)
        }
    }

    private(set) var attachmentSteers: [UUID: Task<Void, Never>] = [:]
    /// A missed note can be sent as a message, with the original attachments and quotes.
    @ObservationIgnored private var steerOriginals: [String: (item: QueuedFollowUp, wire: String)] = [:]

    /// Messages the gateway holds itself (with images or files, a fall-back while it compacts, one it
    /// queued behind a turn this device hadn't seen): shown in the tray, read-only, until it sends
    /// them. Each keeps the whole message, so one Stop clears from Hermes's queue comes back whole.
    private(set) var gatewayHeld = GatewayHeldQueue<QueuedFollowUp>()

    /// The tray's lines for what the gateway holds.
    var gatewayQueued: [String] { gatewayHeld.lines }

    /// The API server holds this chat's run behind another turn (`watchQueuedRun`): it hasn't
    /// started, so the turn waits rather than thinks.
    private(set) var runWaitsInQueue = false
    @ObservationIgnored private var queuedRunWatch: Task<Void, Never>?
    /// The questions the running `/v1/runs` turn asks, on cards like a socket chat's
    /// (`RunQuestions`, `docs/quick-actions.md` §3), and the read of its status that finds one
    /// its events didn't carry (`watchRunStatus`).
    @ObservationIgnored private var runQuestions = RunQuestions()
    /// How the running `/v1/runs` turn's approval cards end (`RunApprovals`, `approval.settled`).
    @ObservationIgnored private var runApprovals = RunApprovals()
    /// The approvals and questions Hermes Agent 0.23 asks as session events (`approval.request`,
    /// `clarify.request`) rather than as server requests, answered with `approval.respond` and
    /// `clarify.respond` (`SessionPrompts`, `docs/chat.md` §2).
    @ObservationIgnored private var sessionPrompts = SessionPrompts()
    @ObservationIgnored private var runStatusWatch: Task<Void, Never>?
    @ObservationIgnored private var lastRunEventAt = Date.distantPast
    /// Gives back what Stop cleared from Hermes's queue once the stopped turn settled.
    @ObservationIgnored private var stopGiveBack: Task<Void, Never>?
    /// Gives back what Hermes dropped from its queue while the app was away, once an attach found it.
    @ObservationIgnored private var droppedGiveBack: Task<Void, Never>?

    /// How many of this chat's messages wait in the gateway's own queue, behind work the gateway
    /// runs in this chat (`session.info` `pending_submissions`), for the tray to say so.
    private(set) var waitingOnGateway = 0

    /// Mid-turn messages and what became of them: steers (waiting, read, carried over, missed),
    /// redirects and background runs.
    private(set) var followUps: [FollowUpRecord] = []

    /// The work of the running turn before a redirect, the mark where it changed course, and the
    /// redirect itself; or the notice a turn Hermes started by itself answers, until the chat has
    /// it (`adopt`). The stored transcript replaces them when the turn ends.
    private(set) var redirectedParts: [TranscriptItem] = []

    /// The queued message being edited in the field: where it goes back, and how it was.
    private(set) var editingQueued: EditingQueued?

    struct EditingQueued: Equatable {
        let original: QueuedFollowUp
        let index: Int
    }

    /// What the gateway holds for the next turn, read-only in the tray ("on Studio Mac").
    var gatewayName: String {
        workspace?.bot.name ?? "Hermes"
    }

    /// How stored messages were sent (the queue, a redirect, a steer sent after the reply), by row.
    @ObservationIgnored private var userCaptions: [String: FollowUpCaption] = [:]
    /// Captions for messages not stored yet, by their text (matched when the transcript reloads).
    @ObservationIgnored private var captionsByText: [String: FollowUpCaption] = [:]
    /// Stop was pressed: the queue waits for a Send instead of draining.
    private(set) var queuePaused = false
    /// Something was queued after Stop, with Send: the person wants it sent once the stopped
    /// turn ends, so the queue doesn't wait (`docs/chat.md` §4b).
    @ObservationIgnored private var sendsAfterStop = false
    /// Hermes refused a message because another of its processes holds this chat (`waitForChat`):
    /// Up Next waits for it, and says so.
    private(set) var waitsForChat = false
    /// What holds the chat while a message waits for it, in words for Up Next: a Bot answering
    /// another Bot, a routine's follow-up, or a terminal (`ChatHolder`).
    private(set) var chatHolder: ChatHolder?
    /// A refusal the app can't wait out, above the composer (`refusedBanner`): Hermes's words and
    /// Try Again. Never the red error banner (`docs/chat.md` §4d).
    var refusedNotice: RefusedNotice?

    /// What Up Next says it waits for, in its header (`UpNextWait`, `docs/follow-ups.md` §4).
    /// `replyOnScreen` is `isWorking`: a turn that holds the chat while its reply isn't here (it's
    /// finishing, or it runs on the gateway with nothing streaming) is a `.hiddenTurn`.
    var upNextWait: UpNextWait {
        UpNextWait.of(isEditing: editingQueued != nil, waitsForChat: waitsForChat,
                      turnHoldsChat: isWorking || isFinishing || isBotTurnOpen || isStopping, replyOnScreen: isWorking,
                      reachable: isReachable,
                      heldOnGateway: !gatewayHeld.isEmpty || waitingOnGateway > 0, allHeld: !queue.isEmpty && queue.allSatisfy(\.isHeld))
    }

    /// When a turn that holds the chat with no reply on screen here started: the live turn's own
    /// start, the one `session.resume` reported for the turn running on the gateway, else when this
    /// chat began holding it. Up Next counts from here (`UpNextWait.hiddenTurn`).
    var hiddenTurnStartedAt: Date? {
        live?.turn.startedAt ?? attachedTurnStartedAt ?? hiddenHoldSince
    }

    /// Check is asking the gateway about the hidden hold (`checkHiddenTurn`).
    private(set) var isCheckingHiddenTurn = false

    /// Check, in Up Next's header (`UpNextWait.hiddenTurn`): asks the gateway about a turn that
    /// holds this chat with no reply on screen. A turn that runs is attached here and shows (one
    /// this chat is still finishing shows once it has); none settles the chat from its stored rows
    /// and lets Up Next go, once the messages the stored chat already has are held
    /// (`settleStuckTurn`, `docs/chat.md` §4b, `docs/follow-ups.md` §4).
    func checkHiddenTurn() {
        guard upNextWait == .hiddenTurn, !isCheckingHiddenTurn, sessionID != nil, gatewayRoster?.isConnected == true else { return }
        isCheckingHiddenTurn = true
        let heldSince = hiddenHoldSince ?? .now
        let newestBefore = SessionTranscript.newestID(rawMessages)
        Task { [weak self] in
            guard let self else { return }
            let running = await self.gatewayRunning()
            self.isCheckingHiddenTurn = false
            // A running turn is attached (or remembered until this chat's finish hands over).
            // Only "nothing runs" settles the hold and releases the queue.
            guard running == false,
                  StuckTurn.holds(isTurnOpen: self.isBotTurnOpen, isFinishing: self.isFinishing, isWorking: self.isWorking)
            else { return }
            self.stuckTurnWatch?.cancel()
            self.stuckTurnWatch = nil
            await self.settleStuckTurn(heldSince: heldSince, newestBefore: newestBefore)
        }
    }

    /// Hermes's refusal behind `chatHolder`, until a message goes.
    @ObservationIgnored private var chatHold: ChatHold?
    @ObservationIgnored private var chatWaitRetry: Task<Void, Never>?
    @ObservationIgnored private var chatWaitAttempts = 0
    /// The stored chat stopped mid-turn at the last look (`watchMidTurn`).
    @ObservationIgnored private var wasMidTurn = false
    /// Its last turn runs where no events reach the app (`TranscriptBuilder.markMidTurn`): another
    /// Bot's message being answered, or a turn whose stored rows stop mid-work. The jump pill
    /// follows it as it follows a live turn.
    private(set) var runsElsewhere = false
    /// Steers waiting when a step finished. Hermes has no event for a steer being read: it goes
    /// in with the result of the step that was running, so the next step after it means they were.
    @ObservationIgnored private var armedSteers: [String] = []
    /// What the gateway is about to send as a turn of its own (a steer it carried over, a message
    /// it queued), so that turn shows the message as it starts.
    @ObservationIgnored private var expectedFromGateway: [(text: String, caption: FollowUpCaption)] = []
    @ObservationIgnored private var carryOverTimeout: Task<Void, Never>?
    /// The draft set aside while a queued message is edited in the field, attachments and skills
    /// included.
    @ObservationIgnored private var stashedDraft: ComposerDraft<ImageAttachment, FileAttachment>?

    /// Side answers (Ask Aside), shown apart from the turn and not part of the history.
    private(set) var asides: [Aside] = []

    // Requests (docs/quick-actions.md)

    /// What Hermes is waiting on besides approvals, oldest first; one card shows at a time.
    private(set) var requests: [HermesRequest] = [] {
        didSet {
            if requests.isEmpty != oldValue.isEmpty { workspace?.activity.conversationChanged() }
            // A card's steps go with it.
            if clarifySteps.keys.contains(where: { id in !requests.contains { $0.id == id } }) {
                clarifySteps = clarifySteps.filter { id, _ in requests.contains { $0.id == id } }
            }
            #if HERMES_PUSH
            PushCenter.shared.conversation(self, requests: requests, old: oldValue)
            #endif
        }
    }
    /// Where each card of several questions is (step, answers, picks), by request id: the card
    /// and the composer answer the same step (`composerAnswerStep`, `docs/quick-actions.md` §7).
    var clarifySteps: [String: ClarifySteps] = [:]
    /// The question a picture, a file, a quote or a command was last sent past, by id
    /// (`needsYouDockWords` stays until the draft is words alone).
    var sentWithoutAnswering: String?
    /// Approvals behind the one on the card (several commands at once).
    private(set) var waitingApprovals: [ApprovalRequest] = []
    /// The waiting item the person stepped to in the dock (`WaitingItem.id`); the first when it's gone.
    var shownWaitingID: String?
    /// Live states from `connection.update`, by op id then target name.
    private(set) var connectionStates: [String: [String: String]] = [:]
    /// "Allow everything in this chat" (the gateway's session `yolo`).
    private(set) var allowsEverything = false
    /// What was allowed in this chat from approval cards, for the permissions sheet.
    private(set) var sessionGrants: [String] = []
    /// Answers given to Hermes's requests over the socket, by request id, until an attach shows
    /// Hermes has them (`AnswerLedger`, `docs/quick-actions.md` §3).
    @ObservationIgnored private var answers = AnswerLedger()

    struct Aside: Identifiable, Equatable {
        let id: String
        var question: String
        var answer: String?
    }

    /// The modes this chat's transport can do: all five over the gateway protocol; the API server
    /// can steer a run and the app can hold a message.
    var availableFollowUpModes: [FollowUpMode] {
        if files.contains(where: \.isVideo) { return [.sendNext] }
        return usesGateway ? FollowUpMode.allCases : [.steer, .sendNext]
    }

    /// What Send does with the text while a turn runs.
    var followUpMode: FollowUpMode {
        if files.contains(where: \.isVideo) { return .sendNext }
        // A queued message being edited goes back in the queue unless another mode is picked.
        if editingQueued != nil { return isWorking ? followUpPick ?? .sendNext : .sendNext }
        // A turn that can't take a note: what's typed waits for it in Up Next.
        if canQueue { return .sendNext }
        // An approval defaults to Send Next unless another mode is picked (`composerNotAnswer`).
        if followUpPick == nil, composerRoute.sendsNext { return .sendNext }
        let mode = followUpPick ?? FollowUpMode.preferredDefault
        return availableFollowUpModes.contains(mode) ? mode : .steer
    }

    /// What Send does with what's in the field now (`ComposerSend`, `docs/chat.md` §4b): send,
    /// steer the running turn, queue it behind a turn that can't take it, or send the first
    /// queued message. Never nothing while there's something to send.
    var sendAction: ComposerSend? {
        guard pendingAttachmentImports == 0 else { return nil }
        // Skills go with a new turn; a running one can't be steered with them alone.
        let hasContent = hasDraftText || replyingTo.hasComments || !attachments.isEmpty || !files.isEmpty || (!skills.isEmpty && !isWorking)
        return ComposerSend.decide(ComposerSend.State(
            hasContent: hasContent, hasQueued: !queue.isEmpty && editingQueued == nil, isWorking: isWorking,
            isStopping: isStopping, isFinishing: isFinishing, isTurnOpen: isBotTurnOpen,
            steersHelper: canSteerHelper, isReachable: isReachable, answersRequest: composerRoute.answers && hasDraftText,
            waitsForChat: waitsForChat
        ))
    }

    /// Anything waiting in the composer or Up Next, for the collapsed iPhone reply button's dot.
    var hasCollapsedDraftBadge: Bool {
        ComposerCollapse.hasDraftBadge(
            hasDraftText: hasDraftText,
            hasAttachments: !attachments.isEmpty,
            hasFiles: !files.isEmpty,
            hasSkills: !skills.isEmpty,
            isWorking: isWorking,
            hasQuotes: !replyingTo.isEmpty,
            hasDraftCommand: draftCommand != nil,
            isEditing: editing != nil || editingQueued != nil,
            hasQueued: !queue.isEmpty
        )
    }

    /// Something typed while a turn runs can go out now.
    var canSendFollowUp: Bool {
        sendAction == .steer && draftCommand == nil
    }

    /// A turn holds the chat and can't take what's typed (it runs elsewhere, it's finishing or
    /// stopping): Send puts it in Up Next, and it goes when the turn ends.
    var canQueue: Bool {
        sendAction == .queue && draftCommand == nil
    }

    /// What's typed answers the question on show, by its id (`composerRoute`).
    var canAnswer: Bool {
        sendAction == .answer && draftCommand == nil
    }

    /// With the field empty and nothing running, Send sends the first queued message.
    var canSendQueued: Bool {
        sendAction == .sendQueued
    }

    /// The caption of a stored message that was sent mid-turn (queue, redirect, carried-over steer).
    func caption(for entry: UserEntry) -> FollowUpCaption? {
        userCaptions[entry.id] ?? userCaptions[displayID(for: .user(entry))]
    }

    /// Where this chat's queue is kept: a new chat's under its key on the device until Hermes makes it.
    private var queueKey: String? {
        if let botName, let roster { return "bot-\(roster.botID.uuidString)-\(botName)" }
        return stableKey ?? waitingChat?.key
    }

    /// Safe, confirmed user plain-text prompts from this conversation (most recent first) for
    /// composer prompt-history completion. Never persisted to disk.
    private(set) var localPromptHistory: [String] = []
    @ObservationIgnored private var confirmedLocalPrompts: [String] = []
    @ObservationIgnored private var declinedRemotePrompts: Set<String> = []
    @ObservationIgnored private var pendingHandTypedPrompts: [String: HandTypedPromptRoute] = [:]

    private struct HandTypedPromptRoute {
        let submissionID: String
        let rawText: String
        let scope: PromptHistoryScope?
        weak var roster: BotRoster?
    }

    /// The resolved profile name used for prompt-history RPC scoping.
    var promptHistoryProfile: String {
        ProfileRows.profileName(gatewayProfile, home: workspace?.bot.profileName)
    }

    /// Active connection + profile scope for prompt history, or nil when this conversation has no
    /// live dedicated gateway socket (never borrows another connection).
    var promptHistoryScope: PromptHistoryScope? {
        guard let roster = gatewayRoster, let connectionID = roster.promptHistoryConnectionID else { return nil }
        return PromptHistoryScope(connectionID: connectionID, profile: promptHistoryProfile)
    }

    /// The socket prompt-history calls go over (`PromptHistoryController`), strictly bound to this
    /// conversation's own gateway roster.
    var gatewayRosterForPromptHistory: BotRoster? { gatewayRoster }

    private func registerHandTypedPrompt(
        submissionID: String,
        rawText: String,
        hasReferences: Bool,
        hasAttachments: Bool,
        hasSkills: Bool,
        hasQuotes: Bool,
        hasCommand: Bool
    ) {
        guard !hasReferences, !hasAttachments, !hasSkills, !hasQuotes, !hasCommand,
              PromptHistoryFilter.isSafePlainUserPrompt(rawText) else { return }
        pendingHandTypedPrompts[submissionID] = HandTypedPromptRoute(
            submissionID: submissionID,
            rawText: rawText,
            scope: promptHistoryScope,
            roster: gatewayRoster
        )
    }

    private func discardHandTypedPrompt(submissionID: String) {
        pendingHandTypedPrompts.removeValue(forKey: submissionID)
    }

    private func confirmHandTypedPrompt(submissionID: String) {
        guard let route = pendingHandTypedPrompts.removeValue(forKey: submissionID) else { return }
        if let scope = route.scope, let roster = route.roster, let workspace {
            workspace.promptHistory.recordAcceptedSend(
                text: route.rawText,
                route: scope,
                submissionID: route.submissionID,
                roster: roster
            ) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .remembered, .fallback:
                    self.rememberConfirmedLocalPrompt(route.rawText)
                case .declined:
                    // `remembered == false`: do not echo into local or remote cache.
                    self.declinedRemotePrompts.insert(route.rawText)
                    self.confirmedLocalPrompts.removeAll { $0 == route.rawText }
                    self.refreshLocalPromptHistory()
                }
            }
        } else {
            // No connected gateway socket: silently keep only safe local current-chat history.
            rememberConfirmedLocalPrompt(route.rawText)
        }
    }

    private func rememberConfirmedLocalPrompt(_ text: String) {
        guard !declinedRemotePrompts.contains(text),
              PromptHistoryFilter.isSafePlainUserPrompt(text) else { return }
        confirmedLocalPrompts.removeAll { $0 == text }
        confirmedLocalPrompts.insert(text, at: 0)
        if confirmedLocalPrompts.count > PromptHistoryFilter.maxEntries {
            confirmedLocalPrompts.removeLast(confirmedLocalPrompts.count - PromptHistoryFilter.maxEntries)
        }
        refreshLocalPromptHistory()
    }

    private func refreshLocalPromptHistory() {
        let fromRaw = PromptHistoryFilter.localCandidates(from: rawMessages)
        let merged = PromptHistoryFilter.sanitizeEntries(confirmedLocalPrompts + fromRaw)
            .filter { !declinedRemotePrompts.contains($0) }
        if merged != localPromptHistory {
            localPromptHistory = merged
        }
    }

    /// The gateway was removed: what this chat kept on the device goes too (how sent messages
    /// were made, the goal, messages waiting to send).
    func forgetLocalData() {
        pendingHandTypedPrompts.removeAll()
        confirmedLocalPrompts.removeAll()
        declinedRemotePrompts.removeAll()
        localPromptHistory = []
        var keys: Set<String> = []
        if let stableKey { keys.insert(stableKey) }
        if let queueKey { keys.insert(queueKey) }
        if let waitingChat {
            keys.insert(waitingChat.key)
            keys.insert(waitingChat.outboxKey)
            keys.insert(waitingChat.rowKey)
        }
        ChatLocalData.forget(keys) { key in
            FollowUpQueueStore.save([], key: key)
            FollowUpQueueStore.saveOutbox([], key: key)
        }
        keptTurn = KeptTurn()
        waitingChat = nil
    }

    /// Whether this chat has a connected backend socket for reading and sending turns.
    private var canUseBackend: Bool {
        isBotChat ? roster?.isConnected == true : gatewayRoster?.isConnected == true
    }

    /// Whether a normal chat can read its stored transcript over the backend or legacy API server.
    private var canLoadTranscript: Bool {
        canUseBackend || gatewayRoster != nil || workspace?.client != nil
    }

    /// The gateway or API server is there to send to.
    private var isReachable: Bool {
        canUseBackend || (!isBotChat && workspace?.client != nil)
    }

    /// What Send would send: the command and its argument, or skills and the text with its pills.
    var draftParts: MessageParts {
        if let draftCommand {
            return MessageParts(command: MessageParts.Command(name: draftCommand, argument: draft))
        }
        return MessageParts(body: draft, references: draftReferences, skills: skills).trimmed()
    }

    /// Command mode waits for the argument before Send turns on (`composerCommand`); one that
    /// only waits for Send (`/update`) is ready at once.
    var canSendCommand: Bool {
        guard let draftCommand else { return false }
        let waitsOnlyForSend = SlashCommands.known(draftCommand)?.confirmsOnSend == true
        guard waitsOnlyForSend || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if isBotChat { return roster?.isConnected == true }
        return canUseBackend || workspace?.client != nil
    }

    @ObservationIgnored private(set) weak var workspace: BotWorkspace?
    /// Bot Mode: the Bot whose forever "Bot Chat" this is. `nil` for gateway sessions.
    let botName: String?
    @ObservationIgnored private(set) weak var roster: BotRoster?
    /// The Bot Chat's id on the backend socket; a new one comes with every resume.
    @ObservationIgnored private(set) var runtimeSessionID: String? {
        didSet {
            if (oldValue == nil) != (runtimeSessionID == nil) { taskSessionAttached = runtimeSessionID != nil }
        }
    }
    @ObservationIgnored private var botTurnDone: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var settleFallback: Task<Void, Never>?
    /// Settling only counts once Hermes has taken our prompt (creating a chat settles too, and so
    /// does building its agent: `TurnSettleGate`).
    @ObservationIgnored private var turnGate = TurnSettleGate()
    /// Which of Hermes's executions the turn on screen is, so Stop names that one (`ExecutionFence`).
    @ObservationIgnored private var executionFence = ExecutionFence()
    /// Counts the Bot socket's reconnects, so a Stop answered before one gives up instead of acting
    /// on the turn it re-attached, which keeps its id (`stopBotTurn`).
    @ObservationIgnored private var reconnectGeneration = 0
    /// A turn the backend started on its own (a routine, another device, a Bot's message).
    @ObservationIgnored private var isRemoteTurn = false
    @ObservationIgnored private var seenActivity: Date?
    /// The Bot Chat's message count and preview as the roster last showed them; `nil` after our own turn.
    @ObservationIgnored private var seenChat: BotChatMark?
    /// A Bot Chat turn is open on the backend until it settles; nothing new can start.
    private(set) var isBotTurnOpen = false {
        didSet {
            guard isBotTurnOpen != oldValue else { return }
            if isBotTurnOpen { botTurnGeneration &+= 1 }
            watchStuckTurn()
        }
    }
    /// Which opening of `isBotTurnOpen` this is: a turn's end clears only its own, never one a
    /// stuck-turn settle let start meanwhile (`finishBotTurn`).
    @ObservationIgnored private var botTurnGeneration = 0
    /// Asks the gateway about a turn flag that holds the chat with nothing streaming
    /// (`watchStuckTurn`).
    @ObservationIgnored private var stuckTurnWatch: Task<Void, Never>?
    /// When this chat began holding the chat with no reply on screen (`UpNextWait.hiddenTurn`), for
    /// the time the tray counts and where Check settles it from.
    @ObservationIgnored private var hiddenHoldSince: Date?
    /// When this chat last heard from the gateway's socket: a turn working there that hears
    /// nothing for a while reads the stored chat (`watchQuietTurn`, `QuietTurn`).
    @ObservationIgnored private var heardAt = Date.now
    /// Reads the stored chat while a turn works over the socket and nothing is heard (`QuietTurn`).
    @ObservationIgnored private var quietTurnWatch: Task<Void, Never>?
    /// When the quiet-turn watch last asked whether the turn runs (`QuietTurn.asksRunning`).
    @ObservationIgnored private var runningAskedAt: Date?
    /// The newest stored row this chat held when this device sent the turn now working: its rows
    /// all come after it (`QuietTurn.verdict`). Nil for a turn started elsewhere.
    @ObservationIgnored private var heldAtSend: Int?
    /// The `prompt.submit` waiting for its answer, which the stored chat may answer first
    /// (`submitWatched`).
    @ObservationIgnored private var submitRace: (id: UUID, continuation: CheckedContinuation<JSONValue?, any Error>)?
    /// Events that arrive while catching up after a reconnect wait here.
    @ObservationIgnored private var catchUpBuffer: [GatewayEvent]?
    /// What Hermes sends for the next turn while this device still finishes the last one waits
    /// here (`NextTurnHold`, `releaseNextTurn`).
    @ObservationIgnored private var nextTurn = NextTurnHold<NextTurnItem>()
    /// Hermes's model switches across this chat's turns: a fallback shows once per switch, a
    /// restore never (`docs/chat.md` §2, "Model switches").
    @ObservationIgnored private var modelSwitches = ModelSwitchNotes()
    /// Whether the chat takes the model Hermes reports for its session: one picked on another
    /// device (`docs/sessions-and-models.md` §4).
    @ObservationIgnored private var modelFollow = ChatModelFollow()
    /// A stuck turn's settle reloads the chat and sends Up Next itself, once the messages the stored
    /// chat already has are held (`settleStuckTurn`): the load doesn't send them first.
    @ObservationIgnored private var checksQueueAfterLoad = false
    enum NextTurnItem {
        case event(GatewayEvent)
        case approval(ApprovalRequest)
    }
    /// The re-attach after a reconnect, and the runtime id it can replay missed events from.
    @ObservationIgnored private var reattachTask: Task<Void, Never>?
    /// A pending check of which requests Hermes still waits on (`RequestSync`).
    @ObservationIgnored private var requestSyncTask: Task<Void, Never>?
    /// Fetching the chat again until it shows how a turn it lost track of ended (`recoverSoon`).
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    /// Reading the stored chat for the steps a replay with a hole missed (`takeStoredSteps`).
    @ObservationIgnored private var storedStepsTask: Task<Void, Never>?
    /// A send whose answer was lost is being looked into (`arrival`): it re-attaches the chat
    /// itself, and the socket coming back leaves the turn to it.
    @ObservationIgnored private var confirmingSend = false
    @ObservationIgnored private var replayRuntime: String?
    /// The newest event applied for the current runtime id and the replay epoch it counts in
    /// (`ReplayCursor`): seqs only grow within an epoch.
    @ObservationIgnored private var replayCursor = ReplayCursor()
    @ObservationIgnored private var turnTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Which folds are open in this chat (`DisclosureState`), kept here so a row's view can come
    /// and go without closing or opening them.
    @ObservationIgnored let disclosures = DisclosureState()
    /// Looking for what an opened notification announced (`notificationOpened`).
    @ObservationIgnored private var notifiedCatchUp: Task<Void, Never>?
    /// A load Hermes was too slow for, asked again (`retriesQuietly`).
    @ObservationIgnored private var quietRetry: Task<Void, Never>?
    /// Set once `cancelAll()` tears this conversation down so late roster/reconnect callbacks never
    /// restart loading or write stale state.
    @ObservationIgnored private var isTornDown = false
    @ObservationIgnored private var quietRetries = 0
    @ObservationIgnored private var lastUserText = ""
    @ObservationIgnored private var lastUserImages: [ImageAttachment] = []
    @ObservationIgnored private var lastUserFiles: [FileAttachment] = []
    /// The last turn ended without reaching the server; reload when we can.
    @ObservationIgnored private var needsReconcile = false
    /// False when the turn's fate on the gateway is unknown, so a retry could run it twice.
    @ObservationIgnored private var failureIsRetryable = true
    @ObservationIgnored private var userImages: [String: [ImageAttachment]] = [:]
    @ObservationIgnored private let backgroundActivity = BackgroundActivity()
    @ObservationIgnored private var subscription: Task<Void, any Error>?
    @ObservationIgnored private var backoff: Task<Void, any Error>?
    @ObservationIgnored private var skipBackoff = false
    /// The turn in flight runs over the gateway socket (decided when it starts).
    @ObservationIgnored private var turnUsesGateway = false

    init(workspace: BotWorkspace, session: HermesSession? = nil) {
        self.workspace = workspace
        self.botName = nil
        self.sessionID = session?.id
        self.stableKey = session?.stableID
        self.newChatProfile = workspace.preferredNewChatProfile
        // A new chat starts with its profile's own last model choice (`docs/inbox.md` §9).
        self.model = workspace.preferredModel(for: session == nil ? (workspace.preferredNewChatProfile ?? workspace.bot.profileName) : workspace.bot.profileName)
        self.reasoningEffort = workspace.preferredEffort
        if let key = session?.stableID {
            goal = UserDefaults.standard.string(forKey: "goal.\(key)")
            queue = FollowUpQueueStore.load(key: key)
            keptFromBefore = FollowUpQueueStore.loadOutbox(key: key)
        }
        // The chat's own model, not the one this device last picked for new chats.
        sessionRowReported(model: session?.model)
    }

    /// A new chat whose first message waited when the app last ran and never left
    /// (`WaitingChat.Resume.send`): it goes again as it was (`sendWaiting`).
    init(workspace: BotWorkspace, waiting: WaitingChat, queue: [QueuedFollowUp]) {
        self.workspace = workspace
        self.botName = nil
        self.newChatProfile = waiting.profile
        self.model = waiting.model ?? workspace.preferredModel(for: waiting.profile ?? workspace.bot.profileName)
        self.reasoningEffort = waiting.effort ?? workspace.preferredEffort
        self.waitingChat = waiting
        self.queue = queue
        self.keptFromRelaunch = true
    }

    /// A Bot's Bot Chat, served by the Hermes backend.
    init(roster: BotRoster, botName: String, workspace: BotWorkspace?) {
        self.workspace = workspace
        self.roster = roster
        self.botName = botName
        self.stableKey = "bot:\(botName)"
        self.goal = UserDefaults.standard.string(forKey: "goal.bot:\(botName)")
        self.queue = FollowUpQueueStore.load(key: "bot-\(roster.botID.uuidString)-\(botName)")
        self.keptFromBefore = FollowUpQueueStore.loadOutbox(key: "bot-\(roster.botID.uuidString)-\(botName)")
    }

    /// Sent from elsewhere and never opened (setup's About You): nothing in it asks for
    /// notifications.
    var sentInBackground = false
    /// Setup's About You may save one memory without asking, during its first turn only.
    @ObservationIgnored var savesOneMemory = false
    @ObservationIgnored private var firstTurnStarted = false

    var isBotChat: Bool { botName != nil }

    // MARK: - Transport

    /// The socket that carries this chat over the gateway protocol: the Bot's roster, or for a
    /// normal chat the gateway's Bot Mode backend (`nil` without one).
    private var gatewayRoster: BotRoster? { roster ?? workspace?.roster }
    /// The socket helper calls go over (`HelperStore`).
    var gatewayRosterForHelpers: BotRoster? { gatewayRoster }
    /// Whether this chat is currently shown on screen (drives 5 s vs 30 s helper polling).
    var isOnScreenForHelpers: Bool { isOnScreen }
    /// Re-attaches the chat when an ancillary read (`subagent.list` / `process.list`) hits a stale
    /// runtime session (`4001 not_found` / `stale_generation`).
    func reattachForAncillary() async -> Bool {
        await attachGatewayChat() != nil
    }

    // MARK: Helpers (docs/helpers.md)

    @ObservationIgnored private var helperStore: HelperStore?
    /// This chat's helpers: live teams, saved runs, notes sent to them.
    var helpers: HelperStore {
        if let helperStore { return helperStore }
        let store = HelperStore(conversation: self)
        helperStore = store
        return store
    }
    /// The helper store only when already created, so idle rows never allocate one.
    var helpersIfLoaded: HelperStore? { helperStore }

    /// Only the open history list needs to scan loaded messages for missing archives and logs.
    var taskHistory: ChatTaskHistory {
        ChatTaskHistory(items: items, teams: helpers.teams,
                        trees: helpers.listedSession == sessionID ? helpers.savedTrees : [:], processes: processes)
    }

    func helpersChanged(from old: HelperTracker, to tracker: HelperTracker) {
        var activity = taskActivity
        activity.updateHelpers(from: old, to: tracker)
        publishTaskActivity(activity)
        workspace?.activity.helpersChanged()
    }

    // MARK: Search (docs/search.md)

    /// A search result to land on once the chat is open: the transcript scrolls to the first
    /// message with its words (loading up to 5 older pages) and flashes it.
    var searchFocus: SearchFocus?

    /// In-chat find (⌘F): what's looked for in the loaded transcript (`nil`: the bar is closed),
    /// and which match is shown, counting from the oldest.
    var findText: String?
    var findIndex = 0

    /// Opens find with `text`, on the newest match.
    func find(_ text: String) {
        findText = text
        findIndex = max(0, findMatches.count - 1)
    }

    /// The rows that say the find text, oldest first.
    var findMatches: [TranscriptItem] {
        guard let findText else { return [] }
        return SearchFocus.rows(saying: findText, in: rows)
    }

    /// The previous or next match, wrapping around.
    func stepFind(_ step: Int) {
        let count = findMatches.count
        guard count > 0 else { return }
        findIndex = ((findIndex + step) % count + count) % count
    }

    // MARK: Inspector (docs/inspector.md)

    @ObservationIgnored private var inspectorStore: InspectorModel?
    /// This chat's Inspector: its tabs and what's behind them.
    var inspector: InspectorModel {
        if let inspectorStore { return inspectorStore }
        let pins = workspace?.inspectorPins ?? InspectorPins(workspaceID: UUID())
        let model = InspectorModel(conversation: self, pins: pins)
        inspectorStore = model
        if let workspace { model.restore(chatKey: stableKey, workspaceID: workspace.id) }
        return model
    }

    /// The Inspector, only if this chat has made one.
    var inspectorIfLoaded: InspectorModel? { inspectorStore }

    /// Before a turn: with Browser set to In this app, this chat's browser registers with the
    /// gateway for the session the turn runs in, so Hermes's browser tools come here (`docs/web.md`
    /// §6); otherwise a browser this chat had is given back.
    private func prepareInAppBrowser(_ route: BrowserController.Route) async {
        guard let workspace else { return }
        // Hermes routes a chat's browser steps by its own profile's switch (`docs/web.md` §6.1).
        await workspace.inAppBrowser.prepare(profile: gatewayProfile)
        guard workspace.inAppBrowser.isOn(profile: gatewayProfile) else {
            inspectorIfLoaded?.browserIfLoaded?.detach()
            return
        }
        inspector.browser.attach(route)
    }

    /// How much of a background process's output the Terminal keeps (never logged).

    // MARK: Checkpoints (docs/checkpoints.md)

    @ObservationIgnored private var checkpointStore: CheckpointsModel?
    /// This chat's checkpoints: the undo bar, Review, Undo and the timeline.
    var checkpoints: CheckpointsModel {
        if let checkpointStore { return checkpointStore }
        let store = CheckpointsModel(conversation: self)
        checkpointStore = store
        return store
    }

    /// The socket checkpoint calls go over (`CheckpointsModel`).
    var gatewayRosterForCheckpoints: BotRoster? { gatewayRoster }

    /// After an undo, the message is back in the composer (`composerEditing`: "Undone · your
    /// message is back to edit").
    private(set) var hasUndoneMessage = false
    /// What the composer held before the undone message replaced it.
    @ObservationIgnored private var draftBeforeUndo: (text: String, references: [MessageReference])?
    /// What restores said, by notice id (`restoredNote`).
    private(set) var restoredNotes: [String: RestoredNote] = [:]
    /// /update's and /restart's cards, by command entry: the gateway job each one started
    /// (`docs/setup.md` §4.2a).
    private(set) var commandJobs: [String: GatewayJob.Ref] = [:]

    /// The job a command card follows: live while it runs, then as it ended.
    func job(forCommand id: String) -> GatewayJob? {
        commandJobs[id].flatMap { workspace?.setup.job($0) }
    }

    /// The runtime session checkpoint calls are scoped to, attaching the chat when it isn't yet.
    func runtimeForCheckpoints() async -> String? {
        guard let visit = checkpointVisit, !isSwitchingBotSession else { return nil }
        if let runtimeSessionID { return runtimeSessionID }
        guard usesGateway else { return nil }
        _ = await attachGatewayChat()
        guard checkpointVisit == visit, !isSwitchingBotSession else { return nil }
        return runtimeSessionID
    }

    /// The visible row numbers in a restore request refer to this snapshot. Older pages
    /// may be prepended while the gateway is applying the checkpoint.
    struct CheckpointWindow {
        let rows: [SessionMessage]
        let hasEarlier: Bool
        let generation: Int
    }

    var checkpointWindow: CheckpointWindow {
        CheckpointWindow(rows: rawMessages, hasEarlier: hasEarlierMessages, generation: rowsGeneration)
    }

    func stillContainsCheckpointTail(_ window: CheckpointWindow) -> Bool {
        if rowsGeneration == window.generation { return true }
        if window.rows.isEmpty { return rawMessages.isEmpty }
        return rawMessages.suffix(window.rows.count).elementsEqual(window.rows)
    }

    /// TranscriptBuilder numbers rows without storage IDs from the first displayed turn.
    /// A user's text preceding a compaction divider belongs to the same underlying row.
    private func undoAnchor(_ userID: String, in window: CheckpointWindow) -> (index: Int, itemID: String)? {
        let suffix = userID.hasSuffix("-p") ? "-p" : ""
        let key = String(userID.dropLast(suffix.count))
        if key.hasPrefix("m"), let id = Int(key.dropFirst()), key == "m\(id)",
           let index = rawMessages.firstIndex(where: { $0.id == id && $0.role == "user" }) {
            return (index, userID)
        }
        guard key.hasPrefix("i"), let position = Int(key.dropFirst()), key == "i\(position)" else { return nil }
        let original = Self.fromTurnStart(window.rows, hasEarlier: window.hasEarlier)
        guard original.indices.contains(position), original[position].id == nil, original[position].role == "user" else { return nil }
        let distanceFromEnd = original.count - position
        let visible = Self.fromTurnStart(rawMessages, hasEarlier: hasEarlierMessages)
        guard distanceFromEnd <= visible.count else { return nil }
        let index = rawMessages.count - distanceFromEnd
        guard rawMessages[index] == original[position] else { return nil }
        return (index, "i\(visible.count - distanceFromEnd)\(suffix)")
    }

    /// A restore started on A must not edit B, or a later visit to A with the same row IDs.
    var checkpointVisit: Int? {
        guard !isTornDown, let sessionID, rowsSessionID == nil || rowsSessionID == sessionID else { return nil }
        return checkpointGeneration
    }

    /// The gateway dropped turns from `userID` on (an undo or restore): take them out here, say
    /// what happened where they were, and load the stored chat again.
    func applyUndo(from userID: String?, in window: CheckpointWindow, note: RestoredNote, returning message: String?) {
        let anchor = userID.flatMap { undoAnchor($0, in: window) }
        if userID != nil {
            // An already-started read must not bring back the confirmed rewind. The refresh
            // below may fail offline, so update the source rows and the cache immediately.
            acceptedHistoryRead = historyRead
            loadEarlierTask?.cancel()
            if let anchor {
                rawMessages.removeSubrange(anchor.index...)
                rowsGeneration += 1
                refreshLocalPromptHistory()
                if rawMessages.isEmpty, hasEarlierMessages, let cacheKey, let sessionID {
                    // The entire visible page was undone. Older rows still exist on the server.
                    TranscriptCache.remove(cacheKey, sessionID: sessionID)
                } else {
                    saveCache()
                }
            }
        }
        animateRows {
            if let id = anchor?.itemID ?? userID, let index = items.firstIndex(where: { $0.id == id }) {
                let gone = Set(items[index...].map(\.id))
                localItems.removeAll { gone.contains($0.item.id) }
                items.removeSubrange(index...)
            }
            let notice = Notice(id: "restored-\(UUID().uuidString)", kind: "restored", text: note.title)
            restoredNotes[notice.id] = note
            appendLocal(.notice(notice))
        }
        if let message {
            draftBeforeUndo = hasDraftText || !draftReferences.isEmpty ? (draft, draftReferences) : nil
            draftReferences = []
            draft = message
            hasUndoneMessage = true
        }
        reload()
    }

    /// Closes the "Undone" strip: the composer gets back what it had.
    func dismissUndoneMessage() {
        hasUndoneMessage = false
        draft = draftBeforeUndo?.text ?? ""
        draftReferences = draftBeforeUndo?.references ?? []
        draftBeforeUndo = nil
    }

    /// Ends this chat's live session on the gateway and resumes it, so Hermes builds its agent
    /// again and reads settings like `checkpoints.enabled`. The history stays. Only when idle.
    @discardableResult
    func reattachForSettings() async -> Bool {
        guard !isWorking, !isFinishing, let roster = gatewayRoster, let runtime = runtimeSessionID else { return false }
        if (try? await roster.sessionAuthority()) == true {
            // Hermes 1.0 has no `session.close`: this connection lets go of the session instead,
            // without ending the chat, and the resume below builds the agent again.
            if let subscription = attachedSubscriptionID {
                _ = try? await roster.request("session.detach", SessionMutation.detachParams(
                    sessionID: runtime, subscriptionID: subscription, profile: gatewayProfile))
            }
        } else {
            _ = try? await CheckpointsClient { method, params in try await roster.request(method, params) }.closeSession(sessionID: runtime)
        }
        runtimeSessionID = nil
        attachedSubscriptionID = nil
        return await attachGatewayChat() != nil
    }

    /// The send-mode menu is open (the chip, or ⌥Return on an iPad's keyboard).
    var showsFollowUpMenu = false

    /// The composer is writing to one helper (Steer): Send goes to it with `subagent.steer`. Only
    /// while that helper can still read a note: once it finishes or stops taking notes, the
    /// composer writes to Hermes again, so a helper long gone never holds up Send or Up Next
    /// (`docs/chat.md` §4b). The strip above the field names it and clears it with one tap.
    var helperSteerTarget: HelperSteerTarget? {
        get {
            guard let pickedHelperTarget, let helper = helpers.helper(pickedHelperTarget.helperID),
                  helper.status.isLive, helper.acceptingSteer else { return nil }
            return pickedHelperTarget
        }
        set { pickedHelperTarget = newValue }
    }
    private var pickedHelperTarget: HelperSteerTarget?

    /// A note for the helper being steered is ready to go.
    var canSteerHelper: Bool { helperSteerTarget != nil && hasDraftText }

    /// A message from elsewhere in the app (Ask Hermes to Retry, a helper's missed note): a steer
    /// into the running turn, held for after it, or a new message.
    func sendMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isWorking, !isStopping, turnUsesGateway {
            steer(trimmed)
        } else if isWorking || isFinishing || isBotTurnOpen {
            queue.insert(QueuedFollowUp(text: trimmed), at: 0)
        } else {
            start(text: trimmed, images: [], files: [])
        }
    }

    /// The profile gateway calls are scoped to: the Bot, this row's own profile when the list
    /// holds every profile's chats (`docs/inbox.md` §9), a new chat's chosen profile, or the
    /// gateway's own. The row's key names its profile, so this reads no list state: a refresh
    /// can't dirty what observes it.
    private var gatewayProfile: String? {
        if let botName { return botName }
        if let stableKey, let profile = ProfileRowKey.parse(stableKey).profile { return profile }
        if sessionID == nil, let profile = waitingChat?.profile ?? newChatProfile { return profile }
        return workspace?.bot.profileName
    }
    /// The profile whose config Turn On Checkpoints writes.
    var gatewayProfileForCheckpoints: String? { gatewayProfile }
    /// The chat's profile, for naming it where the face alone is a guess — the composer's
    /// placeholder says "Ask paimon anything" rather than "Ask Hermes anything". Same source as
    /// `gatewayProfile`.
    var chatProfile: String? { gatewayProfile }
    var canReconstruct: Bool {
        guard let workspace else { return false }
        return sessionID?.isEmpty == false && workspace.draft.pendingUser == nil
    }

    func reconstruct(from turn: AssistantTurn) {
        guard canReconstruct, !turn.isWorking, let messageID = turn.replyMessageID,
              let sessionID, let workspace else { return }
        workspace.startReconstruction(profile: gatewayProfile, prompt: ReconstructionPrompt.make(sessionID: sessionID, messageID: messageID))
    }

    /// The backend this chat's audio goes to (the Bot's voice, Realtime), with its profile.
    var audioBackend: (client: BackendClient, profile: String?)? {
        guard let roster = gatewayRoster, roster.isConnected else { return nil }
        return (roster.backendClient, gatewayProfile)
    }

    /// New turns run over the backend's gateway protocol whenever it's connected: commands,
    /// questions, follow-ups, plans and the rest only exist there. Otherwise the API server.
    var usesGateway: Bool { isBotChat || gatewayRoster?.isConnected == true }

    /// The model and effort last applied to the gateway session, so they're set only on change.
    @ObservationIgnored private var appliedRunSettings: RunSettings?

    /// Forks this chat into a new session (gateway chats only).
    func branch() {
        guard !isBotChat, let workspace, let key = stableKey, let session = workspace.session(forKey: key) else { return }
        Task {
            do {
                try await workspace.fork(session)
            } catch {
                banner = error as? HermesError
            }
        }
    }

    // MARK: - Derived state

    /// Stored rows that took over from what was on screen while their turn ran (the message you
    /// sent, the live reply), mapped to the identity they keep. The swap then redraws those rows
    /// in place; as new rows they were laid out from scratch, which on long chats with heavy
    /// replies showed blank frames before the content came back.
    @ObservationIgnored private var rowAliases: [String: String] = [:]
    // Aliases are append-only. Recheck cached row indexes after a stored handoff.
    var rowAliasVersion: Int { rowAliases.count }
    /// A turn whose stored rows weren't written yet when it ended: what was on screen, kept in its
    /// stored rows' place (`TurnPlacement`) until a later load brings them whole, then handing its
    /// identities over.
    @ObservationIgnored private var heldOver: HeldTurn?
    /// The person tapped Reload on a turn the app lost track of: the load it started settles that
    /// turn from the stored chat (`settleLostTurn`).
    @ObservationIgnored private var settlesLostTurn = false

    private struct HeldTurn {
        /// What was on screen: the person's message while it wasn't stored, then the reply.
        var shown: [TranscriptItem]
        /// The newest stored message from before the turn.
        var after: Int?
        /// The rows on screen when the turn started (`IdentityHandOver`), when this device saw it start.
        var before: Set<String>?
        /// Where Hermes said it stored the turn (`message.complete.persisted_turn`).
        var persisted: PersistedTurn?
        /// It ended without hearing how (a lost run, a re-attach that never came back): a turn
        /// running on the chat again is this one.
        var endUnheard: Bool
        /// Its steps still running when it ended unheard (`LiveTurn.cutOff`).
        var cutOff: Set<String> = []

        var reply: AssistantTurn? {
            if case .assistant(let turn)? = shown.last { turn } else { nil }
        }

        /// The stored chat holds the whole turn: by its reply's row when Hermes said which, else
        /// a reply stored after the turn's message.
        func isStored(in messages: [SessionMessage]) -> Bool {
            TranscriptBuilder.holdsTurn(messages, after: after, persisted: persisted)
        }
    }
    /// Reading the chat again for a turn kept as still working (`awaitStoredReply`).
    @ObservationIgnored private var storedReplyWait: Task<Void, Never>?
    /// Bumped by every `rebuild`: work that awaited before applying rows checks nobody rebuilt in
    /// between with newer ones.
    @ObservationIgnored private var rowsGeneration = 0
    // Page preparation can suspend even when no new rows arrive. Remember the newest
    // *accepted* read so a failed or cancelled one never disqualifies a useful response.
    @ObservationIgnored private var historyRead = 0
    @ObservationIgnored private var acceptedHistoryRead = 0

    private func beginHistoryRead() -> Int {
        historyRead += 1
        return historyRead
    }
    /// What only a live turn knew, which Hermes doesn't store: its plan, usage, models, warning and
    /// that it was stopped (by stored turn id), and each call's diff, output and risk (by call id).
    /// Put back on every rebuild (`applyOverlays`): written into the rows once, the next reload (a
    /// roster poll, a reconnect, a page) took them away again.
    @ObservationIgnored private var turnOverlays: [String: TurnOverlay] = [:]
    @ObservationIgnored private var toolOverlays: [String: ToolOverlay] = [:]
    /// Call ids in the order their overlays came: past `maxToolOverlays` the oldest go, and with
    /// them a long day's build logs.
    @ObservationIgnored private var toolOverlayOrder: [String] = []
    private static let maxToolOverlays = 300
    /// A call's output is kept to its last 64 KB (what a step shows is its end).
    private static let maxOverlayOutput = 64 * 1024

    private struct TurnOverlay {
        var plan: [PlanItem] = []
        var usage: TokenUsage?
        var models: ModelsProgress?
        var warning: String?
        var stopped = false
        /// Hermes's self-review of the reply (`ReviewNote`), which comes after it.
        var review: String?
    }

    private struct ToolOverlay {
        var diff: String?
        var output: String?
        var risk: ToolRisk?
    }

    /// Changes to the transcript's rows (a message sent, a reply settling into the stored one, a
    /// steer read, a redirect) go out as one animated transaction, so the scroll view keeps its
    /// bottom anchored along with the rows instead of jumping ahead of them.
    private func animateRows(_ change: () -> Void) {
        withAnimation(.smooth(duration: 0.36), change)
    }

    /// The cards above the composer (requests, approvals) come and go animated: they rise out of
    /// the composer and sink back into it. The change carries the animation; one the bar added
    /// itself missed changes made by a tap in the card, which then vanished in a frame.
    private func moveCards(_ change: () -> Void) {
        withAnimation(Theme.cardMotion, change)
    }

    /// The identity a row is drawn under (see `rowAliases`).
    func displayID(for item: TranscriptItem) -> String {
        rowAliases[item.id] ?? item.id
    }

    /// Nothing to show and nothing on its way: a new chat, or a Bot with no Bot Chat yet. A stored
    /// chat whose transcript is still loading isn't empty, so it doesn't get the empty layout
    /// (the centred composer) only to drop it when the messages arrive.
    var isKnownEmpty: Bool {
        guard isEmpty, sessionID == nil else { return false }
        switch loadState {
        case .loaded, .failed:
            return true
        case .idle, .loading:
            guard let botName else { return true } // a new chat has nothing to load
            // The gateway's own list: the device's copy can be missing a Bot Chat made since.
            return roster?.hasLiveList == true && roster?.bot(named: botName)?.canonicalSession == nil
        }
    }

    /// The message on its way, unless a live page sent it: that one never shows (`docs/chat.md` §3c).
    var shownPendingUser: UserEntry? {
        if let pendingUser, !pendingUser.isHidden { pendingUser } else { nil }
    }

    /// Everything to render, in order.
    var rows: [TranscriptItem] {
        var rows = items
        if let pendingUser = shownPendingUser { rows.append(.user(pendingUser)) }
        rows += shownTurnReceipts(hasLive: liveRow != nil)
        // A live notice of finished work joins the line just before it, as the stored chat folds it.
        rows = TranscriptBuilder.appending(redirectedParts, to: rows)
        if let liveTurn {
            // A rebuild while it runs (a page loaded above) puts the stored part of this turn back
            // in (`LiveTurn(continuing:)` keeps its id): one turn in one place, the live row.
            rows = LiveTurn.rows(rows, droppingStoredCopyOf: liveTurn.id)
            rows.append(.assistant(liveTurn))
        }
        return rows
    }

    /// `rows` as the transcript lists them: the running reply is there by its outline
    /// (`liveOutline`), which holds still while its words stream in. The reply's own row reads
    /// `liveTurn`, so a streamed word redraws that row and not the whole transcript.
    var listRows: [TranscriptItem] {
        var rows = items
        if let pendingUser = shownPendingUser { rows.append(.user(pendingUser)) }
        rows += shownTurnReceipts(hasLive: liveOutline != nil)
        // A live notice of finished work joins the line just before it, as the stored chat folds it.
        rows = TranscriptBuilder.appending(redirectedParts, to: rows)
        if let liveOutline {
            rows = LiveTurn.rows(rows, droppingStoredCopyOf: liveOutline.id)
            rows.append(.assistant(liveOutline))
        }
        return rows
    }

    /// The running turn's receipts as rows: an answered question shows in the reply instead
    /// (`liveTurn`), while there is one to show it in. `listRows` passes `liveOutline != nil`
    /// rather than reading `liveRow` (which touches `live`): `liveOutline` is synced from `live`
    /// in `syncDerivedState()`, so nilness matches without subscribing the whole transcript to `live`.
    private func shownTurnReceipts(hasLive: Bool) -> [TranscriptItem] {
        guard hasLive else { return turnReceipts }
        return turnReceipts.filter { if case .notice(let notice) = $0 { notice.question == nil } else { true } }
    }

    /// The questions the person answered in the running turn, for its reply.
    private var turnQuestions: [SettledQuestion] {
        turnReceipts.compactMap { if case .notice(let notice) = $0 { notice.question } else { nil } }
    }

    /// The chat had messages when it was opened (not started here): its first message gets a
    /// date line from the start, rather than one appearing above it later.
    private(set) var openedWithHistory = false

    // Mirrors of `live` that change only when their value does, so the sidebar, composer and
    // chat chrome don't re-render for every streamed token.
    private(set) var isEmpty = true
    private(set) var isWorking = false {
        didSet { if isWorking != oldValue { watchStuckTurn() } }
    }
    /// When this conversation last transitioned out of a working turn locally. Used by
    /// `LiveActivity` to ignore a stale `session.active_list` snapshot sent before the turn ended
    /// without suppressing fresher remote turns (`ActiveSessionsRoster.mergeLine`).
    @ObservationIgnored private(set) var lastTurnEndedAt: Date?
    /// True while this conversation holds an active socket subscription on the connected gateway.
    var isLiveSubscribed: Bool { runtimeSessionID != nil && gatewayRoster?.isConnected == true }
    private(set) var pendingApproval: ApprovalRequest?
    private(set) var liveStatus: String?
    /// The running turn's plan (the Inspector's Plan).
    private(set) var livePlan: [PlanItem] = []
    /// How many files the running turn has edited (checkpoints are read again as it changes).
    private(set) var liveEditedFiles = 0
    /// The running turn's file changes, by the key its row folds by: the Changes sheet and tab
    /// follow its edits from here, not from `live`, which changes with every streamed word.
    private(set) var liveChanges: KeyedTurnChanges?
    /// The live turn's id while it runs: views that only need to know which row is live read
    /// this, not `live`, which changes with every streamed word.
    private(set) var liveTurnID: String?
    /// The running (or just finished) reply without its words: what places and keys its row in
    /// the transcript (its id, start and state) and the helpers it started. It changes as steps
    /// start and the turn ends, not with every word.
    private(set) var liveOutline: AssistantTurn?
    /// What the transcript handed its rows last as what they can name (`ReferenceContext`).
    @ObservationIgnored private var lastReferences: ReferenceContext?

    /// The chat list's last line for this chat (`docs/inbox.md` §2): its rows, then what isn't
    /// stored yet, the message on its way and a reply that ended; with the activity it stands for.
    var rowLastLine: (line: LastLine?, asOf: Date) {
        var tail: [TranscriptItem] = []
        if let pendingUser = shownPendingUser { tail.append(.user(pendingUser)) }
        if let turn = liveStorage, turn.isFinished { tail.append(.assistant(turn.turn)) }
        return (LastLine.of(items, then: tail), LastLine.asOf(items, then: tail) ?? .now)
    }

    /// `fresh`, or the equal one handed out before. The environment tells values apart by their
    /// contents, not `==`: a fresh one, its sets just rebuilt, redrew every reply that reads it.
    func stableReferences(_ fresh: ReferenceContext) -> ReferenceContext {
        if let lastReferences, lastReferences == fresh { return lastReferences }
        lastReferences = fresh
        return fresh
    }

    private func syncDerivedState() {
        let wasWorking = isWorking
        let hadApproval = pendingApproval != nil
        let finished = liveStorage?.isFinished ?? false
        if finished != lineSawFinishedTurn {
            lineSawFinishedTurn = finished
            lastLineVersion &+= 1
            if finished {
                LoadTrace.mark(stableKey, "reply ended")
                #if DEBUG
                FrameMonitor.shared.mark("reply ended")
                #endif
            }
        }
        defer {
            // The chat lists' activity line follows the turn, and their last line the chat
            // (`docs/inbox.md` §2).
            if isWorking != wasWorking || (pendingApproval != nil) != hadApproval {
                workspace?.activity.conversationChanged()
            } else if !isWorking, lastLineVersion != announcedLineVersion {
                workspace?.activity.lastLineMoved()
            }
            announcedLineVersion = lastLineVersion
        }
        let empty = items.isEmpty && pendingUser == nil && live == nil
        if empty != isEmpty { isEmpty = empty }
        let working = live.map { !$0.isFinished } ?? false
        // Not thinking before Hermes has the message (`delivery`).
        let mood: BotMood = working && deliveryNote == nil ? (live?.isUsingTool == true ? .working : .thinking) : .idle
        if mood != turnMood { turnMood = mood }
        let replying = working && live.map { !$0.pendingText.isEmpty || !$0.turn.answer.isEmpty } ?? false
        if replying != isReplying { isReplying = replying }
        if working, isResting { isResting = false }
        if working != isWorking {
            if !working { lastTurnEndedAt = .now }
            isWorking = working
            // This Turn's base, and Hermes's ink dots going out when it's done.
            if working, usesGateway, !isBotChat { inspector.turnStarted() }
            if !working { inspectorStore?.turnFinished() }
            // The person's own turn slows Hermes's chat-list reads: no sign the Mac is busy
            // (`docs/connecting-and-voice.md` §3).
            (workspace ?? roster?.workspace)?.ownTurnChanged(self)
            #if HERMES_PUSH
            PushCenter.shared.conversation(self, working: working)
            #endif
        }
        let approval = live?.approval
        if savesOneMemory {
            if live != nil { firstTurnStarted = true } else if firstTurnStarted { savesOneMemory = false }
        }
        if approval != pendingApproval {
            #if HERMES_PUSH
            PushCenter.shared.conversation(self, approval: approval, replacing: pendingApproval)
            #endif
            moveCards { pendingApproval = approval }
            // Setup's About You said Save to Memory: its one save goes through without a
            // second ask nobody would see (`docs/onboarding.md` §3).
            if savesOneMemory, let approval, approval.isTitledMemorySave {
                savesOneMemory = false
                respond(to: approval, with: .once, quietly: true)
            }
        }
        let status = connectionNote ?? live?.status
        if status != liveStatus { liveStatus = status }
        let edited = live.map { TurnFileEdits.paths(in: $0.turn).count } ?? 0
        if edited != liveEditedFiles { liveEditedFiles = edited }
        let changes = live.map { KeyedTurnChanges(key: $0.turn.changesKey, changes: TurnChanges.of($0.turn)) }
        if changes != liveChanges { liveChanges = changes }
        let runningID = working ? live?.turn.id : nil
        if runningID != liveTurnID { liveTurnID = runningID }
        let outline = live?.turn.outline
        if outline != liveOutline {
            liveOutline = outline
            teamClaimIndex.setLive(outline)
            publishTeamClaims()
        }
        let plan = live?.turn.plan ?? []
        if plan != livePlan { livePlan = plan }
    }

    var canSend: Bool {
        if draftCommand != nil { return canSendCommand }
        guard sendAction == .send else { return false }
        // Not the connection: a message to a busy or away Mac shows at once and waits for it
        // (`delivery`). Only a sign-in it could never get past without the person stops it.
        if isBotChat {
            guard let roster else { return false }
            if case .signInRequired = roster.state { return false }
            return true
        }
        return canUseBackend || workspace?.client != nil
    }

    var supportsImages: Bool {
        usesGateway || (workspace?.capabilities?.features.sessionChatStreaming ?? false)
    }

    func images(for entry: UserEntry) -> [ImageAttachment] {
        userImages[entry.id] ?? []
    }

    // MARK: - Loading

    func loadIfNeeded() {
        LoadTrace.mark(stableKey, "loadIfNeeded state=\(loadState) client=\(workspace?.client != nil) backend=\(canUseBackend)")
        guard loadState == .idle, sessionID != nil || isBotChat else { return }
        reload()
    }

    private struct BotSessionSwitchRequired: Error {}

    /// Whether a Bot Chat's loaded session no longer matches the canonical session (or a switch to
    /// another canonical session is in flight before commit). While true, sends must neither reuse
    /// an old runtime nor silently retarget `sessionID` behind `rawMessages` and `LiveTurn`.
    private var isSwitchingBotSession: Bool {
        guard isBotChat, let botName else { return false }
        let loadedID = sessionID ?? rowsSessionID
        if let pending = switchingToSessionID, pending != loadedID {
            return true
        }
        guard let canonical = roster?.bot(named: botName)?.canonicalSession?.resolvedID else { return false }
        return loadedID != nil && loadedID != canonical
    }

    /// Whether a runtime acquired earlier in `runGatewayTurn` still belongs to the active canonical
    /// Bot Chat session (checked against the session ID bound when the runtime was acquired).
    private func isBotRuntimeStillValid(_ runtime: String, boundSessionID: String?) -> Bool {
        guard isBotChat else { return true }
        if isSwitchingBotSession { return false }
        if runtimeSessionID != runtime { return false }
        if let boundSessionID {
            if let current = sessionID, current != boundSessionID { return false }
            if let botName,
               let canonical = roster?.bot(named: botName)?.canonicalSession?.resolvedID,
               canonical != boundSessionID {
                return false
            }
        }
        return true
    }

    func reload() {
        reload(attaching: true)
    }

    /// Reload on a turn the app lost track of (`turnHeaderLost`, `docs/chat.md` §2): the person
    /// asks how it ended, so this load settles it from the stored chat.
    func reloadLostTurn() {
        settlesLostTurn = true
        reload()
    }

    /// - Parameter attaching: over the gateway, attach the chat once loaded (turns started
    ///   elsewhere stream in); off for reads in the background (`readForSync`).
    func reload(attaching: Bool) {
        guard !isTornDown else { return }
        if isBotChat {
            reloadBotChat(attaching: attaching)
            return
        }
        LoadTrace.begin(stableKey ?? "?", "reload (client: \(workspace?.client != nil), backend: \(canUseBackend))")
        guard let requestedSessionID = sessionID, canLoadTranscript else { return }
        loadTask?.cancel()
        let opening = items.isEmpty
        if opening, attaching { loadState = .loading }
        let token = UUID()
        fetchToken = token
        fetchIsAttaching = attaching
        let maxAttempts: Int
        if attaching {
            remainingBackgroundSyncAttempts = nil
            backgroundSyncChainID = nil
            maxAttempts = 1
        } else {
            if remainingBackgroundSyncAttempts == nil || backgroundSyncChainID == nil {
                backgroundSyncChainID = UUID()
            }
            maxAttempts = max(1, remainingBackgroundSyncAttempts ?? (1 + backgroundSyncRetryDelays.count))
            remainingBackgroundSyncAttempts = nil
        }
        let chainID = backgroundSyncChainID
        loadTask = Task {
            defer {
                if fetchToken == token {
                    fetchToken = nil
                    if let chainID, backgroundSyncChainID == chainID {
                        backgroundSyncChainID = nil
                        backgroundSyncWaiters[chainID] = nil
                    }
                }
            }
            // What this device saw last shows at once; the gateway's copy is asked for meanwhile,
            // not once the kept one is on screen.
            var read = beginHistoryRead()
            let kept = opening ? await keptTranscript() : nil
            async let shown: Bool = opening ? showKept(kept) : false
            for attempt in 0..<maxAttempts {
                do {
                    if attempt > 0 { read = beginHistoryRead() }
                    var fetchGeneration = rowsGeneration
                    let page = try await fetchLatest(requestedSessionID, holding: kept?.messages)
                    if await shown { fetchGeneration += 1 }
                    let transcript = try await latest(page, overKept: kept, id: requestedSessionID)
                    LoadTrace.mark(stableKey, "fetched \(transcript.messages.count) rows")
                    guard fetchToken == token, !Task.isCancelled, !isTornDown else { return }
                    guard !isWorking, !isFinishing else {
                        await showHistoryUnderTurn(transcript, read: read)
                        return
                    }
                    let applied = await applyLoaded(transcript, startedAt: fetchGeneration, read: read)
                    guard fetchToken == token, !Task.isCancelled, !isTornDown else { return }
                    if !applied {
                        guard attaching, !isWorking, !isFinishing, live == nil else { return }
                        if self.sessionID != requestedSessionID {
                            reload(attaching: true)
                            return
                        }
                        // Recovery already supplied the page. The opener still owns the attachment.
                        guard read < acceptedHistoryRead else { return }
                    }
                    latestFetchedSessionID = self.sessionID
                    LoadTrace.mark(stableKey, "applied \(items.count) items")
                    loadState = .loaded
                    settleOutbox()
                    if applied { needsReconcile = !transcript.reachedHeld || !keptFromBefore.isEmpty }
                    quietRetries = 0
                    if attaching, let text = sendOnLoad {
                        sendOnLoad = nil
                        draft = text
                        send()
                    }
                    // The transcript now says how an uncertain turn really ended.
                    settleLostTurn()
                    settleUncertainTurn()
                    // Over the gateway protocol, hear about turns started elsewhere and requests
                    // still waiting for an answer.
                    if attaching, usesGateway, runtimeSessionID == nil {
                        _ = await attachGatewayChat()
                        LoadTrace.mark(stableKey, "attached")
                    }
                    // Over the API server, the run this device started and never heard end says how it
                    // stands, before Up Next decides whether the chat is free.
                    if attaching { await askUnheardRun() }
                    // Loaded and attached with nothing running (after a relaunch, a reconnect): what
                    // waits in Up Next goes now, never only after a turn that may not come.
                    if attaching, !checksQueueAfterLoad, !Task.isCancelled { drainQueueIfIdle(afterLoad: true) }
                    return
                } catch is CancellationError {
                    return
                } catch {
                    // Offline or refused: the kept copy still goes up.
                    _ = await shown
                    guard fetchToken == token, !Task.isCancelled, !isTornDown else { return }
                    if !attaching {
                        if isQuietlyRetryable(error), attempt + 1 < maxAttempts {
                            let delayIndex = min(attempt, backgroundSyncRetryDelays.count - 1)
                            if delayIndex >= 0 {
                                try? await Task.sleep(for: backgroundSyncRetryDelays[delayIndex])
                            }
                            guard fetchToken == token, !Task.isCancelled, !isTornDown, !isWorking, !isFinishing else { return }
                            continue
                        }
                        return
                    }
                    if error is SessionTranscript.CatchUpIncomplete {
                        // Drift budget exhausted: keep existing rows untouched without marking loaded,
                        // settling outbox, or flashing an error banner.
                        _ = retriesQuietly(after: error, attaching: true)
                        return
                    }
                    if retriesQuietly(after: error, attaching: true) { return }
                    let isMissingSession: Bool = {
                        if case HermesError.notFound = error { return true }
                        if case BackendClient.Failure.http(404, let message) = error, !BackendClient.isUnroutedPath(message ?? "") { return true }
                        return false
                    }()
                    if waitingChat != nil, isMissingSession {
                        // A new chat whose message went out before a relaunch and that Hermes never
                        // stored: it didn't get the message, which waits in Up Next for a Send.
                        latestFetchedSessionID = self.sessionID
                        loadState = .loaded
                        settleOutbox()
                        return
                    }
                    let usesBackendError = usesGateway || workspace?.client == nil
                    if items.isEmpty {
                        loadState = .failed(error as? HermesError ?? (usesBackendError ? HermesError.botMode(error) : .invalidResponse(error.localizedDescription)))
                    } else {
                        banner = error as? HermesError ?? (usesBackendError ? HermesError.botMode(error) : nil)
                    }
                    return
                }
            }
        }
    }

    private func isQuietlyRetryable(_ error: any Error) -> Bool {
        BackendClient.isSlowAnswer(error) || error is SessionTranscript.CatchUpIncomplete
    }

    /// A load that failed because Hermes was slow (a proxy's 502 or 504, a timeout:
    /// `BackendClient.isSlowAnswer`), not because something's wrong: what's on screen stays,
    /// nothing turns red, and it's asked again after 5, 10, 15… up to 60 s. The status line says
    /// the Mac is busy meanwhile.
    private func retriesQuietly(after error: any Error, attaching: Bool = true) -> Bool {
        guard !isTornDown, isQuietlyRetryable(error) else { return false }
        quietRetries += 1
        let wait = min(60, 5 * Double(quietRetries))
        if items.isEmpty { loadState = .loading }
        quietRetry?.cancel()
        quietRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, !self.isTornDown else { return }
            self.quietRetry = nil
            // While a turn runs, only for the history nothing shows yet (`showHistoryUnderTurn`).
            guard !self.isWorking || self.items.isEmpty, !self.isFinishing, !self.isFetching else { return }
            self.reload(attaching: attaching)
        }
        return true
    }

    /// Adopts the session's latest live id (after a compression rotation elsewhere).
    func adoptSessionID(_ id: String) {
        guard !isWorking, !isFinishing, id != sessionID else { return }
        acceptedHistoryRead = historyRead
        resetReadingContinuity()
        sessionID = id
        rowsSessionID = id
    }

    /// The newest page from the gateway, put after the earlier rows already held (when they
    /// meet; otherwise the page alone, with earlier rows still to fetch). A page that changes
    /// nothing leaves the transcript as it is: no rebuild, no redraw. Returns false when the
    /// task was cancelled before the page was adopted.
    private func apply(_ transcript: SessionTranscript, read: Int? = nil) async -> Bool {
        let order = read ?? beginHistoryRead()
        guard order > acceptedHistoryRead, !isTornDown, !Task.isCancelled else { return false }
        var page = fold(transcript)
        guard page.changed else {
            commitPage(transcript, page, read: order)
            return true
        }
        var built: [TranscriptItem] = []
        while true {
            let generation = rowsGeneration
            built = await Self.prepare(page.messages, hasEarlier: page.hasEarlier, hidesSilence: botName != nil)
            await preloadImages(for: built)
            guard order > acceptedHistoryRead, !isTornDown, !Task.isCancelled else { return false }
            if generation == rowsGeneration { break }
            // A page came, or a turn settled, while these rows were folded: fold the page onto
            // what's held now rather than put the older rows back.
            page = fold(transcript)
            guard page.changed else {
                commitPage(transcript, page, read: order)
                return true
            }
        }
        commitPage(transcript, page, read: order)
        rebuild(from: page.messages, built: built)
        saveCache()
        return true
    }

    /// A transcript page folded onto the rows held, before the chat adopts it.
    private struct FoldedPage {
        var messages: [SessionMessage]
        var hasEarlier: Bool
        var changed: Bool
    }

    private func fold(_ transcript: SessionTranscript) -> FoldedPage {
        let sameHeldSession = rowsSessionID == nil || transcript.sessionID.isEmpty || rowsSessionID == transcript.sessionID
        let held = sameHeldSession ? rawMessages : []
        let heldHasEarlier = sameHeldSession ? hasEarlierMessages : false
        let merged = transcript.caughtUp(with: held, hasEarlier: heldHasEarlier)
        let changed = merged.messages != rawMessages || items.isEmpty || !turnReceipts.isEmpty
        return FoldedPage(messages: merged.messages, hasEarlier: merged.hasEarlier, changed: changed)
    }

    /// Adopts a page's metadata once its rows are the ones kept.
    private func commitPage(_ transcript: SessionTranscript, _ page: FoldedPage, read: Int? = nil) {
        // The end of a live turn supersedes all reads already in flight.
        acceptedHistoryRead = read ?? historyRead
        lastFetchedAt = .now
        if !transcript.sessionID.isEmpty {
            if transcript.sessionID != sessionID {
                sessionID = transcript.sessionID
                runtimeSessionID = nil
            }
            rowsSessionID = transcript.sessionID
        } else if rowsSessionID == nil {
            rowsSessionID = sessionID
        }
        if page.hasEarlier != hasEarlierMessages { hasEarlierMessages = page.hasEarlier }
    }

    /// The page put together with the rows held (see `apply`); `nil` when nothing changed.
    private func merge(_ transcript: SessionTranscript) -> [SessionMessage]? {
        let page = fold(transcript)
        commitPage(transcript, page)
        return page.changed ? page.messages : nil
    }

    /// `apply` for a transcript being opened: the rows are folded into turns and the newest
    /// replies' Markdown parsed off the main thread, so the main thread (and the push or window
    /// animating meanwhile) only takes the result. Defers metadata adoption (`commitPage`) until
    /// after folding and `canCommit` succeed so a mid-prepare canonical switch never commits stale
    /// session state.
    @discardableResult
    private func applyLoaded(
        _ transcript: SessionTranscript,
        startedAt fetchGeneration: Int? = nil,
        read: Int,
        canCommit: (() -> Bool)? = nil
    ) async -> Bool {
        func isCurrent() -> Bool {
            read > acceptedHistoryRead && !Task.isCancelled && !isTornDown && !isWorking && !isFinishing
                && live == nil && (canCommit?() ?? true)
        }
        guard isCurrent() else { return false }
        if let fetchGeneration,
           transcript.isStale(rowsChangedSinceFetch: fetchGeneration != rowsGeneration, held: rawMessages, heldSessionID: sessionID) {
            ConnectionLog.logger.notice("chat: dropped stale transcript page before merge (inRows=\(transcript.messages.count, privacy: .public), heldRows=\(self.rawMessages.count, privacy: .public))")
            return false
        }
        var page = fold(transcript)
        guard page.changed else {
            commitPage(transcript, page, read: read)
            return true
        }
        var generation = rowsGeneration
        var built = await Self.prepare(page.messages, hasEarlier: page.hasEarlier, hidesSilence: botName != nil)
        await preloadImages(for: built)
        // Nor under a turn still on screen: one whose reply is in but that hasn't handed over to
        // its stored rows yet showed twice, live and stored, and the turn's end then took its own
        // rows for history and kept the live copy too. The turn's end fetches the chat itself.
        guard isCurrent() else { return false }
        // Rebuilt meanwhile (a turn ended, a page came): those rows are at least as new, but this
        // page's newest rows still belong after them rather than waiting for the next load. A
        // page behind the rows now held is stale and must not roll them back.
        if generation != rowsGeneration {
            guard !transcript.isStale(rowsChangedSinceFetch: true, held: rawMessages, heldSessionID: sessionID) else {
                ConnectionLog.logger.notice("chat: dropped stale transcript page after prepare (inRows=\(transcript.messages.count, privacy: .public), heldRows=\(self.rawMessages.count, privacy: .public))")
                return false
            }
            page = fold(transcript)
            guard page.changed else {
                commitPage(transcript, page, read: read)
                return true
            }
            generation = rowsGeneration
            built = await Self.prepare(page.messages, hasEarlier: page.hasEarlier, hidesSilence: botName != nil)
            await preloadImages(for: built)
            guard generation == rowsGeneration, isCurrent() else { return false }
        }
        commitPage(transcript, page, read: read)
        rebuild(from: page.messages, built: built)
        saveCache()
        return true
    }

    /// Off the main thread: the turns, and answers parsed into the Markdown cache: the newest
    /// (`warming` 0), or the ones that many rows before the end (a page going in above).
    private static func prepare(_ messages: [SessionMessage], hasEarlier: Bool, hidesSilence: Bool, warming end: Int = 0) async -> [TranscriptItem] {
        let built = await Task.detached(priority: .userInitiated) {
            let items = TranscriptBuilder.build(fromTurnStart(messages, hasEarlier: hasEarlier), hidesSilence: hidesSilence)
            // Every finished reply's artifacts lifted here: the rows and the chat's artifacts
            // (`InspectorModel.artifacts`) read them on the main thread, where a chat of long code
            // replies took hundreds of milliseconds per pass.
            for case .assistant(let turn) in items where !turn.isWorking && !turn.answer.isEmpty {
                _ = ArtifactDetector.liftingArtifacts(from: turn.answer)
            }
            return items
        }.value
        await MarkdownCache.prewarm(Self.answers(in: built.dropLast(min(end, built.count)).suffix(24)))
        return built
    }

    /// The replies in these rows as they're drawn (a finished one without its artifacts), for
    /// `MarkdownCache.prewarm`.
    static func answers(in items: some Sequence<TranscriptItem>) -> [MarkdownCache.Prewarm] {
        items.compactMap { item -> MarkdownCache.Prewarm? in
            guard case .assistant(let turn) = item, !turn.answer.isEmpty else { return nil }
            if turn.isWorking {
                return MarkdownCache.Prewarm(text: turn.answer, finished: false, inlineWidgets: WidgetSettings.rendersInlineBlocks)
            }
            return MarkdownCache.Prewarm(
                text: turn.answer,
                attachments: turn.attachments,
                finished: true,
                inlineWidgets: WidgetSettings.rendersInlineBlocks,
                typedAsText: false)
        }
    }

    private func publishTeamClaims() {
        let all = teamClaimIndex.all
        if all != teamClaims { teamClaims = all }
    }

    /// Builds `items` from stored rows (or takes them `built` already).
    private func rebuild(from messages: [SessionMessage], built prebuilt: [TranscriptItem]? = nil) {
        rowsGeneration += 1
        let existing = Set(items.map(\.id))
        rawMessages = messages
        refreshLocalPromptHistory()
        workspace?.widgets.ingest(messages: messages)
        var built = prebuilt ?? TranscriptBuilder.build(Self.fromTurnStart(messages, hasEarlier: hasEarlierMessages), hidesSilence: botName != nil)
        if sentTurns == 0, completedTurns == 0, !built.isEmpty { openedWithHistory = true }
        // A turn held on screen whose stored rows aren't whole yet: the stored rows that stop
        // partway are that turn, not another one still going somewhere else.
        let held = heldOver.flatMap { $0.isStored(in: messages) ? nil : $0 }
        // A row stored after a stopped turn's mark: it went on after all, or a later turn came.
        let kept = keptTurn.stillStopped(in: messages)
        if kept != keptTurn { keptTurn = kept }
        let midTurn = live == nil && held == nil
            && !TranscriptBuilder.settleMidTurn(&built, messages: messages, endedAt: midTurnEndedAt)
            && !TranscriptBuilder.loseMidTurn(&built, messages: messages, at: midTurnLost)
            && TranscriptBuilder.markMidTurn(&built, messages: messages)
        watchMidTurn(lastRowAt: midTurn ? messages.last?.timestamp : nil)
        // The other process's turn ended: what waited for the chat goes now.
        if wasMidTurn, !midTurn, waitsForChat { retryChat(after: 1) }
        wasMidTurn = midTurn
        if chatHold != nil { describeHold() }
        if runsElsewhere != midTurn { runsElsewhere = midTurn }
        resolveImages(in: built)
        restoreParts(in: &built)
        let lastUserID = built.last { if case .user = $0 { true } else { false } }?.id
        if !turnReceipts.isEmpty, live?.isFinished ?? true {
            // The turn is over: its receipts stay after its message, by the message's id, which
            // stays the same when older pages load.
            localItems += turnReceipts.map { (lastUserID, $0) }
            turnReceipts = []
        }
        if let stored = heldOver, !heldReceipts.isEmpty,
           let anchor = TurnPlacement.answersAnchor(userRowID: stored.persisted?.userRowID, after: stored.after, in: messages)
            ?? (held == nil ? lastUserID : nil) {
            localItems += heldReceipts.map { (anchor, $0) }
            heldReceipts = []
        }
        var merged = mergeLocalItems(into: built)
        if let held {
            // Not whole yet: what streamed in stays, in the place of the part Hermes stored, rather
            // than vanishing with this rebuild, or showing twice. The person's own message only
            // while Hermes hasn't stored it either.
            merged = TurnPlacement.place(held.shown, userRowID: held.persisted?.userRowID, after: held.after, in: merged, messages: messages)
        }
        items = merged + heldReceipts
        teamClaimIndex.setStored(items)
        teamClaimIndex.setLive(liveOutline)
        publishTeamClaims()
        applyOverlays()
        if let stored = heldOver, held == nil {
            heldOver = nil
            handOverIdentity(shown: stored.shown, existing: existing, before: stored.before, persisted: stored.persisted)
            if let reply = stored.reply { carryOverExtras(from: reply, persisted: stored.persisted, heldAs: reply.id) }
            LoadTrace.mark(stableKey ?? "?", "held turn: \(stored.shown.filter { id in items.contains { displayID(for: $0) == id.id } }.count)/\(stored.shown.count) rows kept their identity")
        }
        matchCaptions()
        linkStoredWork()
    }

    /// The stored rows stop mid-turn: Hermes is on it somewhere this app hears nothing from (a
    /// Bot's one-shot `hermes chat` after another Bot's message, a routine). The turn shows working
    /// (`TranscriptBuilder.markMidTurn`), and the chat is fetched again every 10 s while it shows
    /// until the reply is stored, or once the turn has gone quiet too long to be running.
    private func watchMidTurn(lastRowAt: Date?) {
        midTurnWatch?.cancel()
        midTurnWatch = nil
        guard let lastRowAt else { return }
        midTurnWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                let stale = Date.now.timeIntervalSince(lastRowAt) > TranscriptBuilder.midTurnStaleAfter
                guard self.isOnScreen || stale, !self.isWorking, !self.isFinishing, !self.isFetching else { continue }
                // Its rebuild watches again while the turn is still going.
                self.reload()
                return
            }
        }
    }

    /// Hermes says nothing runs on the chat (an attach: after a relaunch, back from the background)
    /// while its stored rows stop mid-work in the person's own turn (`TranscriptBuilder.endsOwnMidTurn`):
    /// the turn died there (a gateway restart), and showed as working for 20 minutes. The app looks
    /// again on `TurnRecovery`'s backoff, quietly; nothing more stored, it ended there, "Stopped"
    /// (`docs/chat.md` §2). A turn running here meanwhile, or rows stored after it, end the looks.
    private func recoverStoredMidTurn() {
        guard midTurnRecovery == nil, heldOver == nil, midTurnEndedAt != TranscriptBuilder.lastTurnRowID(rawMessages),
              TranscriptBuilder.endsOwnMidTurn(rawMessages) else { return }
        let began = Date.now
        midTurnRecovery = Task { [weak self] in
            defer { self?.midTurnRecovery = nil }
            var recovery = TurnRecovery()
            var step = recovery.next(after: .partway)
            while case .wait(let seconds) = step {
                try? await Task.sleep(for: .seconds(seconds))
                guard let self, !Task.isCancelled, self.live == nil else { return }
                let look = await self.lookAtStoredMidTurn(within: TurnRecovery.timeout(elapsed: Date.now.timeIntervalSince(began)))
                step = recovery.next(after: look, elapsed: Date.now.timeIntervalSince(began))
            }
            guard let self, !Task.isCancelled, self.live == nil, step == .settle else { return }
            self.settleStoredMidTurn()
        }
    }

    /// The Bot's roster settled its own turn at stored row `row`, with nothing running for it
    /// (`BotRoster.settleOwnTurn`): kept as this chat's own mark (`KeptTurn`), so the chat shows it
    /// ended there too, after a relaunch as well, rather than working.
    func turnSettledByRoster(at row: Int) {
        midTurnEndedAt = row
        guard loadState == .loaded, live == nil, heldOver == nil, runsElsewhere else { return }
        rebuild(from: rawMessages)
    }

    /// The chat settled its last turn: finished, or ended where Hermes stored it (its `KeptTurn`
    /// mark, which the roster reads), or lost with the reason. The Bot's row, tile, face and working
    /// lines follow at once (`BotRoster.chatSettledTurn`, `docs/bots-groups-skills.md` §1.2). One the
    /// chat lost track of isn't settled: the roster keeps asking after it (`BotRoster.chatLostTurn`).
    private func announceSettledTurn(lost: Bool = false) {
        guard let botName, let roster else { return }
        if lost {
            roster.chatLostTurn(botName, rows: rawMessages)
        } else {
            roster.chatSettledTurn(botName)
        }
    }

    /// The chat's stored turn stops mid-work and nothing runs for it: it ended there, "Stopped", and
    /// stays so across launches (`midTurnEndedAt`) until a row is stored after it.
    private func settleStoredMidTurn() {
        guard TranscriptBuilder.endsOwnMidTurn(rawMessages), let last = TranscriptBuilder.lastTurnRowID(rawMessages) else { return }
        LoadTrace.mark(stableKey ?? "?", "a stored turn that stops mid-work, with nothing running, settled as stopped")
        midTurnEndedAt = last
        rebuild(from: rawMessages)
        announceSettledTurn()
    }

    /// One look for `recoverStoredMidTurn`: the stored chat read again.
    private func lookAtStoredMidTurn(within limit: TimeInterval) async -> TurnRecovery.Look {
        guard let sessionID else { return .gone }
        do {
            let read = beginHistoryRead()
            let fetchGeneration = rowsGeneration
            let page = try await fetchLatest(sessionID, within: limit)
            guard live == nil else { return .running }
            await applyLoaded(page, startedAt: fetchGeneration, read: read)
        } catch {
            return TurnRecovery.look(after: error)
        }
        if live != nil { return .running }
        return TranscriptBuilder.endsOwnMidTurn(rawMessages) ? .partway : .stored
    }

    /// Over the API server alone, nothing but the run itself says whether a chat's turn still runs:
    /// stored rows that stop mid-work showed as working for 20 minutes. A run this device started and
    /// never heard end (it was relaunched meanwhile) is kept on the device and asked once the chat is
    /// loaded (`UnheardRun`, `docs/chat.md` §2): still running, it carries on live in its place; ended
    /// partway, it's "Stopped" at once; finished or forgotten by Hermes, the stored chat says how, on
    /// `TurnRecovery`'s backoff. A status that can't be read is asked again on the same backoff, within
    /// a minute, and at the next load after that.
    private func askUnheardRun() async {
        guard !isBotChat, unheardRunCheck == nil, live == nil, !isFinishing, let runID = keptTurn.runID,
              let client = workspace?.client else { return }
        let began = Date.now
        // The first look before Up Next decides whether the chat is free; the next ones meanwhile.
        if await lookAtUnheardRun(runID, client: client, within: 10) { return }
        unheardRunCheck = Task { [weak self] in
            defer { self?.unheardRunCheck = nil }
            var recovery = TurnRecovery()
            while case .wait(let seconds) = recovery.next(after: .unreachable, elapsed: Date.now.timeIntervalSince(began)) {
                try? await Task.sleep(for: .seconds(seconds))
                guard let self, !Task.isCancelled else { return }
                let limit = TurnRecovery.timeout(elapsed: Date.now.timeIntervalSince(began))
                if await self.lookAtUnheardRun(runID, client: client, within: limit) { return }
            }
            // A minute of no answer: the stored turn says so, with Reload, which asks again.
            guard let self, !Task.isCancelled, self.live == nil, self.keptTurn.runID == runID,
                  TranscriptBuilder.endsOwnMidTurn(self.rawMessages),
                  let last = TranscriptBuilder.lastTurnRowID(self.rawMessages) else { return }
            self.midTurnLost = (last, .unreachable)
            self.rebuild(from: self.rawMessages)
        }
    }

    /// One look at the run for `askUnheardRun`. Returns whether it's decided: what its status says is
    /// done, or a turn runs here now and nothing is left to decide.
    private func lookAtUnheardRun(_ runID: String, client: HermesClient, within limit: TimeInterval) async -> Bool {
        let status: Result<RunStatus, any Error>
        do {
            status = .success(try await Self.within(limit) { try await client.runStatus(runID: runID) })
        } catch {
            status = .failure(error)
        }
        guard !Task.isCancelled, live == nil, !isFinishing, keptTurn.runID == runID else { return true }
        let step = UnheardRun.next(status: status, sessionID: sessionID)
        LoadTrace.mark(stableKey ?? "?", "a run whose end went unheard: \(step)")
        if step != .askAgain, midTurnLost != nil {
            // Answered after all (a Reload): the stored turn is as its rows say again.
            midTurnLost = nil
            rebuild(from: rawMessages)
        }
        switch step {
        case .follow:
            joinUnheardRun(runID, client: client)
        case .settle:
            forgetRun(runID)
            settleStoredMidTurn()
        case .readStored:
            forgetRun(runID)
            recoverStoredMidTurn()
        case .askAgain:
            return false
        }
        return true
    }

    /// The run this device started still runs: it carries on live in the place of its stored part
    /// (`LiveTurn.joining`), Stop and Steer reach it, and its stored reply shows when it ends. Its
    /// status alone is followed, saying so in the turn's live line (`RunFollow.line`): its events
    /// would replay what the stored part holds.
    private func joinUnheardRun(_ runID: String, client: HermesClient) {
        unconfirmed = nil
        if turnError?.canRetry == false { turnError = nil }
        midTurnWatch?.cancel()
        midTurnWatch = nil
        midTurnRecovery?.cancel()
        animateRows {
            resetReadingContinuity()
            let joined = LiveTurn.joining(items, sessionID: sessionID, startedAt: nil)
            if joined.rest.count != items.count { items = joined.rest }
            live = joined.live
            redirectedParts = []
        }
        if let live { turnBaseline = (live.turn.id, newestBeforeTurn, Set(items.map(\.id))) }
        turnGate = TurnSettleGate()
        isRemoteTurn = false
        turnUsesGateway = false
        failureIsRetryable = false
        apply(.runStarted(runID: runID))
        turnTask = Task { [weak self] in
            guard let self else { return }
            backgroundActivity.begin("Hermes reply")
            defer { backgroundActivity.end() }
            var ended: AssistantTurn.State?
            var heard = false
            do {
                try await follow(runID: runID, client: client, listening: false)
                heard = true
                if live?.endedUnheard == false { ended = live?.turn.state }
            } catch {
                live?.markStopped()
            }
            await finishTurn { try await self.fetchLatest($0) }
            if let ended { keepStoppedMark(ended, rows: rawMessages) }
            // Forgotten only now: a relaunch before the turn settled still asks the run.
            if heard { forgetRun(runID) }
        }
    }

    /// The run's end is known: a relaunch no longer asks it.
    private func forgetRun(_ runID: String) {
        if keptTurn.runID == runID { keptTurn.runID = nil }
    }

    /// Events for the chat's turn arrived after all (the app attached to it): the stored copy
    /// stops showing as working; the live turn carries on below.
    private func settleStoredTurn() {
        midTurnWatch?.cancel()
        midTurnWatch = nil
        guard let index = items.lastIndex(where: { if case .assistant = $0 { true } else { false } }),
              case .assistant(var turn) = items[index], turn.isWorking else { return }
        turn.state = .complete
        turn.finishedAt = rawMessages.last?.timestamp
        items[index] = .assistant(turn)
    }

    /// The stored message the turn ending now follows (`TranscriptBuilder.newestBeforeTurn`).
    private var newestBeforeTurn: Int? {
        TranscriptBuilder.newestBeforeTurn(rawMessages, ask: pendingUser?.text, sentAt: pendingUser?.timestamp)
    }
    /// `newestBeforeTurn` as the turn started: at its end the stored rows may hold the turn itself.
    /// `rows`: what was on screen then, so rows that came in while it ran never stop its hand-over.
    @ObservationIgnored private var turnBaseline: (turnID: String, newest: Int?, rows: Set<String>)?

    /// A page that starts partway through a turn starts at its next message from the person
    /// instead (the rest of that turn comes with the earlier page).
    nonisolated private static func fromTurnStart(_ messages: [SessionMessage], hasEarlier: Bool) -> [SessionMessage] {
        guard hasEarlier, let start = messages.firstIndex(where: { $0.role == "user" && $0.displayKind != "hidden" }) else { return messages }
        return Array(messages[start...])
    }

    // MARK: Transcript cache and pages

    /// Where this chat's transcript is kept on the device: per gateway, per chat.
    private var cacheKey: String? {
        if let botName, let roster { return "bot-\(roster.botID.uuidString)-\(botName)" }
        guard let workspace, let stableKey else { return nil }
        return "\(workspace.bot.id.uuidString)-\(stableKey)"
    }

    private func saveCache() {
        guard let cacheKey, let sessionID,
              rowsSessionID == nil || rowsSessionID == sessionID,
              let gateway = workspace?.widgets.gatewayID ?? roster?.botID else { return }
        TranscriptCache.save(cacheKey, gateway: gateway, sessionID: sessionID, messages: rawMessages, hasEarlier: hasEarlierMessages)
    }

    /// The copy of this chat the device kept (`TranscriptCache`), read off the main thread.
    private func keptTranscript() async -> TranscriptCache.Entry? {
        guard let cacheKey else { return nil }
        return await TranscriptCache.load(cacheKey)
    }

    private func showCached() async {
        await showKept(await keptTranscript())
    }

    /// The transcript this device saw last, while the gateway's copy is on its way. Also under a
    /// message that went out before anything showed (`historyUnderTurn`). Returns whether it
    /// rebuilt `items`.
    @discardableResult
    private func showKept(_ cached: TranscriptCache.Entry?) async -> Bool {
        guard let cached, lastFetchedAt == nil, rawMessages.isEmpty else { return false }
        let initialTurn = inFlightTurnKey
        let accepted = acceptedHistoryRead
        let messages = turnInFlight ? historyUnderTurn(cached.messages) : cached.messages
        guard !messages.isEmpty else { return false }
        let built = await Self.prepare(messages, hasEarlier: cached.hasEarlier, hidesSilence: botName != nil)
        await preloadImages(for: built)
        guard items.isEmpty, rawMessages.isEmpty, !isFinishing, !Task.isCancelled, !isTornDown,
              initialTurn == inFlightTurnKey, accepted == acceptedHistoryRead else { return false }
        hasEarlierMessages = cached.hasEarlier
        rowsSessionID = cached.sessionID.isEmpty ? sessionID : cached.sessionID
        rebuild(from: messages, built: built)
        loadState = .loaded
        LoadTrace.mark(stableKey, "showed cache (\(messages.count) rows\(turnInFlight ? ", under a turn" : ""))")
        return true
    }

    /// A message of yours is on its way or being answered.
    private var turnInFlight: Bool { pendingUser != nil || live != nil }
    private var inFlightTurnKey: String? {
        pendingUser?.id ?? live?.turn.id
    }

    /// The stored rows from before the turn in flight (`TranscriptBuilder.history`).
    private func historyUnderTurn(_ messages: [SessionMessage]) -> [SessionMessage] {
        TranscriptBuilder.history(messages, before: pendingUser?.text, sentAt: pendingUser?.timestamp ?? live?.turn.startedAt)
    }

    /// The chat's history came only after a message went out (a busy Mac answers slowly, and
    /// sending doesn't wait for it): it goes in above that message rather than being dropped, which
    /// left the chat showing nothing but the message. Only while nothing is shown; the turn's end
    /// brings its stored copy as it always does.
    private func showHistoryUnderTurn(_ transcript: SessionTranscript, read: Int) async {
        guard read > acceptedHistoryRead, items.isEmpty, let turn = inFlightTurnKey, !isFinishing else { return }
        if !transcript.sessionID.isEmpty,
           let current = live?.sessionID ?? sessionID,
           current != transcript.sessionID {
            return
        }
        let history = historyUnderTurn(transcript.messages)
        guard !history.isEmpty else { return }
        let historyTranscript = SessionTranscript(sessionID: transcript.sessionID, messages: history, hasEarlier: transcript.hasEarlier)
        let page = fold(historyTranscript)
        guard page.changed else { return }
        let built = await Self.prepare(page.messages, hasEarlier: page.hasEarlier, hidesSilence: botName != nil)
        await preloadImages(for: built)
        guard !Task.isCancelled, !isTornDown, items.isEmpty, turn == inFlightTurnKey, !isFinishing,
              read > acceptedHistoryRead else { return }
        if !transcript.sessionID.isEmpty,
           let current = live?.sessionID ?? sessionID,
           current != transcript.sessionID {
            return
        }
        commitPage(historyTranscript, page, read: read)
        rebuild(from: page.messages, built: built)
        loadState = .loaded
        LoadTrace.mark(stableKey, "history under a turn (\(page.messages.count) rows)")
    }

    /// A page of the stored transcript, from wherever this chat is served.
    private func fetchPage(_ id: String, limit: Int, offset: Int) async throws -> SessionTranscript {
        guard !isTornDown, !Task.isCancelled else { throw CancellationError() }
        if let botName, let roster {
            return try await roster.transcript(storedSessionID: id, profile: botName, limit: limit, offset: offset)
        }
        let route = workspace?.route(.sessions)
        // Another profile's row: only its own profile's store holds it (`docs/inbox.md` §9), so
        // the read goes to the backend under that profile even with the API server connected.
        if let roster = gatewayRoster, (route == .backend || roster.isConnected),
           let profile = ProfileRowKey.parse(stableKey ?? id).profile {
            return try await roster.transcript(storedSessionID: id, profile: profile, limit: limit, offset: offset)
        }
        if route == .backend, let roster = gatewayRoster {
            do {
                let transcript = try await roster.transcript(
                    storedSessionID: id,
                    profile: gatewayProfile ?? "default",
                    limit: limit,
                    offset: offset
                )
                workspace?.recordBackendSuccess(for: .sessions)
                return transcript
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if case .legacy = workspace?.recordBackendFailure(error, for: .sessions),
                   workspace?.hasLegacyAPIKey == true, let client = workspace?.client {
                    return try await client.transcript(sessionID: id, limit: limit, offset: offset)
                }
                throw error
            }
        }
        if route == .missing {
            throw BackendCapabilities.Failure.backendUpgradeRequired(
                domain: .sessions,
                detail: workspace?.missingDetail(for: .sessions)
            )
        }
        if let client = workspace?.client {
            return try await client.transcript(sessionID: id, limit: limit, offset: offset)
        }
        if let roster = gatewayRoster {
            do {
                let transcript = try await roster.transcript(
                    storedSessionID: id,
                    profile: gatewayProfile ?? "default",
                    limit: limit,
                    offset: offset
                )
                workspace?.recordBackendSuccess(for: .sessions)
                return transcript
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                workspace?.recordBackendFailure(error, for: .sessions)
                throw error
            }
        }
        throw GatewaySocket.Failure.notConnected
    }

    /// The newest page, reaching back to the rows already held so nothing between them goes
    /// missing (a long turn can add more rows than a page). With rows held (shown, or cached),
    /// a short page first: what's new lands without the dashboard reading and sending 150 rows.
    /// Throws `CancellationError` if cancelled or `SessionTranscript.CatchUpIncomplete` if
    /// persistent forward drift exhausts the restart budget so callers never mistake stale held
    /// rows for a newly fetched page.
    private func fetchLatest(_ id: String, holding kept: [SessionMessage]? = nil) async throws -> SessionTranscript {
        let sameSession = sessionID == nil || sessionID == id
        let fallback = (sameSession && !rawMessages.isEmpty) ? rawMessages : (kept ?? [])
        guard let page = try await SessionTranscript.catchUp(
            holding: { (self.sessionID == nil || self.sessionID == id) && !self.rawMessages.isEmpty ? self.rawMessages : fallback },
            fetch: { limit, offset in try await self.fetchPage(id, limit: limit, offset: offset) }
        ) else {
            if Task.isCancelled { throw CancellationError() }
            throw SessionTranscript.CatchUpIncomplete()
        }
        return page
    }

    /// `fetchLatest`, given up as a timeout after `limit` seconds (`nil`: as long as it takes). A
    /// recovery's reads end within its minute however long a frozen backend holds them (`TurnRecovery`).
    private func fetchLatest(_ id: String, within limit: TimeInterval?) async throws -> SessionTranscript {
        guard let limit else { return try await fetchLatest(id) }
        return try await Self.within(limit) { try await self.fetchLatest(id) }
    }

    /// `operation`, given up as a timeout after `limit` seconds.
    private static func within<Value: Sendable>(_ limit: TimeInterval, _ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(limit))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else { throw URLError(.timedOut) }
            return value
        }
    }

    /// A short page fetched while the kept copy went up (`fetchLatest(holding:)`) goes in below
    /// it. A kept copy that didn't go up after all (something else was shown first) gets a whole
    /// first page instead.
    private func latest(_ page: SessionTranscript, overKept kept: TranscriptCache.Entry?, id: String) async throws -> SessionTranscript {
        guard rawMessages.isEmpty, kept?.messages.isEmpty == false, page.hasEarlier else { return page }
        return try await fetchLatest(id)
    }

    /// The page before the earliest message held (scrolling up). Returns whether the read
    /// progressed (loaded new earlier rows or cleanly reached the start of history); `false` stops
    /// automatic scroll-up re-entry while keeping `hasEarlierMessages == true` for manual retry.
    /// Tracked in `loadEarlierTask` and guarded on every page boundary so `cancelAll()` / teardown
    /// prevents any follow-up upward fetch from being issued.
    @discardableResult
    func loadEarlier() async -> Bool {
        guard hasEarlierMessages, !isLoadingEarlier, !isTornDown, !Task.isCancelled,
              !isSwitchingBotSession,
              let sessionID,
              rowsSessionID == nil || rowsSessionID == sessionID else { return false }
        isLoadingEarlier = true
        let task = Task { @MainActor () -> Bool in
            defer {
                self.loadEarlierTask = nil
                self.isLoadingEarlier = false
            }
            let held = self.rawMessages
            guard let page = try? await SessionTranscript.above(held, fetch: { offset in
                guard !Task.isCancelled, !self.isTornDown, !self.isSwitchingBotSession,
                      self.sessionID == sessionID,
                      self.rowsSessionID == nil || self.rowsSessionID == sessionID,
                      !self.isFinishing else {
                    throw CancellationError()
                }
                let fetched = try await self.fetchPage(sessionID, limit: 200, offset: offset)
                // A compression may resolve this request to another session. Only a newest-page
                // refresh can adopt that session. Never stitch its rows into the old transcript.
                guard fetched.sessionID.isEmpty || fetched.sessionID == sessionID,
                      !Task.isCancelled, !self.isTornDown, !self.isSwitchingBotSession,
                      self.sessionID == sessionID,
                      self.rowsSessionID == nil || self.rowsSessionID == sessionID,
                      !self.isFinishing else {
                    throw CancellationError()
                }
                return fetched
            }), !Task.isCancelled, !self.isTornDown, !self.isSwitchingBotSession,
                  page.status == .loaded,
                  self.sessionID == sessionID,
                  self.rowsSessionID == nil || self.rowsSessionID == sessionID,
                  !self.isFinishing, self.startsWhere(held) else {
                return false
            }
            // Folded off the main thread, with the replies that go in just above what's on screen
            // parsed ahead (scrolling up shows them next).
            let base = self.rawMessages
            let merged = page.prepending(before: base)
            let built = await Self.prepare(merged, hasEarlier: page.hasEarlier, hidesSilence: self.botName != nil, warming: self.items.count)
            await self.preloadImages(for: built)
            guard !Task.isCancelled, !self.isTornDown, !self.isSwitchingBotSession,
                  self.sessionID == sessionID,
                  self.rowsSessionID == nil || self.rowsSessionID == sessionID,
                  !self.isFinishing, self.startsWhere(held) else {
                return false
            }
            // Said with the rows, in the same update: said as the page arrived, the chat showed its
            // start (no loading row) while the page was still being folded.
            self.hasEarlierMessages = page.hasEarlier
            let grew = merged.count > base.count
            if self.rawMessages == base {
                self.rebuild(from: merged, built: built)
            } else {
                // A turn ended meanwhile: fold the page in with what it brought.
                self.rebuild(from: page.prepending(before: self.rawMessages))
            }
            self.settleOutbox()
            self.saveCache()
            return grew || !page.hasEarlier
        }
        loadEarlierTask = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Whether the transcript still starts at the message `rows` start at, so a page read to go
    /// above them still fits. A turn that ended meanwhile can bring a page that replaced them all.
    private func startsWhere(_ rows: [SessionMessage]) -> Bool {
        guard let first = rows.first, let current = rawMessages.first else { return rows.isEmpty && rawMessages.isEmpty }
        return current.isSameMessage(as: first)
    }

    /// Everything from the start, for a branch. Returns whether every earlier page is held: a
    /// failed page or the 50-page cap leaves the count short, and a branch must not use it.
    private func loadAllEarlier() async -> Bool {
        var pages = 0
        while hasEarlierMessages, pages < 50 {
            let before = rawMessages.count
            let progressed = await loadEarlier()
            pages += 1
            if !progressed || rawMessages.count == before { break }
        }
        return !hasEarlierMessages
    }

    /// Captions kept by text find their stored rows: the newest message with that text.
    private func matchCaptions() {
        guard !captionsByText.isEmpty else { return }
        for (text, caption) in captionsByText {
            let row = items.last { if case .user(let entry) = $0 { entry.text == text && entry.isFromPerson } else { false } }
            if let row {
                userCaptions[row.id] = caption
                captionsByText[text] = nil
            }
        }
    }

    /// A tool turn's display id comes from its first row. The final reply can have a different
    /// id, and may still be visible after the opening user row has paged out.
    private func storedTurnRange(_ receipt: PersistedTurn?) -> Range<Int> {
        guard let receipt else { return items.indices }
        let start = receipt.userRowID.flatMap { user in items.lastIndex { $0.id == "m\(user)" } }
        if let final = receipt.finalAssistantRowID {
            guard let last = items.lastIndex(where: { item in
                guard case .assistant(let turn) = item else { return false }
                return turn.replyMessageID == final || (turn.replyMessageID == nil && turn.id == "tm\(final)")
            }) else { return 0..<0 }
            guard let start, start < last else { return last..<(last + 1) }
            return start..<(last + 1)
        }
        guard receipt.userRowID != nil else { return items.indices }
        guard let start else { return 0..<0 }
        let end = items[(start + 1)...].firstIndex { item in
            guard case .user(let entry) = item, entry.isFromPerson, !entry.isSteer else { return false }
            if let id = SessionMutation.storedMessageID(rowID: entry.id), receipt.rowIDs.contains(id) { return false }
            return true
        } ?? items.endIndex
        return start..<end
    }

    /// The stored rows that replace the ones shown while the turn ran keep their on-screen
    /// identities (`IdentityHandOver`).
    /// - Parameters:
    ///   - existing: the rows on screen before these stored rows came.
    ///   - before: the rows on screen when the turn started. Unknown, every row in `existing`
    ///     counts as older than the turn.
    private func handOverIdentity(shown: [TranscriptItem], existing: Set<String>, before: Set<String>?,
                                  persisted: PersistedTurn? = nil) {
        let range = storedTurnRange(persisted)
        let candidates = range == items.indices ? items : Array(items[range])
        let matches = IdentityHandOver.matches(shown: shown, in: candidates, existing: existing, before: before ?? existing)
        // Handed over once, it stays: a later turn never takes a row's identity away.
        for (stored, live) in matches where rowAliases[stored] == nil { rowAliases[stored] = live }
    }

    /// Puts command cards and notes back after the items they followed, and answered questions
    /// into their turn's reply (`QuestionPlacement`).
    private func mergeLocalItems(into built: [TranscriptItem]) -> [TranscriptItem] {
        guard !localItems.isEmpty else { return built }
        var merged = built
        let ids = Set(built.map(\.id))
        var questions: [(after: String?, notice: Notice)] = []
        for (anchor, item) in localItems where !ids.contains(item.id) {
            if case .notice(let notice) = item, notice.question != nil {
                questions.append((anchor, notice))
                continue
            }
            if let index = anchor.flatMap({ id in merged.firstIndex { $0.id == id } }) {
                var insertAt = index + 1
                // Keep several local items after the same anchor in the order they were made.
                while insertAt < merged.count, localItems.contains(where: { $0.item.id == merged[insertAt].id }) { insertAt += 1 }
                merged.insert(item, at: insertAt)
            } else {
                merged.append(item)
            }
        }
        return QuestionPlacement.place(questions, in: merged)
    }

    private func appendLocal(_ item: TranscriptItem) {
        localItems.append((items.last?.id, item))
        if case .notice(let notice) = item, notice.question != nil {
            items = QuestionPlacement.place([(items.last?.id, notice)], in: items)
        } else {
            items.append(item)
        }
    }

    private func updateCommand(_ id: String, _ change: (inout CommandEntry) -> Void) {
        if let index = items.firstIndex(where: { $0.id == id }), case .command(var entry) = items[index] {
            change(&entry)
            items[index] = .command(entry)
            if let local = localItems.firstIndex(where: { $0.item.id == id }) {
                localItems[local].item = .command(entry)
            }
        }
    }

    private func removeLocal(_ id: String) {
        items.removeAll { $0.id == id }
        localItems.removeAll { $0.item.id == id }
    }

    // MARK: Sent parts

    /// A skill's model-facing message replaces what the person typed in the stored history; this
    /// remembers what they typed (and the skills) so a reload shows it the same way.
    private struct SentParts: Codable {
        var text: String
        var skills: [String]
        var references: [MessageReference]?
        var command: MessageParts.Command?
    }

    private static func partsKey(_ text: String) -> String {
        MessageParts.storageKey(text)
    }

    /// Keeps what the message was made of (skills, Bots and files inline) under both what the
    /// gateway stores and what was typed, so a reload draws it the same way.
    private func rememberParts(prompt: String, text: String, skills: [String]) {
        guard let key = stableKey else { return }
        let defaultsKey = "parts.\(key)"
        var stored = (UserDefaults.standard.data(forKey: defaultsKey)).flatMap { try? JSONDecoder().decode([String: SentParts].self, from: $0) } ?? [:]
        let references = turnParts.map { MessageParts.valid($0.references, in: text) } ?? []
        let parts = SentParts(text: text, skills: skills, references: references)
        stored[Self.partsKey(prompt)] = parts
        if !text.isEmpty { stored[Self.partsKey(text)] = parts }
        if stored.count > 60 { stored = Dictionary(uniqueKeysWithValues: stored.suffix(60).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(try? JSONEncoder().encode(stored), forKey: defaultsKey)
    }

    private func restoreParts(in items: inout [TranscriptItem]) {
        guard let key = stableKey,
              let data = UserDefaults.standard.data(forKey: "parts.\(key)"),
              let stored = try? JSONDecoder().decode([String: SentParts].self, from: data), !stored.isEmpty else { return }
        for index in items.indices {
            guard case .user(var entry) = items[index] else { continue }
            // A legacy prefix is not a safe identity. Only use an old record if its original
            // text is exactly the stored row; otherwise leave the row untouched.
            let legacyKey = String(entry.text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(160))
            let legacy = stored[legacyKey].flatMap { $0.text == entry.text ? $0 : nil }
            guard let parts = stored[Self.partsKey(entry.text)] ?? legacy else { continue }
            entry.text = parts.text
            entry.skillNames = parts.skills
            entry.parts = MessageParts(body: parts.text, references: parts.references ?? [], skills: parts.skills, command: parts.command)
            items[index] = .user(entry)
        }
    }

    /// The images for these rows, read and decoded off the main thread first, so building the
    /// rows finds them in memory. (Rows aren't redrawn for images that arrive later.)
    private func preloadImages(for items: [TranscriptItem]) async {
        guard let store = workspace?.imageStore, let key = stableKey else { return }
        var wanted: [(entryID: String, slots: [SentImageStore.Slot])] = []
        var occurrences: [String: Int] = [:]
        for item in items {
            guard case .user(let entry) = item, entry.imagePlaceholderCount > 0 else { continue }
            let occurrence = occurrences[entry.text, default: 0]
            occurrences[entry.text] = occurrence + 1
            guard userImages[entry.id] == nil else { continue }
            let slots = store.slots(conversation: key, text: entry.text, occurrence: occurrence)
            if !slots.isEmpty { wanted.append((entry.id, slots)) }
        }
        guard !wanted.isEmpty else { return }
        let files = wanted.flatMap(\.slots).compactMap { slot -> URL? in
            if case .file(_, let url) = slot { url } else { nil }
        }
        let contents: [URL: Data]
        if files.isEmpty {
            contents = [:]
        } else {
            contents = await SentImageStore.read(files)
            guard !Task.isCancelled else { return }
        }
        let decoded: [URL: CGImage]
        if contents.isEmpty {
            decoded = [:]
        } else {
            decoded = await Task.detached(priority: .userInitiated) { () -> [URL: CGImage] in
                contents.compactMapValues { ImageAttachment.decodedImage(from: $0) }
            }.value
            guard !Task.isCancelled else { return }
        }
        for (entryID, slots) in wanted where userImages[entryID] == nil {
            let images = slots.compactMap { slot -> ImageAttachment? in
                switch slot {
                case .ready(let image):
                    return image
                case .file(let id, let url):
                    guard let data = contents[url], let pixels = decoded[url] else { return nil }
                    return ImageAttachment(id: id, jpegData: data, decoded: pixels)
                }
            }
            if !images.isEmpty { userImages[entryID] = images }
        }
    }

    /// Re-attaches locally kept images that are already in memory to user messages the server
    /// stored with photo lines (`@image:` paths and `[screenshot]` placeholders,
    /// ``StoredImages``).
    private func resolveImages(in items: [TranscriptItem]) {
        guard let store = workspace?.imageStore, let key = stableKey else { return }
        var occurrences: [String: Int] = [:]
        for item in items {
            guard case .user(let entry) = item, entry.imagePlaceholderCount > 0 else { continue }
            let occurrence = occurrences[entry.text, default: 0]
            occurrences[entry.text] = occurrence + 1
            if userImages[entry.id] == nil {
                let images = store.readyImages(conversation: key, text: entry.text, occurrence: occurrence)
                if !images.isEmpty { userImages[entry.id] = images }
            }
        }
    }

    // MARK: - Sending

    /// Reply opens an editor; the passage joins the bar only when the person saves it.
    func reply(to rowID: String, author: String, passage: String) {
        guard QuotedReply.quotes(passage), quoteEdit == nil else { return }
        var edit = QuoteEdit(passage: .init(author: author, quote: passage, rowID: rowID), isNew: true)
        #if os(macOS)
        edit.selectionAnchor = selectedWords.commentAnchor
        #endif
        quoteEdit = edit
        flash(rowID, why: .quoted)
    }

    func saveQuote(_ edit: QuoteEdit, comment: String) {
        if edit.isNew {
            var passage = edit.passage
            passage.comment = comment
            replyingTo.append(passage)
        } else {
            replyingTo.setComment(comment, for: edit.passage.id)
        }
        quoteEdit = nil
    }

    /// A quote's ✕ in the bar.
    func removeQuote(_ id: QuotedReply.Passage.ID) {
        replyingTo.remove(id)
    }

    @ObservationIgnored private var turnQuote: (id: UUID, text: String, passages: [QuotedReply.Passage])?

    /// Puts the bar's quotes in front of the message's own words, each its own block quote, and
    /// empties the bar. Every way a message goes uses it (Send, Steer, Redirect, Send Next, Ask
    /// Aside, Run in Background, a queued message edited), so no Send leaves its quotes behind
    /// (`docs/follow-ups.md` §1). This device remembers where each came from, so the bubble can
    /// say whose it was and jump back to it. A message with no words of its own keeps them in
    /// the bar.
    private func applyQuotes(to parts: inout MessageParts) {
        guard let composed = replyingTo.compose(parts.body) else { return }
        parts.references = parts.references.map { var moved = $0; moved.location += composed.shift; return moved }
        parts.body = composed.text
        if let chat = inboxKey {
            QuoteMemory.remember(message: composed.text, passages: replyingTo.passages, chat: chat)
        }
        replyingTo.removeAll()
    }

    /// A message that didn't go (an aside or a background task refused) comes back as it was:
    /// its quotes in the bar, its words in the field. Quotes already in the bar stay; the
    /// returning ones join them.
    private func restoreUnsent(_ text: String, passages: [QuotedReply.Passage] = []) {
        guard composerDraft.isEmpty, editingQueued == nil, editing == nil else {
            var item = QueuedFollowUp(text: text)
            item.isHeld = true
            QuoteMemory.bind(message: text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
            queue.insert(item, at: 0)
            addReceipt(String(localized: "Not sent · kept in Up Next"), symbol: "info.circle")
            return
        }
        let opened = openQuoted(text)
        draft = opened.message
        if let reply = QuotedReply.parse(text), reply.quotes == passages.map(\.quote), reply.comments == passages.map(\.comment) {
            replyingTo = QuotedReply.Draft(passages)
        } else {
            replyingTo = opened.draft
        }
    }

    /// A message's quotes, each with the author and row this device remembers for it, and its
    /// own words: to edit it again, or to show its quotes in the queue.
    func openQuoted(_ text: String, localRowID: String? = nil) -> (draft: QuotedReply.Draft, message: String) {
        let fallback = botName.flatMap { botTitle($0) } ?? "Hermes"
        return QuotedReply.Draft.opening(text, fallbackAuthor: fallback, sourceAt: { quote, position in
            QuoteMemory.source(of: quote, chat: inboxKey, message: text, position: position, rowID: localRowID)
                .map { (author: $0.author, rowID: $0.rowID) }
        })
    }

    /// Flashes a row (a quote's source, or the passage just quoted).
    func flash(_ rowID: String, why: QuotedReply.Flash = .shown) {
        flashRequest = FlashRequest(rowID: rowID, count: (flashRequest?.count ?? 0) + 1, why: why)
    }

    private func allowsQuotedSend() -> Bool {
        let parts = draftParts
        let knownSkills = usesGateway && slashCatalog?.isLoaded == true ? (slashCatalog?.skillNames ?? []) : []
        let isCommand = draftCommand != nil || QuotedReply.isCommand(
            text: parts.body, selectedSkills: parts.skills, knownSkills: knownSkills,
            hasReferences: !parts.references.isEmpty, hasAttachments: !attachments.isEmpty || !files.isEmpty
        )
        if !QuotedReply.allowsSending(hasQuotes: !replyingTo.isEmpty, toHelper: helperSteerTarget != nil,
                                      editing: editing != nil, command: isCommand) {
            addReceipt(String(localized: "Remove the quotes before sending to a helper, command, or edited message."), symbol: "info.circle")
            return false
        }
        return true
    }

    private func applyTypedSkills(to parts: inout MessageParts) {
        guard let catalog = slashCatalog, catalog.isLoaded, usesGateway else { return }
        let leading = SlashCommands.leadingSkills(in: parts.body, skills: catalog.skillNames)
        guard !leading.skills.isEmpty else { return }
        let removed = parts.body.utf16.count - leading.body.utf16.count
        parts.skills = Array((parts.skills + leading.skills).prefix(MessageParts.maxSkills))
        parts.references = MessageParts.valid(parts.references.map { var moved = $0; moved.location -= removed; return moved }, in: leading.body)
        parts.body = leading.body
    }

    func send() {
        // A passage's comment editor that is open owns ⌘Return and the composer: nothing in the
        // field goes out until the comment is saved or cancelled.
        guard pendingAttachmentImports == 0, quoteEdit == nil else { return }
        if isSwitchingBotSession {
            banner = .invalidResponse(String(localized: "This Bot switched to a new chat. Send again once it loads."))
            if !isFetching { reload(attaching: true) } else { fetchAgain = true }
            return
        }
        if editing != nil, files.contains(where: \.isVideo) {
            addReceipt(String(localized: "Finish editing before sending a video."), symbol: "info.circle")
            return
        }
        guard allowsQuotedSend() else { return }
        if (!attachments.isEmpty || !files.isEmpty), pickedHelperTarget != nil || draftCommand != nil {
            addReceipt(String(localized: "Remove attachments before sending to a helper or running a command."), symbol: "info.circle")
            return
        }
        if followUpPick == .steer, !attachments.isEmpty || !files.isEmpty, !canSendFollowUp {
            addReceipt(String(localized: "This reply can’t take attachments now. Choose Send Next or send again as a new message."), symbol: "info.circle")
            followUpPick = nil
            return
        }
        if let target = helperSteerTarget, hasDraftText {
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = ""
            helperSteerTarget = nil
            if let editing = editingQueued {
                editingQueued = nil
                quoteEdit = nil
                queue.insert(editing.original, at: min(editing.index, queue.count))
                composerDraft = ComposerDraft()
                restoreStashedDraft()
            }
            if let helper = helpers.helper(target.helperID) { helpers.steer(helper, text: text) }
            return
        }
        // The helper stopped taking notes before this Send: the note stays in the field rather
        // than going to Hermes as a steer it wasn't written as, and the composer writes to Hermes
        // from now on.
        if let lapsed = pickedHelperTarget, helperSteerTarget == nil {
            pickedHelperTarget = nil
            if hasDraftText {
                addReceipt(String(localized: "Not sent · helper \(lapsed.number) finished. Send again to send it to Hermes"), symbol: "info.circle")
                return
            }
        }
        // A picture, a file, a quote or a command that goes without answering: once it has gone,
        // the dock keeps saying why the question still waits (`needsYouDockWords`).
        let passing = passingRequest
        if let command = draftCommand {
            let argument = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard canSendCommand else { return }
            draftCommand = nil
            runCommand(command, argument: argument.isEmpty ? nil : argument)
            sentPast(passing)
            return
        }
        if sendComposerAnswer() { return }
        if let editing, !isWorking {
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            self.editing = nil
            draft = ""
            branch(at: .before(editing.id), thenSend: text)
            return
        }
        if editingQueued != nil || canSendFollowUp {
            sendFollowUp()
            sentPast(passing)
            return
        }
        if canSendQueued, !waitsForChat, let first = queue.first {
            sendQueued(first)
            return
        }
        let queues = canQueue
        guard canSend || queues else { return }
        var parts = draftParts
        // A typed "/skill …" is the same as one chosen from the menu.
        applyTypedSkills(to: &parts)
        // A command runs; it isn't sent to the model as text.
        if parts.skills.isEmpty, parts.references.isEmpty, attachments.isEmpty, files.isEmpty, let command = SlashCommands.parse(parts.body) {
            runCommand(command.name, argument: command.argument)
            sentPast(passing)
            return
        }
        addTypedReferences(to: &parts)
        let localPassages = replyingTo.passages
        applyQuotes(to: &parts)
        let images = attachments
        let documents = files
        let rawTyped = parts.body
        let hadReferences = !parts.references.isEmpty
        let hadSkills = !parts.skills.isEmpty
        let hadQuotes = !localPassages.isEmpty
        draft = ""
        draftReferences = []
        attachments = []
        files = []
        skills = []
        let messageID = UUID()
        registerHandTypedPrompt(
            submissionID: messageID.uuidString,
            rawText: rawTyped,
            hasReferences: hadReferences,
            hasAttachments: !images.isEmpty || !documents.isEmpty,
            hasSkills: hadSkills,
            hasQuotes: hadQuotes,
            hasCommand: false
        )
        if waitsForChat || queues {
            // Another Hermes process holds the chat, or a turn this one can't steer: this waits
            // behind what already does, and goes when the chat is free.
            if isStopping { sendsAfterStop = true }
            let item = QueuedFollowUp(id: messageID, text: parts.body, parts: parts.hasStructure ? parts : nil, skills: parts.skills,
                                      images: images, files: documents)
            QuoteMemory.bind(message: item.text, passages: localPassages, localRowID: "queue-\(item.id)", chat: inboxKey)
            animateRows { queue.append(item) }
            sentPast(passing)
            return
        }
        start(id: messageID, text: parts.body, images: images, files: documents, skills: parts.skills, parts: parts, quotePassages: localPassages)
        sentPast(passing)
        ChatSounds.play(.sent)
    }

    /// The request on show that Send is about to pass without answering it: the draft carries a
    /// picture, a file, a quote or a command.
    private var passingRequest: String? {
        switch composerRoute {
        case .message(.quote), .message(.attachment), .command:
            if case .request(let request)? = WaitingItem.shown(waitingItems, selected: shownWaitingID)?.item { return request.id }
            return nil
        case .none, .answer, .answerStep, .message: return nil
        }
    }

    /// Records that the draft went past `request` (`passingRequest`), once it has gone.
    private func sentPast(_ request: String?) {
        if let request { sentWithoutAnswering = request }
    }

    /// Hermes refused the message because another of its processes holds the chat (a Bot answering
    /// another Bot's message in its one-shot `hermes chat`, a routine): it takes one writer per
    /// chat (4090 `SESSION_NOT_OWNED`, or the turn refused once taken). The message waits at the
    /// top of Up Next, nothing lost, which says what holds the chat, and goes once the chat is
    /// free: when its stored turn is seen to end, else after 30 s, 1 and 2 minutes, then every 5.
    /// - Parameter holder: what holds it, when Hermes's refusal says (the gateway's own turn, its chat
    ///   limit) rather than the chat's stored rows (`SendRefusal.holder`).
    private func waitForChat(_ item: QueuedFollowUp, hold: ChatHold?, holder: ChatHolder? = nil) {
        endDelivery()
        pendingUser = nil
        resetReadingContinuity()
        live = nil
        isStopping = false
        // It was going: first in line, with its skills and mentions.
        animateRows { queue.insert(item, at: 0) }
        waitsForChat = true
        if let hold {
            chatHold = hold
            describeHold()
        } else if let holder {
            chatHold = nil
            chatHolder = holder
        }
        chatWaitAttempts += 1
        let delays: [Double] = [30, 60, 120]
        retryChat(after: chatWaitAttempts <= delays.count ? delays[chatWaitAttempts - 1] : 300)
        // The stored rows say what holds it, and watch for it to let go (`watchMidTurn`).
        if !isFetching { reload() }
    }

    /// Hermes refused the message with a reason (4090, `SendRefusal`): it waits for the chat, waits
    /// held for the person, or comes back to them with Hermes's words.
    private func refused(_ refusal: SendRefusal, text: String, images: [ImageAttachment], files: [FileAttachment]) {
        ConnectionLog.logger.notice("chat: Hermes refused a message (\(String(describing: refusal.reason), privacy: .private))")
        switch refusal.action {
        case .waitsForChat:
            var hold: ChatHold?
            if case .chatHeld(let held) = refusal.reason { hold = held }
            waitForChat(sentItem(text: text, images: images, files: files, note: .refused(refusal)), hold: hold, holder: refusal.holder)
        case .settleOnGateway:
            // Only the gateway settles what blocks it: the message waits, held, and never goes by
            // itself (retrying every few minutes only repeated the refusal).
            endDelivery()
            pendingUser = nil
            resetReadingContinuity()
            live = nil
            isStopping = false
            var item = sentItem(text: text, images: images, files: files, note: .refused(refusal))
            item.isHeld = true
            animateRows { queue.insert(item, at: 0) }
            // Sending it again only repeats the refusal: the banner says what settles it, and the
            // row's Send stays the person's choice.
            refusedNotice = RefusedNotice(line: refusal.line, heldItemID: item.id, offersRetry: false)
        case .checkTheChat, .tryAgain:
            // `.checkTheChat` only before the prompt left (it can't): handled with the turn above.
            restoreDraft(text: text, images: images, files: files, error: HermesError.refused(refusal.line))
        }
    }

    /// The message this turn sent, whole: its skills and mentions with its words and attachments.
    private func sentItem(text: String, images: [ImageAttachment], files: [FileAttachment], note: UpNextNote? = nil) -> QueuedFollowUp {
        let item = QueuedFollowUp(text: text, parts: turnParts?.hasStructure == true ? turnParts : nil, skills: turnSkills,
                                  images: images, files: files, note: note)
        if !isRemoteTurn, let quote = turnQuote, quote.text == text {
            QuoteMemory.bind(message: text, passages: quote.passages, localRowID: "queue-\(item.id)", chat: inboxKey)
        }
        return item
    }

    /// What holds the chat, from the refusal and what its stored rows show running. Once Hermes's
    /// own work was seen holding it, a turn ending doesn't make it a terminal: the message goes.
    private func describeHold() {
        guard let chatHold else { return }
        let turn = ElsewhereTurn.of(rawMessages)
        if turn == nil, chatHolder?.isHermesWork == true { return }
        let holder = chatHold.holder(of: turn, inBotChat: isBotChat)
        if holder != chatHolder { chatHolder = holder }
    }

    /// Hermes refused a turn it had already taken: another of its processes holds the chat
    /// (`ChatHold`, a bare `error` event). Never a failure card: a message sent from here waits in
    /// Up Next like one refused at once (Hermes keeps the copy it stored at the send, so that one
    /// shows twice), and a turn Hermes started itself, a finished process's notice, just doesn't
    /// run; the chat shows what holds it from its stored rows.
    private func turnHeld(_ hold: ChatHold) {
        guard let current = live, !current.isFinished else { return }
        guard current.turn.steps.isEmpty, current.turn.answer.isEmpty, current.pendingText.isEmpty else {
            // Under way already: not a refusal Hermes sends, but if it does, its words end the turn.
            applyToLive(SequencedTurnEvent(seq: nil, event: .held(hold)))
            return
        }
        ConnectionLog.logger.notice("chat: Hermes refused a turn it had taken, the chat is held by \(hold.surface ?? "?", privacy: .private) (\(self.isRemoteTurn ? "its own turn" : "a send from here", privacy: .public))")
        settleFallback?.cancel()
        settleFallback = nil
        turnBaseline = nil
        let fromHere = !isRemoteTurn
        isRemoteTurn = false
        isBotTurnOpen = false
        if fromHere {
            waitForChat(sentItem(text: lastUserText, images: lastUserImages, files: lastUserFiles), hold: hold)
        } else {
            endDelivery()
            animateRows {
                pendingUser = nil
                redirectedParts = []
                resetReadingContinuity()
                live = nil
            }
            if !isFetching { reload() }
        }
        if let botTurnDone {
            self.botTurnDone = nil
            botTurnDone.resume()
        }
    }

    private func retryChat(after seconds: Double) {
        chatWaitRetry?.cancel()
        chatWaitRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, self.waitsForChat else { return }
            self.waitsForChat = false
            self.drainQueueIfIdle()
        }
    }

    /// `@handle`s and `@file:` paths typed by hand look the same once sent as picked ones.
    private func addTypedReferences(to parts: inout MessageParts) {
        let typed = referenceVocabulary.references(in: parts.body).filter { found in
            !parts.references.contains { NSIntersectionRange($0.range, found.range).length > 0 }
        }
        if !typed.isEmpty { parts.references = MessageParts.valid(parts.references + typed, in: parts.body) }
    }

    /// The names typed text can refer to in this chat.
    var referenceVocabulary: ReferenceVocabulary {
        var handles = Set<String>()
        if let roster = workspace?.roster {
            for bot in roster.visibleBots + roster.hiddenBots {
                for form in [bot.mentionTag, bot.handle, bot.name] where !form.isEmpty { handles.insert(form.lowercased()) }
            }
        }
        let catalog = slashCatalog
        return ReferenceVocabulary(
            handles: handles,
            commands: ReferenceVocabulary.knownCommands.union(catalog?.commands.map { $0.name.lowercased() } ?? []),
            skills: catalog?.skillNames ?? []
        )
    }

    // MARK: Commands (docs/commands-and-references.md)

    /// The "/" menu's entries for this chat's profile.
    var slashCatalog: SlashCatalog? {
        workspace?.slashCatalog(profile: gatewayProfile)
    }

    /// Loads skills and commands over the gateway protocol, when it's there.
    func loadSlashCatalog() {
        guard usesGateway, let roster = gatewayRoster, let catalog = slashCatalog else { return }
        catalog.load(roster: roster, profile: gatewayProfile)
    }

    /// Enters argument-waiting command mode (`composerCommand`). Refuses to clobber an active
    /// queued- or history-edit session so neither the edited item nor the stashed draft is lost.
    @discardableResult
    func beginCommand(_ name: String) -> Bool {
        guard editingQueued == nil, editing == nil else {
            addReceipt(String(localized: "Finish or cancel editing before running a command."), symbol: "info.circle")
            return false
        }
        draftReferences = []
        draft = ""
        draftCommand = name
        return true
    }

    /// Closes an active queued-message edit before a slash command runs: returns the queued item
    /// to its original position and restores any stashed draft so commands from the `/` menu,
    /// option picks, or Send behave identically and never drop the queued item or stashed draft.
    /// Commands that prefill the composer (`/undo`, or missing argument for `/model`, `/reasoning`,
    /// `/title`) are blocked while editing so they cannot overwrite the edit or stashed draft.
    private func finishQueuedEditForCommand(prefillsComposer: Bool) -> Bool {
        guard let editing = editingQueued else {
            if self.editing != nil, prefillsComposer {
                addReceipt(String(localized: "Finish or cancel editing before running a command."), symbol: "info.circle")
                return false
            }
            draftCommand = nil
            draft = ""
            return true
        }
        if prefillsComposer {
            addReceipt(String(localized: "Finish or cancel editing the queued message first."), symbol: "info.circle")
            return false
        }
        editingQueued = nil
        quoteEdit = nil
        queue.insert(editing.original, at: min(editing.index, queue.count))
        composerDraft = ComposerDraft()
        restoreStashedDraft()
        return true
    }

    /// Runs a slash command. The app handles its own (new chat, rename, model, reasoning, retry,
    /// stop, steer, queue…); the rest run on the gateway (`slash.exec`, then
    /// `command.dispatch`), and the chat shows a command card with what came of it.
    func runCommand(_ rawName: String, argument rawArgument: String?) {
        let name = SlashCommands.canonical(rawName)
        let argument = rawArgument?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasArgument = !(argument ?? "").isEmpty
        let prefillsComposer = name == "undo" || (!hasArgument && ["model", "reasoning", "title"].contains(name))
        guard finishQueuedEditForCommand(prefillsComposer: prefillsComposer) else { return }
        dispatchCommand(name, argument: argument, fromComposer: true)
    }

    /// Executes an already-validated command. Late async `alias` directives and approval-denial
    /// notes pass `fromComposer: false` so they never clear a restored or newly typed draft or
    /// tear down an active edit.
    private func dispatchCommand(_ rawName: String, argument rawArgument: String?, fromComposer: Bool) {
        let name = SlashCommands.canonical(rawName)
        let argument = rawArgument?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasArgument = !(argument ?? "").isEmpty
        switch name {
        case "new":
            if isBotChat {
                // Bot Chats don't reset: they compact.
                start(text: "/compact", images: [], files: [])
            } else {
                workspace?.startNewChat(title: hasArgument ? argument : nil)
            }
            return
        case "compress" where isBotChat:
            start(text: "/compact", images: [], files: [])
            return
        case "retry":
            retryLastMessage()
            return
        case "stop":
            stop()
            return
        case "branch" where !isBotChat:
            branch()
            return
        case "steer" where hasArgument:
            if isWorking { steer(argument!) } else { start(text: argument!, images: [], files: []) }
            return
        case "queue" where hasArgument:
            if isWorking || isFinishing || isBotTurnOpen { queue.append(QueuedFollowUp(text: argument!)) } else { start(text: argument!, images: [], files: []) }
            return
        case "btw" where hasArgument && isWorking && usesGateway:
            askAside(argument!)
            return
        case "bg" where hasArgument && usesGateway:
            runInBackground(argument!)
            return
        case "model":
            guard hasArgument else {
                if fromComposer || (composerDraft.isEmpty && editingQueued == nil && editing == nil) { draft = "/model " }
                return
            }
            if let selection = modelSelection(for: argument!) {
                pickModel(selection)
                appendLocal(.command(CommandEntry(name: name, argument: argument, outcome: .note(String(localized: "Model changed to \(ModelNames.display(selection.model))")))))
            } else {
                appendLocal(.command(CommandEntry(name: name, argument: argument, outcome: .failed(String(localized: "No model called “\(argument!)” on this gateway.")))))
            }
            return
        case "reasoning":
            guard hasArgument else {
                if fromComposer || (composerDraft.isEmpty && editingQueued == nil && editing == nil) { draft = "/reasoning " }
                return
            }
            let wanted = argument!.lowercased()
            if let level = ReasoningEffort(rawValue: wanted) ?? ReasoningEffort.allCases.first(where: { ReasoningNames.title(for: $0).lowercased() == wanted }) ?? (wanted == "off" ? .off : nil) {
                pickEffort(level)
                appendLocal(.command(CommandEntry(name: name, argument: argument, outcome: .note(String(localized: "Reasoning set to \(ReasoningNames.title(for: level))")))))
            } else if wanted == "auto" {
                pickEffort(nil)
                appendLocal(.command(CommandEntry(name: name, argument: argument, outcome: .note(String(localized: "Reasoning set to Auto")))))
            }
            return
        case "title" where !isBotChat:
            guard hasArgument else {
                if fromComposer || (composerDraft.isEmpty && editingQueued == nil && editing == nil) { draft = "/title " }
                return
            }
            let entry = CommandEntry(name: name, argument: argument, outcome: .running(nil))
            appendLocal(.command(entry))
            Task {
                do {
                    guard let workspace, let key = stableKey, let session = workspace.session(forKey: key) else { throw HermesError.notFound(message: nil) }
                    try await workspace.rename(session, to: argument!)
                    updateCommand(entry.id) { $0.outcome = .note(String(localized: "Renamed to “\(argument!)”")) }
                } catch {
                    updateCommand(entry.id) { $0.outcome = .failed(String(localized: "Send a message first, then rename the chat.")) }
                }
            }
            return
        case "update", "restart":
            // Hermes runs /update only from messaging platforms and both are terminal commands
            // on its desktop surface, so the app starts them on the dashboard, as Settings →
            // Setup does, and the card streams their lines (`docs/setup.md` §4.2a).
            let setup = workspace?.setup
            let ref = name == "update" ? setup?.updateHermes() : setup?.restartGateway()
            let entry = CommandEntry(name: name, argument: nil, outcome: ref == nil
                ? .failed(name == "update" ? SetupCenter.needsBotModeToUpdate : SetupCenter.needsBotModeToRestart)
                : .running(nil))
            if let ref { commandJobs[entry.id] = ref }
            appendLocal(.command(entry))
            return
        case "goal":
            if hasArgument, !["clear", "stop", "off", "done"].contains(argument!.lowercased()) {
                goal = argument
            } else if hasArgument {
                goal = nil
            }
        default:
            break
        }
        guard usesGateway, let roster = gatewayRoster else {
            appendLocal(.command(CommandEntry(name: name, argument: argument, outcome: .failed(
                String(localized: "/\(name) needs a connected Hermes server. Update this server's backend address to use commands.")
            ))))
            return
        }
        let entry = CommandEntry(name: name, argument: hasArgument ? argument : nil, outcome: .running(nil))
        appendLocal(.command(entry))
        Task { await executeOnGateway(entry, roster: roster) }
    }

    private func executeOnGateway(_ entry: CommandEntry, roster: BotRoster) async {
        let commandLine = entry.argument.map { "\(entry.name) \($0)" } ?? entry.name
        do {
            let runtime = try await ensureRuntime()
            guard !isTornDown, !Task.isCancelled else { return }
            do {
                let result = try await roster.request("slash.exec", ["session_id": .string(runtime), "command": .string(commandLine)], timeout: .seconds(120))
                guard !isTornDown, !Task.isCancelled else { return }
                // Hermes reroutes some commands (goal, plan, queue, steer, retry, undo, compress,
                // skills, bundles) to command.dispatch itself and answers with its directive.
                if result["type"]?.stringValue != nil {
                    apply(directive: result, to: entry, commandLine: commandLine)
                } else {
                    finishCommand(entry, output: result["output"]?.stringValue, warning: result["warning"]?.stringValue)
                }
                return
            } catch is GatewayRPCError {
                // Older gateways refuse those with an error instead: ask command.dispatch.
            }
            guard !isTornDown, !Task.isCancelled else { return }
            var params: [String: JSONValue] = ["name": .string(entry.name), "arg": .string(entry.argument ?? ""), "session_id": .string(runtime)]
            if let gatewayProfile { params["profile"] = .string(gatewayProfile) }
            let directive = try await roster.request("command.dispatch", params, timeout: .seconds(120))
            guard !isTornDown, !Task.isCancelled else { return }
            apply(directive: directive, to: entry, commandLine: commandLine)
        } catch {
            guard !isTornDown, !Task.isCancelled else { return }
            updateCommand(entry.id) { $0.outcome = .failed((error as? GatewayRPCError)?.message ?? HermesError.botMode(error).errorDescription ?? "") }
        }
    }

    /// What a dispatched command asks for: run another command (alias), send a message (send,
    /// skill), fill the composer (prefill), or show its output (exec, plugin).
    private func apply(directive: JSONValue, to entry: CommandEntry, commandLine: String) {
        switch directive["type"]?.stringValue {
        case "alias":
            removeLocal(entry.id)
            if let target = directive["target"]?.stringValue, let parsed = SlashCommands.parse(target.hasPrefix("/") ? target : "/" + target) {
                dispatchCommand(parsed.name, argument: parsed.argument ?? entry.argument, fromComposer: false)
            }
        case "send", "skill":
            removeLocal(entry.id)
            let typed = "/" + commandLine
            let message = directive["message"]?.stringValue ?? typed
            if directive["type"]?.stringValue == "skill" {
                // Up to five stacked skills: "/one /two the request".
                let known = slashCatalog?.isLoaded == true ? slashCatalog!.skillNames : Set(Self.leadingTokens(entry.argument ?? "").filter { SlashCommands.known($0) == nil })
                let stacked = SlashCommands.leadingSkills(in: entry.argument ?? "", skills: known)
                start(text: stacked.body, images: [], files: [], skills: Array(([entry.name] + stacked.skills).prefix(5)), prompt: message)
            } else {
                start(text: typed, images: [], files: [], prompt: message)
            }
        case "prefill":
            let message = directive["message"]?.stringValue ?? ""
            if message.isEmpty {
                removeLocal(entry.id)
            } else if composerDraft.isEmpty, editingQueued == nil, editing == nil {
                removeLocal(entry.id)
                draft = message
            } else {
                // Composer is occupied (restored draft, newly typed draft, pure non-text draft,
                // or active edit): never overwrite it. Keep the returned text on the command card.
                finishCommand(entry, output: message, warning: nil)
            }
        default:
            finishCommand(entry, output: directive["output"]?.stringValue ?? directive["notice"]?.stringValue, warning: nil)
        }
    }

    /// The leading "/word" tokens of a text, without their slashes.
    private static func leadingTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        for word in text.split(separator: " ") {
            guard word.hasPrefix("/"), word.count > 1 else { break }
            tokens.append(String(word.dropFirst()))
        }
        return tokens
    }

    private func finishCommand(_ entry: CommandEntry, output: String?, warning: String?) {
        let text = [output, warning].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        updateCommand(entry.id) { $0.outcome = text.isEmpty ? .note(String(localized: "Done")) : CommandEntry.outcome(fromOutput: text) }
    }

    /// "claude-opus-4.6", "anthropic/claude-opus-4.6 --provider openrouter" or a display name.
    private func modelSelection(for argument: String) -> ModelSelection? {
        let parts = argument.components(separatedBy: " --provider ")
        let wanted = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        let provider = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
        for option in modelOptions?.usableProviders ?? [] where provider == nil || option.matches(provider: provider) {
            if let model = option.models.first(where: { $0.lowercased() == wanted || ModelSelection(provider: option.slug, model: $0).shortName.lowercased() == wanted || ModelNames.display($0).lowercased() == wanted }) {
                return ModelSelection(provider: option.slug, model: model)
            }
        }
        return nil
    }

    /// Files and folders on the gateway for an `@path` being typed (`complete.path`).
    func completePath(_ word: String) async -> [PathCompletion] {
        guard usesGateway, let roster = gatewayRoster else { return [] }
        var params: [String: JSONValue] = ["word": .string(word)]
        if let runtimeSessionID { params["session_id"] = .string(runtimeSessionID) }
        if let gatewayProfile { params["profile"] = .string(gatewayProfile) }
        guard let result = try? await roster.request("complete.path", params, timeout: .seconds(10)),
              case .array(let items)? = result["items"] else { return [] }
        return items.prefix(12).compactMap { item in
            guard let text = item["text"]?.stringValue else { return nil }
            return PathCompletion(text: text, display: item["display"]?.stringValue ?? text, meta: item["meta"]?.stringValue)
        }
    }

    /// The chat's processes as the gateway lists them (`process.list`): names, folders, and the
    /// only word on exits (most processes send no event when they end).
    func refreshProcesses() async {
        // One at a time, applied in order: a look asked for meanwhile runs once this one is in.
        guard !processRefreshing else {
            processRefreshAgain = true
            return
        }
        processRefreshing = true
        defer { processRefreshing = false }
        let generation = processGeneration
        repeat {
            processRefreshAgain = false
            await listProcesses()
        } while processRefreshAgain && generation == processGeneration
        // Not after `cancelAll`: the chat is going.
        if generation == processGeneration { watchProcesses() }
    }

    private func listProcesses(allowReattach: Bool = true) async {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID else { return }
        let profile = gatewayProfile
        let generation = processGeneration
        do {
            let result = try await ProcessRPC.list(sessionID: runtime, profile: profile) { method, params in
                try await roster.request(method, params)
            }
            guard generation == processGeneration, runtime == runtimeSessionID, tasksConnected,
                  case .array(let rows)? = result["processes"] else { return }
            processListFailures = 0
            processListUnsupported = false
            flushOutput()
            needsProcessList = false
            var tracker = processTracker
            // Names again once the Bots' names are in ("Message to Ada").
            tracker.rename(botName: { self.botTitle($0) })
            let endings = tracker.apply(list: rows, ignoring: clearedProcesses, botName: { self.botTitle($0) })
            if let inspector = inspectorStore, inspector.placement == .visible, !inspector.showsOpenGrid,
               inspector.selected?.kind == .terminal, let id = inspector.terminalPage {
                tracker.markSeen(id)
            }
            processTracker = tracker
            lastProcessListAt = .now
            workspace?.noteDeliveries(tracker.processes)
            if endings.contains(where: { $0.state == .failed }) { failureFeedback() }
            publishProcesses(force: true)
            scheduleUnconfirmedProcessCheckIfNeeded()
        } catch let error as GatewayRPCError where error.isMethodNotFound {
            processListUnsupported = true
            processConfirmTask?.cancel()
            processConfirmTask = nil
        } catch let error as GatewayRPCError where error.isStaleSessionProjection {
            guard generation == processGeneration, runtime == runtimeSessionID else { return }
            // The runtime id is stale (e.g. reaped, rotated, or moved on): re-attach once and retry
            // on the fresh runtime id. If the gateway is connected and still authoritatively says
            // the session isn't live, settle any locally running rows instead of sticking in Running.
            if allowReattach, sessionID != nil, roster.isConnected, await attachGatewayChat() != nil {
                await listProcesses(allowReattach: false)
                return
            }
            if roster.isConnected, !allowReattach || sessionID == nil {
                settleLostProcesses()
            } else {
                processListFailures += 1
            }
        } catch {
            processListFailures += 1
        }
    }

    private func settleLostProcesses() {
        var tracker = processTracker
        let endings = tracker.settleAfterSessionLost()
        guard !endings.isEmpty else { return }
        processTracker = tracker
        lastProcessListAt = .now
        processConfirmTask?.cancel()
        processConfirmTask = nil
        publishProcesses(force: true)
    }

    private func scheduleUnconfirmedProcessCheckIfNeeded() {
        guard processTracker.hasUnconfirmedRunning else {
            processConfirmTask?.cancel()
            processConfirmTask = nil
            return
        }
        guard processConfirmTask == nil else { return }
        let generation = processGeneration
        processConfirmTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled, generation == self.processGeneration else { return }
            self.processConfirmTask = nil
            guard self.processTracker.hasUnconfirmedRunning else { return }
            await self.refreshProcesses()
        }
    }

    /// Stops one process (`process.kill`). Never `process.stop`: that stops every process on the
    /// gateway. "Stopping…" until the list says it exited.
    func stopProcess(_ id: String) {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID, processTracker[id]?.isRunning == true else { return }
        let profile = gatewayProfile
        processTracker.stopRequested(id)
        publishProcesses(force: true)
        Task {
            do {
                let result = try await ProcessRPC.kill(sessionID: runtime, processID: id, profile: profile) { method, params in
                    try await roster.request(method, params)
                }
                if result["status"]?.stringValue == "error" {
                    processTracker.stopFailed(id)
                    publishProcesses(force: true)
                } else if processTracker.applyKillOutcome(id, result: result) != nil {
                    lastProcessListAt = .now
                    publishProcesses(force: true)
                }
            } catch let error as GatewayRPCError where error.isProcessNotFound {
                if processTracker.applyKillOutcome(id, result: nil, notFound: true) != nil {
                    lastProcessListAt = .now
                    publishProcesses(force: true)
                }
            } catch {
                processTracker.stopFailed(id)
                publishProcesses(force: true)
            }
            await refreshProcesses()
        }
    }

    /// The chat came on screen or left it: process exits are looked for every 5 s while it shows,
    /// every 30 s while the app is in use elsewhere (`docs/background-processes.md` §1), and a turn
    /// going on elsewhere is fetched again every 10 s while it shows.
    func screenChanged(shown: Bool) {
        isOnScreen = shown
        if shown, !openedSinceLaunch {
            openedSinceLaunch = true
            // Loaded in the background after a relaunch: what waits in Up Next goes now it's opened.
            if loadState == .loaded, !isFetching { drainQueueIfIdle(afterLoad: true) }
        }
        guard shown else { return }
        let hasRunningProcesses = processTracker.processes.contains(where: \.isRunning)
        let hasLiveHelpers = helpersIfLoaded?.hasLiveHelpers == true
        if runtimeSessionID == nil, usesGateway, sessionID != nil, (hasRunningProcesses || hasLiveHelpers || needsProcessList) {
            Task { _ = await attachGatewayChat() }
            return
        }
        if hasLiveHelpers { helpersIfLoaded?.screenShown() }
        guard hasRunningProcesses else { return }
        // Back at the 5 s pace, starting with a look now.
        processWatch?.cancel()
        processWatch = nil
        watchProcesses(lookingNow: true)
    }

    private func watchProcesses(lookingNow: Bool = false) {
        guard processWatch == nil, !processListUnsupported, processTracker.processes.contains(where: \.isRunning) else { return }
        processWatchID += 1
        let id = processWatchID
        processWatch = Task { [weak self] in
            var looksNow = lookingNow
            while !Task.isCancelled {
                if !looksNow {
                    let base: Double = self?.isOnScreen == true ? 5 : 30
                    let failures = self?.processListFailures ?? 0
                    let interval = failures > 0 ? min(base * Double(1 << min(failures, 3)), 30) : base
                    try? await Task.sleep(for: .seconds(interval))
                }
                looksNow = false
                guard let self, !Task.isCancelled else { return }
                if Self.isInUse { await self.refreshProcesses() }
                guard !self.processListUnsupported, self.processTracker.processes.contains(where: \.isRunning) else { break }
            }
            // A newer loop may have taken over meanwhile: leave it be.
            if self?.processWatchID == id { self?.processWatch = nil }
        }
    }

    /// The app is in use (not in the background on iPhone and iPad).
    private static var isInUse: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState != .background
        #else
        true
        #endif
    }

    /// Steps and the chip catch up: at once for a change of state, at most twice a second for
    /// output (§4).
    private func publishProcesses(force: Bool = false) {
        let wait = 0.5 - Date.now.timeIntervalSince(processesPublishedAt)
        if force || wait <= 0 {
            processesPublish?.cancel()
            processesPublish = nil
            processesPublishedAt = .now
            if processes != processTracker.processes { processes = processTracker.processes }
            updateProcessActivity()
            let running = runningProcessCount
            if running != lastNotifiedProcessCount {
                lastNotifiedProcessCount = running
                workspace?.activity.helpersChanged()
            }
            return
        }
        guard processesPublish == nil else { return }
        processesPublish = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.processesPublish = nil
            self.publishProcesses(force: true)
        }
    }

    /// One wakeup for the nearest four-second deadline, even if several tasks finish together.
    private func publishTaskActivity(_ activity: ChatTaskActivity) {
        guard taskActivity != activity else { return }
        let previous = taskActivity.nextExpiry
        taskActivity = activity
        let visible = !activity.isEmpty
        if visible != showsTaskChip { showsTaskChip = visible }
        guard previous != activity.nextExpiry else { return }
        taskExpiry?.cancel()
        taskExpiry = nil
        guard let deadline = activity.nextExpiry else { return }
        taskExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            var current = self.taskActivity
            current.expire(at: max(deadline, .now))
            self.publishTaskActivity(current)
        }
    }

    func clearTaskFailures(_ targets: Set<ChatTaskActivity.Target>) {
        var activity = taskActivity
        activity.clearFailures(targets, tracker: &processTracker)
        publishTaskActivity(activity)
        publishProcesses(force: true)
    }

    func markHelperSeen(_ id: String, in team: String) {
        var activity = taskActivity
        activity.viewedHelper(id, in: team)
        publishTaskActivity(activity)
    }

    private func updateProcessActivity() {
        var activity = taskActivity
        activity.updateProcesses(processes)
        publishTaskActivity(activity)
        let stoppable = processes.filter(\.isRunning).map { StoppableProcess(id: $0.id, name: $0.name, isStopping: $0.isStopping) }
        if stoppable != stoppableProcesses { stoppableProcesses = stoppable }
    }

    /// A process failed: a haptic, only with the chat on screen (§8).
    private func failureFeedback() {
        #if os(iOS)
        guard isOnScreen else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        #endif
    }

    /// The Terminal showed a failed process: the chip stops counting it.
    func markProcessSeen(_ id: String) {
        guard processTracker[id]?.state == .failed, processTracker[id]?.seenFailure == false else { return }
        processTracker.markSeen(id)
        publishProcesses(force: true)
    }

    /// Clear (the Terminal's Finished): gone from this device; the gateway forgets them by itself.
    func clearFinishedProcesses() {
        let finished = Set(processTracker.processes.filter { !$0.isRunning }.map(\.id))
        guard !finished.isEmpty else { return }
        clearedProcesses.formUnion(finished)
        processTracker.remove(finished)
        publishProcesses(force: true)
    }

    /// Cleared on this device, kept with the chat so they don't come back from the gateway's list.
    private var clearedProcesses: Set<String> {
        get {
            guard let key = clearedProcessesKey else { return [] }
            return Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        }
        set {
            guard let key = clearedProcessesKey else { return }
            UserDefaults.standard.set(Array(newValue.suffix(200)), forKey: key)
        }
    }

    /// The chat's stable key: compression gives it a new session id.
    private var clearedProcessesKey: String? {
        (stableKey ?? sessionID).map { "processes.cleared.\($0)" }
    }

    /// The Bot a profile is ("engineer" → "Engineer"), for names like "Message to Engineer".
    func botTitle(_ profile: String) -> String? {
        (roster ?? gatewayRoster)?.bot(named: profile)?.title
    }

    /// The `terminal` or `message_agent` call that started a process (`tool.complete`): its step
    /// shows the process, and it names it ("Message to Engineer").
    private func linkStartedProcess(_ payload: JSONValue) {
        let name = payload["name"]?.stringValue ?? ""
        let result = payload["result"].map { $0.stringValue ?? $0.displayText }
        let tool = ToolActivity(id: payload["tool_id"]?.stringValue ?? UUID().uuidString, callID: payload["tool_id"]?.stringValue,
                                name: name, arguments: payload["args"], result: result, status: .succeeded)
        guard let id = tool.startedProcessID else { return }
        processTracker.link(id, turnID: live?.turn.id, toolCallID: tool.callID, name: tool.startedProcessName,
                            command: tool.startedCommand, started: true, botName: { self.botTitle($0) })
        lastProcessListAt = .now
        publishProcesses(force: true)
        Task { await refreshProcesses() }
    }

    /// Remember the last delegation while linking the stored chat's processes to their steps.
    private func linkStoredWork() {
        var lastDelegation: ToolActivity?
        var found = false
        for item in items {
            guard case .assistant(let turn) = item else { continue }
            for step in turn.steps {
                guard case .tool(let tool) = step else { continue }
                if tool.name == "delegate_task", tool.result != nil { lastDelegation = tool }
                guard let id = tool.startedProcessID else { continue }
                processTracker.link(id, turnID: turn.id, toolCallID: tool.callID, name: tool.startedProcessName,
                                    command: tool.startedCommand, botName: { self.botTitle($0) })
                found = true
            }
        }
        let stored = lastDelegation.flatMap(StoredDelegation.init(tool:))
        if stored != lastStoredDelegation { lastStoredDelegation = stored }
        guard found else { return }
        publishProcesses(force: true)
        guard !processTracker.hasListed else { return }
        // Asked once the chat is attached (`attachGatewayChat`), or now if it already is.
        needsProcessList = true
        if runtimeSessionID != nil { Task { await refreshProcesses() } }
    }

    /// Clears the goal bar (and the gateway's goal, quietly).
    func clearGoal() {
        goal = nil
        guard usesGateway, let roster = gatewayRoster else { return }
        Task {
            guard let runtime = try? await ensureRuntime() else { return }
            _ = try? await roster.request("slash.exec", ["session_id": .string(runtime), "command": .string("goal clear")])
        }
    }

    // MARK: Branching and editing (docs/chat.md §4)

    typealias BranchPoint = SessionBranch.Point

    /// Edit and Resend works where the gateway can branch from a point.
    var canBranchFromPoint: Bool { usesGateway && !isBotChat && !rawMessages.isEmpty }

    /// Replaces this draft with `text` alone: a command, references, attachments, files, skills,
    /// quotes, editing state or new-chat name left in it don't carry into the new chat.
    func replaceDraft(with text: String) {
        draftCommand = nil
        draftReferences = []
        attachments = []
        files = []
        skills = []
        replyingTo.removeAll()
        quoteEdit = nil
        editing = nil
        helperSteerTarget = nil
        newChatTitle = nil
        draft = text
    }

    func beginEditing(_ entry: UserEntry) {
        guard editingQueued == nil else {
            addReceipt(String(localized: "Finish or cancel editing the queued message first."), symbol: "info.circle")
            return
        }
        editing = entry
        draftCommand = nil
        draftReferences = MessageParts.valid(entry.parts?.references ?? referenceVocabulary.references(in: entry.text), in: entry.text)
        draft = entry.text
    }

    func cancelEditing() {
        editing = nil
        draft = ""
    }

    /// Send Again: the same message as a new turn.
    func sendAgain(_ entry: UserEntry) {
        sendOrQueue(QueuedFollowUp(text: entry.text, parts: entry.parts, skills: entry.skillNames, images: images(for: entry)))
    }

    /// The one way in for a message that goes as a turn of its own from anywhere but the composer
    /// (Send Again, Talk, Send as Message, Try Again): it goes now, or waits in Up Next behind a
    /// running turn, a chat something else holds and what already waits there, never ahead of
    /// them, with its skills, mentions and attachments (`UpNext.goesNow`).
    private func sendOrQueue(_ item: QueuedFollowUp, voice: VoiceTurn? = nil) {
        let goesNow = UpNext.goesNow(turnRunning: isWorking || isFinishing || isBotTurnOpen, waitsForChat: waitsForChat,
                                     othersWaiting: queue.contains { !$0.isHeld }, queuePaused: queuePaused)
        guard goesNow else {
            animateRows { queue.append(item) }
            return
        }
        let passages = openQuoted(item.text, localRowID: "queue-\(item.id)").draft.passages
        start(id: item.id, text: item.text, images: item.images, files: item.files, skills: item.skills, parts: item.parts, voice: voice, quotePassages: passages)
    }

    func sendWhenLoaded(_ text: String) {
        sendOnLoad = text
    }

    /// A new chat with this one's history up to a point: `session.branch` with `count` on an older
    /// gateway, a `branch` change through the last row kept under the session authority
    /// (`docs/chat.md` §4).
    func branch(at point: BranchPoint, thenSend text: String? = nil) {
        guard canBranchFromPoint, let roster = gatewayRoster else {
            branch()
            return
        }
        Task {
            do {
                let mutation = try await roster.sessionMutation(profile: gatewayProfile)
                var decision = SessionBranch.decide(at: point, in: rawMessages, authority: mutation != nil, loadedAll: false)
                switch decision {
                case .authority:
                    // The endpoint is already held: an authority branch needs no earlier pages.
                    break
                default:
                    // An old gateway counts from the start, and a point not held may be in an
                    // earlier page: both need every page before the branch can be made.
                    let loadedAll = await loadAllEarlier()
                    decision = SessionBranch.decide(at: point, in: rawMessages, authority: mutation != nil, loadedAll: loadedAll)
                }
                let stored: String
                let title: String?
                switch decision {
                case .failure(let failure):
                    throw failure
                case .newChat:
                    // Nothing before the first message: that's a new chat, with the words ready
                    // to send.
                    if let workspace {
                        workspace.startNewChat()
                        if let text { workspace.draft.draft = text }
                    }
                    return
                case .authority(let through):
                    guard let mutation else { throw HermesError.invalidResponse("session.mutate") }
                    let runtime = try await ensureRuntime()
                    let result = try await mutation.apply(sessionID: runtime, operation: "branch",
                                                          payload: ["through_message_id": .number(Double(through))])
                    guard let child = result["branched_session_id"]?.stringValue else { throw HermesError.invalidResponse("session.mutate") }
                    (stored, title) = (child, nil)
                case .legacy(let count):
                    let runtime = try await ensureRuntime()
                    let result = try await roster.request("session.branch",
                                                          SessionBranch.legacyParams(sessionID: runtime, count: count,
                                                                                     idempotencyKey: UUID().uuidString))
                    guard let child = result["stored_session_id"]?.stringValue else { throw HermesError.invalidResponse("session.branch") }
                    (stored, title) = (child, result["title"]?.stringValue)
                }
                let parent = stableKey.flatMap { workspace?.session(forKey: $0) }
                workspace?.openBranch(storedID: stored, title: title, from: parent, thenSend: text)
            } catch {
                banner = Self.branchBanner(error)
                if let text { draft = text }
            }
        }
    }

    private static func branchBanner(_ error: any Error) -> HermesError {
        if let failure = error as? SessionBranch.Failure {
            return .server(status: 0, code: nil, message: failure.localizedDescription)
        }
        if let refusal = error as? SessionMutation.Refusal { return .invalidResponse(refusal.localizedDescription) }
        return (error as? GatewayRPCError).map { HermesError.invalidResponse($0.message) } ?? HermesError.botMode(error)
    }

    /// Talk: a spoken message goes like a typed one, and steers a turn that's running. Over the
    /// gateway protocol it's a voice turn (`voice`, `docs/voice.md` §4.1). Returns `false` when it
    /// couldn't go (offline); the words are then kept as the draft.
    @discardableResult
    func sendSpoken(_ text: String, voice: VoiceTurn? = nil) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        if isWorking, !isStopping, !waitsForChat {
            steer(text)
            return true
        }
        if isWorking || isFinishing || isBotTurnOpen || waitsForChat {
            sendOrQueue(QueuedFollowUp(text: text))
            return true
        }
        guard isReachable else {
            draft = draft.isEmpty ? text : draft + " " + text
            return false
        }
        sendOrQueue(QueuedFollowUp(text: text), voice: voice)
        return true
    }

    /// A voice message (`docs/voice.md` §2): the transcript is what Hermes reads. Over the gateway
    /// protocol the recording goes with it (`file.attach`, named `voice-<uuid>.m4a`), so every
    /// device can play it; the API server has no upload, so there it's the transcript alone. While
    /// Hermes works it waits for the next turn, like any message with a file (a recording can't
    /// steer). With no transcript it shows as audio at once, and the gateway's words fill it in
    /// before the prompt goes (`gatewayWords`).
    func sendVoiceMessage(transcript: String, recording: URL) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        var files: [FileAttachment] = []
        if usesGateway, let data = try? Data(contentsOf: recording) {
            files = [FileAttachment(name: recording.lastPathComponent, data: data)]
        } else {
            try? FileManager.default.removeItem(at: recording)
        }
        guard !text.isEmpty || !files.isEmpty else { return }
        if isWorking || isFinishing || isBotTurnOpen || waitsForChat {
            animateRows { queue.append(QueuedFollowUp(text: text, files: files)) }
            return
        }
        start(text: text, images: [], files: files)
        ChatSounds.play(.sent)
    }

    /// The reply being written right now, if a turn is running or just finished.
    var liveTurn: AssistantTurn? {
        guard var row = liveRow else { return nil }
        // What the person answered here stays next to the question while the reply runs.
        let answered = turnQuestions
        if !answered.isEmpty { row.questions += answered }
        return row
    }

    /// The turn `TurnRow` draws for a live row (`isLive == true`): reads `liveTurn` (keeping the
    /// row subscribed to `\.live`) and protects an already-readable streaming answer for the same
    /// turn against falling back to the body-less `liveOutline` or a stale empty working snapshot.
    func displayedLiveTurn(for listed: AssistantTurn) -> AssistantTurn {
        let current = liveTurn
        let resolved = readingContinuity.resolve(
            listed: listed,
            liveTurn: current,
            explicitlyCleared: liveStorage?.answerRetracted == true
        )
        if let anomaly = resolved.anomaly {
            if lastReadingAnomaly?.turnID != listed.id || lastReadingAnomaly?.anomaly != anomaly {
                lastReadingAnomaly = (listed.id, anomaly)
                ConnectionLog.logger.notice(
                    "chat: live answer continuity guard (\(anomaly.kind.rawValue, privacy: .public), prevLen=\(anomaly.previousAnswerLength, privacy: .public), inLen=\(anomaly.incomingAnswerLength, privacy: .public), prevSteps=\(anomaly.previousStepCount, privacy: .public), inSteps=\(anomaly.incomingStepCount, privacy: .public))"
                )
            }
        } else if lastReadingAnomaly?.turnID == listed.id {
            lastReadingAnomaly = nil
        }
        return resolved.turn
    }

    /// What the turn whose row folds by `key` did to files (`docs/chat.md` §1): the running one's
    /// from its mirror, a stored one's from its steps. Once stored, the stored copy wins: it has
    /// each call's arguments and full result, which live events don't carry.
    func changes(forTurn key: String) -> TurnChanges? {
        if isWorking, let liveChanges, liveChanges.key == key { return liveChanges.changes }
        for item in items.reversed() {
            if case .assistant(let turn) = item, turn.changesKey == key { return TurnChanges.of(turn) }
        }
        return liveChanges?.key == key ? liveChanges?.changes : nil
    }

    /// The newest turn that changed files, by its key.
    var latestChangesKey: String? {
        if let liveChanges, !liveChanges.changes.isEmpty { return liveChanges.key }
        for item in items.reversed() {
            if case .assistant(let turn) = item, !TurnFileEdits.paths(in: turn).isEmpty { return turn.changesKey }
        }
        return nil
    }

    /// The newest reply in the chat.
    var latestAssistantTurn: AssistantTurn? {
        for item in rows.reversed() {
            if case .assistant(let turn) = item { return turn }
        }
        return nil
    }

    func dismissAside(_ aside: Aside) {
        asides.removeAll { $0.id == aside.id }
    }

    // MARK: Sending while Hermes works (docs/follow-ups.md)

    /// Sends what's in the field while a turn runs, the way `mode` says (the chip's pick, or the
    /// default). Editing a queued message, Send puts it back in its place.
    func sendFollowUp(_ mode: FollowUpMode? = nil) {
        guard pendingAttachmentImports == 0 else { return }
        guard quoteEdit == nil else { return }
        guard allowsQuotedSend() else { return }
        guard editingQueued != nil || canSendFollowUp else { return }
        let route = composerRoute
        var parts = draftParts
        applyTypedSkills(to: &parts)
        addTypedReferences(to: &parts)
        let images = attachments
        let documents = files
        guard !parts.body.isEmpty || replyingTo.hasComments || !images.isEmpty || !documents.isEmpty else { return }
        var picked = mode.flatMap { availableFollowUpModes.contains($0) ? $0 : nil } ?? followUpMode
        if !isWorking { picked = .sendNext }
        let hasAttachments = !images.isEmpty || !documents.isEmpty
        if hasAttachments, picked != .sendNext, picked != .steer {
            addReceipt(String(localized: "Choose Steer or Send Next to send attachments."), symbol: "info.circle")
            return
        }
        if delivery != nil, !hasAttachments { picked = .sendNext }
        // The quotes go with it whichever way it goes; Steer and Redirect take text, so they
        // carry them as block quotes in front of the words.
        let localPassages = replyingTo.passages
        let rawTyped = parts.body
        let hadReferences = !parts.references.isEmpty
        let hadSkills = !parts.skills.isEmpty
        let hadQuotes = !localPassages.isEmpty
        let isFreshHandTyped = editingQueued == nil
        applyQuotes(to: &parts)
        let originalIndex = editingQueued?.index
        draft = ""
        draftReferences = []
        draftCommand = nil
        attachments = []
        files = []
        skills = []
        followUpPick = nil
        let item = QueuedFollowUp(
            id: editingQueued?.original.id ?? UUID(), text: parts.body, parts: parts.hasStructure ? parts : nil,
            skills: parts.skills, images: images, files: documents
        )
        if isFreshHandTyped {
            registerHandTypedPrompt(
                submissionID: item.id.uuidString,
                rawText: rawTyped,
                hasReferences: hadReferences,
                hasAttachments: hasAttachments,
                hasSkills: hadSkills,
                hasQuotes: hadQuotes,
                hasCommand: false
            )
        }
        QuoteMemory.bind(message: item.text, passages: localPassages, localRowID: "queue-\(item.id)", chat: inboxKey, replacing: editingQueued != nil)
        if let editing = editingQueued {
            editingQueued = nil
            restoreStashedDraft()
            if picked == .sendNext {
                queue.insert(item, at: min(editing.index, queue.count))
                drainQueueIfIdle()
                return
            }
            // Picked another mode while editing: it goes now, that way, instead.
        }
        switch picked {
        case .sendNext where route == .message(.approvalFirst):
            // Hermes takes nothing before the approval: first in Up Next, and its row says why.
            var held = item
            held.note = .sendsNextInstead(.waitsOnApproval)
            let before = queue.prefix { $0.note?.sendsNext == true }.count
            animateRows { queue.insert(held, at: before) }
        case .sendNext:
            queue.append(item)
        case .steer, .redirect:
            if item.hasAttachments {
                steerAttachments(item, at: originalIndex, whileQuestionWaits: route != .none && route != .message(.approvalFirst))
            } else if !item.skills.isEmpty {
                queue.append(item)
            } else if picked == .steer {
                // While a question waits, Hermes reads it only after the answer
                // (`followUpBubbleAfterAnswer`).
                steer(item.text, whileQuestionWaits: route != .none && route != .message(.approvalFirst), passages: localPassages, handTypedSubmissionID: isFreshHandTyped ? item.id.uuidString : nil)
            } else {
                redirect(item.text, passages: localPassages, handTypedSubmissionID: isFreshHandTyped ? item.id.uuidString : nil)
            }
        case .askAside:
            askAside(item.text, passages: localPassages, handTypedSubmissionID: isFreshHandTyped ? item.id.uuidString : nil)
        case .background:
            runInBackground(item.text, passages: localPassages, handTypedSubmissionID: isFreshHandTyped ? item.id.uuidString : nil)
        }
    }

    /// Steer: Hermes reads the note after the step it's on and keeps going (`session.steer`). It
    /// only ever goes into the running turn; when that turn can't take it, it goes as the next
    /// message instead, in Up Next (`SteerOutcome`, `docs/chat.md` §4c).
    private func steer(_ text: String, whileQuestionWaits: Bool = false, passages: [QuotedReply.Passage] = [], handTypedSubmissionID: String? = nil) {
        let record = addSteer(text, whileQuestionWaits: whileQuestionWaits, passages: passages)
        if turnUsesGateway, gatewayRoster != nil {
            let turnID = live?.turn.id
            Task { [weak self] in
                // Mid re-attach (the socket dropped): the note goes once the chat is attached again.
                let deadline = Date.now.addingTimeInterval(40)
                while self?.runtimeSessionID == nil, self?.isWorking == true, Date.now < deadline, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard let self else { return }
                guard let roster = gatewayRoster, let runtime = runtimeSessionID, isWorking else {
                    // It never went: the turn ended, or the chat isn't attached again yet.
                    settleSteer(record, .nextMessage, reason: sendsNextReason(for: nil), handTypedSubmissionID: handTypedSubmissionID)
                    return
                }
                var result: JSONValue?
                var failure: (any Error)?
                do {
                    result = try await roster.correct("session.steer", sessionID: runtime, profile: gatewayProfile, text: text) {
                        try await self.correctionGeneration(for: turnID, runtime: runtime)
                    }
                } catch {
                    failure = error
                }
                let compacting = live?.isCompacting == true
                settleSteer(record, SteerOutcome.steer(result: result, error: failure, compacting: compacting), reason: sendsNextReason(for: failure), handTypedSubmissionID: handTypedSubmissionID)
            }
        } else if let runID = live?.runID, let client = workspace?.client {
            Task {
                var failure: (any Error)?
                do {
                    try await client.steerRun(runID: runID, text: text)
                } catch {
                    failure = error
                }
                settleSteer(record, SteerOutcome.apiServer(error: failure), reason: sendsNextReason(for: failure), handTypedSubmissionID: handTypedSubmissionID)
            }
        } else {
            settleSteer(record, .nextMessage, reason: sendsNextReason(for: nil), handTypedSubmissionID: handTypedSubmissionID)
        }
    }

    /// Why a steer the running turn couldn't take goes as the next message instead, for its row.
    private func sendsNextReason(for failure: (any Error)?) -> SendsNextReason {
        SendsNextReason.steer(error: failure, turnRunning: isWorking, waitingForApproval: live?.turn.state == .waitingForApproval,
                              runQueued: runWaitsInQueue, attached: runtimeSessionID != nil || live?.runID != nil)
    }

    /// What Hermes did with a steer or a redirect sent while a tool ran (`SteerOutcome`).
    private func settleSteer(_ id: String, _ outcome: SteerOutcome, reason: SendsNextReason, handTypedSubmissionID: String? = nil) {
        switch outcome {
        case .accepted, .redirected:
            if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
        case .unknown:
            // The answer was lost and Hermes may have read it: it stays waiting, and the stored
            // turn says whether it was read (`settleSteers`). Never sent again by itself.
            if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
        case .heldByHermes:
            if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
            guard let record = followUps.first(where: { $0.id == id }) else { return }
            let item = QueuedFollowUp(text: record.text)
            let passages = openQuoted(record.text, localRowID: record.id).draft.passages
            QuoteMemory.bind(message: item.text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
            animateRows {
                followUps.removeAll { $0.id == id }
                holdOnGateway(record.text, item: item)
            }
        case .nextMessage:
            if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
            sendsNextInstead(id, reason: reason)
        }
    }

    /// The running turn couldn't take the steer (it ended, its agent was still being built, it
    /// waits on an approval, or the chat never came back while it waited): it goes as the next
    /// message, first in Up Next, and its row says so.
    private func sendsNextInstead(_ id: String, reason: SendsNextReason) {
        guard let index = followUps.firstIndex(where: { $0.id == id }), followUps[index].isPending else { return }
        let record = followUps[index]
        armedSteers.removeAll { $0 == id }
        let before = queue.prefix { $0.note?.sendsNext == true }.count
        animateRows {
            followUps.remove(at: index)
            let item = QueuedFollowUp(text: record.text, note: .sendsNextInstead(reason))
            let passages = openQuoted(record.text, localRowID: record.id).draft.passages
            QuoteMemory.bind(message: item.text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
            queue.insert(item, at: before)
        }
        drainQueueIfIdle()
    }

    @discardableResult
    private func addSteer(_ text: String, wasRedirect: Bool = false, answerLost: Bool = false, whileQuestionWaits: Bool = false, passages: [QuotedReply.Passage] = []) -> String {
        let record = FollowUpRecord(text: text, state: isWorking ? .steerWaiting : .steerMissed, turnID: live?.turn.id,
                                    wasRedirect: wasRedirect, answerLost: answerLost, whileQuestionWaits: whileQuestionWaits)
        QuoteMemory.bind(message: text, passages: passages, localRowID: record.id, chat: inboxKey)
        animateRows { followUps.append(record) }
        return record.id
    }

    /// Fallback for a steer being read (Hermes has no event for it): a step finishing arms the
    /// steers waiting then, and whatever Hermes does next shows it has read them.
    private func trackSteers(_ event: TurnEvent) {
        guard let live else { return }
        switch event {
        case .toolFinished:
            for record in followUps where record.state == .steerWaiting && record.turnID == live.turn.id && !armedSteers.contains(record.id) {
                armedSteers.append(record.id)
            }
        case .toolStarted, .textDelta, .reasoning, .subagentStarted:
            readArmedSteers() // the final text isn't a step: a stop ends with it too
        case .commentary(_, let alreadyStreamed) where !alreadyStreamed:
            readArmedSteers()
        default:
            break
        }
    }

    /// The armed steers move into the turn, read after the steps so far (`steerStep`).
    private func readArmedSteers() {
        guard !armedSteers.isEmpty, live != nil else { return }
        let read = armedSteers.compactMap { id in followUps.first { $0.id == id && $0.state == .steerWaiting } }
        armedSteers = []
        guard !read.isEmpty else { return }
        let afterStep = live?.turn.steps.count ?? 0
        let ids = Set(read.map(\.id))
        animateRows {
            for record in read {
                live?.turn.steers.append(SteerNote(id: record.id, text: record.text, afterStep: afterStep, timestamp: .now))
            }
            followUps.removeAll { ids.contains($0.id) }
        }
    }

    /// Redirect: stops what Hermes is doing and changes course (`session.redirect`).
    private func redirect(_ text: String, passages: [QuotedReply.Passage] = [], handTypedSubmissionID: String? = nil) {
        guard turnUsesGateway, let roster = gatewayRoster, let runtime = runtimeSessionID else {
            steer(text, passages: passages, handTypedSubmissionID: handTypedSubmissionID)
            return
        }
        let turnID = live?.turn.id
        Task {
            var result: JSONValue?
            var failure: (any Error)?
            do {
                result = try await roster.correct("session.redirect", sessionID: runtime, profile: gatewayProfile, text: text) {
                    try await self.correctionGeneration(for: turnID, runtime: runtime)
                }
            } catch {
                failure = error
            }
            let current = live
            let toolRunning = current?.turn.steps.contains(where: { if case .tool(let tool) = $0 { tool.status == .running } else { false } }) == true
            switch SteerOutcome.redirectPlacement(result: result, error: failure,
                                                  turnRunning: current.map { !$0.isFinished } ?? false,
                                                  toolRunning: toolRunning) {
            case .steerRunningTool:
                // Hermes never stops a tool for a redirect: it goes in with the tool's result.
                if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
                addSteer(text, wasRedirect: true, passages: passages)
            case .changeCourse:
                if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
                changeCourse(text, passages: passages)
            case .acceptedIntoStoredTurn:
                // Hermes took it into the turn, but that turn has already ended here: its stored
                // rows carry the redirect, so queueing it would send it a second time.
                if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
            case .holdForNextTurn:
                // The agent was still starting, or the chat is being compacted: next turn.
                if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
                let item = QueuedFollowUp(text: text)
                QuoteMemory.bind(message: text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
                animateRows { holdOnGateway(text, item: item) }
            case .nextMessage:
                // The reply ended first, or Hermes refused it: it goes as the next message.
                if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
                let before = queue.prefix { $0.note?.sendsNext == true }.count
                let item = QueuedFollowUp(text: text, note: .sendsNextInstead(sendsNextReason(for: failure)))
                QuoteMemory.bind(message: text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
                animateRows { queue.insert(item, at: before) }
                drainQueueIfIdle()
            case .answerLost:
                // The answer was lost: Hermes may have changed course with it, so it isn't given
                // back to send again. It waits like a steer, and the stored turn says whether it
                // was read (`settleSteers`).
                if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
                addSteer(text, wasRedirect: true, answerLost: true, passages: passages)
            }
        }
    }

    /// What Hermes was doing, for "Stopped while …".
    private var currentActivity: String? {
        guard let live else { return nil }
        if case .tool(let tool)? = live.turn.steps.last, tool.status == .running {
            return ToolDescriptor.describe(tool.name).activeTitle.lowercased()
        }
        return live.pendingText.isEmpty ? String(localized: "thinking") : String(localized: "writing")
    }

    /// A redirect landed: the work so far stays as it was, a mark says where it changed course,
    /// then the redirect and the work that follows it (Hermes keeps them as these rows too).
    private func changeCourse(_ text: String, passages: [QuotedReply.Passage] = []) {
        // Only a turn on screen can change course: an accepted redirect whose turn has already
        // ended or left the screen is in the stored chat and must never be queued to run again.
        guard let current = live, !current.isFinished else { return }
        let caption = FollowUpCaption.redirect(stoppedWhile: currentActivity)
        var part = current.snapshot
        part.state = .complete
        part.finishedAt = .now
        let entry = UserEntry(id: "local-\(UUID().uuidString)", text: text, timestamp: .now)
        QuoteMemory.bind(message: text, passages: passages, localRowID: entry.id, chat: inboxKey)
        userCaptions[entry.id] = caption
        captionsByText[text] = caption
        var next = LiveTurn(id: "live-\(UUID().uuidString)", sessionID: current.sessionID)
        if let runID = current.runID { next.apply(SequencedTurnEvent(seq: nil, event: .runStarted(runID: runID))) }
        armedSteers = []
        // Still one turn on screen: its stored rows start where they did.
        if let baseline = turnBaseline { turnBaseline = (next.turn.id, baseline.newest, baseline.rows) }
        animateRows {
            resetReadingContinuity()
            redirectedParts += [.assistant(part), .user(entry)]
            live = next
            for index in followUps.indices where followUps[index].turnID == current.turn.id {
                followUps[index].turnID = next.turn.id
            }
        }
    }

    /// Keep the full message held locally until the gateway takes it. A turn ending during
    /// file.attach must never drain this item as a new prompt.
    private func steerAttachments(_ item: QueuedFollowUp, at index: Int? = nil, whileQuestionWaits: Bool = false) {
        guard attachmentSteers[item.id] == nil else { return }
        var held = item
        held.isHeld = true
        if let existing = queue.firstIndex(where: { $0.id == item.id }) {
            queue[existing] = held
        } else {
            queue.insert(held, at: min(index ?? queue.count, queue.count))
        }
        guard item.skills.isEmpty, turnUsesGateway, let roster = gatewayRoster,
              let runtime = runtimeSessionID, let turn = live?.turn.id, let stored = sessionID,
              !waitsForChat, !isStopping, !isFinishing, delivery == nil, isWorking else {
            banner = .server(status: 0, code: nil, message: String(localized: "Steer with attachments needs a live gateway reply and no skills. Your message is in Up Next."))
            return
        }
        let profile = gatewayProfile
        let connection = reconnectGeneration
        let original = executionFence.generation(for: turn)
        attachmentSteers[item.id] = Task { [weak self] in
            guard let self else { return }
            defer { attachmentSteers[item.id] = nil }
            var generation = original
            @MainActor func current() -> Bool {
                guard !Task.isCancelled, self.gatewayRoster === roster, self.gatewayProfile == profile,
                      self.sessionID == stored, self.runtimeSessionID == runtime, self.reconnectGeneration == connection,
                      self.turnUsesGateway, self.live?.turn.id == turn, self.live?.isFinished == false,
                      !self.isStopping, !self.isFinishing, !self.waitsForChat, self.delivery == nil else { return false }
                if let generation, let now = self.executionFence.generation(for: turn) { return generation == now }
                return true
            }
            var wire: String?
            var result: JSONValue?
            var failure: (any Error)?
            var compacting = false
            do {
                guard current() else { throw AttachmentSteer.Failure.changedTurn }
                let authority = try await roster.sessionAuthority()
                guard current() else { throw AttachmentSteer.Failure.changedTurn }
                if authority, generation == nil {
                    generation = try await correctionGeneration(for: turn, runtime: runtime)
                }
                let large = item.files.contains { $0.data.count > FileUpload.olderHermesLimit }
                    || item.images.contains { $0.jpegData.count > FileUpload.olderHermesLimit }
                let version = large ? await roster.hermesVersion(waitingUpTo: .seconds(5)) : nil
                let uploads = item.images.map { AttachmentSteer.Upload(data: $0.jpegData, mime: "image/jpeg", name: "photo.jpg", image: true) }
                    + item.files.map { AttachmentSteer.Upload(data: $0.data, mime: $0.mimeType, name: $0.name) }
                result = try await AttachmentSteer.send(text: item.text, uploads: uploads, runtime: runtime, profile: profile,
                                                        authority: authority, generation: generation, version: version, current: current) { call in
                    if call.method == "session.steer" {
                        guard try await roster.sessionAuthority() == authority, current() else { throw AttachmentSteer.Failure.changedTurn }
                        compacting = live?.isCompacting == true
                        wire = call.params["text"]?.stringValue
                        if let i = queue.firstIndex(where: { $0.id == item.id }) { queue[i].note = .mayHaveArrived }
                    }
                    return try await roster.request(call.method, call.params, timeout: .seconds(120))
                }
            } catch {
                failure = error
            }
            guard let i = queue.firstIndex(where: { $0.id == item.id }) else { return }
            // Cancellation after dispatch cannot prove that Hermes did not take the note.
            let outcome: SteerOutcome = failure is CancellationError ? .unknown
                : SteerOutcome.steer(result: result, error: failure, compacting: compacting)
            guard let wire, outcome != .nextMessage else {
                queue[i].note = item.note
                let reason: String
                switch failure as? AttachmentSteer.Failure {
                case .tooLarge?: reason = String(localized: "An attachment is too large for this gateway.")
                case .tooManyPhotos?: reason = String(localized: "Hermes takes up to 10 photos per message.")
                default: reason = String(localized: "Couldn’t steer this reply with attachments.")
                }
                banner = .server(status: 0, code: nil, message: reason + " " + String(localized: "Your message is in Up Next."))
                return
            }
            if outcome == .unknown {
                banner = .server(status: 0, code: nil, message: String(localized: "Hermes may have received your note. Check the chat before sending again."))
                guard current() else { return }
            }
            queue.remove(at: i)
            let summary = AttachmentSteer.summary(item.text, count: item.images.count + item.files.count)
            if outcome == .heldByHermes, current() {
                holdOnGateway(summary, item: item)
            } else if current() {
                let passages = openQuoted(item.text, localRowID: "queue-\(item.id)").draft.passages
                let id = addSteer(summary, answerLost: outcome == .unknown, whileQuestionWaits: whileQuestionWaits, passages: passages)
                steerOriginals[id] = (item, wire)
            }
        }
    }

    /// Takes back photos staged for a prompt Hermes didn't take (`image.detach`): Hermes keeps them
    /// for whichever prompt comes next.
    private func takeBack(_ staged: StagedImages, runtime: String, roster: BotRoster) async {
        // Hermes 1.0's session authority has no `image.detach` (a call would come back "session not
        // found"): photos it staged stay with this connection until its next message.
        guard !staged.paths.isEmpty, (try? await roster.sessionAuthority()) != true else { return }
        for path in staged.paths {
            _ = try? await roster.request("image.detach", mediaParams(runtime: runtime, ["path": .string(path)]))
        }
    }

    /// An upload's params: the chat's runtime and its Bot, so the session authority routes it to the
    /// connection that resumed the chat, as it does the message (`docs/composer.md` §2).
    private func mediaParams(runtime: String, _ fields: [String: JSONValue]) -> [String: JSONValue] {
        var params = fields
        params["session_id"] = .string(runtime)
        if let gatewayProfile { params["profile"] = .string(gatewayProfile) }
        return params
    }

    /// A message the gateway holds: shown in the tray until its turn starts. `item` is the whole
    /// message, given back if Hermes drops it (Stop).
    private func holdOnGateway(_ text: String, item: QueuedFollowUp? = nil) {
        // Words alone join Hermes's head envelope; photos, files and skills are envelopes of their own.
        // `after`: where the turn they wait behind starts, should Hermes drop them while away.
        gatewayHeld.hold(text, item: item, isTextOnly: item.map { !$0.hasAttachments && $0.skills.isEmpty } ?? true,
                         after: turnBaseline?.newest ?? newestBeforeTurn)
        captionsByText[text] = .fromQueue
        expectedFromGateway.append((text, .fromQueue))
    }

    /// Ask Aside: a side question answered while the turn keeps going (`prompt.btw`).
    private func askAside(_ text: String, passages: [QuotedReply.Passage] = [], handTypedSubmissionID: String? = nil) {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID else {
            // No live chat to ask beside: it goes as the next message, and its row says so.
            if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
            let item = QueuedFollowUp(text: text, note: .sendsNextInstead(.noAside))
            QuoteMemory.bind(message: text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
            animateRows { queue.append(item) }
            return
        }
        Task {
            do {
                let result = try await roster.request("prompt.btw", ["session_id": .string(runtime), "text": .string(text)])
                if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
                let id = result["task_id"]?.stringValue ?? UUID().uuidString
                QuoteMemory.bind(message: text, passages: passages, localRowID: "aside-\(id)", chat: inboxKey)
                asides.append(Aside(id: id, question: text, answer: nil))
            } catch {
                if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
                banner = HermesError.botMode(error)
                restoreUnsent(text, passages: passages)
            }
        }
    }

    /// Run in Background: another Hermes works on it (`prompt.background`); the answer lands here.
    private func runInBackground(_ prompt: String, passages: [QuotedReply.Passage] = [], handTypedSubmissionID: String? = nil) {
        guard let roster = gatewayRoster else {
            // Over the API server nothing runs beside the chat: it goes as the next message
            // instead of being dropped, and its row says so.
            if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
            let item = QueuedFollowUp(text: prompt, note: .sendsNextInstead(.noBackground))
            QuoteMemory.bind(message: prompt, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
            animateRows { queue.append(item) }
            return
        }
        var record = FollowUpRecord(text: prompt, state: .background(answer: nil), turnID: nil)
        QuoteMemory.bind(message: prompt, passages: passages, localRowID: record.id, chat: inboxKey)
        followUps.append(record)
        Task {
            do {
                let runtime = try await ensureRuntime()
                let result = try await roster.request("prompt.background", ["session_id": .string(runtime), "text": .string(prompt)])
                if let handTypedSubmissionID { confirmHandTypedPrompt(submissionID: handTypedSubmissionID) }
                record.taskID = result["task_id"]?.stringValue
                if let index = followUps.firstIndex(where: { $0.id == record.id }) { followUps[index].taskID = record.taskID }
                if let id = record.taskID { backgroundPrompts[id] = prompt }
            } catch {
                if let handTypedSubmissionID { discardHandTypedPrompt(submissionID: handTypedSubmissionID) }
                followUps.removeAll { $0.id == record.id }
                banner = HermesError.botMode(error)
                restoreUnsent(prompt, passages: passages)
            }
        }
    }

    /// `background.complete`: the started line becomes the answer's card.
    private func finishBackground(taskID: String, answer: String) -> Bool {
        guard let index = followUps.firstIndex(where: { $0.taskID == taskID }) else { return false }
        followUps[index].state = .background(answer: answer)
        backgroundResults["background-\(taskID)"] = (followUps[index].text, answer)
        return true
    }

    /// Finished background runs settle into the transcript before the next turn, so they stay
    /// where they happened.
    private func settleBackgroundRuns() {
        for record in followUps {
            guard case .background(let answer?) = record.state, let taskID = record.taskID else { continue }
            let passages = openQuoted(record.text, localRowID: record.id).draft.passages
            QuoteMemory.bind(message: record.text, passages: passages, localRowID: "background-sent-\(taskID)", chat: inboxKey)
            appendLocal(.notice(Notice(id: "background-sent-\(taskID)", kind: "background-sent", text: record.text)))
            appendLocal(.notice(Notice(id: "background-\(taskID)", kind: "background", text: answer)))
        }
        followUps.removeAll { if case .background(_?) = $0.state { true } else { false } }
    }

    // Missed steers (`steerMissed`)

    /// Send as Message: a missed steer goes as a message of its own.
    func sendMissed(_ record: FollowUpRecord) {
        followUps.removeAll { $0.id == record.id }
        let item = steerOriginals.removeValue(forKey: record.id)?.item ?? QueuedFollowUp(text: record.text)
        let passages = openQuoted(record.text, localRowID: record.id).draft.passages
        QuoteMemory.bind(message: item.text, passages: passages, localRowID: "queue-\(item.id)", chat: inboxKey)
        sendOrQueue(item)
    }

    func discardMissed(_ record: FollowUpRecord) {
        steerOriginals[record.id] = nil
        followUps.removeAll { $0.id == record.id }
    }

    /// Unread steers when the turn ends. Hermes sends one it never read as the next turn by
    /// itself, right away, as it does what it holds in its queue; if that turn doesn't come, or
    /// the turn was stopped (Stop drops unread steers), the steer is missed.
    /// - Parameter newest: the newest stored message before this turn.
    private func settleSteers(stopped: Bool, after newest: Int?, readLive: [SteerNote]) {
        armedSteers = []
        // The steers the stored reply has (the last few rows: a redirect splits it).
        let storedSteers = Set(items.suffix(8).flatMap { item -> [String] in
            if case .assistant(let turn) = item { turn.steers.map(\.text) } else { [] }
        })
        // A redirect whose answer was lost is stored as a message of its own if Hermes took it: a
        // message from the person stored since this turn's own, never an earlier one with the same words.
        let storedSince = Set(rawMessages.filter { message in
            message.role == "user" && !message.isWaitingInQueue && (message.id ?? 0) > (newest ?? Int.max)
        }.map { AttachmentSteer.display($0.content.text) }.dropFirst())
        // Two photos can both read “1 attachment”. Match the actual uploaded paths for these
        // notes so a previous one cannot settle another with the same caption.
        @MainActor func stored(_ id: String, text: String, answerLost: Bool) -> Bool {
            guard let original = self.steerOriginals[id] else {
                return storedSteers.contains(text) || (answerLost && storedSince.contains(text))
            }
            return self.rawMessages.contains { row in
                row.role == "user" && !row.isWaitingInQueue && (row.displayKind == "steer" || answerLost)
                    && (row.displayContent == original.wire || row.content.text.contains(original.wire))
            }
        }
        // Shown as read but not in what Hermes stored: it never got there. Never lose one quietly.
        for note in readLive where !stored(note.id, text: note.text, answerLost: false) {
            let record = FollowUpRecord(text: note.text, state: .steerWaiting, turnID: nil)
            steerOriginals[record.id] = steerOriginals.removeValue(forKey: note.id)
            let passages = openQuoted(note.text, localRowID: note.id).draft.passages
            QuoteMemory.bind(message: note.text, passages: passages, localRowID: record.id, chat: inboxKey)
            followUps.append(record)
        }
        // Read after all, by the stored transcript: the reply shows it in place.
        followUps.removeAll { $0.isPending && stored($0.id, text: $0.text, answerLost: $0.answerLost) }
        steerOriginals = steerOriginals.filter { id, _ in followUps.contains { $0.id == id } }
        for index in followUps.indices where followUps[index].isPending {
            if stopped || !turnUsesGateway {
                followUps[index].state = .steerMissed
            } else {
                followUps[index].state = .steerCarriedOver
                captionsByText[followUps[index].text] = .steerAfterReply
                expectedFromGateway.append((followUps[index].text, .steerAfterReply))
            }
        }
        guard !expectedFromGateway.isEmpty else { return }
        carryOverTimeout?.cancel()
        carryOverTimeout = Task {
            try? await Task.sleep(for: .seconds(6))
            // A turn under way, or one held for its start, is the one carrying it (`takeExpectedFromGateway`).
            guard !Task.isCancelled, !isWorking, live == nil, !nextTurn.isHolding else { return }
            // Nothing came: the steer is missed, and what the gateway held has gone some other way.
            animateRows {
                for index in followUps.indices where followUps[index].state == .steerCarriedOver {
                    followUps[index].state = .steerMissed
                }
            }
            expectedFromGateway = []
            animateRows { gatewayHeld.removeAll() }
            drainQueueIfIdle()
        }
    }

    /// A turn the gateway started by itself: the carried-over steers or held message it sends. Hermes
    /// sends one envelope of its queue per turn, the steers it couldn't deliver joined to the head
    /// (`GatewayHeldQueue`): this turn carries those and the head, and the rest stay held for the
    /// turns after it.
    private func takeExpectedFromGateway() {
        guard !expectedFromGateway.isEmpty else { return }
        carryOverTimeout?.cancel()
        let steers = expectedFromGateway.filter { $0.caption == .steerAfterReply }.map(\.text)
        var held = gatewayHeld.taken().map(\.line)
        if held.isEmpty, steers.isEmpty, let first = expectedFromGateway.first { held = [first.text] }
        for line in held {
            if let index = expectedFromGateway.firstIndex(where: { $0.caption == .fromQueue && $0.text == line }) {
                expectedFromGateway.remove(at: index)
            }
        }
        expectedFromGateway.removeAll { $0.caption == .steerAfterReply }
        for record in followUps where record.state == .steerCarriedOver { steerOriginals[record.id] = nil }
        followUps.removeAll { $0.state == .steerCarriedOver }
        let texts = steers + held
        guard !texts.isEmpty else { return }
        let caption: FollowUpCaption = steers.isEmpty ? .fromQueue : .steerAfterReply
        let text = texts.joined(separator: "\n\n")
        let lastUser = items.last { if case .user = $0 { true } else { false } }
        if case .user(let entry)? = lastUser, texts.contains(entry.text) { return } // already stored (Hermes keeps it at once)
        let entry = UserEntry(id: "local-\(UUID().uuidString)", text: text, timestamp: .now)
        userCaptions[entry.id] = caption
        captionsByText[text] = caption
        pendingUser = entry
    }

    // The queue (Send Next)

    /// Whenever the chat becomes idle and reachable (a turn's end, a load after a relaunch, an idle
    /// reconnect, a turn recovered as idle, a hold that cleared), the first queued message goes,
    /// one per turn, unless Stop paused the queue or something else holds the chat (`UpNext.next`).
    /// A held message waits for its Send; the ones behind it go as usual.
    /// - Parameter afterLoad: a load or a reconnect, not a turn's end here: only in a chat the
    ///   person has opened since launch.
    private func drainQueueIfIdle(afterLoad: Bool = false) {
        let chat = UpNext.Chat(turnHoldsChat: isWorking || isFinishing || isBotTurnOpen || nextTurn.isHolding,
                               reachable: isReachable, paused: queuePaused, waitsForChat: waitsForChat,
                               expectsGatewayTurn: !expectedFromGateway.isEmpty, sendsOnLoad: sendOnLoad != nil,
                               opened: openedSinceLaunch || !(afterLoad || keptFromRelaunch))
        guard let first = UpNext.next(in: queue, chat: chat, isHeld: \.isHeld) else { return }
        sendQueued(first)
    }

    /// Sends a queued message now, as the next turn (`prompt.submit {queued: true}`: the gateway
    /// never makes it a steer).
    func sendQueued(_ item: QueuedFollowUp) {
        guard attachmentSteers[item.id] == nil else { return }
        guard UpNext.canSendNow(turnRunning: isWorking || isFinishing || isBotTurnOpen, waitsForChat: waitsForChat) else { return }
        captionsByText[item.text] = .fromQueue
        // The tray gives up the message as it appears in the chat, in one movement.
        animateRows {
            queue.removeAll { $0.id == item.id }
            let sources = openQuoted(item.text, localRowID: "queue-\(item.id)").draft.passages
            start(id: item.id, text: item.text, images: item.images, files: item.files, skills: item.skills, parts: item.parts, quotePassages: sources)
            if let pendingUser { userCaptions[pendingUser.id] = .fromQueue }
        }
    }

    func moveQueued(fromOffsets source: IndexSet, toOffset destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
    }

    /// VoiceOver's "Move up" / "Move down".
    func moveQueued(_ item: QueuedFollowUp, by offset: Int) {
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        let target = index + offset
        guard queue.indices.contains(target) else { return }
        queue.swapAt(index, target)
    }

    func moveQueuedToTop(_ item: QueuedFollowUp) {
        guard let index = queue.firstIndex(where: { $0.id == item.id }), index > 0 else { return }
        queue.insert(queue.remove(at: index), at: 0)
    }

    func removeQueued(_ item: QueuedFollowUp) {
        guard attachmentSteers[item.id] == nil else { return }
        discardHandTypedPrompt(submissionID: item.id.uuidString)
        queue.removeAll { $0.id == item.id }
    }

    func clearQueue() {
        for item in queue where attachmentSteers[item.id] == nil {
            discardHandTypedPrompt(submissionID: item.id.uuidString)
        }
        queue.removeAll { attachmentSteers[$0.id] == nil }
    }

    /// Steer Now: a queued message goes into the running turn as a steer.
    func steerNow(_ item: QueuedFollowUp) {
        guard let item = queue.first(where: { $0.id == item.id }) else { return }
        guard !item.files.contains(where: \.isVideo) else {
            addReceipt(String(localized: "Videos need their own turn. Use Send Next."), symbol: "info.circle")
            return
        }
        if item.hasAttachments {
            steerAttachments(item)
            return
        }
        guard UpNext.canSendNow(turnRunning: false, waitsForChat: waitsForChat) else { return }
        guard isWorking else {
            sendQueued(item)
            return
        }
        queue.removeAll { $0.id == item.id }
        if !item.skills.isEmpty {
            queue.append(item)
        } else {
            steer(item.text, passages: openQuoted(item.text, localRowID: "queue-\(item.id)").draft.passages)
        }
    }

    /// Tapping a queued message puts it in the field; it leaves the queue until Send puts it back.
    func editQueued(_ item: QueuedFollowUp) {
        guard attachmentSteers[item.id] == nil else { return }
        guard editing == nil else {
            addReceipt(String(localized: "Finish or cancel editing the message first."), symbol: "info.circle")
            return
        }
        if editingQueued != nil { cancelEditingQueued() }
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        discardHandTypedPrompt(submissionID: item.id.uuidString)
        quoteEdit = nil
        stashedDraft = composerDraft.setAside
        queue.remove(at: index)
        editingQueued = EditingQueued(original: item, index: index)
        // Its quotes go back in the bar and its own words in the field; Send puts them together
        // again.
        let opened = openQuoted(item.text, localRowID: "queue-\(item.id)")
        let shift = item.text.utf16.count - opened.message.utf16.count
        composerDraft = ComposerDraft(
            text: opened.message,
            references: MessageParts.valid((item.parts?.references ?? []).map { var moved = $0; moved.location -= shift; return moved }, in: opened.message),
            quotes: opened.draft, images: item.images, files: item.files, skills: item.skills
        )
    }

    /// The strip's close button: the message goes back as it was.
    func cancelEditingQueued() {
        guard let editing = editingQueued else { return }
        editingQueued = nil
        quoteEdit = nil
        queue.insert(editing.original, at: min(editing.index, queue.count))
        composerDraft = ComposerDraft()
        restoreStashedDraft()
    }

    /// The draft set aside by `editQueued` comes back, beside any quotes the edited message left
    /// in the bar (`ComposerDraft.restored`).
    private func restoreStashedDraft() {
        guard let stashed = stashedDraft else { return }
        stashedDraft = nil
        composerDraft = stashed.restored(beside: replyingTo)
    }

    /// All the composer holds for the next message, read and replaced as one.
    private var composerDraft: ComposerDraft<ImageAttachment, FileAttachment> {
        get {
            ComposerDraft(text: draft, references: draftReferences, command: draftCommand, quotes: replyingTo,
                          images: attachments, files: files, skills: skills)
        }
        set {
            // The text first: setting it drops references that don't fit it.
            draft = newValue.text
            draftReferences = newValue.references
            draftCommand = newValue.command
            replyingTo = newValue.quotes
            attachments = newValue.images
            files = newValue.files
            skills = newValue.skills
        }
    }

    /// Sends the last user message again after a failed turn, images included.
    /// A chat opened from history has no message sent since launch: its last message from the
    /// person is sent again (as text; its pictures stay with the gateway's copy).
    func retryLastMessage() {
        guard !isWorking, !isFinishing, !isBotTurnOpen else { return }
        if !lastUserText.isEmpty || !lastUserImages.isEmpty || !lastUserFiles.isEmpty {
            // With its skills and mentions, as it was sent.
            sendOrQueue(QueuedFollowUp(text: lastUserText, parts: turnParts?.hasStructure == true ? turnParts : nil,
                                       skills: turnSkills, images: lastUserImages, files: lastUserFiles))
        } else if let text = lastSentText {
            sendOrQueue(QueuedFollowUp(text: text))
        }
    }

    /// The person's last message in the transcript.
    private var lastSentText: String? {
        for item in items.reversed() {
            if case .user(let entry) = item {
                let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : entry.text
            }
        }
        return nil
    }

    /// Add Key… on a turn whose provider refused Hermes's key: the new key goes to the gateway
    /// (`model.save_key`, Bot Mode), for this chat's Bot. The key is never kept or logged here.
    func saveProviderKey(_ key: String, for problem: ProviderProblem) async throws {
        guard let roster = gatewayRoster, roster.isConnected, let slug = problem.provider else {
            throw HermesError.invalidResponse(String(localized: "\(gatewayName) isn't connected, so the key can't be saved there from here."))
        }
        var params: [String: JSONValue] = ["slug": .string(slug), "api_key": .string(key)]
        if let profile = gatewayProfile { params["profile"] = .string(profile) }
        _ = try await roster.request("model.save_key", params, timeout: .seconds(30))
    }

    /// Sign In… on a turn whose provider's sign-in expired: Hermes's device-code sign-in in the
    /// browser (`POST /api/providers/oauth/<provider>/start`, then its poll), as the setup flow
    /// does for Nous. True once Hermes says it's approved.
    func signInToProvider(_ problem: ProviderProblem) async throws -> Bool {
        guard let roster = gatewayRoster, roster.isConnected, let provider = problem.provider else {
            throw HermesError.invalidResponse(String(localized: "\(gatewayName) isn't connected, so the sign-in can't start from here."))
        }
        let flow = try await roster.startProviderSignIn(provider: provider, profile: gatewayProfile)
        Task { @MainActor in _ = await BrowserSignIn.shared.open(flow.url) }
        defer { BrowserSignIn.shared.cancel() }
        for _ in 0..<120 {
            try await Task.sleep(for: .seconds(max(flow.interval, 1)))
            let status = try await roster.pollProviderSignIn(provider: provider, sessionID: flow.sessionID, profile: gatewayProfile)
            if status == "approved" { return true }
            if status != "pending" { return false }
        }
        return false
    }

    /// Whether Add Key… can reach the gateway: `model.save_key` runs over Bot Mode.
    var canSaveProviderKey: Bool { gatewayRoster?.isConnected == true }

    func dismissTurnError() {
        turnError = nil
        unconfirmed = nil
    }

    /// The transcript just loaded says how an uncertain turn really ended. A message Hermes didn't
    /// confirm keeps its card (and Send Again) until it shows up in the stored chat (`unconfirmed`).
    private func settleUncertainTurn() {
        if let unconfirmed {
            guard unconfirmed.wasStored(in: rawMessages) else { return }
            self.unconfirmed = nil
        }
        // Not while a turn that lost its run is held: the stored rows don't say how it ended yet.
        if turnError?.canRetry == false, heldOver?.endUnheard != true { turnError = nil }
    }

    /// A live page in the latest reply asked to send `text` (`hermes.send`, `docs/chat.md` §3c),
    /// the person having allowed it. It goes as a hidden message of theirs, as Hermes Desktop sends
    /// one, and only into an idle chat on the gateway's protocol: anything else says it couldn't.
    func sendFromPage(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, usesGateway, !isWorking, !isFinishing, !isBotTurnOpen, !isStopping, pendingUser == nil else { return false }
        start(text: trimmed, images: [], files: [], hidden: true)
        return true
    }

    /// `id` is the message's own: a queued one keeps its id, so Hermes knows it again if it already
    /// has it (`PromptSubmitContract`).
    private func start(id: UUID = UUID(), text: String, images: [ImageAttachment], files: [FileAttachment], skills: [String] = [], prompt: String? = nil, parts: MessageParts? = nil, voice: VoiceTurn? = nil, hidden: Bool = false, quotePassages: [QuotedReply.Passage] = []) {
        turnQuote = quotePassages.isEmpty ? nil : (id, text, quotePassages)
        QuoteMemory.bind(message: text, passages: quotePassages, localRowID: "queue-\(id)", chat: inboxKey)
        recoveryTask?.cancel() // a new turn: whatever an earlier one left uncertain shows with it
        settleBackgroundRuns()
        hasUndoneMessage = false
        draftBeforeUndo = nil
        banner = nil
        refusedNotice = nil
        turnError = nil
        unconfirmed = nil
        lastUserText = text
        workspace?.widgets.noteEnteredTurn(text)
        lastUserImages = images
        lastUserFiles = files
        turnSkills = skills
        turnPrompt = prompt
        turnParts = parts
        turnVoice = voice
        // A page's message is the page's to send again, never Retry's.
        failureIsRetryable = !hidden
        // A voice message's recording is its bubble, not a file chip.
        let voice = files.first { VoiceMessageFile.isVoiceMessage($0.name) }
        var entry = UserEntry(id: "local-\(UUID().uuidString)", text: text, timestamp: .now,
                              fileNames: files.map(\.name).filter { !VoiceMessageFile.isVoiceMessage($0) }, skillNames: skills)
        if let quote = turnQuote {
            QuoteMemory.bind(message: quote.text, passages: quote.passages, localRowID: entry.id, chat: inboxKey)
        }
        entry.voicePath = voice?.name
        entry.isHidden = hidden
        turnHidden = hidden
        if let parts, parts.hasStructure, parts.command == nil { entry.parts = parts }
        userImages[entry.id] = images
        armedSteers = []
        queuePaused = false
        sendsAfterStop = false
        // A turn still being recovered is over, as far as Hermes stored it: one moving thing per place.
        if heldOver?.endUnheard == true {
            storedReplyWait?.cancel()
            settleHeldTurn()
        }
        animateRows {
            resetReadingContinuity()
            pendingUser = entry
            redirectedParts = []
            live = LiveTurn(id: "live-\(UUID().uuidString)", sessionID: sessionID)
            if let live { turnBaseline = (live.turn.id, newestBeforeTurn, Set(items.map(\.id))) }
            sentTurns += 1
        }
        beginDelivery(QueuedFollowUp(id: id, text: text, parts: parts?.hasStructure == true ? parts : nil, skills: skills, images: images, files: files))
        turnGate = TurnSettleGate()
        isRemoteTurn = false
        if !isBotChat {
            workspace?.rememberModelChoice(model, effort: reasoningEffort, profile: gatewayProfile)
            // Working lists the chats the person sent in last first (`docs/inbox.md` §2a); a
            // settled chat is un-settled first, without holding up the send (S3).
            if let stableKey {
                workspace?.noteSent(stableKey)
                workspace?.unsettleBeforeSend(stableKey)
            }
        }
        // The API server addresses the gateway's own profile, so a foreign profile must wait
        // for its gateway connection even when it is offline at the moment of sending.
        turnUsesGateway = usesGateway || runsInAnotherProfile
        if turnUsesGateway {
            isBotTurnOpen = true
            turnTask = Task { await runGatewayTurn(text: text, images: images, files: files, messageID: id) }
            return
        }
        turnTask = Task { await runTurn(text: text, images: images, files: files, entryID: entry.id, messageID: id) }
    }

    /// The API server has no upload: readable files go inline after the message.
    private static func inlined(_ text: String, files: [FileAttachment]) throws -> String {
        guard !files.isEmpty else { return text }
        var parts = text.isEmpty ? [] : [text]
        for file in files {
            guard let contents = file.inlineText else {
                throw HermesError.invalidResponse(String(localized: "“\(file.name)” isn't text. Connect to a Hermes server to send other files."))
            }
            parts.append(AttachedFiles.inline(name: file.name, contents: contents))
        }
        return parts.joined(separator: "\n\n")
    }

    private func runTurn(text: String, images: [ImageAttachment], files: [FileAttachment], entryID: String, messageID: UUID = UUID()) async {
        guard let workspace, let client = workspace.client else { return }
        backgroundActivity.begin("Hermes reply")
        defer { backgroundActivity.end() }

        let input: String
        do {
            input = try Self.inlined(text, files: files)
        } catch {
            restoreDraft(text: text, images: images, files: files, error: error)
            return
        }
        // A busy or away gateway makes the message wait, not fail: the session and the run are
        // asked for again until it answers, the run under one `Idempotency-Key`, so it starts once
        // (`SendFailure.overHTTP`). A picture goes over a stream Hermes doesn't dedupe: not again.
        let idempotencyKey = UUID().uuidString
        // The same body each time: Hermes dedupes on the key and the body together.
        let runModel = model
        let runEffort = reasoningEffort
        modelFollow.sent(runModel, effort: ChatModelFollow.Effort(runEffort))
        var attempt = 0
        var remembered = false
        // A POST that may have reached Hermes (in flight, or its answer lost): Stop can't give the
        // message back then, as Hermes may run it under the key.
        var postInFlight = false
        var mayHaveRun = false
        // The run whose end was heard: forgotten once the turn has settled from the stored chat, so a
        // relaunch before that still asks it (`askUnheardRun`).
        var heardRun: String?
        defer { if let heardRun { forgetRun(heardRun) } }
        do {
            while true {
                do {
                    let sessionID = try await ensureSession(client: client, workspace: workspace)
                    if attempt == 0 { await prepareInAppBrowser(.apiServer(sessionID: sessionID)) }
                    if !remembered, !images.isEmpty, let key = stableKey {
                        workspace.imageStore.remember(images, conversation: key, text: text)
                        remembered = true
                    }
                    waitingChatLeft()
                    if images.isEmpty {
                        postInFlight = true
                        let runID = try await client.startRun(
                            sessionID: sessionID,
                            input: input,
                            model: runModel,
                            reasoningEffort: runEffort,
                            idempotencyKey: idempotencyKey
                        )
                        endDelivery()
                        confirmHandTypedPrompt(submissionID: messageID.uuidString)
                        apply(.runStarted(runID: runID))
                        // Kept until its end is heard: a relaunch meanwhile asks it how it stands.
                        keptTurn.runID = runID
                        watchQueuedRun(runID, client: client)
                        try await follow(runID: runID, client: client)
                        heardRun = runID
                    } else {
                        try await streamChat(sessionID: sessionID, text: input, images: images, client: client)
                    }
                    break
                } catch where live?.runID == nil && images.isEmpty && !Task.isCancelled && SendFailure.overHTTP(error) == .sendAgain {
                    if postInFlight, !Self.neverReached(error) { mayHaveRun = true }
                    postInFlight = false
                    attempt += 1
                    markWaiting()
                    try await Task.sleep(for: SendFailure.pause(before: attempt))
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled, live?.runID == nil, mayHaveRun || postInFlight {
                // Stopped while a send that may have reached Hermes was being asked for again: it may
                // run there under its key, so it isn't given back to send twice. The chat says how it went.
                failureIsRetryable = false
                live?.markFailed(String(localized: "Stopped before Hermes answered. It may still have this message: reload to see."))
                endDelivery()
                await finishTurn { try await self.fetchLatest($0) }
                return
            }
            if live?.runID == nil, SendFailure.overHTTP(error) != .mayHaveArrived {
                // Nothing started on the server; give the message back to the composer.
                discardHandTypedPrompt(submissionID: messageID.uuidString)
                restoreDraft(text: text, images: images, files: files, error: error)
                return
            }
            if error is CancellationError {
                live?.markStopped()
            } else if live?.runID == nil {
                // Hermes had a send with this key already: the chat says how it went, never a retry.
                failureIsRetryable = false
                live?.markFailed(String(localized: "Couldn't tell whether Hermes got this message. Reload to see."))
            } else {
                live?.markFailed((error as? HermesError)?.errorDescription ?? error.localizedDescription)
            }
        }
        endDelivery() // a stream that ended with no event never said
        await finishTurn { try await self.fetchLatest($0) }
    }

    /// A run Hermes queued behind another turn in the chat answers `started` and sends nothing until
    /// it runs: only its status says it waits (`RunStatus.isQueued`). Asked every 2 s until it runs.
    private func watchQueuedRun(_ runID: String, client: HermesClient) {
        queuedRunWatch?.cancel()
        queuedRunWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.live?.runID == runID, self.isWorking else { break }
                guard let status = try? await client.runStatus(runID: runID) else { break }
                if status.isQueued != self.runWaitsInQueue { self.runWaitsInQueue = status.isQueued }
                if !status.isQueued { break }
                try? await Task.sleep(for: .seconds(2))
            }
            if self?.runWaitsInQueue == true { self?.runWaitsInQueue = false }
        }
    }

    /// While the run's events are quiet, its status is read now and then (`RunStatusWatch`): a
    /// gateway that lists a question only there (`pending_controls`) still gets its card, and a card
    /// answered on another device or expired goes (`docs/quick-actions.md` §3).
    private func watchRunStatus(runID: String, client: HermesClient) {
        runStatusWatch?.cancel()
        runStatusWatch = Task { [weak self] in
            var read: Date?
            var pause: TimeInterval = 1
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(min(max(pause, 0.25), RunStatusWatch.longestSleep)))
                guard let self, !Task.isCancelled, let live = self.live, live.runID == runID, !live.isFinished else { return }
                let now = Date.now
                pause = RunStatusWatch.pause(now: now, heard: self.lastRunEventAt, read: read,
                                             askingStep: RunStatusWatch.asks(live.turn),
                                             cardUp: self.runQuestions.isAsking(in: runID))
                guard pause == 0 else { continue }
                read = now
                pause = RunStatusWatch.longestSleep
                guard let status = try? await client.runStatus(runID: runID), !Task.isCancelled, self.live?.runID == runID else { continue }
                self.applyRunQuestions(status, runID: runID, readAt: now)
                // The run ended while its stream said nothing (a connection gone quiet without
                // closing): the stream is let go, and `follow` ends the turn from this status
                // rather than waiting out the stream (`docs/chat.md` §4b).
                if status.isTerminal {
                    self.subscription?.cancel()
                    return
                }
            }
        }
    }

    /// The run's status, read from `readAt`: its questions' cards come and go (`RunQuestions`).
    private func applyRunQuestions(_ status: RunStatus, runID: String, readAt: Date) {
        for change in runQuestions.reconcile(status, runID: runID, readAt: readAt) {
            applyRunQuestion(change)
        }
    }

    private func applyRunQuestion(_ change: RunQuestions.Change) {
        switch change {
        case .show(let request):
            // A card up already comes again when Hermes's event brought its deadline forward.
            if let index = requests.firstIndex(where: { $0.id == request.id }) {
                requests[index].deadline = request.deadline
            } else {
                receive(request)
            }
        case .end(let id, let ending):
            withdrawRequest(id: id, method: "clarify", reason: ending == .timedOut ? "timeout" : "resolved")
        case .drop(let id):
            withdrawRequest(id: id, method: "clarify", reason: nil)
        }
    }

    /// A question a `/v1/runs` turn asks on its events (`clarify.request`), or stopped waiting on.
    private func runQuestionEvent(_ event: TurnEvent) {
        switch event {
        case .questionAsked(let prompt):
            guard let runID = live?.runID, let request = runQuestions.ask(prompt, runID: runID) else { return }
            applyRunQuestion(.show(request))
        case .questionSettled(let id):
            guard let ending = runQuestions.settle(id) else { return }
            applyRunQuestion(.end(id: id, ending))
        default:
            break
        }
    }

    /// A `/v1/runs` turn's approval card going up, or Hermes no longer waiting on one
    /// (`approval.settled`): the card goes, with a line unless it was answered here or the person
    /// is stopping the reply, which ends the prompt with it (the turn says how it ended).
    private func runApprovalEvent(_ event: TurnEvent) {
        switch event {
        case .approvalRequested(let approval) where approval.gatewayRequestID == nil:
            runApprovals.show(approval)
        case .approvalSettled(let id, let generation):
            guard let ending = runApprovals.settle(id, generation: generation), !isStopping,
                  let receipt = Self.withdrawalReceipt(ending == .timedOut ? "timeout" : "resolved") else { return }
            addReceipt(receipt.text, symbol: receipt.symbol)
        default:
            break
        }
    }

    /// A request that certainly never reached the gateway (refused at connect, a name that
    /// couldn't be looked up, no network).
    nonisolated static func neverReached(_ error: any Error) -> Bool {
        switch error {
        case HermesError.unreachable(_, .cannotConnect), HermesError.unreachable(_, .nameNotFound),
             HermesError.unreachable(_, .offline):
            true
        case let error as URLError:
            [.cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .dnsLookupFailed].contains(error.code)
        default:
            false
        }
    }

    private func ensureSession(client: HermesClient, workspace: BotWorkspace) async throws -> String {
        if let sessionID { return sessionID }
        // Under an id chosen here: asked for again, Hermes makes it once (`createSession(id:)`).
        let session = try await client.createSession(id: newSessionID)
        sessionID = session.id
        stableKey = session.stableID
        waitingChatCreated(session.stableID)
        apply(.sessionChanged(session.id))
        workspace.adopt(self, session: session)
        return session.id
    }

    /// Follows a detached run, re-attaching to its event stream whenever it drops.
    ///
    /// A lost connection never fails the turn: the run keeps executing on the gateway,
    /// so this keeps trying (and says "Reconnecting…") until it learns the outcome. Once Hermes has
    /// swept the run's events (`RunFollow`), its status alone is followed, and the live line says so.
    /// - Parameter listening: off for a run joined after a relaunch (`joinUnheardRun`): its events
    ///   would replay what its stored part holds, so its status alone is followed.
    private func follow(runID: String, client: HermesClient, listening: Bool = true) async throws {
        var failures = 0
        var eventsGone = !listening
        while true {
            try Task.checkCancellation()
            let seqBefore = live?.lastSeq
            if !eventsGone {
                lastRunEventAt = .now
                let subscription = Task { @MainActor [weak self] in
                    for try await event in client.runEvents(runID: runID, after: self?.live?.lastSeq) {
                        guard let self else { return }
                        self.connectionNote = nil
                        self.lastRunEventAt = .now
                        self.apply(event.event, seq: event.seq)
                        if self.live?.isFinished == true { return }
                    }
                }
                self.subscription = subscription
                watchRunStatus(runID: runID, client: client)
                defer {
                    runStatusWatch?.cancel()
                    runStatusWatch = nil
                }
                do {
                    try await withTaskCancellationHandler {
                        try await subscription.value
                    } onCancel: {
                        subscription.cancel()
                    }
                } catch {
                    // Transport errors are handled below by asking for the run's status. A 404 says
                    // the events are gone for good, even if the run goes on.
                    if RunFollow.eventsGone(after: error) {
                        eventsGone = true
                        ConnectionLog.logger.notice("chat: Hermes no longer keeps this run's events; following its status")
                    }
                }
                self.subscription = nil
            }
            try Task.checkCancellation() // the whole turn was cancelled
            if live?.isFinished == true { return }
            if live?.lastSeq != seqBefore { failures = 0 }

            // The stream ended early. Reconcile with the run's status.
            let status: Result<RunStatus, any Error>
            let readAt = Date.now
            do {
                status = .success(try await client.runStatus(runID: runID))
            } catch {
                try Task.checkCancellation()
                status = .failure(error)
            }
            switch RunFollow.next(eventsGone: eventsGone, status: status) {
            case .end:
                if case .success(let ended) = status { applyTerminal(ended) }
                return
            case .recover:
                // Hermes keeps a run's status for an hour and not over a restart: nothing runs, and
                // the stored chat says how the turn ended (`TurnRecovery`, `docs/chat.md` §2).
                live?.settleUnheard()
                return
            case .waitForSignIn:
                // The access gateway wants the person to sign in again. The chat's banner says so
                // and offers the sign-in, so this asks nothing more until it's done
                // (`resumeIfNeeded` ends the wait); the run goes on on the gateway meanwhile
                // (`docs/connecting-and-voice.md` §11.10).
                connectionNote = nil
                workspace?.checkConnectionNow()
                skipBackoff = false
                let pause = Task { try await Task.sleep(for: .seconds(3600)) }
                self.backoff = pause
                try? await withTaskCancellationHandler {
                    try await pause.value
                } onCancel: {
                    pause.cancel()
                }
                self.backoff = nil
                skipBackoff = false
                failures = 0
                continue
            case .listen, .watchStatus:
                if case .success(let running) = status {
                    if let approval = running.approval, live?.approval == nil, !runApprovals.isSettled(approval.id) {
                        apply(.approvalRequested(approval))
                    }
                    applyRunQuestions(running, runID: runID, readAt: readAt)
                    if running.isQueued != runWaitsInQueue { runWaitsInQueue = running.isQueued }
                }
            }
            if eventsGone {
                // Nothing more will stream: the run's status, read every few seconds, is the turn's
                // true state, and the stored reply takes over when it ends (`finishTurn`).
                // Waiting on the person, the card says so; queued, the header does (`runWaitsInQueue`).
                connectionNote = live?.approval == nil && !runQuestions.isAsking(in: runID) ? RunFollow.line : nil
                try await Task.sleep(for: .seconds(RunFollow.statusInterval))
                continue
            }

            // A deliberate re-attach (app came back to the foreground) isn't a failure.
            if skipBackoff {
                skipBackoff = false
                continue
            }
            failures += 1
            if failures >= 2 {
                connectionNote = String(localized: "Reconnecting…")
            }
            let delay = min(15, 0.5 * pow(2, Double(failures)))
            let backoff = Task { try await Task.sleep(for: .seconds(delay)) }
            self.backoff = backoff
            try? await withTaskCancellationHandler {
                try await backoff.value
            } onCancel: {
                backoff.cancel()
            }
            self.backoff = nil
        }
    }

    /// Streams a multimodal turn. On this transport a dropped connection ends the turn.
    private func streamChat(sessionID: String, text: String, images: [ImageAttachment], client: HermesClient) async throws {
        let stream = client.streamChat(
            sessionID: sessionID,
            text: text,
            imageDataURLs: images.map(\.dataURL),
            model: model,
            reasoningEffort: reasoningEffort
        )
        do {
            for try await event in stream {
                endDelivery()
                apply(event.event, seq: event.seq)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The connection dropped; the run may still have finished. Ask before giving up.
            guard let runID = live?.runID, let status = try? await client.runStatus(runID: runID), status.isTerminal else {
                throw error
            }
            applyTerminal(status)
        }
        // A cancelled consumer ends the loop without throwing.
        if Task.isCancelled {
            live?.markStopped()
            return
        }
        if live?.isFinished == false, let runID = live?.runID, let status = try? await client.runStatus(runID: runID), status.isTerminal {
            applyTerminal(status)
        }
        if live?.isFinished == false {
            live?.markFailed(String(localized: "The connection closed before Hermes finished."))
        }
    }

    /// A turn kept as still working after it ended with nothing in it (`finishTurn`): the chat is
    /// read again every 5 s until the stored reply takes its place. After 3 minutes without one,
    /// it says so, with Reload, and keeps looking a while longer (`recoverSoon`).
    private func awaitStoredReply() {
        storedReplyWait?.cancel()
        storedReplyWait = Task { [weak self] in
            for _ in 0..<36 {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                // Handed over, or a turn runs here again (it took the waiting turn's place).
                guard self.heldOver != nil, self.live == nil else { return }
                if !self.isFetching, !self.isFinishing { self.reload() }
            }
            guard let self, !Task.isCancelled, self.heldOver != nil, self.live == nil else { return }
            self.stopWaitingForReply()
        }
    }

    private func stopWaitingForReply() {
        guard let held = heldOver, var turn = held.reply, turn.isWorking else { return }
        let message = String(localized: "Hermes hasn't answered this here yet. Reload to see whether it has.")
        turn.state = .failed(message)
        turn.finishedAt = .now
        heldOver?.shown = Array(held.shown.dropLast()) + [.assistant(turn)]
        if let index = items.lastIndex(where: { $0.id == turn.id }) { items[index] = .assistant(turn) }
        failureIsRetryable = false
        turnError = TurnFailure(message: message, canRetry: false)
        recoverSoon()
    }

    /// A turn that never heard how it ended (`LiveTurn.settleUnheard`: Hermes reaped the session
    /// while the socket was down, a run's status is gone) and whose stored rows weren't whole at its
    /// end: the app finds out by itself (`TurnRecovery`, `docs/chat.md` §2). It keeps its last state
    /// meanwhile, with nothing new moving, and looks again after 1, 2, 4, 8 and 15 s: a turn running
    /// again carries on in its place, stored whole its rows take over, still partway it ended there
    /// ("Stopped"). Only when no look could read the chat, or Hermes says it's gone, does the turn say
    /// it lost track, and why, with Reload.
    private func recoverHeldTurn(after found: TurnRecovery.Look, since unheardAt: Date) {
        storedReplyWait?.cancel()
        storedReplyWait = Task { [weak self] in
            var recovery = TurnRecovery()
            var step = recovery.next(after: found, elapsed: Date.now.timeIntervalSince(unheardAt))
            while case .wait(let seconds) = step {
                try? await Task.sleep(for: .seconds(seconds))
                guard let self, !Task.isCancelled, self.heldOver?.endUnheard == true else { return }
                // Another turn started here: this one is over, as far as Hermes stored it.
                guard self.live == nil else {
                    self.settleHeldTurn()
                    return
                }
                let look = await self.lookAtHeldTurn(within: TurnRecovery.timeout(elapsed: Date.now.timeIntervalSince(unheardAt)))
                step = recovery.next(after: look, elapsed: Date.now.timeIntervalSince(unheardAt))
                LoadTrace.mark(self.stableKey ?? "?", "recovering a turn: look \(recovery.looks), \(step)")
            }
            guard let self, !Task.isCancelled, self.heldOver?.endUnheard == true, self.live == nil else { return }
            switch step {
            case .settle: self.settleHeldTurn()
            case .lost(let reason): self.loseHeldTurn(reason)
            case .follow, .handOver, .wait: break
            }
        }
    }

    /// One look at Hermes for a turn being recovered: the stored chat read and applied (whole, its
    /// rows take over in `rebuild`), and over the gateway the chat attached again when it isn't (a
    /// turn running carries on in its place, `reopenHeldTurn`).
    private func lookAtHeldTurn(within limit: TimeInterval) async -> TurnRecovery.Look {
        guard let sessionID else { return .gone }
        do {
            let read = beginHistoryRead()
            let fetchGeneration = rowsGeneration
            let page = try await fetchLatest(sessionID, within: limit)
            guard heldOver != nil, live == nil else { return live == nil ? .stored : .running }
            await applyLoaded(page, startedAt: fetchGeneration, read: read)
        } catch {
            return TurnRecovery.look(after: error)
        }
        if heldOver == nil { return .stored }
        if usesGateway, runtimeSessionID == nil, gatewayRoster?.isConnected == true {
            _ = await attachGatewayChat()
        }
        if live != nil { return .running }
        return heldOver == nil ? .stored : .partway
    }

    /// The turn being recovered ended where Hermes stored it (`AssistantTurn.endedPartway`). It stays
    /// held as that: should the rest be stored after all, the stored rows still take over. A turn
    /// running on the chat later is another one.
    private func settleHeldTurn() {
        guard let held = heldOver, let reply = held.reply, reply.isWorking,
              let index = items.lastIndex(where: { $0.id == reply.id }),
              case .assistant(let placed) = items[index] else { return }
        let settled = placed.endedPartway(cutOff: held.cutOff, messages: rawMessages)
        heldOver?.shown = Array(held.shown.dropLast()) + [.assistant(settled)]
        heldOver?.endUnheard = false
        animateRows { items[index] = .assistant(settled) }
        keepStoppedMark(settled.state, rows: rawMessages)
        announceSettledTurn()
    }

    /// The turn being recovered: the app couldn't find out how it ended, and says why
    /// (`turnHeaderLost`); Reload asks again (`reloadLostTurn`).
    private func loseHeldTurn(_ reason: LostTurn) {
        guard let held = heldOver, let reply = held.reply,
              let index = items.lastIndex(where: { $0.id == reply.id }),
              case .assistant(let placed) = items[index] else { return }
        let lost = placed.lost(reason)
        heldOver?.shown = Array(held.shown.dropLast()) + [.assistant(lost)]
        animateRows { items[index] = .assistant(lost) }
        failureIsRetryable = false
        turnError = TurnFailure(message: reason.line, canRetry: false)
        announceSettledTurn(lost: true)
    }

    /// The person's Reload on a turn the app lost track of, once the chat is read. Stored whole, it
    /// has handed over to its rows already (`rebuild`); still partway, the session said it's idle,
    /// so nothing more is coming and it ended there (`AssistantTurn.settledAfterLoss`). It stays
    /// held as that: should the rest be stored after all, the stored rows still take over. The
    /// chat's own reads never settle it, as a busy database's late reply is still on its way.
    private func settleLostTurn() {
        guard settlesLostTurn else { return }
        settlesLostTurn = false
        guard let held = heldOver, let reply = held.reply,
              let index = items.lastIndex(where: { $0.id == reply.id }),
              case .assistant(let placed) = items[index],
              let settled = placed.settledAfterLoss(cutOff: held.cutOff, messages: rawMessages) else { return }
        // As placed: with the steps Hermes stored when they went further than what it heard.
        heldOver?.shown = Array(held.shown.dropLast()) + [.assistant(settled)]
        animateRows { items[index] = .assistant(settled) }
        heldOver?.endUnheard = false
        if let failure = turnError, LostTurn(line: failure.message) != nil { turnError = nil }
        keepStoppedMark(settled.state, rows: rawMessages)
        announceSettledTurn()
    }

    /// A turn that ended without finishing, and whose stored rows stop partway, ended there: kept so
    /// on the device (`midTurnEndedAt`), so a relaunch shows it ended rather than drawing those rows
    /// as a turn still working (`TranscriptBuilder.stoppedMark`).
    private func keepStoppedMark(_ state: AssistantTurn.State, rows: [SessionMessage]) {
        guard let mark = TranscriptBuilder.stoppedMark(endedAs: state, messages: rows) else { return }
        midTurnEndedAt = mark
    }

    /// A turn held on screen that the turn now running here continues: one kept as still working
    /// (the same one, come back, or the next), and one that never heard how it ended (it lost its
    /// run, or couldn't re-attach): a turn running on the chat now is that one, carrying on in its
    /// place rather than below a copy of itself saying it was lost. Its error card goes with it.
    private func reopenHeldTurn() {
        storedReplyWait?.cancel()
        guard let held = heldOver, var turn = held.reply, turn.isWorking || held.endUnheard,
              let index = items.lastIndex(where: { $0.id == turn.id }) else { return }
        heldOver?.shown = Array(held.shown.dropLast())
        // One kept as still working because it waits for its reply goes: the turn running is the
        // next. One being recovered (`recoverHeldTurn`) is the turn running.
        guard !turn.isWorking || held.endUnheard, index == items.indices.last else {
            items.remove(at: index)
            return
        }
        // It carries on live (`LiveTurn.joining`).
        turn.state = .streaming
        turn.finishedAt = nil
        items[index] = .assistant(turn)
        if turnError?.canRetry == false { turnError = nil }
        recoveryTask?.cancel()
    }

    private func applyTerminal(_ status: RunStatus) {
        switch status.status {
        case "completed":
            apply(.completed(output: status.output, usage: status.usage, runtime: status.runtime))
        case "cancelled":
            apply(.cancelled)
        case "interrupted":
            apply(.interrupted(status.error))
        default:
            apply(.failed(status.error))
        }
    }

    private func apply(_ event: TurnEvent, seq: Int? = nil) {
        // The card is the step: the widget tool's own steps never show (`docs/widgets.md` §2).
        if widgetToolEvent(event) { return }
        runQuestionEvent(event)
        runApprovalEvent(event)
        trackSteers(event)
        applyToLive(SequencedTurnEvent(seq: seq, event: event))
    }

    /// Streamed words go into the turn at once, but the transcript hears of them at most 15 times
    /// a second: a reply streams in tens of pieces a second, and redrawing it for each one was a
    /// tenth of the Mac's main thread while it wrote (`docs/chat.md` §3). The new words fade in
    /// along the line either way. Anything else that changes the turn redraws it at once.
    private func applyToLive(_ event: SequencedTurnEvent) {
        guard case .textDelta = event.event, liveStorage?.turn.state == .streaming else {
            live?.apply(event)
            return
        }
        liveStorage?.apply(event)
        liveVersion &+= 1
        // `.textDelta` on a streaming turn only appends to `pendingText` and clears `status` /
        // `isCompacting` (`LiveTurn.apply`). Steps, edits, changes, outline, plan, approval, id
        // and finish state cannot move here, so sync only what can change instead of running full
        // `syncDerivedState()` (which recomputes `TurnFileEdits.paths`, `TurnChanges.of`, outline
        // and plan on every token).
        if isResting { isResting = false }
        if !isReplying, liveStorage?.pendingText.isEmpty == false { isReplying = true }
        let status = connectionNote ?? liveStorage?.status
        if status != liveStatus { liveStatus = status }
        guard wordsRedraw == nil else { return }
        wordsRedraw = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(66))
            guard let self, !Task.isCancelled else { return }
            wordsRedraw = nil
            withMutation(keyPath: \.live) {}
        }
    }

    /// Resolves which session a finishing turn may adopt and reconcile, ensuring an older turn
    /// never overwrites a newer canonical or switched session identity.
    private func resolveFinishedTurnSession(_ finished: LiveTurn) -> (fetchID: String?, reloadCanonical: Bool) {
        let canonicalBotSessionID = botName.flatMap { roster?.bot(named: $0)?.canonicalSession?.resolvedID }
        let finishedBelongsToStaleBotSession = canonicalBotSessionID != nil
            && finished.sessionID != nil
            && finished.sessionID != canonicalBotSessionID
        if let newID = finished.sessionID, newID != sessionID {
            if !finishedBelongsToStaleBotSession && (sessionID == nil || finished.didChangeSession) {
                sessionID = newID
                if finished.didChangeSession {
                    rowsSessionID = newID
                }
            } else {
                return (fetchID: nil, reloadCanonical: true)
            }
        }
        if finishedBelongsToStaleBotSession {
            runtimeSessionID = nil
            return (fetchID: nil, reloadCanonical: true)
        }
        return (fetchID: sessionID, reloadCanonical: false)
    }

    /// Whether `finished` has been superseded by a newer Bot Chat canonical session (or a different
    /// session identity) during `finishTurn`'s async awaits.
    private func isFinishedTurnSuperseded(_ finished: LiveTurn, fetchID: String) -> Bool {
        if let botName,
           let canonical = roster?.bot(named: botName)?.canonicalSession?.resolvedID,
           canonical != fetchID {
            return true
        }
        if let current = sessionID, current != fetchID {
            return true
        }
        return false
    }

    private func finishTurn(fetch: @escaping (String) async throws -> SessionTranscript) async {
        let wasStopping = isStopping
        isStopping = false
        connectionNote = nil
        settleFallback?.cancel()
        guard let finished = live else { return }
        // Skills shows a skill Hermes wrote here without a refresh (docs/bots-groups-skills.md §3).
        if !finished.turn.createdSkills.isEmpty { workspace?.skillsChanged() }
        // A question the turn asked goes with it; the turn says how it ended.
        for id in runQuestions.endAll() { applyRunQuestion(.drop(id: id)) }
        runApprovals.endAll()
        let finishing = UUID()
        finishingTurn = finishing
        isFinishing = true
        var shouldReloadCanonical = false
        var completedOwnership = false
        func stillOwnsTurn() -> Bool {
            finishingTurn == finishing && live?.turn.id == finished.turn.id
        }
        defer {
            if finishingTurn == finishing {
                finishingTurn = nil
                isFinishing = false
                if completedOwnership {
                    if shouldReloadCanonical {
                        nextTurn = NextTurnHold()
                        pendingRemoteTurn = nil
                        if !isTornDown {
                            reload(attaching: true)
                        }
                    } else {
                        // The turn Hermes started as this one ended (a carried-over steer, its queue) shows now.
                        releaseNextTurn()
                        beginPendingRemoteTurn()
                    }
                }
            }
        }
        let turnSession = resolveFinishedTurnSession(finished)
        shouldReloadCanonical = turnSession.reloadCanonical
        if case .failed(let message) = finished.turn.state {
            turnError = TurnFailure(message: message, canRetry: failureIsRetryable, provider: finished.turn.providerProblem)
        }
        let stoppedByUser = wasStopping || finished.turn.state == .stopped
        let waitsForReply = !stoppedByUser && finished.turn.endedEmpty
        heldOver = nil // a turn before this one that never got its stored rows: too late to match
        heldReceipts = [] // its answers go with it
        settlesLostTurn = false // a Reload asked for that turn, never for this one
        storedReplyWait?.cancel()
        // What was on screen, in order, to hand its identities to the stored rows.
        let shownRows = (shownPendingUser.map { [TranscriptItem.user($0)] } ?? []) + redirectedParts + [.assistant(finished.turn)]
        if !isRemoteTurn, let pendingUser, let quote = turnQuote, pendingUser.text == quote.text {
            QuoteMemory.bind(message: quote.text, passages: quote.passages, rowID: finished.persisted?.userRowID, chat: inboxKey)
        }
        // Hermes can write the turn's rows a moment after it says the turn ended. A transcript
        // without them would swap your message for its stored copy as a new row (it left and came
        // back) and drop the reply: ask again for up to about 2 s, then keep what's on screen.
        let newestBefore = turnBaseline?.turnID == finished.turn.id ? turnBaseline?.newest : newestBeforeTurn
        let rowsBefore = turnBaseline?.turnID == finished.turn.id ? turnBaseline?.rows : nil
        turnBaseline = nil
        var transcript: SessionTranscript?
        // Folded off the main thread, the reply's Markdown parsed ahead: the swap below is then
        // only the swap, not a whole chat built in one frame as the reply ends.
        var prepared: (page: FoldedPage, items: [TranscriptItem])?
        // What these reads found, for a turn that never heard its end (`TurnRecovery`): once one read
        // the chat stopping partway, that's known, whatever the next ones say. Its reads end within
        // the recovery's minute, however slow the backend is.
        var found = TurnRecovery.Look.unreachable
        let unheardAt = Date.now
        // The newest rows these reads found, whole or not (`keepStoppedMark`).
        var newestRows: [SessionMessage]?
        if let fetchID = turnSession.fetchID {
            for wait in [0, 500, 1500] {
                if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
                guard stillOwnsTurn() else { return }
                if isFinishedTurnSuperseded(finished, fetchID: fetchID) {
                    shouldReloadCanonical = true
                    runtimeSessionID = nil
                    break
                }
                // Fetch in an unstructured task: a turn that ended by cancellation must still reconcile.
                let fetched: SessionTranscript
                do {
                    let limit = finished.endedUnheard ? TurnRecovery.timeout(elapsed: Date.now.timeIntervalSince(unheardAt)) : nil
                    fetched = try await Task(operation: {
                        if let limit { return try await self.fetchLatest(fetchID, within: limit) }
                        return try await fetch(fetchID)
                    }).value
                } catch {
                    guard stillOwnsTurn() else { return }
                    if isFinishedTurnSuperseded(finished, fetchID: fetchID) {
                        shouldReloadCanonical = true
                        runtimeSessionID = nil
                        break
                    }
                    if found != .partway { found = TurnRecovery.look(after: error) }
                    continue
                }
                guard stillOwnsTurn() else { return }
                if isFinishedTurnSuperseded(finished, fetchID: fetchID) {
                    shouldReloadCanonical = true
                    runtimeSessionID = nil
                    break
                }
                found = .partway
                newestRows = fetched.messages
                // By the rows Hermes said it stored the turn in, when it said; else a reply after its message.
                guard TranscriptBuilder.holdsTurn(fetched.messages, after: newestBefore, persisted: finished.persisted,
                                                  stopped: stoppedByUser) else { continue }
                transcript = fetched
                let initialPage = fold(fetched)
                if stillOwnsTurn(), initialPage.changed {
                    let generation = rowsGeneration
                    let items = await Self.prepare(initialPage.messages, hasEarlier: initialPage.hasEarlier, hidesSilence: botName != nil)
                    await preloadImages(for: items)
                    guard stillOwnsTurn() else { return }
                    if isFinishedTurnSuperseded(finished, fetchID: fetchID) {
                        shouldReloadCanonical = true
                        runtimeSessionID = nil
                        transcript = nil
                        prepared = nil
                        break
                    }
                    // A page loaded above meanwhile: put this page after it rather than drop it.
                    if generation == rowsGeneration {
                        prepared = (initialPage, items)
                    } else {
                        let remerged = fold(fetched)
                        if remerged.changed {
                            let rebuilt = await Self.prepare(remerged.messages, hasEarlier: remerged.hasEarlier, hidesSilence: botName != nil)
                            await preloadImages(for: rebuilt)
                            guard stillOwnsTurn() else { return }
                            if isFinishedTurnSuperseded(finished, fetchID: fetchID) {
                                shouldReloadCanonical = true
                                runtimeSessionID = nil
                                transcript = nil
                                prepared = nil
                                break
                            }
                            prepared = (remerged, rebuilt)
                        } else {
                            prepared = (remerged, self.items)
                        }
                    }
                }
                break
            }
            guard stillOwnsTurn() else { return }
            if isFinishedTurnSuperseded(finished, fetchID: fetchID) {
                shouldReloadCanonical = true
                runtimeSessionID = nil
                transcript = nil
                prepared = nil
            }
        }
        guard stillOwnsTurn(), let ending = live else { return }
        completedOwnership = true
        // The stored rows take over from the live ones in place (same identities), in one
        // animated step: the reply's actions fade in where it ends instead of shoving it up.
        animateRows {
            if let transcript {
                // What was on screen before the stored rows came: older rows, never this turn's.
                var existing: Set<String> = []
                if let prepared {
                    commitPage(transcript, prepared.page)
                    if prepared.page.changed {
                        existing = Set(items.map(\.id))
                        rebuild(from: prepared.page.messages, built: prepared.items)
                        saveCache()
                    }
                } else {
                    commitPage(transcript, fold(transcript))
                }
                handOverIdentity(shown: shownRows, existing: existing, before: rowsBefore, persisted: finished.persisted)
                needsReconcile = false
                // As it is now: what came after its end (Hermes's self-review) goes along.
                carryOverExtras(from: ending.turn, persisted: finished.persisted, stopped: finished.turn.state == .stopped)
            } else if !shouldReloadCanonical {
                // Couldn't reach the server, or it hasn't written the turn yet: keep what streamed
                // in, in its stored rows' place (`TurnPlacement`), and read the chat again until
                // they're whole (`awaitStoredReply`). A turn that ended with nothing in it stays a
                // turn still working, never an empty space under the message; one that never heard
                // how it ended stays as it last was while the app finds out (`LiveTurn.heldTurn`,
                // `recoverHeldTurn`).
                var held = shownRows
                if let last = held.indices.last, case .assistant(var turn) = held[last] {
                    turn = ending.heldTurn
                    if waitsForReply {
                        turn.state = .streaming
                        turn.finishedAt = nil
                    }
                    held[last] = .assistant(turn)
                }
                // Failed without knowing how it ended ("Couldn't reconnect…"): the same, for a turn running again.
                var uncertain = finished.endedUnheard
                if case .failed = finished.turn.state, !failureIsRetryable { uncertain = true }
                heldOver = HeldTurn(shown: held, after: newestBefore, before: rowsBefore, persisted: finished.persisted,
                                     endUnheard: uncertain, cutOff: finished.cutOff)
                heldReceipts = turnReceipts
                turnReceipts = []
                items = TurnPlacement.place(held, userRowID: finished.persisted?.userRowID, after: newestBefore, in: items, messages: rawMessages) + heldReceipts
                needsReconcile = true
            }
            pendingUser = nil
            redirectedParts = []
            live = nil
            settleSteers(stopped: stoppedByUser, after: newestBefore, readLive: transcript == nil ? [] : (shownRows.flatMap { row -> [SteerNote] in
                if case .assistant(let turn) = row { turn.steers } else { [] }
            }))
        }
        // Its end was heard (Hermes said it, or the person stopped it), not guessed.
        if !shouldReloadCanonical, !finished.endedUnheard, failureIsRetryable || finished.turn.state == .stopped {
            keepStoppedMark(finished.turn.state, rows: newestRows ?? rawMessages)
        }
        loadState = .loaded
        completedTurns += 1
        if transcript != nil { announceSettledTurn() }
        if workspace?.currentConversation === self { ChatSounds.play(.received) }
        LoadTrace.mark(stableKey ?? "?", "turn end: \(shownRows.filter { id in items.contains { displayID(for: $0) == id.id } }.count)/\(shownRows.count) rows kept their identity\(transcript == nil ? ", held for a later load" : "")")
        if transcript == nil, !shouldReloadCanonical, sessionID != nil {
            if finished.endedUnheard {
                recoverHeldTurn(after: found, since: unheardAt)
            } else {
                awaitStoredReply()
            }
        }
        if let botName {
            seenActivity = .now
            seenChat = nil // the next roster read describes this turn
            roster?.turnFinished(in: botName)
        } else {
            workspace?.turnFinished(in: self)
        }
        if !queue.isEmpty, !shouldReloadCanonical {
            // Stop leaves the queue for a Send, unless one was pressed since.
            if stoppedByUser { queuePaused = !sendsAfterStop }
            Task { @MainActor in
                // After the gateway has settled the turn.
                try? await Task.sleep(for: .milliseconds(300))
                self.drainQueueIfIdle()
            }
        }
    }

    /// The turn an attach found running while the last one finished (`RemoteTurnAttach`): its
    /// events may never have come (the attach itself was the first the app heard of it), so it
    /// starts here and asks the live session for what it has so far.
    private func beginPendingRemoteTurn() {
        guard let pending = pendingRemoteTurn else { return }
        pendingRemoteTurn = nil
        let shown = RemoteTurnAttach.Shown(liveFinished: live?.isFinished, isFinishing: isFinishing)
        guard RemoteTurnAttach.showsRememberedTurn(remembered: true, shown: shown) else { return }
        beginRemoteTurn(startedAt: pending.startedAt, continuingStored: pending.continuingStored)
        Task { await readRemoteTurn() }
    }

    /// The stored transcript keeps no inline diffs, full outputs, plan updates, usage or
    /// warnings; carry them over from the live turn that just finished.
    /// - Parameter heldID: the turn was held on screen under this id (`heldOver`): its stored copy
    ///   is the row that took its identity, and what it gathered meanwhile (a review) goes along.
    private func carryOverExtras(from live: AssistantTurn, persisted: PersistedTurn?,
                                 heldAs heldID: String? = nil, stopped: Bool = false) {
        let rows = items[storedTurnRange(persisted)]
        let handedOver = heldID.flatMap { id in rows.lastIndex { rowAliases[$0.id] == id } }
        guard let index = handedOver ?? rows.lastIndex(where: { if case .assistant = $0 { true } else { false } }),
              case .assistant(let turn) = rows[index]
        else { return }
        var overlay = turnOverlays[turn.id] ?? TurnOverlay()
        if let heldID, let gathered = turnOverlays.removeValue(forKey: heldID) {
            overlay.review = overlay.review ?? gathered.review
        }
        overlay.review = overlay.review ?? live.review
        if overlay.plan.isEmpty { overlay.plan = live.plan }
        overlay.usage = overlay.usage ?? live.usage
        overlay.models = overlay.models ?? live.models
        if (stopped || live.state == .stopped), !rows[index...].contains(where: { if case .user = $0 { true } else { false } }) {
            overlay.stopped = true
        }
        // A warning belongs on the opening part of a split reply, even when the next turn is visible.
        if let warning = live.warning, let sent = rows[..<index].lastIndex(where: {
            if case .user(let entry) = $0 { !entry.isSteer && entry.isFromPerson } else { false }
        }), let first = rows[(sent + 1)..<index].first(where: { if case .assistant = $0 { true } else { false } }),
           case .assistant(let opening) = first {
            turnOverlays[opening.id, default: TurnOverlay()].warning = warning
        } else {
            overlay.warning = overlay.warning ?? live.warning
        }
        turnOverlays[turn.id] = overlay
        for step in live.steps {
            guard case .tool(let tool) = step, let id = tool.callID,
                  tool.diff != nil || tool.output != nil || tool.risk != nil else { continue }
            if toolOverlays[id] == nil { toolOverlayOrder.append(id) }
            let output = tool.output.map { $0.utf8.count > Self.maxOverlayOutput ? String($0.suffix(Self.maxOverlayOutput)) : $0 }
            toolOverlays[id] = ToolOverlay(diff: tool.diff, output: output, risk: tool.risk)
        }
        if toolOverlayOrder.count > Self.maxToolOverlays {
            for id in toolOverlayOrder.prefix(toolOverlayOrder.count - Self.maxToolOverlays) { toolOverlays[id] = nil }
            toolOverlayOrder.removeFirst(toolOverlayOrder.count - Self.maxToolOverlays)
        }
        applyOverlays()
    }

    /// Puts what only live turns knew back on the stored rows (`turnOverlays`, `toolOverlays`).
    private func applyOverlays() {
        guard !turnOverlays.isEmpty || !toolOverlays.isEmpty else { return }
        // Changed rows go in at once: each write to `items` works out everything derived from it.
        var updated = items
        var changed = false
        for index in updated.indices {
            guard case .assistant(var turn) = updated[index] else { continue }
            let original = turn
            if let overlay = turnOverlays[turn.id] {
                if turn.plan.isEmpty { turn.plan = overlay.plan }
                turn.usage = turn.usage ?? overlay.usage
                turn.models = turn.models ?? overlay.models
                turn.warning = turn.warning ?? overlay.warning
                turn.review = turn.review ?? overlay.review
                if overlay.stopped {
                    turn.state = .stopped
                    turn.steps = turn.steps.map { step in
                        guard case .tool(var tool) = step, tool.result == nil else { return step }
                        tool.status = .failed
                        return .tool(tool)
                    }
                }
            }
            let overlaid = !toolOverlays.isEmpty && turn.steps.contains { step in
                if case .tool(let tool) = step, let id = tool.callID { toolOverlays[id] != nil } else { false }
            }
            if overlaid {
                turn.steps = turn.steps.map { step in
                    guard case .tool(var tool) = step, let id = tool.callID, let overlay = toolOverlays[id] else { return step }
                    tool.diff = tool.diff ?? overlay.diff
                    tool.output = tool.output ?? overlay.output
                    tool.risk = tool.risk ?? overlay.risk
                    return .tool(tool)
                }
            }
            if turn != original {
                updated[index] = .assistant(turn)
                changed = true
            }
        }
        if changed { items = updated }
    }

    // MARK: Delivery (docs/chat.md §4)

    /// The message just shown sets off (`delivery`). A quick gateway takes it before anything
    /// shows; after half a second it says "Sending…" (a big upload to a healthy Mac stays there),
    /// and "Waiting for <Mac>…" once the gateway is away or busy, or 10 s have gone without it.
    private func beginDelivery(_ message: QueuedFollowUp) {
        deliveryWatch?.cancel()
        delivery = .sending
        outgoingIsKept = false
        outgoing = OutboxItem(message: message, sentAt: .now, knownNewestID: SessionTranscript.newestID(rawMessages))
        if sessionID == nil, !isBotChat, waitingChat == nil {
            waitingChat = WaitingChat(title: message.line, model: model, effort: reasoningEffort,
                                      projectID: nil, profile: newChatProfile, requestedID: newSessionID)
        }
        deliveryWatch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, self.delivery == .sending else { return }
            self.deliveryNote = .sending
            var waited = 0.5
            while !Task.isCancelled, self.delivery == .sending {
                // A switch Hermes asked about is the person deciding, not the gateway: the bubble
                // stays sending for as long as the answer takes (`docs/sessions-and-models.md` §4.1).
                if self.isAwaitingModelConfirmation {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                if self.gatewayAwayOrBusy || waited >= 10 {
                    self.markWaiting()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
                // A long recording takes the gateway a while to transcribe: that's not waiting.
                if !self.isTranscribingVoice { waited += 1 }
            }
        }
    }

    /// The gateway this message goes to can't take it now: its socket is away, or it's busy.
    private var gatewayAwayOrBusy: Bool {
        if turnUsesGateway, let roster = gatewayRoster {
            return !roster.isConnected || roster.isBusy || workspace?.isBusy == true
        }
        return workspace?.isBusy == true || workspace?.connection.isFailed == true
    }

    /// Hermes can't take it yet: the gateway is busy, or away. Kept on the device from now on, so
    /// quitting the app loses nothing (`settleOutbox` looks for it after a relaunch).
    private func markWaiting() {
        guard delivery != nil, delivery != .waiting else { return }
        delivery = .waiting
        deliveryNote = .waiting
        keepWaitingChat()
        saveOutbox()
        ConnectionLog.logger.notice("chat: a message waits for the gateway (away: \(self.gatewayRoster.map { !$0.isConnected } ?? false, privacy: .public), busy: \(self.gatewayAwayOrBusy, privacy: .public))")
    }

    /// Hermes has the message (`prompt.submit` answered, the run started, its turn's first event),
    /// or it went back to the person or the queue: either way it's no longer on its way.
    private func endDelivery() {
        guard delivery != nil || outgoing != nil else { return }
        deliveryWatch?.cancel()
        deliveryWatch = nil
        let wasKept = delivery == .waiting || outgoingIsKept
        if let outgoing {
            ConnectionLog.logger.notice("chat: a message's delivery ended after \(Int(Date.now.timeIntervalSince(outgoing.sentAt) * 1000))ms\(wasKept ? ", having waited" : "", privacy: .public)")
        }
        delivery = nil
        deliveryNote = nil
        outgoing = nil
        outgoingIsKept = false
        if wasKept { saveOutbox() }
        // Hermes has a new chat's first message, or it went back to the person: nothing of it is
        // kept on the device any more.
        if let waitingChat {
            self.waitingChat = nil
            FollowUpQueueStore.save([], key: waitingChat.key)
            workspace?.forgetWaiting(waitingChat)
        }
    }

    // MARK: A new chat's first message (`WaitingChat`)

    /// The id this new chat is asked for under over the API server.
    private var newSessionID: String {
        if let id = waitingChat?.requestedID ?? newChatID { return id }
        let id = WaitingChat.newSessionID()
        newChatID = id
        return id
    }

    /// The message waits: the chat is kept on the device and listed until Hermes has it.
    private func keepWaitingChat() {
        guard let waitingChat, delivery == .waiting else { return }
        workspace?.keepWaiting(waitingChat, in: self)
    }

    /// Hermes made the chat: what was kept under the device's key moves to the chat's own.
    private func waitingChatCreated(_ stored: String) {
        guard var chat = waitingChat else { return }
        let before = chat.outboxKey
        chat.created(stored)
        waitingChat = chat
        let after = chat.outboxKey
        guard before != after else { return }
        if !queue.isEmpty {
            FollowUpQueueStore.save([], key: before)
            FollowUpQueueStore.save(queue, key: after)
        }
        if delivery == .waiting {
            FollowUpQueueStore.saveOutbox([], key: before)
            saveOutbox()
        }
        keepWaitingChat()
    }

    /// The message is going out to Hermes: from now on it may have it, so a relaunch never sends
    /// it again by itself.
    private func waitingChatLeft() {
        guard var chat = waitingChat, let sessionID else { return }
        chat.left(in: sessionID)
        waitingChat = chat
        keepWaitingChat()
    }

    /// A new chat that waited when the app last ran goes again (`WaitingChat.Resume.send`).
    func sendWaiting(_ message: QueuedFollowUp) {
        let passages = openQuoted(message.text, localRowID: "queue-\(message.id)").draft.passages
        start(id: message.id, text: message.text, images: message.images, files: message.files, skills: message.skills, parts: message.parts, quotePassages: passages)
    }

    /// A new chat whose message had gone out when the app last ran (`WaitingChat.Resume.lookFor`):
    /// listed under its record until Hermes lists it (`nil` then), the message looked for once it loads.
    func restoreWaiting(_ chat: WaitingChat?) {
        waitingChat = chat
        if chat != nil { keptFromRelaunch = true }
    }

    /// The person deleted the chat while it waited: nothing more of it goes, and nothing stays.
    func discardWaiting() {
        guard let chat = waitingChat else { return }
        waitingChat = nil
        cancelAll()
        for key in Set([chat.key, chat.outboxKey]) {
            FollowUpQueueStore.save([], key: key)
            FollowUpQueueStore.saveOutbox([], key: key)
        }
    }

    private func saveOutbox() {
        guard let queueKey else { return }
        let keepsOutgoing = delivery == .waiting || outgoingIsKept
        FollowUpQueueStore.saveOutbox(keptFromBefore + (keepsOutgoing ? outgoing.map { [$0] } ?? [] : []), key: queueKey)
    }

    /// After a relaunch, messages the last run kept and never saw taken are looked for in the
    /// stored chat (`SubmitCheck`). One that's there arrived; one that isn't goes to the top of Up
    /// Next, held (`QueuedFollowUp.isHeld`) for the person to send or delete. Never sent again by
    /// itself: Hermes may have it stored in another form (mentions, files, skills), or later.
    private func settleOutbox() {
        guard !keptFromBefore.isEmpty, let sessionID, latestFetchedSessionID == sessionID else { return }
        let kept = keptFromBefore
        var stillPending = kept
        stillPending.removeAll(keepingCapacity: true)
        var missing = stillPending
        for item in kept {
            if SubmitCheck.arrived(item.message.text, sentAt: item.sentAt, knownNewestID: item.knownNewestID, in: rawMessages) {
                continue
            }
            if SubmitCheck.covers(sentAt: item.sentAt, knownNewestID: item.knownNewestID, in: rawMessages, hasEarlier: hasEarlierMessages) {
                missing.append(item)
            } else {
                // History gap above `rawMessages` has not been read down to `item.knownNewestID`:
                // keep the item pending instead of falsely re-queuing a message that may have arrived.
                stillPending.append(item)
            }
        }
        keptFromBefore = stillPending
        if !missing.isEmpty {
            animateRows {
                queue.insert(contentsOf: missing.map { item in
                    var held = item.message
                    held.isHeld = true
                    held.note = .mayHaveArrived
                    return held
                }, at: 0)
            }
            ConnectionLog.logger.notice("chat: \(missing.count) message(s) kept from before a relaunch weren't in the chat; held in Up Next")
        }
        if stillPending.count != kept.count {
            saveOutbox()
        }
    }

    private func restoreDraft(text: String, images: [ImageAttachment], files: [FileAttachment], error: any Error) {
        endDelivery()
        pendingUser = nil
        resetReadingContinuity()
        live = nil
        isStopping = false
        var heldID: UUID?
        if composerDraft.isEmpty, editingQueued == nil, editing == nil {
            // As it was sent: its skills and mentions too.
            if QuotedReply.parse(text)?.comments.contains(where: { !$0.isEmpty }) == true {
                let opened = openQuoted(text)
                let shift = text.utf16.count - opened.message.utf16.count
                draft = opened.message
                replyingTo = opened.draft
                draftReferences = MessageParts.valid((turnParts?.references ?? []).map { var moved = $0; moved.location -= shift; return moved }, in: opened.message)
            } else {
                draft = text
                draftReferences = MessageParts.valid(turnParts?.references ?? [], in: text)
            }
            attachments = images
            self.files = files
            skills = turnSkills
        } else {
            // Something new is in the field (typed while it waited): the message goes to the top
            // of Up Next, held for a Send, rather than being lost.
            var item = sentItem(text: text, images: images, files: files)
            item.isHeld = true
            heldID = item.id
            animateRows { queue.insert(item, at: 0) }
        }
        // A stop pressed before the run started is not an error, and a refusal isn't a failure:
        // it shows in Hermes's words, with Try Again (`refusedBanner`, `docs/chat.md` §4d).
        if let refusal = error as? HermesError, refusal.isRefusal {
            refusedNotice = RefusedNotice(line: refusal.errorDescription ?? "", heldItemID: heldID, offersRetry: refusal.refusalOffersRetry)
        } else if !(error is CancellationError) {
            banner = error as? HermesError ?? .invalidResponse(error.localizedDescription)
        }
    }

    /// Try Again on a refusal: the message goes again, from the field or from Up Next.
    func retryRefused() {
        guard let notice = refusedNotice else { return }
        refusedNotice = nil
        guard let id = notice.heldItemID else {
            send()
            return
        }
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        if isWorking || isFinishing || isBotTurnOpen {
            // It goes after the turn that's running, like any other message in Up Next.
            queue[index].isHeld = false
        } else {
            sendQueued(queue[index])
        }
    }

    // MARK: - Control

    func stop() {
        guard let live, !live.isFinished, !isStopping else { return }
        isStopping = true
        queuePaused = true
        sendsAfterStop = false
        // The prompt already left: it may be with Hermes, so the turn is stopped there; the bubble
        // no longer says it waits. (Before it left, Stop gives the message back: `restoreDraft`.)
        if turnGate.sent || live.runID != nil { endDelivery() }
        if turnUsesGateway || isBotChat {
            stopBotTurn()
            return
        }
        guard let runID = live.runID, let client = workspace?.client else {
            turnTask?.cancel()
            return
        }
        Task {
            // A queued run has no live agent yet and answers 409; keep asking until it stops.
            for _ in 0..<12 {
                guard self.live?.runID == runID, self.isWorking else { return }
                do {
                    try await client.stopRun(runID: runID)
                    break
                } catch {
                    if let status = try? await client.runStatus(runID: runID), status.isTerminal { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            // The event stream delivers the cancellation. If it never does, stop waiting.
            try? await Task.sleep(for: .seconds(15))
            if self.live?.runID == runID, self.isWorking {
                self.turnTask?.cancel()
            }
        }
    }

    func respond(to approval: ApprovalRequest, with choice: ApprovalChoice, quietly: Bool = false) {
        // A card fill is answered once or not at all: Hermes remembers nothing for cards, and no
        // card offers more (`docs/web.md` §4).
        if approval.isPaymentFill, choice == .session || choice == .always { return }
        // Hermes stopped waiting on it (`approval.settled`): the answer would go nowhere.
        if approval.gatewayRequestID == nil, runApprovals.isSettled(approval.id) {
            addReceipt(String(localized: "Not sent · already answered on another device"), symbol: "info.circle")
            return
        }
        WelcomeProgress.shared.mark(.runCommand)
        // One behind the card, stepped to in the dock: answered by its id, and the card's stays.
        if let index = waitingApprovals.firstIndex(where: { $0.id == approval.id }), pendingApproval?.id != approval.id {
            guard let roster = gatewayRoster, let requestID = approval.gatewayRequestID else { return }
            waitingApprovals.remove(at: index)
            if !quietly { addApprovalReceipt(for: approval, choice: choice) }
            sendAnswer(.object(["choice": .string(choice.rawValue), "all": .bool(false)]), to: requestID, about: approval.summary, roster: roster)
            return
        }
        if !quietly { addApprovalReceipt(for: approval, choice: choice) }
        defer { showNextApproval() }
        if approval.gatewayRequestID != nil {
            respondInBotChat(to: approval, with: choice)
            return
        }
        guard let runID = live?.runID, let client = workspace?.client else { return }
        runApprovals.answer(approval.id)
        apply(.approvalResolved(requestID: approval.requestID))
        sendRunAnswer(.approval(approval, choice: choice), runID: runID, client: client, about: approval.summary) { [weak self] in
            guard let self, self.live?.runID == runID, self.isWorking, self.runApprovals.unanswer(approval.id) else { return }
            self.apply(.approvalRequested(approval))
        }
    }

    /// Answers a `/v1/runs` turn's approval or question. A busy or unreachable gateway gets the
    /// answer when it can: asked again for up to four minutes (Hermes waits five for an approval).
    /// A repeat that lands after the first finds nothing waiting, which may be its own first
    /// answer, so only the first says so. `failed` runs once the error is on the banner.
    /// `question` is the request a question's answer goes to: its item says it wasn't sent.
    private func sendRunAnswer(_ answer: RunPromptAnswer, runID: String, client: HermesClient, about summary: String,
                               question: String? = nil, failed: @escaping @MainActor () -> Void) {
        Task {
            let began = Date.now
            for attempt in 0... {
                do {
                    let outcome = try await client.answer(answer, runID: runID)
                    if outcome == .notPending, attempt == 0, !(question.map { markNotSent($0, .stoppedWaiting) } ?? false) {
                        // Answered on another device, timed out, or the turn ended.
                        addReceipt(String(localized: "Hermes stopped waiting before your answer got there · \(summary)"), symbol: "clock")
                    }
                    return
                } catch let error as HermesError where error.isTransient && Date.now.timeIntervalSince(began) < 240 && self.live?.runID == runID {
                    try? await Task.sleep(for: .seconds(min(30, 2 << min(attempt, 4))))
                } catch {
                    banner = error as? HermesError
                    failed()
                    return
                }
            }
        }
    }

    /// Answers a question a `/v1/runs` turn asked (`RunQuestions`) with its card's result, over
    /// HTTP: the card goes, its receipt stays, and an answer that couldn't go brings it back.
    private func answerRunQuestion(_ request: HermesRequest, with result: JSONValue, receipt: String?, symbol: String) {
        guard let client = workspace?.client, let asked = runQuestions.answer(request.id) else { return }
        moveCards { requests.removeAll { $0.id == request.id } }
        if let receipt { addReceipt(receipt, symbol: symbol, question: SettledQuestion.local(request: request, result: result)) }
        let answer = RunPromptAnswer.clarify(request, result: result, generation: asked.generation)
        sendRunAnswer(answer, runID: asked.runID, client: client, about: Self.title(of: request), question: request.id) { [weak self] in
            guard let self, self.live?.runID == asked.runID, self.isWorking, let card = self.runQuestions.unanswer(request.id) else { return }
            self.receive(card)
        }
    }

    /// Called when the app returns to the foreground. The socket may have died while
    /// suspended, so re-attach to the run at once; or reload a turn that ended offline.
    func resumeIfNeeded() {
        // The roster reconnects chats that run over its socket.
        guard !isBotChat, !(turnUsesGateway && isWorking) else { return }
        if isWorking, live?.runID != nil {
            skipBackoff = true
            subscription?.cancel()
            backoff?.cancel()
        } else if needsReconcile, !isFinishing {
            reload()
        }
    }

    /// Cancellation-aware waiter for an unstructured `Task<Void, Never>` that exits promptly when
    /// the caller is cancelled without cancelling the awaited task itself.
    @MainActor
    private final class LoadWaiter {
        private var continuation: CheckedContinuation<Void, Never>?
        private var done = false

        func wait(for task: Task<Void, Never>) async {
            guard !Task.isCancelled else { return }
            let watcher = Task { @MainActor [weak self] in
                await task.value
                self?.resume()
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if done || Task.isCancelled {
                        done = true
                        cont.resume()
                    } else {
                        continuation = cont
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.resume() }
            }
            watcher.cancel()
        }

        private func resume() {
            guard !done else { return }
            done = true
            continuation?.resume()
            continuation = nil
        }
    }

    /// Waits for an in-flight transcript fetch (`loadTask`) to finish, exiting promptly on
    /// cancellation without cancelling the fetch itself.
    func waitForCurrentFetch() async {
        guard let task = loadTask else { return }
        let waiter = LoadWaiter()
        await waiter.wait(for: task)
    }

    /// A background push said this chat changed (`sync`): its stored rows are read now and kept on
    /// the device, so it shows as it is when the person comes back. Only read: attaching it would
    /// bring the socket back in the background. Returns once read (including bounded retries), or
    /// returns promptly on cancellation — cancelling its own background load while leaving any
    /// foreground load undisturbed.
    func readForSync() async {
        @MainActor
        final class WaiterBox {
            let id = UUID()
            var chainID: UUID?
        }

        guard !isTornDown, !isWorking, !isFinishing, sessionID != nil || isBotChat else { return }
        if !isFetching {
            remainingBackgroundSyncAttempts = nil
            backgroundSyncChainID = nil
            reload(attaching: false)
        }
        let ownership = WaiterBox()
        if !fetchIsAttaching, let chainID = backgroundSyncChainID {
            ownership.chainID = chainID
            backgroundSyncWaiters[chainID, default: []].insert(ownership.id)
        }
        func releaseWaiter(cancelIfLast: Bool) {
            guard let chainID = ownership.chainID else { return }
            ownership.chainID = nil
            backgroundSyncWaiters[chainID]?.remove(ownership.id)
            let noWaitersLeft = backgroundSyncWaiters[chainID]?.isEmpty ?? true
            if noWaitersLeft { backgroundSyncWaiters[chainID] = nil }
            if cancelIfLast, noWaitersLeft, !fetchIsAttaching, backgroundSyncChainID == chainID {
                loadTask?.cancel()
                fetchToken = nil
                remainingBackgroundSyncAttempts = nil
                backgroundSyncChainID = nil
            }
        }

        let maxHops = max(4, 1 + backgroundSyncRetryDelays.count)
        var waited = 0
        defer {
            releaseWaiter(cancelIfLast: Task.isCancelled || waited >= maxHops)
        }
        await withTaskCancellationHandler {
            while let task = loadTask, waited < maxHops, !Task.isCancelled {
                let token = fetchToken
                let waiter = LoadWaiter()
                await waiter.wait(for: task)
                waited += 1
                if Task.isCancelled || isTornDown || fetchToken == nil || fetchToken == token { break }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let chainID = ownership.chainID else { return }
                ownership.chainID = nil
                self.backgroundSyncWaiters[chainID]?.remove(ownership.id)
                let noWaitersLeft = self.backgroundSyncWaiters[chainID]?.isEmpty ?? true
                if noWaitersLeft { self.backgroundSyncWaiters[chainID] = nil }
                if noWaitersLeft, !self.fetchIsAttaching, self.backgroundSyncChainID == chainID {
                    self.loadTask?.cancel()
                    self.fetchToken = nil
                    self.remainingBackgroundSyncAttempts = nil
                    self.backgroundSyncChainID = nil
                }
            }
        }
    }

    /// Back from the background: what happened meanwhile is read now, over HTTP, while the socket
    /// is still coming back (a connect, the Bots and a re-attach take seconds on a busy Mac).
    func catchUpOnReturn() {
        // A turn working over the socket, this device's or one started elsewhere, looks at the
        // stored chat now: it may have ended while the phone slept, and a socket that went quiet
        // never says so (`QuietTurn`).
        if turnUsesGateway, isWorking { watchQuietTurn(lookNow: true) }
        guard loadState == .loaded, sessionID != nil || isBotChat, isQuiet, !isFetching else { return }
        if let lastFetchedAt, Date.now.timeIntervalSince(lastFetchedAt) < 3 { return }
        reload()
    }

    func cancelAll() {
        isTornDown = true
        for task in attachmentSteers.values { task.cancel() }
        deliveryWatch?.cancel()
        turnTask?.cancel()
        loadTask?.cancel()
        loadEarlierTask?.cancel()
        loadEarlierTask = nil
        fetchToken = nil
        remainingBackgroundSyncAttempts = nil
        backgroundSyncChainID = nil
        backgroundSyncWaiters.removeAll()
        storedReplyWait?.cancel()
        midTurnRecovery?.cancel()
        unheardRunCheck?.cancel()
        reattachTask?.cancel()
        recoveryTask?.cancel()
        storedStepsTask?.cancel()
        subscription?.cancel()
        backoff?.cancel()
        settleFallback?.cancel()
        stuckTurnWatch?.cancel()
        stuckTurnWatch = nil
        quietTurnWatch?.cancel()
        quietTurnWatch = nil
        processWatch?.cancel()
        processWatch = nil
        processConfirmTask?.cancel()
        processConfirmTask = nil
        processListFailures = 0
        processGeneration += 1
        helpersIfLoaded?.cancelWatch()
        midTurnWatch?.cancel()
        notifiedCatchUp?.cancel()
        quietRetry?.cancel()
        quietRetry = nil
        chatWaitRetry?.cancel()
        queuedRunWatch?.cancel()
        runStatusWatch?.cancel()
        stopGiveBack?.cancel()
        droppedGiveBack?.cancel()
        processesPublish?.cancel()
        taskExpiry?.cancel()
        outputFlush?.cancel()
        botTurnDone?.resume()
        botTurnDone = nil
        // The chat is going: its browser is given back and closed (`docs/web.md` §6.5).
        resetReadingContinuity()
        inspectorStore?.browserIfLoaded?.tearDown()
        // Nor does its turn excuse a slow Mac any longer (`docs/connecting-and-voice.md` §3).
        (workspace ?? roster?.workspace)?.ownTurnCutOff(self)
    }
}

// MARK: - Bot Chat

/// A Bot Chat runs over the backend's gateway socket instead of the API server: the
/// chat is resumed by its stored id, prompts go to `prompt.submit`, events stream in
/// through the roster, and `session.info {running: false}` says the turn has settled.
extension ConversationModel {
    static let kickoffText = "Hey, tell me about yourself!"

    /// Events that mean a turn is under way, even one this device didn't start.
    private static let turnEvents: Set<String> = [
        "message.start", "message.delta", "message.interim", "reasoning.delta", "reasoning.available",
        "tool.start", "subagent.start",
    ]

    /// The person's first hello to a brand-new Bot, so it introduces itself.
    func sendKickoff() {
        guard isEmpty, !isWorking, !isBotTurnOpen else { return }
        start(text: Self.kickoffText, images: [], files: [])
    }

    fileprivate func reloadBotChat(attaching: Bool = true) {
        guard !isTornDown, let roster, let botName else { return }
        LoadTrace.begin(stableKey ?? "?", "bot reload (connected: \(roster.isConnected))")
        loadTask?.cancel()
        fetchToken = nil // A cancelled load brings nothing: the roster's call back mustn't wait for it
        fetchAgain = false
        let opening = items.isEmpty
        if opening, attaching { loadState = .loading }
        let connected = roster.isConnected
        let reconnects = reconnectGeneration
        if !attaching {
            // Background sync is HTTP-only and never wakes a paused or offline socket.
            guard opening || sessionID != nil || roster.bot(named: botName)?.canonicalSession != nil else { return }
        } else if !connected {
            roster.retryNow() // Reload means now, not after the backoff; the roster calls back once online
            // The stored chat is read all the same: it's plain HTTP, which a busy Mac answers long
            // before it gives a socket. Attaching waits for the roster's call back.
            guard opening || sessionID != nil || roster.bot(named: botName)?.canonicalSession != nil else { return }
        }
        let token = UUID()
        fetchToken = token
        fetchIsAttaching = attaching
        let maxAttempts: Int
        if attaching {
            remainingBackgroundSyncAttempts = nil
            backgroundSyncChainID = nil
            maxAttempts = 1
        } else {
            if remainingBackgroundSyncAttempts == nil || backgroundSyncChainID == nil {
                backgroundSyncChainID = UUID()
            }
            maxAttempts = max(1, remainingBackgroundSyncAttempts ?? (1 + backgroundSyncRetryDelays.count))
            remainingBackgroundSyncAttempts = nil
        }
        let chainID = backgroundSyncChainID
        loadTask = Task {
            defer {
                if fetchToken == token {
                    fetchToken = nil
                    switchingToSessionID = nil
                    if let chainID, backgroundSyncChainID == chainID {
                        backgroundSyncChainID = nil
                        backgroundSyncWaiters[chainID] = nil
                    }
                }
            }
            // The kept copy goes up while the gateway's is asked for (`reload`).
            var read = beginHistoryRead()
            let kept = opening ? await keptTranscript() : nil
            var fetchGeneration = rowsGeneration
            async let shown: Bool = opening ? showKept(kept) : false
            for attempt in 0..<maxAttempts {
                do {
                    if attempt > 0 { read = beginHistoryRead() }
                    let stored: String?
                    if !attaching {
                        // Background sync resolves only from local state: never call
                        // `resolveBotChat`, which would wake a paused socket via `session.list`.
                        stored = roster.bot(named: botName)?.canonicalSession?.resolvedID ?? sessionID ?? kept?.sessionID
                        guard stored != nil else {
                            _ = await shown
                            return
                        }
                    } else if !roster.isConnected, roster.bot(named: botName)?.canonicalSession == nil {
                        // Opened before the roster came (a launch, from the device): the id the chat
                        // had, else the kept copy's. Without either, the roster calls back once online.
                        stored = sessionID ?? kept?.sessionID
                        guard stored != nil else {
                            _ = await shown
                            // Once online already, its call back came while this load was out and left
                            // the chat to it (`botChatReconnected`): ask again, or nothing would.
                            if BotChatColdStart.shouldReloadAfterOfflineMiss(
                                isConnected: roster.isConnected,
                                hasCanonicalSession: roster.bot(named: botName)?.canonicalSession != nil,
                                isActive: BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown)
                            ) {
                                LoadTrace.mark(stableKey, "the roster came meanwhile")
                                reload(attaching: attaching)
                            }
                            return
                        }
                    } else {
                        stored = try await roster.resolveBotChat(botName)
                    }
                    guard BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown) else { return }
                    LoadTrace.mark(stableKey, "resolved \(stored ?? "nil")")
                    var reachedHeld = true
                    var committedTranscriptID: String?
                    if let stored {
                        let keptForSession = (kept?.sessionID == nil || kept?.sessionID == stored) ? kept?.messages : nil
                        let page = try await fetchLatest(stored, holding: keptForSession)
                        if await shown { fetchGeneration += 1 }
                        let transcript = try await latest(page, overKept: kept, id: stored)
                        reachedHeld = transcript.reachedHeld
                        committedTranscriptID = transcript.sessionID
                        LoadTrace.mark(stableKey, "fetched \(transcript.messages.count) rows")
                        let isStillCanonical: () -> Bool = {
                            guard BotChatColdStart.isActiveLoad(token: token, currentToken: self.fetchToken, isCancelled: Task.isCancelled, isTornDown: self.isTornDown) else {
                                return false
                            }
                            let currentCanonical = roster.bot(named: botName)?.canonicalSession?.resolvedID
                            return BotChatColdStart.matchesCanonical(
                                resolvedSessionID: stored,
                                transcriptSessionID: transcript.sessionID,
                                currentCanonicalID: currentCanonical
                            )
                        }
                        guard BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown) else { return }
                        if !isStillCanonical() {
                            let movedTo = roster.bot(named: botName)?.canonicalSession?.resolvedID
                            LoadTrace.mark(stableKey, "canonical moved from \(stored) to \(movedTo ?? "nil") mid-load; discarding")
                            if attaching {
                                reload(attaching: true)
                            } else {
                                let remaining = maxAttempts - (attempt + 1)
                                if remaining > 0 {
                                    remainingBackgroundSyncAttempts = remaining
                                    reload(attaching: false)
                                }
                            }
                            return
                        }
                        guard !isWorking, !isFinishing, live == nil else {
                            await showHistoryUnderTurn(transcript, read: read)
                            return
                        }
                        let targetSessionID = transcript.sessionID.isEmpty ? stored : transcript.sessionID
                        let currentLoadedSessionID = sessionID ?? rowsSessionID
                        if currentLoadedSessionID != targetSessionID {
                            // Old session is no longer canonical: invalidate its runtime and mark
                            // the switch in progress before async `prepare` without relabelling old
                            // `rawMessages` as the new session.
                            runtimeSessionID = nil
                            if currentLoadedSessionID != nil || !rawMessages.isEmpty {
                                switchingToSessionID = targetSessionID
                            }
                        }
                        let applied = await applyLoaded(transcript, startedAt: fetchGeneration, read: read, canCommit: isStillCanonical)
                        if switchingToSessionID == targetSessionID {
                            switchingToSessionID = nil
                        }
                        guard BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown) else { return }
                        if !isStillCanonical() {
                            let movedTo = roster.bot(named: botName)?.canonicalSession?.resolvedID
                            LoadTrace.mark(stableKey, "canonical moved from \(stored) to \(movedTo ?? "nil") during prepare; discarding")
                            if attaching {
                                reload(attaching: true)
                            } else {
                                let remaining = maxAttempts - (attempt + 1)
                                if remaining > 0 {
                                    remainingBackgroundSyncAttempts = remaining
                                    reload(attaching: false)
                                }
                            }
                            return
                        }
                        if !applied {
                            if isWorking || isFinishing || live != nil {
                                await showHistoryUnderTurn(transcript, read: read)
                                return
                            }
                            guard attaching, read < acceptedHistoryRead, sessionID == targetSessionID else { return }
                            reachedHeld = !needsReconcile
                        }
                        if sessionID != targetSessionID {
                            sessionID = targetSessionID
                            rowsSessionID = targetSessionID
                            runtimeSessionID = nil
                        }
                        latestFetchedSessionID = self.sessionID
                        LoadTrace.mark(stableKey, "applied \(items.count) items")
                    } else if let movedTo = roster.bot(named: botName)?.canonicalSession?.resolvedID {
                        LoadTrace.mark(stableKey, "canonical appeared (\(movedTo)) mid-load; reloading")
                        if attaching {
                            reload(attaching: true)
                        } else {
                            let remaining = maxAttempts - (attempt + 1)
                            if remaining > 0 {
                                remainingBackgroundSyncAttempts = remaining
                                reload(attaching: false)
                            }
                        }
                        return
                    }
                    _ = await shown
                    guard BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown) else { return }
                    let bot = roster.bot(named: botName)
                    if let stored,
                       !BotChatColdStart.matchesCanonical(
                           resolvedSessionID: stored,
                           transcriptSessionID: committedTranscriptID ?? stored,
                           currentCanonicalID: bot?.canonicalSession?.resolvedID
                       ) {
                        if attaching {
                            reload(attaching: true)
                        } else {
                            let remaining = maxAttempts - (attempt + 1)
                            if remaining > 0 {
                                remainingBackgroundSyncAttempts = remaining
                                reload(attaching: false)
                            }
                        }
                        return
                    }
                    seenActivity = bot?.activitySession?.lastActive
                    seenChat = bot?.canonicalSession.map(BotChatMark.init)
                    loadState = .loaded
                    if stored != nil {
                        settleOutbox()
                        needsReconcile = !reachedHeld || !keptFromBefore.isEmpty
                    } else {
                        needsReconcile = false
                    }
                    quietRetries = 0
                    settleLostTurn()
                    settleUncertainTurn()
                    if attaching, sessionID != nil, runtimeSessionID == nil, roster.isConnected {
                        if let stored,
                           !BotChatColdStart.matchesCanonical(
                               resolvedSessionID: stored,
                               transcriptSessionID: committedTranscriptID ?? stored,
                               currentCanonicalID: roster.bot(named: botName)?.canonicalSession?.resolvedID
                           ) {
                            reload(attaching: true)
                            return
                        }
                        _ = await attachGatewayChat()
                        LoadTrace.mark(stableKey, "attached")
                    }
                    // As for a chat (`reload`): idle once loaded, Up Next goes.
                    if attaching, !checksQueueAfterLoad, BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown) {
                        drainQueueIfIdle(afterLoad: true)
                    }
                    if fetchAgain, BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown) {
                        if attaching {
                            reload(attaching: true)
                        } else {
                            let remaining = maxAttempts - (attempt + 1)
                            if remaining > 0 {
                                remainingBackgroundSyncAttempts = remaining
                                reload(attaching: false)
                            }
                        }
                    }
                    return
                } catch is CancellationError {
                    return
                } catch {
                    // Offline: what the device kept stays up, and the roster reloads once it's back.
                    _ = await shown
                    let isActive = BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown)
                    guard isActive else { return }
                    if !attaching {
                        let remaining = maxAttempts - (attempt + 1)
                        if isQuietlyRetryable(error), remaining > 0 {
                            let delayIndex = min(attempt, backgroundSyncRetryDelays.count - 1)
                            if delayIndex >= 0 {
                                try? await Task.sleep(for: backgroundSyncRetryDelays[delayIndex])
                            }
                            guard BotChatColdStart.isActiveLoad(token: token, currentToken: fetchToken, isCancelled: Task.isCancelled, isTornDown: isTornDown), !isWorking, !isFinishing else { return }
                            continue
                        }
                        if remaining > 0, BotChatColdStart.shouldReloadAfterFailure(
                            startedConnected: connected,
                            isConnectedNow: roster.isConnected,
                            reconnectsChanged: reconnectGeneration != reconnects,
                            fetchAgain: fetchAgain,
                            isEmpty: items.isEmpty,
                            isActive: isActive
                        ) {
                            remainingBackgroundSyncAttempts = remaining
                            reload(attaching: false)
                        }
                        return
                    }
                    if error is SessionTranscript.CatchUpIncomplete {
                        _ = retriesQuietly(after: error, attaching: true)
                        return
                    }
                    guard connected || roster.isConnected else { return }
                    if retriesQuietly(after: error, attaching: true) { return }
                    // The roster came back or moved while this load was out, and left the chat to it:
                    // it's asked again before anything reads as failed.
                    if BotChatColdStart.shouldReloadAfterFailure(
                        startedConnected: connected,
                        isConnectedNow: roster.isConnected,
                        reconnectsChanged: reconnectGeneration != reconnects,
                        fetchAgain: fetchAgain,
                        isEmpty: items.isEmpty,
                        isActive: isActive
                    ) {
                        reload(attaching: true)
                        return
                    }
                    if items.isEmpty {
                        loadState = .failed(HermesError.botMode(error))
                    } else {
                        banner = HermesError.botMode(error)
                    }
                    return
                }
            }
        }
    }

    /// Attaches this chat for a send. Hermes refuses a resume for a moment after a socket dropped
    /// mid-turn (4009 while that turn settles, 4007 once it's gone): a few quick tries over about
    /// 6 s while connected, then the send fails and its draft comes back.
    private func attachForSend() async throws -> String {
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(for: .seconds(Double(attempt))) }
            if isSwitchingBotSession {
                runtimeSessionID = nil
                throw BotSessionSwitchRequired()
            }
            let began = Date.now
            if await attachGatewayChat(patient: true) != nil, let runtimeSessionID { return runtimeSessionID }
            // A slow refusal is a busy gateway, not a settling turn: trying again would only wait longer.
            guard gatewayRoster?.isConnected == true, Date.now.timeIntervalSince(began) < 5 else { break }
        }
        // Without a socket the send waits for one and goes again (`runGatewayTurn`); one that's
        // there and keeps refusing gives the message back.
        guard gatewayRoster?.isConnected == true else { throw GatewaySocket.Failure.notConnected }
        throw GatewayRPCError(code: -1, message: String(localized: "Hermes wouldn't open this chat just now. Try again in a moment."))
    }

    /// `session.resume`: registers this chat on the socket so its events reach us.
    /// Returns whether a turn is running on the backend, or `nil` if it failed.
    @discardableResult
    /// - Parameter patient: for a send, waits as long as an open socket does for a frozen backend
    ///   (`BotRoster.patientTimeout`): the person's message goes when Hermes wakes, not into an error.
    fileprivate func attachGatewayChat(patient: Bool = false) async -> Bool? {
        guard !isTornDown, !isSwitchingBotSession, let roster = gatewayRoster, let stored = sessionID else { return nil }
        var params: [String: JSONValue] = ["session_id": .string(stored), "omit_messages": .bool(true)]
        if let profile = gatewayProfile { params["profile"] = .string(profile) }
        let isBotChat = isBotChat
        do {
            let snapshot = try await roster.request(timeout: patient ? BotRoster.patientTimeout : .seconds(45)) { authority in
                var params = params
                // As the app's own platform (`desktop`, or `gui` under Hermes 1.0's authority), so
                // Hermes can open and use the Inspector. The stored row keeps its own source; Bot
                // chats keep theirs.
                if !isBotChat { params["source"] = .string(SessionWire.chatSource(sessionAuthority: authority)) }
                return SessionCall(method: "session.resume", params: params)
            }
            guard let runtime = snapshot["session_id"]?.stringValue else { return nil }
            guard !isTornDown, !isSwitchingBotSession, sessionID == stored else { return nil }
            if let botName,
               let canonical = roster.bot(named: botName)?.canonicalSession?.resolvedID,
               canonical != stored {
                return nil
            }
            // What `session.detach` names when this chat lets go of its session (Hermes 1.0).
            attachedSubscriptionID = snapshot["subscription_id"]?.stringValue
            if runtime != runtimeSessionID {
                replayCursor = ReplayCursor()
                // The session runs on what Hermes reports for its runtime: `sessionReported`
                // below takes the model and level as its baseline, so a pick made here is set
                // again only where it differs.
                appliedRunSettings = nil
            }
            runtimeSessionID = runtime
            if !isBotChat { roster.attach(self) }
            // A model or level picked for this chat on another device is the one its next message uses.
            sessionReported(snapshot["info"], snapshot: true)
            // Attached on this socket now: the app's browser registers on it too (`docs/web.md` §6.2).
            inspectorIfLoaded?.browserIfLoaded?.chatReattached(runtime: runtime)
            if let info = LiveWorkspace(info: snapshot["info"]) { liveWorkspace = info }
            processListUnsupported = false
            processListFailures = 0
            // Helpers that ran on while nobody watched (`subagent.list`), in Bot Chats too.
            Task { await helpers.reconcile() }
            let running = snapshot["running"]?.boolValue ?? false
            // Only the time Hermes reports: without one, a lost send counts as taken (`LostPrompt`).
            attachedTurnStartedAt = running ? HermesDate.fromEpoch(snapshot["turn_started_at"]?.doubleValue) : nil
            let inflight = running ? InflightTurn(snapshot: snapshot) : nil
            let shown = RemoteTurnAttach.Shown(liveFinished: live?.isFinished, isFinishing: isFinishing)
            // A turn the gateway says is over doesn't stay remembered: it ended before the finish
            // here handed over, and would show later as a reply nobody is writing.
            if !running { pendingRemoteTurn = nil }
            switch RemoteTurnAttach.decision(running: running, shown: shown) {
            case .begin:
                // Stored partway (Hermes stores as it goes): the stored part is this turn's when
                // its message is, and carries on live.
                let startedAt = LiveTurn.joinedStart(reported: inflight?.startedAt ?? attachedTurnStartedAt, items: items)
                beginRemoteTurn(startedAt: startedAt, continuingStored: inflight?.isStored(in: items) ?? true)
            case .beginAfterFinish:
                // Hermes started a turn as the last one ended (a finished process's notice, its own
                // queue) while this chat was finishing that one: it shows the moment the finish
                // hands over, instead of waiting unseen behind a reply that ended.
                let startedAt = LiveTurn.joinedStart(reported: inflight?.startedAt ?? attachedTurnStartedAt, items: items)
                pendingRemoteTurn = (startedAt, inflight?.isStored(in: items) ?? true)
            case .recoverStored:
                recoverStoredMidTurn()
            case .keep:
                break
            }
            if let inflight { adopt(inflight) }
            if running {
                executionFence.resumed(snapshot["execution_generation"]?.truncatedIntValue, turn: live?.turn.id)
            }
            // What Hermes holds for the next turn: the tray keeps this device's whole messages.
            let head = GatewayQueue.queuedPrompt(in: snapshot).map { $0.isEmpty ? String(localized: "Photo") : AttachmentSteer.display($0) }
            let heldNone = gatewayHeld.isEmpty
            let dropped = gatewayHeld.attached(head: head)
            if let head, heldNone {
                captionsByText[head] = .fromQueue
                expectedFromGateway.append((head, .fromQueue))
            } else if head == nil, !heldNone {
                expectedFromGateway.removeAll { $0.caption == .fromQueue }
            }
            if let dropped { giveBackDropped(dropped) }
            if let pending = snapshot["pending_connection"], let connection = HermesRequest.connection(from: pending) {
                receive(connection)
            }
            // Cards answered on another device, or past their deadline, while this one was away.
            if let open = RequestSync.openIDs(snapshot["open_requests"]) { takeDownEndedRequests(open: open) }
            // Hermes Agent 0.23 lists its session prompts apart (`prompts`), never in `open_requests`.
            if snapshot["prompts"] != nil {
                let listed = sessionPrompts.list(snapshot["prompts"])
                for id in listed.ended { takeDownSessionPrompt(id, ending: .answeredElsewhere) }
                for card in listed.cards { raise(card) }
            }
            if case .array(let requests)? = snapshot["open_requests"] {
                settleAnswers(open: requests.compactMap { $0["id"]?.stringValue }, roster: roster)
                for request in requests {
                    guard let id = request["id"]?.stringValue, let method = request["method"]?.stringValue else { continue }
                    // Answered here already (it goes again above): no card to answer twice.
                    guard !answers.holds(id) else { continue }
                    let serverRequest = GatewayServerRequest(id: id, method: method, params: request["params"] ?? .object([:]))
                    if let approval = GatewayTurnDecoder.approval(from: serverRequest) {
                        receive(approval)
                    } else if let other = HermesRequest.parse(serverRequest) {
                        receive(other)
                    }
                }
            }
            // The stored chat started processes: how they are now (an old chat's say "Ended").
            if needsProcessList { Task { await refreshProcesses() } }
            // Attached again after a disconnect: a process known to still run here was left
            // unwatched when its socket went (`cancelAll`), and the list look that follows its
            // next exit never comes: look now, and the 5 s watch resumes from there (§1).
            if processTracker.processes.contains(where: \.isRunning) { Task { await refreshProcesses() } }
            return running
        } catch {
            return nil
        }
    }

    /// The chat's runtime id, resuming the Bot Chat or creating it on first use.
    /// A session in this chat's profile, for commands the gateway scopes by session (`/memory`).
    func runtimeForCommands() async throws -> String {
        try await ensureRuntime()
    }

    /// What the memory tool saved or updated in this chat ("New in this chat" in Memory).
    var memorySaves: [String] {
        rows.flatMap { item -> [String] in
            guard case .assistant(let turn) = item else { return [] }
            return turn.memoryChanges.filter { $0.kind == .saved || $0.kind == .updated }.map(\.text)
        }
    }

    private func ensureRuntime() async throws -> String {
        if isSwitchingBotSession {
            runtimeSessionID = nil
            throw BotSessionSwitchRequired()
        }
        if let runtimeSessionID { return runtimeSessionID }
        guard let botName else { return try await ensureChatRuntime() }
        guard let roster else { throw GatewaySocket.Failure.notConnected }
        if sessionID == nil {
            // Fails closed: a lookup error must never mint a second Bot Chat.
            let resolved = try await roster.resolveBotChat(botName)
            guard !isSwitchingBotSession else {
                runtimeSessionID = nil
                throw BotSessionSwitchRequired()
            }
            if let resolved, let existingRows = rowsSessionID, existingRows != resolved {
                runtimeSessionID = nil
                throw BotSessionSwitchRequired()
            }
            sessionID = resolved
            if let resolved { apply(.sessionChanged(resolved)) }
        }
        guard !isSwitchingBotSession else {
            runtimeSessionID = nil
            throw BotSessionSwitchRequired()
        }
        if sessionID != nil {
            return try await attachForSend()
        }
        let created = try await roster.request { authority in
            SessionCall(method: "session.create", params: SessionWire.createBotChat(profile: botName, sessionAuthority: authority))
        }
        guard let runtime = created["session_id"]?.stringValue else {
            throw HermesError.invalidResponse("session.create")
        }
        runtimeSessionID = runtime
        replayCursor = ReplayCursor()
        let createdStored = created["stored_session_id"]?.stringValue
        sessionID = createdStored
        if let createdStored { apply(.sessionChanged(createdStored)) }
        do {
            _ = try await roster.request("session.title", ["session_id": .string(runtime), "title": .string(botChatTitle)])
        } catch let error as GatewayRPCError where error.code == -32601 {
            // The session authority (Hermes Agent 0.23.3 and newer) has no `session.title`: it
            // named the chat from `session.create`'s `title`.
        }
        return runtime
    }

    /// `messageID` is the message's submission id, the same on every try (`PromptSubmitContract`).
    fileprivate func runGatewayTurn(text: String, images: [ImageAttachment], files: [FileAttachment], messageID: UUID) async {
        guard let roster = gatewayRoster else {
            isBotTurnOpen = false
            restoreDraft(text: text, images: images, files: files, error: HermesError.invalidResponse("Connect Bot Mode to send in this profile."))
            return
        }
        backgroundActivity.begin("Hermes reply")
        defer { backgroundActivity.end() }
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A voice message the device heard no words in: the gateway's are asked for now, beside
        // the upload, and the prompt goes once they're back (`docs/voice.md` §2).
        var text = text
        let voice = text.isEmpty ? files.first { VoiceMessageFile.isVoiceMessage($0.name) } : nil
        let transcription = voice.map { voice in Task { await self.gatewayWords(for: voice, roster: roster) } }
        defer { transcription?.cancel() }
        var submitted: SentPrompt?
        var tries = 0
        let videoCount = files.filter(\.isVideo).count
        var retriedLegacyVideo = false
        // Photos and videos staged for this message and not taken back yet (`StagedImages`).
        var staged = StagedImages()
        var stagedOn: String?
        // The plugin files the marker under both ids. A resume may change the runtime, but a
        // second marker for the same stored chat and text could match another client's next turn.
        var announced: (stored: String, hash: String)?
        func announceClient(runtime: String, prompt: String) async {
            guard let widgets = workspace?.widgets, let stored = sessionID else { return }
            let hash = ClientApp.textHash(prompt)
            if let announced, announced.stored == stored, announced.hash == hash { return }
            let filed = await widgets.announceClient(runtime: runtime, storedID: stored, textHash: hash, profile: gatewayProfile) { method, params in
                try await roster.request(method, params)
            }
            if filed { announced = (stored, hash) }
        }
        // Until Hermes has the message, a busy or away gateway makes it wait, not fail: with no
        // socket it waits for the Bots (for as long as it takes; Stop gives it back) and goes again.
        // Nothing can run twice: it goes again only when the prompt never left (`SendFailure`).
        sending: while true {
            submitted = nil
            turnGate = TurnSettleGate()
            do {
                if !roster.isConnected {
                    markWaiting()
                    // A new socket when it's back: the chat attaches to it afresh.
                    runtimeSessionID = nil
                }
                guard await roster.untilConnected() else { throw CancellationError() }
                var runtime = try await ensureRuntime()
                var boundSessionID = sessionID
                guard try await roster.allowsPromptPhotos(images.count + videoCount) else {
                    discardHandTypedPrompt(submissionID: messageID.uuidString)
                    isBotTurnOpen = false
                    let refusal = videoCount == 0
                        ? PromptSubmitContract.photoLimitRefusal : PromptSubmitContract.mediaLimitRefusal
                    restoreDraft(text: text, images: images, files: files, error: refusal)
                    return
                }
                if isBotChat, videoCount == 0, ["/new", "/reset", "/compact", "/compress"].contains(command) {
                    if !isBotRuntimeStillValid(runtime, boundSessionID: boundSessionID) {
                        throw BotSessionSwitchRequired()
                    }
                    endDelivery()
                    try await compactBotChat(runtime: runtime, wasReset: command == "/new" || command == "/reset")
                    isBotTurnOpen = false
                    return
                }
                if !isBotChat {
                    // A stale runtime is resumed here, and the pick set on the new one, before the prompt.
                    runtime = try await applyRunSettings(runtime: runtime, roster: roster)
                }
                if !staged.isEmpty {
                    // A try before this one staged them and never sent its prompt: not twice.
                    await takeBack(staged, runtime: runtime, roster: roster)
                    staged = StagedImages()
                }
                var references: [String] = []
                var resumed = false
                uploading: while true {
                    do {
                        stagedOn = runtime
                        for (index, image) in images.enumerated() {
                            staged.staged(try await roster.request("image.attach_bytes", mediaParams(runtime: runtime, [
                                "content_base64": .string(image.jpegData.base64EncodedString()),
                                "filename": .string("image-\(index + 1).jpg"),
                            ])))
                        }
                        references = []
                        for file in files {
                            if let reference = try await attach(file, runtime: runtime, roster: roster,
                                                                staged: &staged) {
                                references.append(reference)
                            }
                        }
                        break uploading
                    } catch where PromptSubmitContract.isStaleSession(error) && !resumed {
                        // The backend no longer has this runtime id (another client closed the session,
                        // or a restart), or the session authority refuses the upload because this socket
                        // hasn't resumed the chat (`permission_denied`, as for the submit): what was
                        // staged went with it. Resume and upload again, once.
                        resumed = true
                        staged = StagedImages()
                        runtimeSessionID = nil
                        runtime = try await ensureRuntime()
                        boundSessionID = sessionID
                        // A new runtime starts from what Hermes reports: set the chat's pick on it
                        // again, so this message still runs on it.
                        runtime = try await applyRunSettings(runtime: runtime, roster: roster)
                    }
                }
                if !images.isEmpty, let key = stableKey {
                    workspace?.imageStore.remember(images, conversation: key, text: text)
                }
                if let transcription, text.isEmpty {
                    // Hermes reads the words, not the recording: the prompt waits for them.
                    text = await withTaskCancellationHandler { await transcription.value } onCancel: { transcription.cancel() }
                    try Task.checkCancellation()
                    heardVoiceWords(text)
                }
                var prompt = botName.map { BotMentions.prompt(for: text, roster: roster.profiles, activeBot: $0) } ?? text
                if !references.isEmpty {
                    prompt = ([prompt] + references).filter { !$0.isEmpty }.joined(separator: "\n")
                }
                if let override = turnPrompt {
                    // A command's model-facing message (`command.dispatch` → send / skill).
                    prompt = override
                    rememberParts(prompt: prompt, text: text, skills: turnSkills)
                } else if let first = turnSkills.first {
                    // Skills go as `/skill` prefixes; the gateway expands them into the message.
                    var params: [String: JSONValue] = [
                        "name": .string(first),
                        "arg": .string((turnSkills.dropFirst().map { "/\($0)" } + [prompt]).joined(separator: " ")),
                        "session_id": .string(runtime),
                    ]
                    if let gatewayProfile { params["profile"] = .string(gatewayProfile) }
                    let expanded = try await roster.request("command.dispatch", params)
                    if let message = expanded["message"]?.stringValue, !message.isEmpty {
                        prompt = message
                    }
                    rememberParts(prompt: prompt, text: text, skills: turnSkills)
                } else if turnParts?.references.isEmpty == false {
                    rememberParts(prompt: prompt, text: text, skills: [])
                }
                await markForWidgets(runtime: runtime, roster: roster)
                await prepareInAppBrowser(.socket(sessionID: runtime))
                await announceClient(runtime: runtime, prompt: prompt)
                try Task.checkCancellation()
                if !isBotRuntimeStillValid(runtime, boundSessionID: boundSessionID) {
                    throw BotSessionSwitchRequired()
                }
                turnGate.send()
                submitted = SentPrompt(at: .now, knownNewestID: SessionTranscript.newestID(rawMessages))
                waitingChatLeft()
                // A new message never becomes a steer or a redirect of a turn this device hasn't
                // seen yet (a process's notice, a held message Hermes sends as a turn ends, another
                // device's): with `queued` a busy chat queues it, and the answer says so.
                var extras = turnVoice?.submitParams ?? [:]
                // Hermes takes `hidden` as the one display kind a client may ask for.
                if turnHidden { extras["display_kind"] = .string("hidden") }
                let submit = PromptSubmitContract(sessionID: runtime, text: prompt, queued: true,
                                                  extras: extras, submissionID: messageID.uuidString,
                                                  profile: gatewayProfile, images: staged)
                // Patient: on an open socket the answer comes when a frozen backend wakes; a socket that
                // dies fails it at once. One that goes quiet never answers, so the stored chat is read
                // meanwhile (`submitWatched`), counted from here.
                heardAt = .now
                heldAtSend = SessionTranscript.newestID(rawMessages)
                watchQuietTurn()
                // The backend forgot this runtime id (a restart): resume, set the chat's model and
                // effort on the new one, and send it again, once.
                let answer: JSONValue?
                if staged.videoAuthority == false {
                    // A legacy runtime holds the bytes itself. A stale submit must restage the
                    // entire selection on the resumed runtime before the prompt can go again.
                    do {
                        answer = try await submitWatched(submit, roster: roster)
                    } catch where !retriedLegacyVideo && PromptSubmitContract.isStaleSession(error) {
                        retriedLegacyVideo = true
                        await takeBack(staged, runtime: runtime, roster: roster)
                        staged = StagedImages()
                        runtimeSessionID = nil
                        continue sending
                    }
                } else {
                    answer = try await PromptSubmitContract.submittingOnce(submit) { submit in
                        try await submitWatched(submit, roster: roster)
                    } resume: {
                        runtimeSessionID = nil
                        runtime = try await ensureRuntime()
                        boundSessionID = sessionID
                        if !isBotChat {
                            runtime = try await applyRunSettings(runtime: runtime, roster: roster)
                        }
                        await announceClient(runtime: runtime, prompt: submit.text)
                        try Task.checkCancellation()
                        if !isBotRuntimeStillValid(runtime, boundSessionID: boundSessionID) {
                            throw BotSessionSwitchRequired()
                        }
                        return runtime
                    }
                }
                endDelivery()
                chatWaitAttempts = 0
                chatHold = nil
                chatHolder = nil
                guard let answer else {
                    // The answer never came, and the stored chat holds the message and its reply:
                    // the turn ended while the socket said nothing, and its stored rows take over.
                    confirmHandTypedPrompt(submissionID: messageID.uuidString)
                    turnGate.take()
                    if live?.isFinished == false { apply(.completed(output: nil, usage: nil, runtime: nil)) }
                    await finishBotTurn()
                    return
                }
                // Only Hermes's answer says whether the message started its own turn (`SubmitAnswer`).
                // The session authority's receipt says only that it took it: sent here with no turn
                // seen, the turn that comes is this message's.
                let outcome = SubmitAnswer(result: answer)
                confirmHandTypedPrompt(submissionID: messageID.uuidString)
                if outcome.ownsTheNextTurn, let quote = turnQuote, quote.id == messageID, quote.text == text {
                    QuoteMemory.bind(message: text, passages: quote.passages, rowID: outcome.userRowID, chat: inboxKey)
                }
                guard outcome.ownsTheNextTurn else {
                    hermesTook(outcome, item: QueuedFollowUp(
                        id: messageID, text: text, parts: turnParts?.hasStructure == true ? turnParts : nil, skills: turnSkills, images: images, files: files
                    ))
                    return
                }
                if turnVoice != nil {
                    // Spoken turns are marked in the chat (`docs/voice.md` §4.3), by the row Hermes stored.
                    SpokenMessages.shared.markSent(localID: pendingUser?.id, rowID: outcome.userRowID, session: sessionID)
                }
                // An admission receipt is not the turn running: the gateway publishes an idle
                // `session.info` right after it and starts the turn later (`TurnSettleGate`), so
                // taking it here ended the turn on screen and took the chat out of Working until
                // its first event came. An answer that says the turn started is taken now; an
                // admission's turn is taken by its first event (`applyTurnEvent`).
                if outcome.startedItsTurn { turnGate.take() }
                if live?.runID == nil { apply(.runStarted(runID: runtime)) }
                break sending
            } catch {
                // Photos staged for a prompt Hermes didn't take would ride on the next message.
                if !staged.isEmpty, StagedImages.takeBack(after: error, promptSent: submitted != nil) {
                    if let stagedOn, roster.isConnected {
                        await takeBack(staged, runtime: stagedOn, roster: roster)
                        staged = StagedImages()
                    }
                } else {
                    staged = StagedImages() // the prompt may have them
                }
                if error is BotSessionSwitchRequired {
                    runtimeSessionID = nil
                    discardHandTypedPrompt(submissionID: messageID.uuidString)
                    isBotTurnOpen = false
                    restoreDraft(
                        text: text,
                        images: images,
                        files: files,
                        error: HermesError.invalidResponse(String(localized: "This Bot switched to a new chat. Send again once it loads."))
                    )
                    if !isTornDown {
                        if isFetching {
                            fetchAgain = true
                        } else {
                            reload(attaching: true)
                        }
                    }
                    return
                }
                // Nothing reached Hermes (no socket, or one gone before the prompt left): a Bot's chat
                // waits for its Bots and sends again; a normal chat goes over the API server below.
                let failure = SendFailure.overSocket(error)
                if isBotChat, !Task.isCancelled, live?.runID == nil, (submitted == nil && failure != .refused) || failure == .notSent {
                    runtimeSessionID = nil
                    tries += 1
                    // "Reconnect to continue": this socket's backend is retiring.
                    if (error as? GatewayRPCError)?.code == 5035 { await roster.reconnectNow() }
                    // With a socket there, a pause before the next try: never a spin.
                    if roster.isConnected { try? await Task.sleep(for: SendFailure.pause(before: tries)) }
                    continue sending
                }
                // The message went out and the answer never came (the socket closed, or the answer was
                // too late): it may be with Hermes already. Sending it again, by hand or over the API
                // server, ran it twice (three "ok"s on 2026-10-15), so what became of it is asked first.
                if let submitted, Self.mayHaveArrived(error) {
                    let arrival = await arrival(of: submitted)
                    ConnectionLog.logger.notice("chat: a send's answer was lost (\(BotRoster.describe(error), privacy: .private)); it \(String(describing: arrival), privacy: .public)")
                    endDelivery()
                    switch arrival {
                    case .running:
                        // Attached again: the turn running is this message's.
                        confirmHandTypedPrompt(submissionID: messageID.uuidString)
                        turnGate.take()
                        if live?.runID == nil, let runtime = runtimeSessionID { apply(.runStarted(runID: runtime)) }
                        await waitForBotTurn()
                        await finishBotTurn()
                        return
                    case .answered:
                        // Done already: the stored chat has it, and its reply.
                        confirmHandTypedPrompt(submissionID: messageID.uuidString)
                        if live?.isFinished == false { apply(.completed(output: nil, usage: nil, runtime: nil)) }
                        await finishBotTurn()
                        return
                    case .unfollowed:
                        // Its turn may still be running where this chat can't follow it: the card offers
                        // a reload, not a retry, and the chat reloads by itself until it's attached again.
                        discardHandTypedPrompt(submissionID: messageID.uuidString)
                        failureIsRetryable = false
                        live?.markFailed(String(localized: "Couldn't reconnect to this chat. Reload to see how it ended."))
                        await finishBotTurn()
                        recoverSoon()
                        return
                    case .unknown:
                        // Hermes may still take it, so it isn't sent again by itself: the card says so
                        // and offers Send Again, and goes once the message shows up (`unconfirmed`).
                        discardHandTypedPrompt(submissionID: messageID.uuidString)
                        failureIsRetryable = false
                        live?.markFailed(String(localized: "Couldn't tell whether Hermes got this message. It may still show up; if it doesn't, send it again."))
                        await finishBotTurn()
                        unconfirmed = LostPrompt(knownNewestID: submitted.knownNewestID, sentAt: submitted.at)
                        turnError?.mayResend = true
                        recoverSoon()
                        return
                    }
                }
                if let refusal = (error as? GatewayRPCError).flatMap(SendRefusal.init), refusal.action == .checkTheChat, let submitted {
                    // The gateway didn't confirm it in time and may have it queued (SESSION_OWNER_UNCONFIRMED):
                    // like a lost answer, never sent again by itself and never around it over the API
                    // server. The card says so, offers Reload, and Send Again only as the person's choice.
                    discardHandTypedPrompt(submissionID: messageID.uuidString)
                    ConnectionLog.logger.notice("chat: the gateway didn't confirm a message; it isn't sent again by itself")
                    endDelivery()
                    isBotTurnOpen = false
                    failureIsRetryable = false
                    live?.markFailed(refusal.line)
                    await finishBotTurn()
                    unconfirmed = LostPrompt(knownNewestID: submitted.knownNewestID, sentAt: submitted.at)
                    turnError?.mayResend = true
                    recoverSoon()
                    return
                }
                if let refusal = (error as? GatewayRPCError).flatMap(SendRefusal.init), live?.runID == nil,
                   !(live?.turn.steps.isEmpty == false) {
                    // Hermes said why (`docs/chat.md` §4d). Never around it: the API server would be
                    // a second writer, or a second copy of a message the gateway may hold.
                    discardHandTypedPrompt(submissionID: messageID.uuidString)
                    isBotTurnOpen = false
                    refused(refusal, text: text, images: images, files: files)
                    return
                }
                if !isBotChat, submitted == nil, !(error is GatewayRPCError || error is FileRefusal) || failure == .notSent {
                    // The socket couldn't take it and the prompt never left; the API server still can,
                    // if nothing started. Never around an answer Hermes gave: that would be a second
                    // writer, or a second copy of a message it may hold.
                    if live?.runID == nil, workspace?.client != nil, !runsInAnotherProfile, !(error is CancellationError) {
                        if let existing = pendingHandTypedPrompts[messageID.uuidString] {
                            // Fell back to legacy HTTP API server: clear gateway socket route so
                            // confirmation never calls `prompt.history.add` over a dead socket.
                            pendingHandTypedPrompts[messageID.uuidString] = HandTypedPromptRoute(
                                submissionID: existing.submissionID,
                                rawText: existing.rawText,
                                scope: nil,
                                roster: nil
                            )
                        }
                        isBotTurnOpen = false
                        turnUsesGateway = false
                        runtimeSessionID = nil
                        await runTurn(text: text, images: images, files: files, entryID: pendingUser?.id ?? "", messageID: messageID)
                        return
                    }
                }
                if live?.runID == nil, !(live?.turn.steps.isEmpty == false) {
                    discardHandTypedPrompt(submissionID: messageID.uuidString)
                    isBotTurnOpen = false
                    restoreDraft(text: text, images: images, files: files, error: error is CancellationError ? error : HermesError.botMode(error))
                    return
                }
                live?.markFailed(HermesError.botMode(error).errorDescription ?? "")
                endDelivery()
                break sending
            }
        }
        await waitForBotTurn()
        await finishBotTurn()
    }

    /// Hermes didn't start a turn for the message (`SubmitAnswer`, `docs/chat.md` §4c). It holds it
    /// behind a turn running in this chat, or in the gateway's own queue, and sends it as a turn of
    /// its own later; or it put it into the running turn. The turn on screen, if there is one, is
    /// Hermes's, never this message's: it carries on as a turn this device didn't start.
    private func hermesTook(_ outcome: SubmitAnswer, item: QueuedFollowUp) {
        ConnectionLog.logger.notice("chat: Hermes didn't start a turn for a message (\(String(describing: outcome), privacy: .private))")
        animateRows {
            pendingUser = nil
            // In the tray until its turn starts; Hermes sends it after the one running.
            if outcome.isQueued { holdOnGateway(item.line, item: item) }
        }
        if outcome == .steered || outcome == .redirected {
            addSteer(item.text, wasRedirect: outcome == .redirected)
        }
        switch outcome {
        case .queuedBehindTurn, .steered, .redirected:
            // A turn runs here: the one on screen is it. Its message is read from the live session.
            isRemoteTurn = true
            turnGate.take()
            Task { await readRemoteTurn() }
        case .queuedOnGateway, .voiceStopped, .started, .admitted:
            // Nothing runs here for it: the gateway's turn reaches this socket only as the start and
            // end of this message's own, which then shows as a turn of its own.
            isBotTurnOpen = false
            isRemoteTurn = false
            turnGate = TurnSettleGate()
            animateRows {
                resetReadingContinuity()
                live = nil
            }
        }
    }

    /// The gateway's words for a voice message the device heard none in (`POST
    /// /api/audio/transcribe`), asked for again while the gateway is away or busy: the message
    /// waits meanwhile, kept on the device. "" when it heard none or couldn't: the message then goes
    /// with the recording alone, as Hermes can still reach it, and the bubble says why.
    private func gatewayWords(for voice: FileAttachment, roster: BotRoster) async -> String {
        let transcripts = VoiceTranscripts.shared
        transcripts.set(.pending, for: voice.name)
        isTranscribingVoice = true
        defer { isTranscribingVoice = false }
        // Not with Hermes until its words are: quitting the app meanwhile loses nothing.
        outgoingIsKept = true
        saveOutbox()
        var attempt = 0
        trying: while !Task.isCancelled {
            if !roster.isConnected {
                markWaiting()
                guard await roster.untilConnected() else { break trying }
            }
            let result: Result<String, any Error>
            do {
                result = .success(try await roster.backendClient.transcribe(voice.data, mimeType: "audio/mp4", profile: gatewayProfile, timeout: 300))
            } catch {
                result = .failure(error)
            }
            switch VoiceTranscription.outcome(of: result) {
            case .settled(let state):
                transcripts.set(state, for: voice.name)
                if case .failed = state {
                    ConnectionLog.logger.notice("chat: the gateway couldn't transcribe a voice message; it goes with the recording alone")
                }
                return state.words
            case .tryAgain:
                attempt += 1
                markWaiting()
                do { try await Task.sleep(for: SendFailure.pause(before: attempt)) } catch { break trying }
            case .cancelled:
                break trying
            }
        }
        transcripts.set(nil, for: voice.name)
        return ""
    }

    /// The gateway's words fill in the voice message's bubble, and go with it if it's kept.
    private func heardVoiceWords(_ words: String) {
        guard !words.isEmpty else { return }
        lastUserText = words
        animateRows { pendingUser?.text = words }
        outgoing?.message.text = words
        if outgoingIsKept || delivery == .waiting { saveOutbox() }
    }

    /// Uploads a file and returns any text it adds to the prompt. A video adds none. A PDF's
    /// pages go as images (`pdf.attach`, which needs pdftoppm on the gateway), anything else, or
    /// a PDF the gateway can't render or Hermes 1.0 (no `pdf.attach`), as an `@file:` reference
    /// (`file.attach`).
    private func attach(_ file: FileAttachment, runtime: String, roster: BotRoster,
                        staged: inout StagedImages) async throws -> String? {
        // The file goes whole in one socket frame, and a Hermes before 0.23.1 closes the socket on a
        // frame over 16 MiB: the message would never arrive, and a Bot Chat would try again forever.
        if file.data.count > FileUpload.olderHermesLimit {
            let version = await roster.hermesVersion(waitingUpTo: .seconds(5))
            if file.data.count > FileUpload.limit(hermesVersion: version) {
                throw FileRefusal.tooLargeForThisHermes(name: file.name)
            }
        }
        if file.isVideo {
            let authority = try await roster.sessionAuthority()
            try await staged.attachVideo(name: file.name, data: file.data, scope: mediaParams(runtime: runtime, [:]),
                                         sessionAuthority: authority) { call in
                try await roster.request(call.method, call.params, timeout: .seconds(120))
            }
            return nil
        }
        // Hermes 1.0's session authority has no `pdf.attach`: a PDF goes as a file there.
        if file.isPDF, (try? await roster.sessionAuthority()) != true {
            do {
                let result = try await roster.request("pdf.attach", mediaParams(runtime: runtime, [
                    "content_base64": .string(file.data.base64EncodedString()),
                    "filename": .string(file.name),
                ]), timeout: .seconds(120))
                if result["attached"]?.boolValue != false {
                    staged.staged(result) // its pages go as photos
                    return AttachedFiles.pdfNote(name: file.name)
                }
            } catch where FileRefusal(name: file.name, refusing: error) == nil {
                // A lost session or socket is the send's to handle, not a reason to go as a file.
                throw error
            } catch {
                // No pdftoppm on the gateway, or a PDF over its 50 MB: it goes as a file instead.
            }
        }
        let result: JSONValue
        do {
            result = try await roster.request("file.attach", mediaParams(runtime: runtime, [
                "data_url": .string(file.dataURL),
                "name": .string(file.name),
            ]), timeout: .seconds(120))
        } catch {
            // Hermes's own words are an exception's text ("[Errno 28] …"): say it plainly, with the
            // file's name (`docs/composer.md` §2). Anything else is the send's to handle.
            throw FileRefusal(name: file.name, refusing: error) ?? error
        }
        return result["ref_text"]?.stringValue ?? "@file:\(result["path"]?.stringValue ?? file.name)"
    }

    /// Bot Chats never reset: `/new` compacts the conversation instead, like Desktop.
    private func compactBotChat(runtime: String, wasReset: Bool) async throws {
        guard let roster else { return }
        pendingUser = nil
        apply(.status(String(localized: "Compacting context…")))
        let result = try await roster.request("session.compress", ["session_id": .string(runtime)], timeout: .seconds(300))
        let headline = result["summary"]?["headline"]?.stringValue ?? String(localized: "Compacted the conversation.")
        resetReadingContinuity()
        live = nil
        // Read like any catch-up, so messages scrolled to stay.
        let read = beginHistoryRead()
        if botName != nil, let stored = sessionID, let transcript = try? await fetchLatest(stored) {
            guard await apply(transcript, read: read) else { return }
        }
        guard !Task.isCancelled else { return }
        let note = wasReset
            ? String(localized: "Bot Chats are one continuous conversation, so this one was compacted instead. \(headline)")
            : headline
        appendLocal(.notice(Notice(id: "compact-\(UUID().uuidString)", kind: "compaction", text: note)))
        completedTurns += 1
        if workspace?.currentConversation === self { ChatSounds.play(.received) }
    }

    private func waitForBotTurn() async {
        guard live != nil, live?.isFinished == false || settleFallback != nil else { return }
        // Hermes just answered the send: the quiet is counted from here.
        heardAt = .now
        watchQuietTurn()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Never strand an earlier waiter.
                botTurnDone?.resume()
                botTurnDone = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settle() }
        }
    }

    private func finishBotTurn() async {
        let generation = botTurnGeneration
        defer {
            if botTurnGeneration == generation {
                isBotTurnOpen = false
                // Its quiet watch ends with it, unless a turn started meanwhile works on.
                if live?.isFinished != false {
                    quietTurnWatch?.cancel()
                    quietTurnWatch = nil
                }
            }
        }
        endDelivery()
        if roster != nil || canLoadTranscript {
            await finishTurn { try await self.fetchLatest($0) }
        }
    }

    /// A normal chat's runtime id over the gateway: resume its stored session, or create one
    /// (with this chat's model and effort) and file it in the sidebar.
    private func ensureChatRuntime() async throws -> String {
        guard let roster = gatewayRoster else { throw GatewaySocket.Failure.notConnected }
        if sessionID != nil {
            return try await attachForSend()
        }
        let createdProfile = gatewayProfile
        let chat = SessionWire.NewChat(
            requestKey: newChatCreateKey, profile: createdProfile, model: model?.model, provider: model?.provider,
            reasoningEffort: reasoningEffort?.rawValue, title: newChatTitle
        )
        // In the shape the socket's gateway takes (`docs/chat.md` §2): the old one on Hermes Agent
        // 1.0 would turn the socket's prompts into requests a Bot's answer never reaches.
        let created = try await roster.request { SessionCall(method: "session.create", params: SessionWire.create(chat, sessionAuthority: $0)) }
        guard let runtime = created["session_id"]?.stringValue, let stored = created["stored_session_id"]?.stringValue else {
            throw HermesError.invalidResponse("session.create")
        }
        runtimeSessionID = runtime
        replayCursor = ReplayCursor()
        appliedRunSettings = RunSettings(model: model, effort: reasoningEffort)
        modelFollow.sent(model, effort: ChatModelFollow.Effort(reasoningEffort))
        roster.attach(self)
        sessionID = stored
        // Another profile's new chat keeps its row under that profile (`docs/inbox.md` §9), so
        // its keys, history reads and notices all name the profile the create ran in.
        var row = HermesSession(id: stored, title: newChatTitle)
        if let profile = createdProfile, !ProfileRows.isHome(profile, home: workspace?.bot.profileName) {
            row.profile = profile
            row.keyProfile = profile
        }
        stableKey = row.stableID
        waitingChatCreated(stored)
        if let workspace { inspectorStore?.restore(chatKey: row.stableID, workspaceID: workspace.id) }
        if let info = LiveWorkspace(info: created["info"]) { liveWorkspace = info }
        sessionReported(created["info"])
        // `session.create` applied the model and level it was given; an older gateway's info
        // leaves the level out, so keep the requested one as the baseline rather than treating it
        // as unknown and sending it again (or resetting it) on the first message.
        if appliedRunSettings?.effortKnown == false {
            appliedRunSettings?.effort = reasoningEffort
            appliedRunSettings?.effortKnown = true
            if let appliedRunSettings { recordModelSent(appliedRunSettings) }
        }
        apply(.sessionChanged(stored))
        workspace?.adopt(self, session: row)
        return runtime
    }

    /// The chat's model and reasoning effort, set on its gateway session when they change. A runtime
    /// Hermes no longer has (4001) is resumed and the pick set on the new one, so the message that
    /// follows runs on it. A switch Hermes holds for confirmation waits for the person here, before
    /// the caller's prompt goes: the message is never sent on a model Hermes held back
    /// (`docs/sessions-and-models.md` §4 and §4.1). Returns the runtime the prompt must go to.
    private func applyRunSettings(runtime: String, roster: BotRoster) async throws -> String {
        let wanted = RunSettings(model: model, effort: reasoningEffort)
        guard wanted != appliedRunSettings else {
            // The turn goes with what the session already has, the gateway's default included, so a
            // pick made here is settled and the chat follows other devices again.
            recordModelSent(appliedRunSettings)
            return runtime
        }
        // A gateway with the session authority refuses `config.set model`
        // (`4001 use_session_mutation_model`) and writes nothing, so a pick sent that way never
        // lands and its message runs on the old model. There a pick is the revision-fenced
        // `session.mutate` operation (`docs/sessions-and-models.md` §4). A gateway without the
        // authority keeps the config write.
        let modelSwitch: ModelSwitchCall? = ((try? await roster.sessionAuthority()) == true)
            ? ModelSwitchCall(profile: gatewayProfile) { method, params in
                try await roster.request(method, params)
            }
            : nil
        let confirmTokens = ModelSwitchConfirmTokens()
        let writeConfig: @Sendable (String, String, String) async throws -> JSONValue = { runtime, key, value in
            try await roster.request("config.set", [
                "session_id": .string(runtime), "key": .string(key), "value": .string(value),
            ])
        }
        let writeConfirmedConfig: @Sendable (String, String, String) async throws -> JSONValue = { runtime, key, value in
            try await roster.request("config.set", [
                "session_id": .string(runtime), "key": .string(key), "value": .string(value),
                "confirm_expensive_model": .bool(true),
            ])
        }
        let askAboutSwitch: @Sendable (ModelSelection, String) async throws -> ModelSwitchDecision = { [weak self] selection, message in
            guard let self else { throw CancellationError() }
            return try await self.awaitModelConfirmation(selection: selection, message: message)
        }
        let resumeForSettings: @Sendable () async throws -> RunSettingsApply.Reattach = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.reattachForRunSettings()
        }
        let mutatePick: (@Sendable (String, ModelSelection?, ReasoningEffort?, Bool) async -> ConfigSetAnswer)?
        if let modelSwitch {
            mutatePick = { @Sendable runtime, model, effort, confirmed in
                do {
                    if let model {
                        let key = "\(model.provider)|\(model.model)"
                        let answer = try await modelSwitch.pickModel(
                            sessionID: runtime, model: model, effort: effort,
                            confirm: confirmed ? confirmTokens.token(for: key) : nil
                        )
                        if case .confirmRequired(_, let token) = answer, !token.isEmpty {
                            confirmTokens.store(token, for: key)
                        }
                        return answer.configSetAnswer
                    }
                    return try await modelSwitch.pickEffort(sessionID: runtime, effort: effort).configSetAnswer
                } catch {
                    return ConfigSetAnswer(result: nil, error: error)
                }
            }
        } else {
            mutatePick = nil
        }
        let outcome = try await RunSettingsApply.run(
            wanted: wanted,
            applied: appliedRunSettings,
            runtime: runtime,
            set: writeConfig,
            reattach: resumeForSettings,
            confirmSet: writeConfirmedConfig,
            confirm: askAboutSwitch,
            mutate: mutatePick
        )
        appliedRunSettings = outcome.applied
        if !outcome.modelApplied {
            // The pick didn't take, or the person kept the model the chat had: the chat shows the
            // model its session really runs, and the message says which one it went with when
            // there is anything to say.
            self.model = outcome.applied?.model
            if let notice = outcome.notice {
                appendLocal(.notice(Notice(id: "model-switch-\(UUID().uuidString)", kind: "model", text: notice)))
            }
        } else if wanted.model != nil {
            // A confirmed switch took: the chip shows the pick this message runs on.
            self.model = outcome.applied?.model
        }
        recordModelSent(outcome.applied)
        // A level that didn't take is left for the next send, still an unsent local choice:
        // protect it from remote reports until then.
        if !outcome.effortApplied, wanted.effort != outcome.applied?.effort {
            modelFollow.picked()
        }
        return outcome.runtime
    }

    /// Records what this device just set on the live session for the chat's follow state, with the
    /// level's known/unknown state so an older gateway's missing level stays unknown.
    private func recordModelSent(_ settings: RunSettings?) {
        guard let settings else {
            modelFollow.sent(nil)
            return
        }
        if settings.effortKnown {
            modelFollow.sent(settings.model, effort: ChatModelFollow.Effort(settings.effort))
        } else {
            modelFollow.sent(settings.model)
        }
    }

    /// Hermes held the switch back: the message waits here until the person answers, and ends with
    /// `CancellationError` when the turn does first (Stop, the chat closing). Returns only once
    /// answer or cancellation has happened (`docs/sessions-and-models.md` §4.1).
    private func awaitModelConfirmation(
        selection: ModelSelection, message: String
    ) async throws -> ModelSwitchDecision {
        let gate = ModelConfirmationGate()
        // While the person decides, the chat shows the model Hermes still runs.
        model = appliedRunSettings?.model
        modelConfirmGate = gate
        isAwaitingModelConfirmation = true
        modelConfirmation = ModelConfirmation(selection: selection, message: message)
        // The message waits on the person, not the gateway: it stays on the device, so a relaunch
        // while the alert is up brings it back held in Up Next instead of losing it, and never
        // sends it again by itself (`settleOutbox`, `docs/sessions-and-models.md` §4.1).
        outgoingIsKept = true
        saveOutbox()
        defer {
            isAwaitingModelConfirmation = false
            // The alert is answered, or the turn ended: it never stays up over a question nobody
            // is waiting on any more.
            if modelConfirmGate === gate {
                modelConfirmGate = nil
                modelConfirmation = nil
            }
        }
        return try await gate.wait()
    }

    /// `config.set` found this chat's runtime gone: resumes it, and says what Hermes reports for the
    /// one it got, so `RunSettingsApply` can set what still differs before the prompt.
    private func reattachForRunSettings() async throws -> RunSettingsApply.Reattach {
        runtimeSessionID = nil
        let runtime = try await ensureRuntime()
        // `appliedRunSettings` is read here, after the resume: attaching set it from the model and
        // level Hermes reports for the runtime it gave back, so `RunSettingsApply` sees what the
        // new runtime really runs and sets the chat's pick again where it differs.
        // Opening the resumed session may also have taken another device's pick (`ChatModelFollow`):
        // what the chat wants now is what goes on the new runtime.
        return RunSettingsApply.Reattach(
            runtime: runtime, applied: appliedRunSettings,
            wanted: RunSettings(model: model, effort: reasoningEffort)
        )
    }

    /// The person picked the chat's model on this device: it wins over another device's pick for
    /// this device's next message (`docs/sessions-and-models.md` §4).
    func pickModel(_ selection: ModelSelection?) {
        model = selection
        modelFollow.picked()
    }

    /// The person picked the chat's reasoning level on this device (Auto is nil). Like a model
    /// pick, it wins over another device's report until this device's next send, and an effort-only
    /// pick (Auto included) is protected the same way as a model pick.
    func pickEffort(_ effort: ReasoningEffort?) {
        reasoningEffort = effort
        modelFollow.picked()
    }

    /// The chat's row in the chat list named its model (`HermesSession.model`).
    func sessionRowReported(model reported: String?) {
        guard !isBotChat, let reported else { return }
        guard let adopted = modelFollow.reported(ChatModelFollow.Report(model: reported, source: .row),
                                                 current: model, options: modelOptions) else { return }
        model = adopted
    }

    /// The socket's session info (`session.resume`, `session.create`, `session.info`) named the
    /// session's model, provider and level. The session is authoritative for ordinary gateway
    /// chats: adopt the model/provider and level as a pair when no unsent local pick protects them,
    /// while always tracking the server's baseline for the actual send.
    private func sessionReported(_ info: JSONValue?, snapshot: Bool = false) {
        guard !isBotChat, let info, let report = ChatModelFollow.Report(info: info) else { return }
        let current = RunSettings(model: model, effort: reasoningEffort)
        let observation = modelFollow.observed(
            report, current: current, options: modelOptions,
            turnRunning: info["running"]?.boolValue == true || isWorking, snapshot: snapshot
        )
        if let baseline = observation.baseline { appliedRunSettings = baseline }
        if let adopted = observation.adopted {
            model = adopted.model
            reasoningEffort = adopted.effort
        }
    }

    /// The person confirmed the model Hermes asked about: the message that asked goes on it, once
    /// the switch takes (`docs/sessions-and-models.md` §4.1).
    func confirmModel(_ confirmation: ModelConfirmation) {
        guard confirmation.id == modelConfirmation?.id, let gate = modelConfirmGate else { return }
        modelConfirmation = nil
        modelConfirmGate = nil
        model = confirmation.selection
        Task { await gate.resolve(.switchToThePickedModel) }
    }

    /// Keep Current Model, Esc, or the alert closing any other way: the message goes with the model
    /// the chat had, and there is nothing to tell.
    func keepCurrentModel(_ confirmation: ModelConfirmation) {
        guard confirmation.id == modelConfirmation?.id, let gate = modelConfirmGate else { return }
        modelConfirmation = nil
        modelConfirmGate = nil
        Task { await gate.resolve(.keepCurrentModel) }
    }

    /// The alert went away without a button (its screen closed): that is Keep Current Model, so the
    /// message is never left waiting on an alert nobody can see.
    func dismissModelConfirmation() {
        guard let confirmation = modelConfirmation else { return }
        keepCurrentModel(confirmation)
    }

    /// Events for this chat, routed by the roster.
    func receive(_ event: GatewayEvent) {
        heardAt = .now
        // Helpers report on this session, during the turn and after it (background delegation):
        // the helper store keeps its own state and never reopens the turn. Their events wait for a
        // catch-up and apply once like any other, so a replay after a reconnect can't repeat them.
        if event.type.hasPrefix("subagent.") {
            switch EventIntake.decide(catchingUp: catchUpBuffer != nil, event: event, cursor: &replayCursor) {
            case .buffer: catchUpBuffer?.append(event)
            case .drop: break
            case .apply: helpers.receive(event)
            }
            return
        }
        if event.type == "tool.start" || event.type == "tool.complete", event.payload["name"]?.stringValue == "delegate_task" {
            helpers.delegationEvent(event)
        }
        // A widget was made or updated: its payload rides in the result (`docs/widgets.md` §2).
        if event.type == "tool.complete", event.payload["name"]?.stringValue == WidgetToolResult.widgetTool {
            receiveWidgetResult(event.payload["result"])
        }
        // A background process started: its step shows it.
        if event.type == "tool.complete", ["terminal", "message_agent"].contains(event.payload["name"]?.stringValue ?? "") {
            linkStartedProcess(event.payload)
        }
        // A file changed: localhost Previews reload, open files and Changes catch up.
        if event.type == "tool.complete", let raw = event.payload["inline_diff"]?.stringValue, let diff = InlineDiff.unified(raw) {
            inspectorStore?.filesChanged(paths: Self.diffPaths(diff))
        }
        // Hermes tells no one else when a device answers a request: while a card is up and the
        // chat moves on, ask which requests it still waits on (`RequestSync`).
        if !shownRequestCards.isEmpty, !["request.cancel", "connection.request", "connection.update"].contains(event.type) {
            scheduleRequestSync()
        }
        switch event.type {
        case "request.cancel":
            let id = event.payload["id"]?.stringValue
            // Only withdrawing the approval on the card clears it (the turn reads that as answered);
            // a withdrawn one still waiting its turn just leaves the queue.
            let isShownApproval = event.payload["method"]?.stringValue == "approval" && id != nil && pendingApproval?.gatewayRequestID == id
            withdrawRequest(id: id, method: event.payload["method"]?.stringValue, reason: event.payload["reason"]?.stringValue)
            if !isShownApproval { return }
        case "connection.request":
            if let request = HermesRequest.connection(from: event.payload) { receive(request) }
            return
        case "connection.update":
            updateConnection(event.payload)
            return
        case "session.info":
            if let yolo = event.payload["yolo"]?.boolValue, yolo != allowsEverything { allowsEverything = yolo }
            // A message waiting in the gateway's own queue (`SubmitAnswer.queuedOnGateway`).
            if let pending = GatewayQueue.pendingOnGateway(in: event.payload), pending.count != waitingOnGateway {
                waitingOnGateway = pending.count
            }
            // A move (`session.workspace.move`) or `session.cwd.set` names the new folder.
            if let info = LiveWorkspace(info: event.payload), info != liveWorkspace { liveWorkspace = info }
            // Another device switched this chat's model (`config.set`).
            sessionReported(event.payload)
        case "review.summary":
            if let text = event.payload["text"]?.stringValue.flatMap(ReviewNote.text) { noteReview(text) }
            return
        case "message.reaction":
            if let row = event.payload["row_id"].flatMap({ $0.stringValue ?? $0.truncatedIntValue.map(String.init) }),
               case .array(let list)? = event.payload["reactions"] {
                reactions["m\(row)"] = list.compactMap { $0["emoji"]?.stringValue }
            }
            return
        case "background.complete":
            let id = event.payload["task_id"]?.stringValue ?? UUID().uuidString
            let answer = event.payload["text"]?.stringValue ?? ""
            if finishBackground(taskID: id, answer: answer) { return }
            let noticeID = "background-\(id)"
            backgroundResults[noticeID] = (backgroundPrompts[id] ?? "", answer)
            appendLocal(.notice(Notice(id: noticeID, kind: "background", text: answer)))
            return
        case "agent.terminal.output":
            guard let id = event.payload["process_id"]?.stringValue else { return }
            let chunk = event.payload["chunk"]?.stringValue ?? ""
            if processTracker[id] != nil {
                pendingOutput[id, default: ""] += chunk
                if outputFlush == nil {
                    outputFlush = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled else { return }
                        self?.flushOutput()
                    }
                }
            } else if !clearedProcesses.contains(id) {
                processTracker.receiveOutput(chunk, for: id)
                publishProcesses(force: true)
                inspector.processOutput(id)
                // Its name, folder and the call that started it.
                Task { await refreshProcesses() }
            }
            return
        case "terminal.close":
            // Hermes closed the Terminal tab (`close_terminal`). Not an exit: the process keeps
            // running, in the list and the chip (`docs/background-processes.md` §1).
            if let id = event.payload["process_id"]?.stringValue {
                processTracker.terminalClosed(id)
                inspector.terminalClosed(id)
            }
            return
        case "status.update" where event.payload["kind"]?.stringValue == "process":
            // A process Hermes watches ended or matched (`notify_on_complete`): look again. Its text
            // is for Hermes, which answers in its next turn, never a line here.
            Task { await refreshProcesses() }
            if GatewayTurnDecoder.isProcessNotice(event.payload["text"]?.stringValue ?? "") { return }
        // Hermes's browser tools, run by this app's browser (`docs/web.md` §6).
        case "browser.controller.command", "browser.controller.cancel":
            inspectorIfLoaded?.browserIfLoaded?.receive(BrowserControlFrame(method: event.type, params: event.payload))
            return
        // Hermes opens and closes the Inspector's Preview (`desktop_preview`) and reveals its panes.
        case "preview.open":
            if let url = event.payload["url"]?.stringValue, !url.isEmpty {
                inspector.previewOpen(url: url, label: event.payload["label"]?.stringValue)
            }
            return
        case "preview.close":
            inspector.previewClose(url: event.payload["url"]?.stringValue ?? "")
            return
        case "pane.reveal":
            if let pane = event.payload["pane"]?.stringValue { inspector.paneReveal(pane) }
            return
        case "preview.restart.complete":
            inspectorStore?.previewServerRestarted()
            return
        case "preview.restart.progress":
            return
        default:
            break
        }
        if event.type == "btw.complete" {
            let id = event.payload["task_id"]?.stringValue ?? ""
            let answer = event.payload["text"]?.stringValue ?? ""
            if let index = asides.firstIndex(where: { $0.id == id }) {
                asides[index].answer = answer
            } else {
                asides.append(Aside(id: id, question: event.payload["question"]?.stringValue ?? "", answer: answer))
            }
            return
        }
        if event.type == "session.replay_gap" {
            // Hermes stopped sending this socket the chat's events: it fell too far behind. The
            // chat attaches again, replays what Hermes still holds and takes the rest from the
            // stored chat (`docs/chat.md` §2).
            live?.noteGap()
            botChatReconnected()
            return
        }
        if event.type == "session.reclaimed" {
            // The gateway put this idle chat to sleep; the next message resumes it.
            isResting = true
            runtimeSessionID = nil
            replayCursor = ReplayCursor()
            nextTurn = NextTurnHold()
            pendingRemoteTurn = nil
            appliedRunSettings = nil
            if !items.isEmpty {
                addReceipt(String(localized: "This chat was resting · it picks up where you left off"), symbol: "moon.zzz")
            }
            // Don't leave locally tracked processes or helpers frozen in Running with a nil runtime
            // id: re-attach immediately if on screen, otherwise mark for refresh on next open.
            let hasRunningProcesses = processTracker.processes.contains(where: \.isRunning)
            let hasLiveHelpers = helpersIfLoaded?.hasLiveHelpers == true
            if hasRunningProcesses || hasLiveHelpers {
                needsProcessList = true
                if isOnScreen, sessionID != nil, gatewayRoster?.isConnected == true {
                    Task { _ = await attachGatewayChat() }
                }
            }
            return
        }
        // Replays and live delivery can overlap after a reconnect: hold events during a catch-up
        // and apply each once.
        switch EventIntake.decide(catchingUp: catchUpBuffer != nil, event: event, cursor: &replayCursor) {
        case .buffer:
            catchUpBuffer?.append(event)
            return
        case .drop:
            return
        case .apply:
            break
        }
        // An approval or question Hermes Agent 0.23 asks, or stopped waiting on, as a session
        // event: its card is raised or taken down like a server request's.
        if let prompt = SessionPromptEvent(event) {
            receive(prompt)
            return
        }
        // The next turn's, while the last one still finishes: it starts once that one has handed over.
        if nextTurn.holds(.event(event), startsTurn: Self.turnEvents.contains(event.type), turnEnded: turnHasEnded) {
            releaseNextTurn()
            return
        }
        applyTurnEvent(event)
    }

    /// The turn on screen has ended and is being finished: a turn that starts now is the next one.
    private var turnHasEnded: Bool {
        live?.isFinished == true || (live == nil && isFinishing)
    }

    /// The next turn's events held while the last one finished (`NextTurnHold`), once it has
    /// handed over: they start that turn, in order, as if they came now. A carried-over steer or a
    /// message the gateway held shows as its message (`takeExpectedFromGateway`), never as missed.
    private func releaseNextTurn() {
        guard nextTurn.isHolding, live == nil, !isFinishing else { return }
        let held = nextTurn.release()
        LoadTrace.mark(stableKey ?? "?", "next turn: \(held.count) events held while the last one finished")
        for item in held {
            switch item {
            case .event(let event):
                // A turn after that one, all inside the finish: it waits for that one's end in turn.
                if nextTurn.holds(item, startsTurn: Self.turnEvents.contains(event.type), turnEnded: turnHasEnded) { continue }
                applyTurnEvent(event)
            case .approval(let approval):
                receive(approval)
            }
        }
    }

    private func applyTurnEvent(_ event: GatewayEvent) {
        // Every event, a turn on screen or not: the chat's model switches span its turns.
        let decoded = modelSwitches.filter(GatewayTurnDecoder.decode(event))
        for case .modelSwitch(.fallback(let route)) in decoded.map(\.event) { modelFollow.fellBack(to: route.fallback) }
        if live == nil {
            guard Self.turnEvents.contains(event.type), !isFinishing else { return }
            beginRemoteTurn()
            Task { await readRemoteTurn() }
        }
        connectionNote = nil
        if Self.turnEvents.contains(event.type) || event.type == "message.complete" {
            executionFence.event(event.executionGeneration, turn: live?.turn.id)
            turnGate.take()
            endDelivery()
        }
        for item in decoded {
            switch item.event {
            case .settled:
                // Idle before Hermes took the prompt (it builds a chat's agent first): not the end.
                if turnGate.settles() { settle() }
            case .titleChanged:
                if !isBotChat { workspace?.titleChanged(in: self) }
            case .held(let hold):
                turnHeld(hold)
            default:
                trackSteers(item.event)
                applyToLive(item)
            }
        }
        if live?.isFinished == true, settleFallback == nil {
            // Older backends may not send the settle; don't wait forever for it.
            settleFallback = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.settle()
            }
        }
    }

    /// The files a unified diff touches (`+++ b/path`).
    static func diffPaths(_ diff: String) -> [String] {
        diff.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("+++ ") else { return nil }
            var path = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            if path == "/dev/null" { return nil }
            if path.hasPrefix("b/") { path.removeFirst(2) }
            return path
        }
    }

    /// An approval the backend asked for (a server→client request).
    func receive(_ approval: ApprovalRequest) {
        // Asked by the next turn while the last one still finishes: it waits with that turn's events.
        if nextTurn.holds(.approval(approval), startsTurn: true, turnEnded: turnHasEnded) {
            releaseNextTurn()
            return
        }
        if live == nil { beginRemoteTurn() }
        // Parallel tool calls ask at once: keep the others waiting behind the card.
        if let current = pendingApproval, current.id != approval.id {
            if !waitingApprovals.contains(where: { $0.id == approval.id }) { waitingApprovals.append(approval) }
            return
        }
        apply(.approvalRequested(approval))
    }

    // MARK: Requests (docs/quick-actions.md)


    /// Turns "allow everything in this chat" on or off (`config.set yolo`, session scope).
    func setAllowsEverything(_ on: Bool) {
        allowsEverything = on
        guard let roster = gatewayRoster else { return }
        Task {
            guard let runtime = try? await ensureRuntime() else { return }
            _ = try? await roster.request("config.set", ["key": .string("yolo"), "value": .string(on ? "on" : "off"), "session_id": .string(runtime), "scope": .string("session")])
        }
        addReceipt(on ? String(localized: "Everything is allowed in this chat") : String(localized: "Commands ask again in this chat"), symbol: on ? "bolt.shield" : "shield")
    }

    /// Deny, then tell Hermes why (a Steer Now while the turn runs).
    func deny(_ approval: ApprovalRequest, saying note: String) {
        respond(to: approval, with: .deny)
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        dispatchCommand("steer", argument: text, fromComposer: false)
    }

    /// Every approval waiting, the card's first.
    var approvalQueue: [ApprovalRequest] {
        (pendingApproval.map { [$0] } ?? []) + waitingApprovals
    }

    /// Everything waiting on the person, approvals first: what the dock steps through.
    var waitingItems: [WaitingItem] {
        WaitingItem.all(approvals: approvalQueue, requests: requests)
    }

    /// The request a card or the dock shows: the one stepped to, else the oldest. An approval
    /// still takes the card first.
    var shownRequest: HermesRequest? {
        if case .request(let request)? = WaitingItem.shown(waitingItems, selected: shownWaitingID)?.item { return request }
        return requests.first
    }

    /// Where Send takes the composer's words while something waits on the person
    /// (`ComposerRoute`, `docs/quick-actions.md` §1 and §7): the answer to the question on show,
    /// or a message, and why.
    var composerRoute: ComposerRoute {
        // Editing a sent or queued message is never an answer.
        guard editing == nil, editingQueued == nil else { return .none }
        let shown = WaitingItem.shown(waitingItems, selected: shownWaitingID)?.item
        var steps: ClarifySteps?
        if case .request(let request)? = shown { steps = clarifySteps[request.id] }
        return ComposerRoute.decide(shown: shown, steps: steps, draft: ComposerRoute.Draft(
            hasAttachments: !attachments.isEmpty || !files.isEmpty,
            hasQuote: !replyingTo.isEmpty,
            isCommand: draftCommand != nil || draft.trimmingCharacters(in: .whitespaces).hasPrefix("/")
        ))
    }

    /// The strip that says where the draft goes when Send won't answer the question on show
    /// (`composerNotAnswer`); HermesKit decides when it shows (`ComposerRoute.strip`).
    var composerNotAnswerStrip: ComposerNotAnswerStrip? {
        composerRoute.strip(hasDraftText: hasDraftText, sendNextPicked: followUpMode == .sendNext)
            .map { ComposerNotAnswerStrip($0, mode: followUpMode) }
    }

    /// The card's steps for `request`, as the card and the composer share them.
    func steps(for request: HermesRequest) -> ClarifySteps? {
        guard case .clarify(let questions) = request.kind, questions.count > 1 else { return nil }
        if let steps = clarifySteps[request.id], steps.questions == questions { return steps }
        return ClarifySteps(questions: questions)
    }

    /// Sends what's in the composer as the answer to the question on show, by its id, the way the
    /// card's own field does; on a card of several questions it saves the step on show, and the
    /// last sends them all. Both transports answer through `answer(_:with:receipt:)`.
    private func sendComposerAnswer() -> Bool {
        let route = composerRoute
        guard route.answers, case .request(let request)? = WaitingItem.shown(waitingItems, selected: shownWaitingID)?.item else { return false }
        let said = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return false }
        switch route {
        case .answer:
            guard let result = route.answer(said) else { return false }
            draft = ""
            answer(request, with: result, receipt: String(localized: "Answered · \(said)"))
        case .answerStep(let number, let count, _):
            guard var steps = steps(for: request) else { return false }
            draft = ""
            if steps.record(said) {
                answerSteps(request, steps)
            } else {
                steps.savedFromComposer = true
                clarifySteps[request.id] = steps
                AccessibilityNotification.Announcement(String(localized: "Answer saved. Question \(number + 1) of \(count).")).post()
            }
        case .none, .message, .command:
            return false
        }
        return true
    }

    /// Sends every answer of a card of several questions, from the card or the composer.
    func answerSteps(_ request: HermesRequest, _ steps: ClarifySteps) {
        let given = steps.given
        let receipt = given.isEmpty
            ? String(localized: "Skipped · \(ClarifySteps.short(steps.questions[0].question))")
            : String(localized: "Answered · \(given.joined(separator: " · "))")
        answer(request, with: steps.result, receipt: receipt)
    }

    /// Who's asking, for card headers: "Hermes", or the Bot.
    var askerName: String {
        if let botName { return roster?.bot(named: botName)?.title ?? botName }
        return "Hermes"
    }

    func receive(_ request: HermesRequest) {
        guard !requests.contains(where: { $0.id == request.id }) else { return }
        moveCards { requests.append(request) }
    }

    private func receive(_ prompt: SessionPromptEvent) {
        switch prompt {
        case .asked(let asked):
            if let card = sessionPrompts.ask(asked) { raise(card) }
        case .settled(let id, _):
            if let ending = sessionPrompts.settle(id) { takeDownSessionPrompt(id, ending: ending) }
        }
    }

    private func raise(_ card: SessionPromptCard) {
        switch card {
        case .approval(let approval): receive(approval)
        case .question(let request): receive(request)
        }
    }

    /// Hermes stopped waiting on session prompt `id` while its card was up here: it goes, saying
    /// whether it was answered on another device or ran out of time.
    private func takeDownSessionPrompt(_ id: String, ending: SessionPrompts.Ending) {
        let isApproval = pendingApproval?.gatewayRequestID == id || waitingApprovals.contains { $0.gatewayRequestID == id }
        if let shown = pendingApproval, shown.gatewayRequestID == id { apply(.approvalResolved(requestID: shown.requestID)) }
        withdrawRequest(id: id, method: isApproval ? "approval" : nil, reason: ending == .timedOut ? "timeout" : "resolved")
    }

    /// Sends the card's answer. `receipt` is the line left in the chat; never put a secret in it.
    func answer(_ request: HermesRequest, with result: JSONValue, receipt: String?, symbol: String = "checkmark.circle") {
        // A double tap answers once.
        guard requests.contains(where: { $0.id == request.id }) else { return }
        // A `/v1/runs` turn's question goes back over HTTP, whatever else this gateway talks.
        if runQuestions.owns(request.id) {
            answerRunQuestion(request, with: result, receipt: receipt, symbol: symbol)
            return
        }
        guard let roster = gatewayRoster else {
            // Nothing to send it on: the card stays to be answered.
            banner = .invalidResponse(String(localized: "\(gatewayName) isn't connected, so that didn't go. Answer again when it's back."))
            return
        }
        moveCards { requests.removeAll { $0.id == request.id } }
        connectionStates[request.id] = nil
        let carriesSecret = request.kind.carriesSecret
        // A password or code's receipt waits until it went. A question's answer stays next to it
        // (`SettledQuestion`); a secret's never does.
        if let receipt, !carriesSecret { addReceipt(receipt, symbol: symbol, question: SettledQuestion.local(request: request, result: result)) }
        switch request.kind {
        case .clarify, .choose:
            // Kept until Hermes has it, like an approval (`AnswerLedger`).
            sendAnswer(result, to: request.id, about: Self.title(of: request), roster: roster)
        case .secret, .sudo, .vaultUnlock, .vaultSaveLogin, .vaultCode:
            // A password or key is never kept for later: with no socket to take it now, the card
            // comes back to be answered again.
            Task {
                // Never sent to a request Hermes stopped waiting on.
                guard await stillWaitsOn(request.id) else {
                    addReceipt(String(localized: "Not sent · already answered on another device"), symbol: "info.circle")
                    return
                }
                if await roster.respond(to: request.id, result: result) {
                    if let receipt { addReceipt(receipt, symbol: symbol) }
                    return
                }
                if !requests.contains(where: { $0.id == request.id }) { moveCards { requests.append(request) } }
                banner = .invalidResponse(String(localized: "\(gatewayName) isn't connected, so that didn't go. Answer again when it's back."))
            }
        case .connection:
            Task {
                guard let runtime = runtimeSessionID else { return }
                _ = try? await roster.request("connection.respond", [
                    "owner": .object(["type": .string("session"), "session_id": .string(runtime)]),
                    "op_id": .string(request.id),
                    "result": result,
                ])
            }
        }
    }

    /// `connection.respond`'s result: a status (and values) per target.
    static func connectionResult(_ answers: [String: (String, [String: JSONValue])]) -> JSONValue {
        .object(["targets": .array(answers.sorted { $0.key < $1.key }.map { name, answer in
            var target: [String: JSONValue] = ["name": .string(name), "status": .string(answer.0)]
            if !answer.1.isEmpty { target["env"] = .object(answer.1) }
            return .object(target)
        })])
    }

    /// Answers a connection but keeps its card, which then follows `connection.update` (OAuth).
    func respondToConnection(_ request: HermesRequest, targets: [String: (String, [String: JSONValue])]) async {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID else { return }
        _ = try? await roster.request("connection.respond", [
            "owner": .object(["type": .string("session"), "session_id": .string(runtime)]),
            "op_id": .string(request.id),
            "result": Self.connectionResult(targets),
        ])
    }

    /// Signs in through the browser for a connection card, then tells Hermes the browser came back
    /// (`connectors.operation.wake`): the same flow as Settings → Apps and Tools. The card keeps
    /// following `connection.update`.
    func signIn(_ request: HermesRequest, at url: URL) async {
        let back = await BrowserSignIn.shared.open(url)
        guard let roster = gatewayRoster, let runtime = runtimeSessionID else { return }
        _ = try? await roster.request("connectors.operation.wake", [
            "owner": .object(["type": .string("session"), "session_id": .string(runtime)]),
            "op_id": .string(back?.connectionDoneOperation ?? request.id),
        ])
    }

    func skip(_ request: HermesRequest) {
        answer(request, with: request.skipResult, receipt: String(localized: "Skipped · \(Self.title(of: request))"), symbol: "arrow.uturn.forward.circle")
    }

    /// Answers several approvals the same way (the batch card).
    /// Answers the approvals the card showed (`shown`, their ids): one that arrived after it drew
    /// waits for its own answer.
    func respondToAll(with choice: ApprovalChoice, shown: [String]) {
        let all = approvalQueue.filter { shown.contains($0.id) }
        waitingApprovals.removeAll { shown.contains($0.id) }
        for approval in all {
            respond(to: approval, with: choice, quietly: true)
        }
        if let first = all.first {
            addApprovalReceipt(for: first, choice: choice, count: all.count)
        }
    }

    private func showNextApproval() {
        guard pendingApproval == nil, !waitingApprovals.isEmpty else { return }
        let next = waitingApprovals.removeFirst()
        apply(.approvalRequested(next))
    }

    /// Hermes withdrew a request (`request.cancel`): clear only its card, and say why.
    private func withdrawRequest(id: String?, method: String?, reason: String?) {
        guard let id else { return }
        answers.forget(id)
        let receipt = Self.withdrawalReceipt(reason)
        var matched = false
        // A question keeps its place in the chat, with how the wait ended.
        let question = requests.first { $0.id == id }.flatMap { request in
            Self.withdrawalOutcome(reason, request: request).flatMap { SettledQuestion.withdrawn(request: request, outcome: $0) }
        }
        if requests.contains(where: { $0.id == id }) {
            moveCards { requests.removeAll { $0.id == id } }
            connectionStates[id] = nil
            matched = true
        }
        if waitingApprovals.contains(where: { $0.gatewayRequestID == id }) {
            waitingApprovals.removeAll { $0.gatewayRequestID == id }
            matched = true
        }
        if method == "approval", pendingApproval?.gatewayRequestID == id {
            matched = true
            DispatchQueue.main.async { [weak self] in self?.showNextApproval() }
        }
        if matched, let receipt { addReceipt(receipt.text, symbol: receipt.symbol, question: question) }
    }

    /// How a question's wait ended, by `request.cancel`'s reason, as its item says it.
    private static func withdrawalOutcome(_ reason: String?, request: HermesRequest) -> SettledQuestion.Outcome? {
        switch reason {
        case "timeout": .timedOut(after: request.deadline.map { $0.timeIntervalSince(request.receivedAt) })
        case "resolved": .elsewhere
        case "interrupted": .interrupted
        default: nil
        }
    }

    /// The line a card leaves when Hermes stops waiting on it, by `request.cancel`'s reason
    /// (`docs/quick-actions.md` §1); none for a reason without one.
    private static func withdrawalReceipt(_ reason: String?) -> (text: String, symbol: String)? {
        switch reason {
        case "timeout": (String(localized: "Hermes stopped waiting · no answer in time"), "clock")
        case "resolved": (String(localized: "Answered on another device"), "checkmark.circle.fill")
        case "interrupted": (String(localized: "Cancelled · you stopped this reply"), "stop.circle")
        default: nil
        }
    }

    /// The request cards up in this chat that Hermes lists in `open_requests` (connection requests
    /// are tracked by their own operation, not here).
    private var shownRequestCards: [RequestSync.Card] {
        // A `/v1/runs` turn's question is Hermes's run's, not the socket's: the socket never lists
        // it, and its card comes and goes with the run (`RunQuestions`).
        // Nor does it list Hermes Agent 0.23's session prompts: they end with `<kind>.settled`.
        let cards = requests.filter {
            if case .connection = $0.kind { false } else { !runQuestions.owns($0.id) && !sessionPrompts.owns($0.id) }
        }.map { RequestSync.Card(id: $0.id, deadline: $0.deadline) }
        let approvals = ([pendingApproval].compactMap { $0 } + waitingApprovals).compactMap(\.gatewayRequestID)
            .filter { !sessionPrompts.owns($0) }
        return cards + approvals.map { RequestSync.Card(id: $0) }
    }

    /// Takes down the cards for requests Hermes no longer waits on: answered on another device,
    /// or past their deadline (`docs/quick-actions.md` §1).
    private func takeDownEndedRequests(open: Set<String>) {
        let ended = RequestSync.ended(shown: shownRequestCards, open: open, answeredHere: Set(answers.entries.map(\.id)))
        for (id, ending) in ended {
            let isApproval = pendingApproval?.gatewayRequestID == id || waitingApprovals.contains { $0.gatewayRequestID == id }
            // The turn stops waiting for the approval on its card too.
            if let shown = pendingApproval, shown.gatewayRequestID == id { apply(.approvalResolved(requestID: shown.requestID)) }
            withdrawRequest(id: id, method: isApproval ? "approval" : nil, reason: ending == .timedOut ? "timeout" : "resolved")
        }
    }

    private func scheduleRequestSync() {
        guard requestSyncTask == nil else { return }
        requestSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            if let open = await self.openRequestIDs() { self.takeDownEndedRequests(open: open) }
            self.requestSyncTask = nil
        }
    }

    /// The requests Hermes still waits on in this chat (`session.events.since` lists them; it only
    /// reads), or nil when it can't be asked.
    private func openRequestIDs() async -> Set<String>? {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID,
              let result = try? await eventsSince(replayCursor, runtime: runtime, on: roster)
        else { return nil }
        return RequestSync.openIDs(result["open_requests"])
    }

    /// `session.events.since` for this chat's live session. The session authority finds a Bot's
    /// session only in its profile, so it's named there; older gateways never took it.
    private func eventsSince(_ cursor: ReplayCursor, runtime: String, on roster: BotRoster) async throws -> JSONValue {
        let profile = gatewayProfile
        return try await roster.request {
            SessionCall(method: "session.events.since", params: cursor.sinceParams(sessionID: runtime, profile: $0 ? profile : nil))
        }
    }

    /// Whether Hermes still waits on request `id`; true when it can't be asked (the answer then
    /// goes as before, kept until an attach shows how it went).
    private func stillWaitsOn(_ id: String) async -> Bool {
        // The list never names Hermes Agent 1.0's relay requests (`RequestSync.isListed`).
        guard RequestSync.isListed(id), let open = await openRequestIDs() else { return true }
        if !open.contains(id) { takeDownEndedRequests(open: open) }
        return open.contains(id)
    }

    private func updateConnection(_ payload: JSONValue) {
        guard let opID = payload["op_id"]?.stringValue else { return }
        if case .array(let targets)? = payload["targets"] {
            for target in targets {
                guard let name = target["name"]?.stringValue, let state = target["state"]?.stringValue ?? target["status"]?.stringValue else { continue }
                connectionStates[opID, default: [:]][name] = state
            }
        }
        if payload["settled"]?.boolValue == true, let request = requests.first(where: { $0.id == opID }) {
            moveCards { requests.removeAll { $0.id == opID } }
            // Say what happened to each target (pending, initiated, connected, skipped, failed,
            // expired, not_connected), not "Connected" whatever the outcome.
            let states = connectionStates[opID] ?? [:]
            let connected = states.filter { $0.value == "connected" }.keys.sorted()
            let missed = states.filter { $0.value != "connected" && $0.value != "skipped" }.keys.sorted()
            if !connected.isEmpty, missed.isEmpty {
                addReceipt(String(localized: "Connected · \(connected.formatted(.list(type: .and)))"), symbol: "checkmark.seal.fill")
            } else if !connected.isEmpty {
                addReceipt(String(localized: "Connected \(connected.formatted(.list(type: .and))) · \(missed.formatted(.list(type: .and))) didn't connect"), symbol: "checkmark.seal")
            } else if !missed.isEmpty {
                addReceipt(String(localized: "Didn't connect · \(missed.formatted(.list(type: .and)))"), symbol: "xmark.seal")
            } else if states.isEmpty {
                addReceipt(String(localized: "Connected · \(Self.title(of: request))"), symbol: "checkmark.seal.fill")
            } else {
                addReceipt(String(localized: "Skipped · \(Self.title(of: request))"), symbol: "xmark.seal")
            }
        }
    }

    /// Hermes's self-review goes on the reply it reviewed (`ReviewNote.reviewed`): the turn ending
    /// now, carried over to its stored rows as it hands over, or one already in the chat.
    private func noteReview(_ text: String) {
        guard let target = ReviewNote.reviewed(in: items, live: live?.turn) else { return }
        if live?.turn.id == target {
            live?.turn.review = text
        } else {
            turnOverlays[target, default: TurnOverlay()].review = text
            applyOverlays()
        }
    }

    /// `question` is the question the receipt settled: it shows as the settled item, in the reply
    /// of its turn, rather than as a line.
    private func addReceipt(_ text: String, symbol: String, question: SettledQuestion? = nil) {
        var notice = Notice(id: "receipt-\(UUID().uuidString)", kind: "receipt:\(symbol)", text: text)
        notice.question = question
        addReceipt(notice)
    }

    private func addReceipt(_ notice: Notice) {
        // A question answered after the reply finished, before the chat reloaded, still belongs
        // to that turn: the reload files it after the turn's message.
        if live.map({ !$0.isFinished }) ?? false || (notice.question != nil && live != nil) {
            turnReceipts.append(.notice(notice))
        } else {
            appendLocal(.notice(notice))
        }
    }

    /// The answer to question `requestID` never reached Hermes: its item says so in place
    /// (`notSent`), rather than with a second line. False when no item of this chat shows it.
    @discardableResult
    private func markNotSent(_ requestID: String, _ reason: SettledQuestion.NotSentReason) -> Bool {
        func markedQuestion(_ question: SettledQuestion) -> SettledQuestion? {
            guard question.requestID == requestID else { return nil }
            var question = question
            question.outcome = .notSent(reason)
            return question
        }
        func markedItem(_ item: TranscriptItem) -> TranscriptItem? {
            switch item {
            case .notice(var notice):
                guard let question = notice.question.flatMap(markedQuestion) else { return nil }
                notice.question = question
                return .notice(notice)
            case .assistant(var turn):
                guard let index = turn.questions.firstIndex(where: { $0.requestID == requestID }),
                      let question = markedQuestion(turn.questions[index]) else { return nil }
                turn.questions[index] = question
                return .assistant(turn)
            default:
                return nil
            }
        }
        var found = false
        for (index, item) in turnReceipts.enumerated() {
            if let item = markedItem(item) { turnReceipts[index] = item; found = true }
        }
        for (index, item) in heldReceipts.enumerated() {
            if let item = markedItem(item) { heldReceipts[index] = item; found = true }
        }
        for (index, local) in localItems.enumerated() {
            if let item = markedItem(local.item) { localItems[index].item = item; found = true }
        }
        for (index, item) in items.enumerated() {
            if let item = markedItem(item) { items[index] = item }
        }
        return found
    }

    private func addApprovalReceipt(for approval: ApprovalRequest, choice: ApprovalChoice, count: Int = 1) {
        if approval.isMemorySave {
            // "Save to memory?" answered: no command was run, nothing to add to Chat Permissions.
            switch choice {
            case .deny: addReceipt(String(localized: "Not saved · \(approval.memoryText)"), symbol: "xmark.circle")
            case .session: addReceipt(String(localized: "Saving to memory in this chat · \(approval.memoryText)"), symbol: "brain")
            default: addReceipt(String(localized: "Saved to memory · \(approval.memoryText)"), symbol: "brain")
            }
            return
        }
        if let fill = approval.paymentFill {
            // "Filled your card on amazon.com" / "Not filled": the card's name, never its number.
            addReceipt(choice == .deny ? String(localized: "Not filled · \(fill.label) on \(fill.site)") : String(localized: "Fill allowed · \(fill.label) on \(fill.site)"),
                       symbol: choice == .deny ? "xmark.circle" : "creditcard")
            return
        }
        let subject = count > 1 ? String(localized: "\(count) commands") : approval.summary
        switch choice {
        case .once:
            addReceipt(String(localized: "Allowed once · \(subject)"), symbol: "checkmark.circle")
        case .session:
            let scope = approval.description ?? approval.patternKeys.first?.replacingOccurrences(of: "_", with: " ") ?? subject
            if !sessionGrants.contains(scope) { sessionGrants.append(scope) }
            addReceipt(Notice(id: "receipt-\(UUID().uuidString)", kind: "receipt:session", text: String(localized: "Allowed in this chat · \(scope.lowercased())")))
        case .always:
            addReceipt(String(localized: "Always allowed · \(subject)"), symbol: "checkmark.shield")
        case .deny:
            addReceipt(String(localized: "Denied · \(subject)"), symbol: "xmark.circle")
        }
    }

    /// The card's title, for receipts.
    static func title(of request: HermesRequest) -> String {
        switch request.kind {
        case .clarify(let questions): questions.first?.question ?? String(localized: "Question")
        case .secret(let envVar, _): envVar
        case .sudo: String(localized: "Administrator password")
        case .vaultUnlock(_, let name): String(localized: "Unlock \(name ?? "password manager")")
        case .vaultSaveLogin(_, let site): String(localized: "Save a login for \(site ?? "this site")")
        case .vaultCode(let site, _): String(localized: "Code for \(site ?? "sign-in")")
        case .choose(let choice): choice.question
        case .connection(let connection): connection.targets.map(\.name).formatted(.list(type: .and))
        }
    }

    /// - Parameter continuingStored: the stored rows that stop partway are this turn's (Hermes takes
    ///   one writer per chat), so it carries on from them as one turn instead of settling them as
    ///   done and starting a second one below (`LiveTurn.joining`). Off when the attach says the
    ///   turn running answers another message than the one stored last.
    private func beginRemoteTurn(startedAt: Date? = nil, continuingStored: Bool = true) {
        // A turn running on the gateway answers "how did it end?" (and "did Hermes get it?").
        unconfirmed = nil
        pendingRemoteTurn = nil
        if turnError?.canRetry == false { turnError = nil }
        midTurnWatch?.cancel()
        midTurnWatch = nil
        if !continuingStored { settleStoredTurn() }
        reopenHeldTurn()
        animateRows {
            resetReadingContinuity()
            let joined = LiveTurn.joining(items, sessionID: sessionID, startedAt: startedAt)
            if joined.rest.count != items.count { items = joined.rest }
            live = joined.live
            redirectedParts = []
            takeExpectedFromGateway()
        }
        if let live { turnBaseline = (live.turn.id, newestBeforeTurn, Set(items.map(\.id))) }
        isRemoteTurn = true
        // Its events come over the socket, so a steer goes there too.
        turnUsesGateway = true
        // A turn of its own, even right after one of this device's: that one's end, still being
        // finished, clears only its own opening (`finishBotTurn`).
        if isBotTurnOpen { botTurnGeneration &+= 1 }
        isBotTurnOpen = true
        turnGate.take()
        // Its events come only over the socket, which can go quiet without closing (`QuietTurn`).
        heardAt = .now
        heldAtSend = nil
        watchQuietTurn()
    }

    /// A turn started elsewhere while this chat was open: another device, a routine, another Bot.
    /// Its events carry no message, so the live session is asked for it (`session.activate`, which
    /// keeps the other device attached too, or `session.resume` on a gateway with the session
    /// authority, `SessionWire`) and it shows at once (`docs/chat.md` §2).
    private func readRemoteTurn() async {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID, let turnID = live?.turn.id else { return }
        let profile = gatewayProfile
        guard let snapshot = try? await roster.request(timeout: .seconds(20), {
                  SessionWire.readLiveTurn(sessionID: runtime, profile: profile, sessionAuthority: $0)
              }),
              live?.turn.id == turnID, let inflight = InflightTurn(snapshot: snapshot)
        else { return }
        adopt(inflight)
    }

    /// What the live session says of a turn this device didn't start: the message it answers (until
    /// the stored chat has it, which under turn isolation is only once the turn's process starts)
    /// and the reply so far, for a device that joins partway (`docs/chat.md` §2).
    private func adopt(_ inflight: InflightTurn) {
        guard isRemoteTurn, live != nil, !isFinishing else { return }
        switch inflight.reading(id: "local-\(UUID().uuidString)") {
        case .message(let entry):
            if pendingUser == nil, !inflight.isStored(in: items) { animateRows { pendingUser = entry } }
        case .notice(let notice):
            // A finished process, a heartbeat, helpers' results: shown as the stored chat will show
            // them, never as the person's message (`docs/chat.md` §2a).
            if redirectedParts.isEmpty, !inflight.isStored(in: items) { animateRows { redirectedParts = [.notice(notice)] } }
        case .nothing:
            break
        }
        if let live, !inflight.assistant.isEmpty, live.pendingText.isEmpty, live.turn.steps.isEmpty, live.turn.answer.isEmpty {
            apply(.textDelta(inflight.assistant))
        }
        // The run's own start (`turn_started_at`): the live count and the final "Worked for" agree.
        if let started = inflight.startedAt, live?.turn.startedAt != started { live?.turn.startedAt = started }
    }

    /// The turn is over on the backend.
    private func settle() {
        settleFallback?.cancel()
        settleFallback = nil
        guard let live else { return }
        if !live.isFinished {
            if isStopping {
                self.live?.markStopped()
            } else {
                // Idle without the turn's end (it ended while the socket was down, the gateway
                // restarted): how it ended is read from the stored chat, and until that shows it
                // the turn stays as it last was, never finished (`heldTurn`, `recoverHeldTurn`).
                self.live?.settleUnheard()
            }
        }
        if let botTurnDone {
            self.botTurnDone = nil
            botTurnDone.resume()
        } else if isRemoteTurn {
            isRemoteTurn = false
            Task { await finishBotTurn() }
        }
    }

    /// Arms the stuck-turn check while a turn flag holds the chat with nothing streaming, and
    /// disarms it as soon as one streams or the flags clear (`StuckTurn`, `docs/chat.md` §4b).
    private func watchStuckTurn() {
        // A turn that holds the chat while no reply is on screen: Up Next counts from its start,
        // or from here when the app has none (`hiddenTurnStartedAt`).
        if !isWorking, isFinishing || isBotTurnOpen || isStopping {
            if hiddenHoldSince == nil { hiddenHoldSince = .now }
        } else {
            hiddenHoldSince = nil
        }
        guard StuckTurn.holds(isTurnOpen: isBotTurnOpen, isFinishing: isFinishing, isWorking: isWorking) else {
            stuckTurnWatch?.cancel()
            stuckTurnWatch = nil
            return
        }
        // Over the API server alone there's no gateway to ask; its reads end by their timeouts.
        guard stuckTurnWatch == nil, gatewayRoster != nil else { return }
        let heldSince = Date.now
        let newestBefore = SessionTranscript.newestID(rawMessages)
        stuckTurnWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: StuckTurn.grace)
                guard !Task.isCancelled, let self,
                      StuckTurn.holds(isTurnOpen: isBotTurnOpen, isFinishing: isFinishing, isWorking: isWorking) else { return }
                let running = await gatewayRunning()
                guard !Task.isCancelled,
                      StuckTurn.holds(isTurnOpen: isBotTurnOpen, isFinishing: isFinishing, isWorking: isWorking) else { return }
                switch StuckTurn.outcome(running: running, recovering: isFinishing && live?.endedUnheard == true) {
                case .settle:
                    // This check is done: what settling changes may arm the next one.
                    stuckTurnWatch = nil
                    await settleStuckTurn(heldSince: heldSince, newestBefore: newestBefore)
                    return
                case .follow, .askAgain:
                    // Still running (attached now, it streams on here) or not asked: messages wait
                    // in Up Next, and it's asked again after another grace.
                    continue
                }
            }
        }
    }

    /// Looks at the stored chat while a turn works over the socket (this device's, from its send
    /// on, or one started elsewhere) and the socket says nothing (`QuietTurn`, `docs/chat.md` §4b).
    /// A socket can go quiet without closing (a phone asleep as the turn ended, a network that
    /// drops its traffic), and the turn's end then never comes: the header counted "Thinking…"
    /// until the app's cache was cleared. Starting it again replaces the one watching.
    /// - Parameter lookNow: the first look is taken at once (back from the background, where the
    ///   phone heard nothing), not after `QuietTurn.lookEvery`.
    private func watchQuietTurn(lookNow: Bool = false) {
        quietTurnWatch?.cancel()
        runningAskedAt = nil
        quietTurnWatch = Task { [weak self] in
            var wait = !lookNow
            while !Task.isCancelled {
                if wait { try? await Task.sleep(for: QuietTurn.lookEvery) }
                wait = true
                guard !Task.isCancelled, let self, await self.lookAtQuietTurn() else { return }
            }
        }
    }

    /// One look at a turn working over the socket, once it has heard nothing for
    /// `QuietTurn.quietAfter`: the stored chat first, read over HTTP (a quiet socket answers
    /// nothing), then the gateway's `running` when the rows don't settle it and the socket itself
    /// is quiet (`QuietTurn.asksRunning`). While the send still waits for its answer only the
    /// stored chat ends it: Hermes may not have started the turn yet. Returns false once the turn
    /// is over.
    private func lookAtQuietTurn() async -> Bool {
        guard let live, !live.isFinished else { return false }
        // Before the message leaves (uploads, waiting for the Bots) there's nothing to look at yet.
        let submit = submitRace?.id
        guard turnUsesGateway, submit != nil || botTurnDone != nil || isRemoteTurn else { return true }
        guard QuietTurn.isQuiet(heardAt: heardAt), let id = sessionID else { return true }
        let turnID = live.turn.id
        let after = turnBaseline?.turnID == turnID ? turnBaseline?.newest : newestBeforeTurn
        let stored = try? await fetchLatest(id, within: QuietTurn.readTimeout).messages
        var verdict = QuietTurn.verdict(stored: stored, after: after, running: nil, heldAtSend: heldAtSend)
        if verdict == .keep, submit == nil, let roster = gatewayRoster,
           QuietTurn.asksRunning(socketHeard: await roster.socketHeard(within: QuietTurn.quietAfter), lastAsked: runningAskedAt) {
            runningAskedAt = .now
            let running = try? await Self.within(QuietTurn.readTimeout) { await self.gatewayRunning() }
            verdict = QuietTurn.verdict(stored: stored, after: after, running: running ?? nil, heldAtSend: heldAtSend)
        }
        // Something was heard meanwhile, or the turn ended, changed or got its send's answer:
        // this look is stale.
        guard !Task.isCancelled, self.live?.turn.id == turnID, self.live?.isFinished == false,
              submitRace?.id == submit, QuietTurn.isQuiet(heardAt: heardAt)
        else { return self.live?.isFinished == false }
        guard verdict != .keep else { return true }
        ConnectionLog.logger.notice("chat: a turn heard nothing for \(Int(Date.now.timeIntervalSince(self.heardAt)))s\(submit == nil ? "" : " waiting for its send's answer", privacy: .public); the stored chat \(verdict == .settle ? "holds its reply" : "says nothing runs", privacy: .public)")
        if let submit {
            // The send ends from the stored chat (`submitWatched`), and its turn with it.
            resolveSubmit(submit, with: .success(nil))
            return false
        }
        // Its end went unheard: it ends here, and the stored chat says how (`finishTurn`).
        settle()
        return false
    }

    /// `prompt.submit`, patient (`BotRoster.patientTimeout`), that gives way to the stored chat. A
    /// socket that goes quiet before the answer never sends it, while Hermes may have stored the
    /// message and its reply already (`lookAtQuietTurn`). Nil when the stored chat answered
    /// first. The request is left to end on its own then, never cancelled: its answer, if it comes,
    /// changes nothing. Stop still cancels it.
    private func submitWatched(_ submit: PromptSubmitContract, roster: BotRoster) async throws -> JSONValue? {
        let request = Task { try await roster.submitPrompt(submit, timeout: BotRoster.patientTimeout) }
        let race = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue?, any Error>) in
                // Never strand an earlier send's wait.
                if let earlier = submitRace { resolveSubmit(earlier.id, with: .failure(CancellationError())) }
                submitRace = (race, continuation)
                Task { self.resolveSubmit(race, with: await request.result.map { Optional($0) }) }
            }
        } onCancel: {
            request.cancel()
        }
    }

    /// Ends the send's wait `race`, once: a later answer to a send already ended does nothing.
    private func resolveSubmit(_ race: UUID, with result: Result<JSONValue?, any Error>) {
        guard let submitRace, submitRace.id == race else { return }
        self.submitRace = nil
        submitRace.continuation.resume(with: result)
    }

    /// Whether a turn runs in this chat on the gateway now: `session.resume`'s `running`, which
    /// also attaches the chat, so a turn still running streams on here. `nil` when it couldn't
    /// be asked.
    private func gatewayRunning() async -> Bool? {
        guard sessionID != nil, gatewayRoster?.isConnected == true else { return nil }
        return await attachGatewayChat()
    }

    /// Nothing runs on the gateway, yet a turn flag held the chat past the grace: the app never
    /// heard that turn end (it ended while the socket was down, past the moment Hermes lets a
    /// detached session go). The flags clear, the chat reads its stored rows, and Up Next sends,
    /// once: a queued message the stored chat already has from since the hold began stays in Up
    /// Next held for a Send, rather than going twice.
    private func settleStuckTurn(heldSince: Date, newestBefore: Int?) async {
        ConnectionLog.logger.notice("chat: a turn held the chat for \(Int(Date.now.timeIntervalSince(heldSince)))s with nothing running on the gateway (open: \(self.isBotTurnOpen, privacy: .public), finishing: \(self.isFinishing, privacy: .public), remote: \(self.isRemoteTurn, privacy: .public)); settled from the stored chat")
        settleFallback?.cancel()
        settleFallback = nil
        // A send of ours waiting for the end it'll never hear goes on: with no live turn left it
        // only clears its own flags.
        if let botTurnDone {
            self.botTurnDone = nil
            botTurnDone.resume()
        }
        isRemoteTurn = false
        if live != nil || pendingUser != nil {
            let surviving = live
            let shownUser = shownPendingUser
            let parts = redirectedParts
            let receipts = turnReceipts
            let baseline = turnBaseline
            let shouldHold = surviving.map { !$0.snapshot.answer.isEmpty } ?? false
            endDelivery()
            animateRows {
                if shouldHold, let surviving {
                    let reply = surviving.heldTurn
                    let shown = (shownUser.map { [TranscriptItem.user($0)] } ?? []) + parts + [.assistant(reply)]
                    let after = baseline?.turnID == surviving.turn.id ? baseline?.newest : newestBefore
                    let before = baseline?.turnID == surviving.turn.id ? baseline?.rows : nil
                    heldOver = HeldTurn(shown: shown, after: after, before: before, persisted: surviving.persisted,
                                         endUnheard: surviving.endedUnheard, cutOff: surviving.cutOff)
                    heldReceipts = receipts
                    turnReceipts = []
                    items = TurnPlacement.place(shown, userRowID: surviving.persisted?.userRowID, after: after, in: items, messages: rawMessages) + heldReceipts
                    needsReconcile = true
                    ConnectionLog.logger.notice("chat: stuck turn settle preserved readable answer in heldOver (len=\(reply.answer.count, privacy: .public), steps=\(reply.steps.count, privacy: .public))")
                }
                pendingUser = nil
                redirectedParts = []
                live = nil
            }
            if shouldHold { awaitStoredReply() }
        }
        finishingTurn = nil
        pendingRemoteTurn = nil
        isFinishing = false
        isBotTurnOpen = false
        releaseNextTurn()
        // Up Next goes below, once what the stored chat already has is held: not from the load.
        checksQueueAfterLoad = true
        defer { checksQueueAfterLoad = false }
        reload()
        await loadTask?.value
        guard !isWorking, !isFinishing, !isBotTurnOpen else { return }
        for index in queue.indices where !queue[index].isHeld
            && SubmitCheck.arrived(queue[index].text, sentAt: heldSince, knownNewestID: newestBefore, in: rawMessages) {
            queue[index].isHeld = true
            queue[index].note = .mayHaveArrived
        }
        checksQueueAfterLoad = false
        drainQueueIfIdle()
    }

    #if DEBUG
    /// `-HERMES_STUCK_TURN <s>`: the chat holds as a missed turn end leaves it, a turn open on the
    /// gateway with nothing streaming (`docs/chat.md` §4b, `docs/development.md`).
    func holdAsIfATurnEndWasMissed() {
        guard live == nil, !isFinishing else { return }
        isRemoteTurn = true
        isBotTurnOpen = true
    }
    #endif

    private func stopBotTurn() {
        guard let roster = gatewayRoster, let runtime = runtimeSessionID, turnGate.sent else {
            turnTask?.cancel()
            return
        }
        let turnID = live?.turn.id
        let baseline = turnBaseline?.newest
        let reconnects = reconnectGeneration
        // Hermes ends more than the turn: the chat's helpers and the approval it waited on.
        let helpersRunning = helpers.teams.reduce(0) { $0 + $1.runningCount + $1.waitingCount }
        let approvalWaiting = live?.approval != nil
        Task {
            let outcome: BotStopOutcome
            do {
                outcome = try await roster.interruptPrompt(sessionID: runtime, profile: gatewayProfile) {
                    guard let turnID else { return nil }
                    return try await stopGeneration(for: turnID, runtime: runtime)
                }
            } catch {
                // The turn ended, or the chat moved on, before Hermes named it: nothing to stop.
                return
            }
            // A refusal says the turn on screen goes on only if the socket hasn't dropped since: a
            // re-attached turn says how it ends with its own events. A queue Hermes cleared still
            // comes back, and a Stop that never got there is still reported, either way.
            let sameSocket = reconnectGeneration == reconnects
            switch outcome {
            case .taken(queueCleared: true):
                // The legacy dispatcher empties its queue with the turn: nothing it held for the
                // next one runs.
                giveBackClearedByStop(baseline: baseline)
                if let line = StopReceipt.line(helpersStopped: helpersRunning, approvalDeclined: approvalWaiting) {
                    addReceipt(line, symbol: "stop.circle")
                }
            case .taken(queueCleared: false):
                // The session authority stops this turn's execution only: its queue runs next, and
                // the chat's helpers keep going, so there's nothing to give back or report.
                break
            case .refused(_, turnGoesOn: false):
                // Hermes answered with a refusal: the chat has nothing running to stop.
                break
            case .refused(_, turnGoesOn: true):
                guard sameSocket, self.live?.turn.id == turnID, self.isWorking else { return }
                self.isStopping = false
                banner = .server(status: 0, code: nil, message: String(localized: "\(gatewayName) didn't stop this. It's still running."))
                return
            case .unanswered:
                // The stop never got there, or its answer was lost: the turn may still be running,
                // so it isn't shown as stopped (its events, or the next attach, say how it ends).
                if self.live?.turn.id == turnID { self.isStopping = false }
                banner = .server(status: 0, code: nil, message: String(localized: "Couldn't reach \(gatewayName) to stop this. It may still be running."))
                return
            }
            try? await Task.sleep(for: .seconds(12))
            guard self.live?.turn.id == turnID, self.isWorking, reconnectGeneration == reconnects else { return }
            if outcome == .taken(queueCleared: false) {
                // Hermes ends the turn with its own events; settling here would run ahead of the
                // queued message it starts next.
                self.isStopping = false
            } else {
                self.live?.markStopped()
                self.settle()
            }
        }
    }

    /// The execution Stop names for `turnID` (`ExecutionFence`). A Stop tapped before the turn's
    /// first event waits up to 5 s for Hermes to name it; one whose turn ends meanwhile stops nothing.
    private func stopGeneration(for turnID: String, runtime: String) async throws -> Int {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            guard live?.turn.id == turnID, live?.isFinished == false, runtimeSessionID == runtime else {
                if live?.turn.id == turnID { isStopping = false }
                throw CancellationError()
            }
            if let generation = executionFence.generation(for: turnID) { return generation }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw GatewaySocket.Failure.missingExecutionGeneration
    }

    /// The execution a steer or a redirect names for `turnID` (`ExecutionFence`), asked only of the
    /// session authority. Like Stop's, it waits up to 5 s for Hermes to name a turn that just
    /// started. If the turn's own events still named none (attached mid-turn, or a fence written
    /// under another turn's id), it falls back to asking Hermes directly (`runningGeneration(for:)`
    /// via `session.resume`), but only while that same turn is still on screen; a turn that ended
    /// or was replaced meanwhile, or one Hermes says isn't running, can't take it, and it goes as
    /// the next message (`SteerOutcome.failed`).
    private func correctionGeneration(for turnID: String?, runtime: String) async throws -> Int {
        try await CorrectionGeneration.resolve(
            turnID: turnID, runtime: runtime,
            state: { [weak self] in
                guard let self else {
                    return CorrectionGeneration.Snapshot(runtime: nil, turnID: nil, isFinished: true, generation: nil)
                }
                return CorrectionGeneration.Snapshot(
                    runtime: self.runtimeSessionID,
                    turnID: self.live?.turn.id,
                    isFinished: self.live?.isFinished ?? true,
                    generation: turnID.flatMap { self.executionFence.generation(for: $0) }
                )
            },
            running: { [weak self] in
                guard let self else { return nil }
                return await self.runningGeneration(for: runtime)
            }
        )
    }

    /// The generation `session.resume` says runs `runtime` now, or nil when Hermes says nothing
    /// runs there, the chat moved on to another runtime, or the socket can't answer.
    private func runningGeneration(for runtime: String) async -> Int? {
        guard runtimeSessionID == runtime, let roster = gatewayRoster else { return nil }
        let profile = gatewayProfile
        guard let snapshot = try? await roster.request(timeout: .seconds(10), {
                  SessionWire.readLiveTurn(sessionID: runtime, profile: profile, sessionAuthority: $0)
              }),
              snapshot["running"]?.boolValue == true else { return nil }
        return snapshot["execution_generation"]?.truncatedIntValue
    }

    /// Stop emptied Hermes's queue (`session.interrupt`): what the tray showed comes back to the top
    /// of Up Next, whole, held for a Send. Not at once: a turn Hermes started from its queue just
    /// before the Stop got there shows first and takes its envelope out of the tray
    /// (`takeExpectedFromGateway`); then, once the stopped turn settled, the stored chat says which
    /// of the rest ran after all (a row of their own turn) and which never did (`GatewayHeldQueue.
    /// purged(ranSince:)`). Only those come back, so nothing that ran is offered to run again.
    /// `baseline`: the newest stored message before the stopped turn.
    private func giveBackClearedByStop(baseline: Int?) {
        guard !gatewayHeld.isEmpty else { return }
        stopGiveBack?.cancel()
        stopGiveBack = Task { [weak self] in
            let deadline = Date.now.addingTimeInterval(15)
            while let self, self.isWorking || self.isFinishing, Date.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled, !self.gatewayHeld.isEmpty else { return }
            var stored: [SessionMessage]?
            if let id = self.sessionID { stored = try? await self.fetchLatest(id).messages }
            guard !Task.isCancelled else { return }
            let cleared: [GatewayHeldQueue<QueuedFollowUp>.Entry]
            if let stored {
                // The person's messages since the stopped turn began, past that turn's own.
                let since = stored.filter { $0.role == "user" && ($0.id ?? 0) > (baseline ?? -1) }
                let ownIndex = since.firstIndex { !$0.isWaitingInQueue }
                cleared = self.gatewayHeld.purged(ranSince: ownIndex.map { Array(since[since.index(after: $0)...]) } ?? since)
            } else {
                // The chat couldn't be read: they come back held, for the person to decide.
                cleared = self.gatewayHeld.purged()
            }
            self.expectedFromGateway.removeAll { $0.caption == .fromQueue }
            guard !cleared.isEmpty else { return }
            ConnectionLog.logger.notice("chat: Stop cleared \(cleared.count) message(s) from the gateway's queue; back in Up Next")
            self.animateRows {
                self.queue.insert(contentsOf: cleared.map { entry in
                    var item = entry.item ?? QueuedFollowUp(text: entry.line)
                    item.isHeld = true
                    item.note = .clearedByStop
                    return item
                }, at: 0)
            }
        }
    }

    /// An attach found Hermes holding nothing this device had in the tray: it ran them while the
    /// app was away, or it let the chat go and dropped its queue (`docs/follow-ups.md` §4). The
    /// stored chat says which ran; the rest come back to the top of Up Next, whole, held for a
    /// Send (Maybe sent when Hermes still stores their waiting row, or the chat can't be read).
    private func giveBackDropped(_ dropped: GatewayHeldQueue<QueuedFollowUp>.Dropped) {
        // One give-back at a time and none lost: a later attach's waits for an earlier one's.
        let earlier = droppedGiveBack
        droppedGiveBack = Task { [weak self] in
            await earlier?.value
            guard let self, !Task.isCancelled else { return }
            var stored: [SessionMessage]?
            if let id = self.sessionID { stored = try? await self.fetchLatest(id).messages }
            guard !Task.isCancelled else { return }
            let given = dropped.givenBack(stored: stored)
            guard !given.isEmpty else { return }
            ConnectionLog.logger.notice("chat: the gateway dropped \(given.count) held message(s); back in Up Next")
            self.animateRows {
                self.queue.insert(contentsOf: given.map { back in
                    var item = back.entry.item ?? QueuedFollowUp(text: back.entry.line)
                    item.isHeld = true
                    item.note = back.maybeSent ? .mayHaveArrived : .droppedByGateway
                    return item
                }, at: 0)
            }
        }
    }

    private func respondInBotChat(to approval: ApprovalRequest, with choice: ApprovalChoice) {
        guard let roster = gatewayRoster, let requestID = approval.gatewayRequestID else { return }
        apply(.approvalResolved(requestID: approval.requestID))
        let result: JSONValue = .object(["choice": .string(choice.rawValue), "all": .bool(false)])
        sendAnswer(result, to: requestID, about: approval.summary, roster: roster)
    }

    /// Sends the person's answer to request `id` and keeps it until an attach shows Hermes has it
    /// (`AnswerLedger`): with no socket to send it on, it goes as soon as the chat is attached again,
    /// to that request only, if Hermes still waits for it.
    private func sendAnswer(_ result: JSONValue, to id: String, about summary: String, roster: BotRoster) {
        // Asked as a session event: answered in the same shape, never as a server request's response.
        if sessionPrompts.owns(id) {
            answerSessionPrompt(id, with: result, about: summary, roster: roster)
            return
        }
        answers.record(id: id, result: result, summary: summary)
        Task {
            // Hermes drops an answer to a request it no longer waits on without a word.
            guard await stillWaitsOn(id) else {
                answers.forget(id)
                if !markNotSent(id, .answeredElsewhere) {
                    addReceipt(String(localized: "Not sent · already answered on another device"), symbol: "info.circle")
                }
                return
            }
            let sent = await roster.respond(to: id, result: result)
            answers.finishSending(id, sent: sent)
            if !sent, answers.holds(id) {
                addReceipt(String(localized: "Your answer goes to \(gatewayName) when it's back"), symbol: "clock")
            }
        }
    }

    /// Answers a Hermes Agent 0.23 session prompt with `approval.respond` or `clarify.respond`, by
    /// its id and generation. Answered elsewhere or in an ended generation settles the card
    /// quietly; an answer Hermes refused or never got raises the card again to be answered.
    private func answerSessionPrompt(_ id: String, with result: JSONValue, about summary: String, roster: BotRoster) {
        // The banners show these sentences as written; `.invalidResponse` would wrap them as a reply
        // the app doesn't understand.
        let notConnected = String(localized: "\(gatewayName) isn't connected, so that didn't go. Answer again when it's back.")
        // A Bot's session is found by its profile; without it the answer comes back `not_found`.
        guard let runtime = runtimeSessionID,
              let call = sessionPrompts.answer(id, result: result, sessionID: runtime, profile: gatewayProfile) else {
            banner = .server(status: 0, code: nil, message: notConnected)
            return
        }
        Task {
            let outcome: SessionPromptOutcome
            do {
                outcome = SessionPrompts.outcome(result: try await roster.request(call.method, call.params))
            } catch {
                outcome = SessionPrompts.outcome(error: error)
            }
            if let card = sessionPrompts.finish(call, outcome: outcome) { raise(card) }
            switch outcome {
            case .resolved:
                break
            case .answeredElsewhere:
                addReceipt(String(localized: "Not sent · already answered on another device"), symbol: "info.circle")
            case .stoppedWaiting:
                if !markNotSent(id, .stoppedWaiting) {
                    addReceipt(String(localized: "Hermes stopped waiting before your answer got there · \(summary)"), symbol: "clock")
                }
            case .notWaiting:
                // The session is gone or moved on: the card stays down rather than asking again.
                if !markNotSent(id, .stoppedWaiting) {
                    addReceipt(String(localized: "Hermes isn't waiting on this answer any more · \(summary)"), symbol: "clock")
                }
            case .refused(let message):
                banner = .server(status: 0, code: nil, message: message)
            case .notSent:
                banner = .server(status: 0, code: nil, message: notConnected)
            }
        }
    }

    /// Hermes listed the requests still open on attaching (`open_requests`): answers it never got
    /// go again, by id, and answers that never went out to requests it stopped waiting for say so.
    private func settleAnswers(open: [String], roster: BotRoster) {
        let settled = answers.settle(openIDs: open)
        for entry in settled.resend {
            Task {
                let sent = await roster.respond(to: entry.id, result: entry.result)
                answers.finishSending(entry.id, sent: sent)
            }
        }
        for entry in settled.expired where !markNotSent(entry.id, .stoppedWaiting) {
            addReceipt(String(localized: "Hermes stopped waiting before your answer got there · \(entry.summary)"), symbol: "clock")
        }
    }

    /// The roster's socket dropped.
    func botChatConnectionLost() {
        // A message not taken yet says it's waiting, on its bubble. Not while the access gateway
        // wants a sign-in: the chat's banner says that, and no reconnect is coming until it's done
        // (`docs/connecting-and-voice.md` §11.10).
        if isWorking, delivery == nil, workspace?.accessRefusal == nil { connectionNote = String(localized: "Reconnecting…") }
    }

    /// The access gateway refused the roster's socket: it waits for the sign-in and says nothing
    /// of reconnecting meanwhile (`docs/connecting-and-voice.md` §11.10).
    func botChatWaitsForSignIn() {
        connectionNote = nil
    }

    /// The roster's socket is back: re-attach and catch up on what was missed.
    /// Nothing running here and nothing waiting on the person.
    var isQuiet: Bool {
        !isWorking && !isFinishing && live == nil && pendingApproval == nil && requests.isEmpty && pendingUser == nil
            && queue.isEmpty && !helpers.hasLiveHelpers && !processTracker.processes.contains(where: \.isRunning)
    }

    /// The socket came back while this chat sat quiet and out of sight: it catches up when it's
    /// next opened (the ordinary open: fetch, then attach) rather than every chat ever opened
    /// resuming its session at once on a gateway that may only just have come back.
    func reconnectedOutOfSight() {
        guard !isBotChat, loadState == .loaded, sessionID != nil, isQuiet else {
            botChatReconnected()
            return
        }
        runtimeSessionID = nil
        loadState = .idle
    }

    func botChatReconnected() {
        guard !isTornDown else { return }
        // A Stop still waiting on its answer is let go: Stop shows again, and the re-attached
        // turn's events say how it ends (`stopBotTurn`).
        reconnectGeneration &+= 1
        isStopping = false
        // A send still on its way attaches the chat itself once the Bots are back (`runGatewayTurn`).
        guard !confirmingSend, delivery == nil else { return }
        switch loadState {
        case .idle:
            return // not opened yet
        case .loading, .failed:
            if !isWorking {
                // A load already under way carries on; starting it again would fetch twice. One
                // that ends with nothing to show asks again itself (`reloadBotChat`).
                if !isFetching { reload() }
                return
            }
        case .loaded:
            break
        }
        guard sessionID != nil else { return }
        // A second drop mid re-attach keeps the first runtime id: that's the one with our events.
        let previous = runtimeSessionID ?? replayRuntime
        replayRuntime = previous
        let cursor = replayCursor
        runtimeSessionID = nil
        // Hold live events until the missed ones have been replayed, then apply both in order.
        catchUpBuffer = []
        reattachTask?.cancel()
        reattachTask = Task {
            let running = await attachRetrying()
            guard !Task.isCancelled else { return }
            replayRuntime = nil
            var replay: EventReplay?
            if live != nil, let roster = gatewayRoster, let runtime = runtimeSessionID, runtime == previous,
               let result = try? await eventsSince(cursor, runtime: runtime, on: roster) {
                replay = EventReplay(result, runtime: runtime, sentEpoch: cursor.epoch)
            }
            let held = catchUpBuffer ?? []
            catchUpBuffer = nil
            connectionNote = nil
            guard live != nil else {
                // Helper events never reach the stored transcript, so the ones held while
                // re-attaching still go to the helper store, once.
                for event in held where event.type.hasPrefix("subagent.") { receive(event) }
                // A transcript fetched moments ago (the socket connecting as the app starts) is
                // current: only a real outage needs catching up. Idle either way: Up Next goes, by
                // itself, unless that load is still attaching (it sends once it knows nothing runs).
                if let lastFetchedAt, Date.now.timeIntervalSince(lastFetchedAt) < 5 {
                    if !isFetching { drainQueueIfIdle(afterLoad: true) }
                    return
                }
                reload()
                return
            }
            applyCatchUp(replay, held: held)
            if running == nil, isWorking {
                // Half a minute of refusals: the turn's outcome is on the gateway. Sending the
                // message again could run it twice, so the card offers a reload, not a retry, and
                // the chat reloads by itself until it shows how the turn ended.
                failureIsRetryable = false
                live?.markFailed(String(localized: "Couldn't reconnect to this chat. Reload to see how it ended."))
                settle()
                recoverSoon()
            } else if running == false {
                endAfterReattach()
            }
        }
    }

    /// Attached again after a drop, and Hermes says nothing runs on the chat
    /// (`TurnRecovery.afterReattach`). A turn on screen that hasn't heard its end by now never will:
    /// Hermes reaps a session 20 s after its socket left, and the new runtime replays nothing. It
    /// ends here and the stored chat says how (`recoverHeldTurn`). Not running yet is not over: a
    /// prompt Hermes hasn't taken (the send finds out what became of it) or a chat's agent still
    /// being built — past `TurnSettleGate.preTurnGrace`, a prompt no turn of its own came for is
    /// over anyway.
    private func endAfterReattach() {
        switch TurnRecovery.afterReattach(working: isWorking, promptTaken: turnGate.settles()) {
        case .recover: settle()
        case .wait: break
        case .idle: drainQueueIfIdle() // what waited while offline goes now
        }
    }

    /// Applies a catch-up after an attach: the replay's events, then those that arrived while it
    /// was asked for, each once. A replay with a hole (or in another replay epoch than the chat
    /// knew) moves the cursor to the epoch Hermes answered in, so the held events still apply, and
    /// the turn takes what it missed from the stored chat (`takeStoredSteps`).
    private func applyCatchUp(_ replay: EventReplay?, held: [GatewayEvent]) {
        if let replay, replay.truncated { replayCursor.rejoin(after: replay) }
        for event in (replay?.events ?? []) + held { receive(event) }
        if let replay, replay.truncated { replayCursor.settle(after: replay) }
        takeStoredSteps(after: replay)
    }

    /// The socket's replay is in. One with a hole (`session.events.since` answered `truncated` or
    /// `snapshot_required`, or answered in a new replay epoch): Hermes no longer held every event
    /// the turn sent while the socket was down. The turn is marked for its stored rows as a run's
    /// `replay.truncated` marks it (`LiveTurn.note`), as `session.replay_gap` marks it
    /// (`LiveTurn.noteGap`), and the steps it took meanwhile are read from the stored chat now
    /// (Hermes stores as it goes): the live turn carries on from them, rather than without them
    /// until its end (`docs/chat.md` §2). Over the API server the steps have no call ids to pair
    /// them by, so its turn waits for its end.
    private func takeStoredSteps(after replay: EventReplay?) {
        if let replay { live?.note(replay) }
        guard let turnID = live?.turn.id, live?.needsReload == true, let sessionID else { return }
        let after = turnBaseline?.turnID == turnID ? turnBaseline?.newest : newestBeforeTurn
        storedStepsTask?.cancel()
        storedStepsTask = Task { [weak self] in
            guard let page = try? await self?.fetchLatest(sessionID), let self, !Task.isCancelled,
                  self.live?.turn.id == turnID else { return }
            self.live?.takeStored(from: page.messages, after: after)
            LoadTrace.mark(self.stableKey, "replay truncated: \(self.live?.needsReload == false ? "took the stored steps" : "nothing stored yet")")
        }
    }

    /// `session.resume`, retried while a turn is open. Right after a drop Hermes is often still
    /// settling the old connection ("session disconnect interrupt settling", "retry resume") while
    /// the turn keeps running, so one refusal says nothing about the turn. Idle chats attach again
    /// with their next message.
    private func attachRetrying() async -> Bool? {
        var delay = 0.5
        for attempt in 0..<8 {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 8)
            }
            guard !Task.isCancelled, gatewayRoster?.isConnected == true else { return nil }
            if let running = await attachGatewayChat() { return running }
            guard live != nil else { return nil }
        }
        return nil
    }

    /// A turn's outcome is on the gateway and this chat lost track of it: it reloads by itself, every
    /// few seconds while connected, until the transcript shows how the turn ended (the uncertain
    /// card clears then) and the chat is attached again (a turn still running streams on here), as
    /// Reload would. Stops after two minutes, or when something else attached it.
    private func recoverSoon() {
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            for attempt in 0..<20 {
                try? await Task.sleep(for: .seconds(attempt == 0 ? 2 : 6))
                guard !Task.isCancelled, let self else { return }
                guard self.turnError?.canRetry == false || self.runtimeSessionID == nil else { return }
                guard !self.isWorking, !self.isFinishing, self.gatewayRoster?.isConnected == true else { continue }
                self.reload()
                await self.loadTask?.value
            }
        }
    }

    /// A prompt sent over the socket, to find it again if its answer never came.
    /// A prompt sent over the socket, to find it again if its answer never came: by where and
    /// when it went in, never by its words (`LostPrompt`).
    struct SentPrompt {
        let at: Date
        /// The newest stored message the chat knew when it was sent.
        let knownNewestID: Int?
    }

    enum Arrival {
        /// Attached again, and a turn runs: this message's (it was the last thing sent).
        case running
        /// Stored, and nothing runs: its turn is over and the stored chat has the reply.
        case answered
        /// Stored, but the chat couldn't attach again to follow its turn.
        case unfollowed
        /// No sign of it, which proves nothing: Hermes may still take it (`LostPrompt`). Never
        /// sent again by itself; the person can, from the card.
        case unknown
    }

    /// Whether a failed send may still have reached Hermes: it went out and the answer was lost.
    /// Hermes refusing it, or no socket to send it on, is a clear no.
    nonisolated static func mayHaveArrived(_ error: any Error) -> Bool {
        if error is GatewayRPCError || error is FileRefusal || error is CancellationError { return false }
        if let failure = error as? GatewaySocket.Failure, failure == .notConnected { return false }
        return true
    }

    /// What became of a prompt whose answer never came: a turn running on the chat is its
    /// (it was the last thing sent); otherwise the stored chat has it or not. Not "not there"
    /// unless Hermes also says nothing runs: a busy gateway may not have stored it yet.
    private func arrival(of sent: SentPrompt) async -> Arrival {
        confirmingSend = true
        defer { confirmingSend = false }
        // Attached again, with what streamed meanwhile caught up first (as `botChatReconnected`).
        let previous = runtimeSessionID
        let cursor = replayCursor
        catchUpBuffer = []
        // Settled only by evidence, a turn Hermes took with or after it or a row it stored
        // (`LostPrompt`), looked for every 3 s for a minute and a half: Hermes can take a prompt
        // late (building the chat's agent it says idle; a starved Mac reads a dead socket's last
        // frames late), and a resend then ran the message twice. The socket usually died with the
        // answer, and the roster hears of it a moment after: each look waits for a live
        // connection, and a reply running streams on here.
        let key = LostPrompt(knownNewestID: sent.knownNewestID, sentAt: sent.at)
        let deadline = Date.now.addingTimeInterval(Self.lostAnswerPatience)
        var running: Bool?
        var finding = LostPrompt.Finding.nothingYet
        while !Task.isCancelled {
            while gatewayRoster?.isConnected != true, Date.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            // One attach per look: the looks themselves are the retries.
            if let attached = await attachGatewayChat() { running = attached }
            var messages: [SessionMessage]?
            if !key.wasTaken(running: running == true, turnStartedAt: attachedTurnStartedAt), let stored = sessionID {
                messages = (try? await fetchLatest(stored))?.messages
            }
            finding = key.finding(running: running == true, turnStartedAt: attachedTurnStartedAt, messages: messages)
            guard finding == .nothingYet, Date.now < deadline, !Task.isCancelled else { break }
            try? await Task.sleep(for: .seconds(3))
        }
        var replay: EventReplay?
        if running == true, let roster = gatewayRoster, let runtime = runtimeSessionID, runtime == previous,
           let result = try? await eventsSince(cursor, runtime: runtime, on: roster) {
            replay = EventReplay(result, runtime: runtime, sentEpoch: cursor.epoch)
        }
        let held = catchUpBuffer ?? []
        catchUpBuffer = nil
        applyCatchUp(replay, held: held)
        // Not attached on this socket: the next reload attaches (`botChatReconnected` stood aside).
        if running == nil { runtimeSessionID = nil }
        switch finding {
        case .taken: return .running
        case .stored: return running == false ? .answered : .unfollowed
        case .nothingYet: return .unknown
        }
    }

    /// How long a send whose answer was lost is looked for before the person is asked.
    static let lostAnswerPatience: TimeInterval = 90

    /// The roster changed: pick up messages that arrived while nothing streamed here
    /// (routine results, other Bots' messages, turns on another device).
    /// A notification for this chat was opened: the reply it announced is fetched now, not when
    /// the roster next notices the chat moved (after the socket is back and a busy Mac has
    /// answered `profiles.list`). Not there yet, it's looked for again a few times over about
    /// 20 s: Hermes notifies as a turn ends, and a busy Mac can store the reply after that.
    func notificationOpened(sentAt: Date?) {
        guard sessionID != nil || isBotChat else { return }
        notifiedCatchUp?.cancel()
        let held = rawMessages.last?.id
        notifiedCatchUp = Task { [weak self] in
            for wait in [0.0, 2, 3, 5, 10] {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                guard let self, !Task.isCancelled else { return }
                // Here, or streaming in: nothing to look for.
                if self.live != nil || self.isWorking { return }
                if SessionTranscript.showsAnnouncedReply(self.rawMessages, sentAt: sentAt, heldNewest: held) { return }
                if !self.isFetching { self.reload() }
                await self.loadTask?.value
            }
        }
    }

    func botRosterChanged(_ bot: BotProfile, previous: BotProfile?) {
        // A turn shown here, even one whose reply is in, ends with its own fetch (`applyLoaded`).
        guard !isTornDown, !isWorking, !isFinishing, live == nil else { return }
        if let canonicalID = bot.canonicalSession?.resolvedID,
           let currentSessionID = sessionID,
           canonicalID != currentSessionID {
            runtimeSessionID = nil
        }
        // Still on its placeholder with no load under way and none waiting its turn
        // (`retriesQuietly`): the roster is here, so the chat can load.
        if BotChatColdStart.shouldReloadOnRosterChange(
            isLoading: loadState == .loading,
            isFetching: isFetching,
            hasQuietRetry: quietRetry != nil,
            isTornDown: isTornDown
        ) {
            reload()
            return
        }
        if loadState == .loading, isFetching,
           bot.canonicalSession?.resolvedID != previous?.canonicalSession?.resolvedID {
            fetchAgain = true
            return
        }
        guard loadState == .loaded else { return }
        // Shown from the device's copy while the first fetch is out (a launch): that fetch isn't
        // thrown away for the roster's news, it goes once more after (`fetchAgain`).
        func reloadAfterAnyFetch() {
            if isFetching { fetchAgain = true } else { reload() }
        }
        if sessionID == nil, bot.canonicalSession != nil {
            reloadAfterAnyFetch()
            return
        }
        // New messages can come without a newer activity time: Hermes' one-shot `hermes chat` (a
        // Bot's message delivered while no app held the chat) answers its own background process
        // without touching `last_activity_at`.
        let chat = bot.canonicalSession.map(BotChatMark.init)
        let chatMoved = chat != nil && seenChat != nil && chat != seenChat
        seenChat = chat
        guard let active = bot.activitySession?.lastActive else { return }
        if let seen = seenActivity, active <= seen.addingTimeInterval(0.5) {
            if chatMoved { reloadAfterAnyFetch() }
            return
        }
        seenActivity = active
        if chatMoved || bot.canonicalSession?.lastActive == active {
            reloadAfterAnyFetch()
        }
    }
}

extension HermesError {
    /// Bot Mode failures (socket, RPC and backend errors) as an app error.
    nonisolated static func botMode(_ error: any Error) -> HermesError {
        if let error = error as? HermesError { return error }
        return .server(status: 0, code: nil, message: BotRoster.describe(error))
    }
}

/// What the roster says about a Bot Chat's newest message, to notice turns that didn't stream here.
struct BotChatMark: Equatable {
    var count: Int?
    var preview: String?

    init(_ session: BotSessionRef) {
        count = session.messageCount
        preview = session.preview
    }
}

/// A turn that ended badly, as shown under the transcript.
struct TurnFailure: Equatable {
    let message: String
    /// Whether sending the message again is safe (the failed run definitely stopped).
    let canRetry: Bool
    /// The model provider's sign-in or key, or no provider at all (`docs/setup.md` §4.3).
    var provider: ProviderProblem?
    /// Hermes didn't confirm it got the message: the card offers Send Again, the person's choice
    /// (never automatic: it may still show up).
    var mayResend = false
}


// MARK: - Widgets (docs/widgets.md)

extension ConversationModel {
    /// The platform word an answer carries, so other devices can say where it was given.
    static var widgetDevice: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    /// The chat's facts follow its rows and the message on its way (§5). Only on gateways with
    /// widgets, or with inline widgets on: nothing to scan anywhere else.
    fileprivate func refreshWidgetFacts() {
        let inline = WidgetSettings.rendersDeliveryBlocks(pluginPresent: workspace?.widgets.isAvailable == true)
        guard let widgets = workspace?.widgets, widgets.isAvailable || inline || !widgetFacts.shown.isEmpty else { return }
        var rows = items
        if let pendingUser { rows.append(.user(pendingUser)) }
        let facts = WidgetChatFacts.build(rows) { entry in
            // A routine's delivery the plugin processed carries its widgets inline (§2).
            guard inline, entry.routineName != nil else { return [] }
            return ReplySplitter.split(entry.text, inlineWidgets: true).compactMap { segment in
                guard case .inline(let json) = segment else { return nil }
                return widgets.ingest(json, fromText: true)?.id
            }
        }
        if facts != widgetFacts { widgetFacts = facts }
    }

    /// How this chat's widgets reach the store and send their answers; one per chat.
    var widgetHost: WidgetHost? {
        guard let widgets = workspace?.widgets else { return nil }
        if let widgetHostStorage { return widgetHostStorage }
        let host = WidgetHost(conversation: self, store: widgets)
        widgetHostStorage = host
        return host
    }

    /// A message can go now, or wait for the gateway.
    var canSendWidgetAnswer: Bool { isReachable }

    /// Sends a widget's answer as Send Next, whatever the follow-up setting, and never through the
    /// composer: the draft stays as it was (§5). Offline it isn't sent at all (batches wait in the
    /// store instead).
    func sendWidgetAnswer(_ answer: WidgetAnswer) {
        var answer = answer
        if answer.device == nil { answer.device = Self.widgetDevice }
        guard isReachable else {
            workspace?.widgets.noteNotSent(answer)
            return
        }
        sendWidgetMessage(answer.message, answer: answer)
    }

    /// Try Again: the same message, mid and all, so the agent's `claim` answers it once.
    func resendWidgetAnswer(_ text: String) {
        guard let answer = WidgetAnswer.parse(text) else { return }
        guard isReachable else {
            workspace?.widgets.noteNotSent(answer)
            return
        }
        sendWidgetMessage(text, answer: answer)
    }

    private func sendWidgetMessage(_ text: String, answer: WidgetAnswer) {
        if isWorking || isFinishing || isBotTurnOpen || waitsForChat {
            // Behind the running turn: it never steers or redirects it.
            workspace?.widgets.noteSent(answer, queued: true)
            animateRows { queue.append(QueuedFollowUp(text: text)) }
        } else {
            workspace?.widgets.noteSent(answer, queued: false)
            start(text: text, images: [], files: [])
        }
    }

    /// A suggestion's words, sent as the person's own message (§7).
    func sendSuggestion(_ words: String) {
        guard isReachable, !isWorking, !isFinishing, !isBotTurnOpen else { return }
        start(text: words, images: [], files: [])
    }

    /// The widget tool's own steps never show: its run events are read here instead (§2).
    fileprivate func widgetToolEvent(_ event: TurnEvent) -> Bool {
        switch event {
        case .toolStarted(_, let name, _, _), .toolDetails(_, let name, _, _), .toolArguments(_, let name, _):
            return WidgetToolResult.toolNames.contains(name)
        case .toolFinished(_, let name, _, _, _, _):
            guard WidgetToolResult.toolNames.contains(name) else { return false }
            // A run's event carries only a preview; Hermes stored the row before saying so.
            if name == WidgetToolResult.widgetTool, !usesGateway { Task { await fetchWidgetRows() } }
            return true
        default:
            return false
        }
    }

    /// The socket's `tool.complete` carries the parsed result, when tool progress is on; without
    /// it, the stored row has it.
    fileprivate func receiveWidgetResult(_ result: JSONValue?) {
        if let result, let json = WidgetToolResult.payload(from: result) {
            workspace?.widgets.ingest(json)
        } else {
            Task { await fetchWidgetRows() }
        }
    }

    /// Reads the chat's newest rows again for widget payloads, with the ones compression set aside.
    func fetchWidgetRows(limit: Int = 30) async {
        guard let sessionID else { return }
        let page: SessionTranscript?
        if botName == nil, let client = workspace?.client, !usesGateway {
            page = try? await client.transcript(sessionID: sessionID, limit: limit, offset: 0, includeCompacted: true)
        } else {
            page = try? await fetchPage(sessionID, limit: limit, offset: 0)
        }
        if let page { workspace?.widgets.ingest(messages: page.messages) }
    }

    /// Tells the plugin this chat is the app's, before its first prompt: Hermes builds a chat's
    /// system prompt once, and only the app's chats keep their directives (§11). A Bot Chat asks its
    /// own Bot's profile, which can have the plugin when Hermes itself doesn't, and the other way round.
    fileprivate func markForWidgets(runtime: String, roster: BotRoster) async {
        guard let widgets = workspace?.widgets, widgets.reaches(profile: gatewayProfile), let stored = sessionID,
              widgets.needsMark(stored) else { return }
        // The agent runs under the stored id; the plugin marks every id it's given (§11).
        let client = AppWidgetsClient(profile: gatewayProfile) { method, params in try await roster.request(method, params) }
        guard (try? await client.markSession(runtimeID: runtime, storedID: stored)) != nil else { return }
        widgets.noteMarked(stored)
        // Where only a Bot has the plugin, its open chat is the way in for the rest (`pluginClient`).
        widgets.markKnownChats()
        await widgets.registerKeyIfNeeded()
    }

}
