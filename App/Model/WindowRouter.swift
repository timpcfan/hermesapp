#if os(macOS)
import Darwin
import Dispatch
#endif
import HermesKit
import Observation
import SwiftUI

/// A sheet a window shows. One at a time, owned by that window, so Mac windows and iPad
/// scenes never mirror each other's sheets.
enum WindowSheet: Identifiable {
    case addGateway
    case addGatewayPrefilled(name: String?, backendURL: URL, signIn: BackendLink.SignIn)
    case editGateway(BotConfiguration)
    /// Settings as a sheet (iPhone and iPad; the Mac has its Settings window).
    case settings
    /// A gateway's pairing QR code.
    case pairing(UUID)
    /// Connecting from a pairing code or link. `rightAway` skips the confirmation step,
    /// for codes the person just scanned in Hermes.
    case connect(PairingLink, rightAway: Bool)
    /// The pairing-code scanner (iPhone and iPad).
    case scanner
    /// ⌘K: jump to a chat, Bot, place or gateway.
    case quickOpen
    /// Tasks, over the window on iPad and Mac.
    case tasks
    /// Skills, over the window on iPad and Mac.
    case skills
    /// Stats, over the window on iPad and Mac.
    case monitoring
    /// Same-gateway active tasks opened from the Live Activity's multi-task footer (`ActivityListLink`).
    case activeTasks(UUID)

    var id: String {
        switch self {
        case .addGateway: "add"
        case .addGatewayPrefilled(_, let url, _): "add-\(url.absoluteString)"
        case .editGateway(let bot): "edit-\(bot.id)"
        case .settings: "settings"
        case .tasks: "tasks"
        case .skills: "skills"
        case .monitoring: "monitoring"
        case .activeTasks(let gatewayID): "active-tasks-\(gatewayID)"
        case .pairing(let botID): "pairing-\(botID)"
        case .connect(let link, _): "connect-\(link.primaryURL.absoluteString)"
        case .scanner: "scanner"
        case .quickOpen: "quick-open"
        }
    }
}

/// Presents this window's sheets. Changing `sheet` while one is up swaps it: the scanner hands
/// over to the connect sheet, Add Gateway to the pairing code.
@MainActor
@Observable
final class WindowRouter {
    /// Names this window to `AppModel`, which keeps the gateway each window shows.
    let windowID = UUID()
    var sheet: WindowSheet? {
        didSet {
            let wasCovered = if case .monitoring = oldValue { true } else { false }
            if wasCovered != monitoringCoversChat { monitoringCoverageChanged?() }
        }
    }
    @ObservationIgnored var monitoringCoverageChanged: (() -> Void)?

    var monitoringCoversChat: Bool {
        if case .monitoring = sheet { return true }
        return false
    }

    /// A destination requested outside Stats only dismisses this presentation.
    func revealMonitoringDestination() {
        if case .monitoring = sheet { sheet = nil }
    }
    /// Runs once the current sheet has gone: for actions that bring up another of the
    /// window's sheets, which can't appear while this one is still leaving.
    @ObservationIgnored var afterDismiss: (() -> Void)?

    /// The Mac's ⌘K search palette (`macSearch`), over the window.
    var showsSearchPalette = false
    /// Bumped to put the sidebar's search field in focus (⌥⌘F, Show All Results).
    private(set) var sidebarSearchFocus = 0

    func focusSidebarSearch() {
        #if os(macOS)
        // If the sidebar is hidden (narrow overlay or collapsed wide column), show it first so
        // its search field is on screen before taking focus (`F-P1-5`).
        if !layout.showsSidebar {
            layout.toggleSidebar()
            if layout.isNarrow {
                searchesWhenSidebarShows = true
                return
            }
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.sidebarSearchFocus += 1
            }
            return
        }
        #endif
        sidebarSearchFocus += 1
    }

    var isShowingQuickOpen: Bool {
        if case .quickOpen = sheet { true } else { false }
    }

    var isShowingTasks: Bool {
        if case .tasks = sheet { true } else { false }
    }

    #if os(macOS)
    /// Mac and regular-width iPad windows show Tasks and Skills in sheets rather than replacing
    /// the selected chat.
    @ObservationIgnored let usesPanelSheets = true
    #else
    /// Regular-width iPad windows show Tasks and Skills in sheets; compact iPhone windows keep
    /// them in the tab stack. Synced from `MainView`'s window size class (sheets on iPad report a
    /// compact size class of their own).
    @ObservationIgnored var usesPanelSheets = false
    #endif

    /// ⌘K: opens Quick Open, or closes it if it's up. Leaves other sheets alone.
    func toggleQuickOpen() {
        if isShowingQuickOpen {
            sheet = nil
        } else if sheet == nil {
            sheet = .quickOpen
        }
    }

    func sheetDidDismiss() {
        let action = afterDismiss
        afterDismiss = nil
        action?()
    }

    /// Apps and Tools opening requests from Skills and `hermesapp://plugin/install?catalog=`
    /// links (`docs/connections.md` §2, §5).
    var settingsOpen = SettingsOpenRequest()

    /// The Inspector is open: on iPad it takes the sidebar's room; on a Mac window under 1,400 pt
    /// opening it beside the chat collapses the sidebar, and opening it over the chat, under
    /// 840 pt, doesn't (`docs/inspector.md` §1, `WindowLayout.inspectorChanged`).
    var inspectorIsOpen = false

    #if os(macOS)
    /// What the window shows at its width (`docs/chat.md` §4): the sidebar beside the chat, over
    /// it or put away, and the Inspector beside the chat or over it. `MainView` measures the
    /// window; the sidebar button and View > Show/Hide Sidebar go through `toggleSidebar()`.
    var layout = WindowLayout()

    /// ⌃⌘S and the sidebar button: beside the chat in a wide window, over it in a narrow one.
    func toggleSidebar() {
        layout.toggleSidebar()
    }

    /// ⌥⌘F brought the sidebar over the chat: its search field takes the focus as it appears.
    @ObservationIgnored var searchesWhenSidebarShows = false

    /// Bumped to open the Settings window: the Mac has no Settings sheet, and only a view can
    /// call `openSettings` (RootView does).
    private(set) var settingsWindowRequest = 0
    /// Bounded render-state cache for warm chat switches in this Mac window (`docs/chat.md` §4).
    /// Non-observed so recording scroll and window state never redraws views.
    @ObservationIgnored let transcriptWarmStore = TranscriptWarmStore()
    #endif

    /// Settings → Apps and Tools: the Settings sheet (iPhone, iPad), or the Settings window on
    /// its Apps & Tools pane (Mac).
    func showAppsAndTools() {
        #if os(macOS)
        UserDefaults.standard.set("apps", forKey: MacSettingsView.paneKey)
        settingsWindowRequest += 1
        #else
        settingsOpen.openAppsAndTools()
        sheet = .settings
        #endif
    }

    /// Settings opens on Voice & Audio (a fallback note's Set Up…, `docs/voice.md` §6.1).
    var opensVoiceSettings = false

    /// Settings → Voice & Audio, in the Settings sheet (iPhone, iPad).
    func showVoiceSettings() {
        opensVoiceSettings = true
        sheet = .settings
    }

    /// Explicit upgrade guidance when a removed `v=1` pairing link is opened via Camera or URL.
    var legacyPairingNotice: String?

    /// Opens `hermesapp://connect` and `hermesapp://plugin/install?catalog=<name>` links; ignores
    /// everything else.
    @discardableResult
    func open(_ url: URL) -> Bool {
        if url.host() == "plugin", url.path() == "/install",
           let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "catalog" })?.value,
           !name.isEmpty {
            settingsOpen.openPluginInstall(name)
            #if os(macOS)
            showAppsAndTools()
            #else
            sheet = .settings
            #endif
            return true
        }
        do {
            let link = try PairingLink.parse(url)
            sheet = .connect(link, rightAway: false)
            return true
        } catch PairingLink.ParseError.legacyVersion {
            legacyPairingNotice = PairingLink.ParseError.legacyVersion.errorDescription
            return true
        } catch {
            return false
        }
    }
}

extension FocusedValues {
    /// The key window's router, for menu commands.
    @Entry var windowRouter: WindowRouter?
}

extension EnvironmentValues {
    /// Stats has its own shared demand; a minimized Mac window contributes none.
    @Entry var monitoringWindowIsVisible = true
    /// A Mac window under 700 pt (`docs/chat.md` §4): toolbars keep only what fits.
    @Entry var windowIsNarrow = false
    /// The sidebar is over a narrow window's chat: the toolbar's centered item steps aside, so
    /// the window's toolbar never draws over its glass.
    @Entry var sidebarShowsOverChat = false
}

#if os(macOS)
/// Per-window Mac owner of `TranscriptWarmCache` (bounded to 5 recent conversations including
/// current) with memory-pressure eviction. Not `@Observable`.
@MainActor
final class TranscriptWarmStore {
    // A transcript may activate before RootView registers its router with AppModel.
    private static let windows = NSHashTable<TranscriptWarmStore>.weakObjects()
    let pages = TranscriptPageDeck()
    private var cache: TranscriptWarmCache
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?

    init(capacity: Int = TranscriptWarmCache.defaultCapacity) {
        self.cache = TranscriptWarmCache(capacity: capacity)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let critical = self.memoryPressureSource?.data.contains(.critical) == true
                self.cache.evictForMemoryPressure(keepingActive: !critical)
            }
        }
        source.resume()
        memoryPressureSource = source
        Self.windows.add(self)
    }

    static func revoke(workspaceID: UUID, conversationKey: String) {
        // Retire every old writer before removing a page can notify another window.
        let stores = windows.allObjects
        for store in stores { store.cache.invalidate(workspaceID: workspaceID, conversationKey: conversationKey) }
        for store in stores { store.pages.remove(workspace: workspaceID, name: conversationKey) }
    }

    static func revoke(workspaceID: UUID) {
        for store in windows.allObjects { store.invalidate(workspaceID: workspaceID) }
    }

    func lookup(_ probe: TranscriptWarmProbe) -> TranscriptWarmDecision {
        guard !TranscriptRefusal.blocks(probe.key.workspaceID) else { return .miss(.notCached) }
        return cache.lookup(probe)
    }

    @discardableResult
    func activate(_ key: TranscriptWarmKey) -> UInt64 {
        guard !pages.isClosed, !TranscriptRefusal.blocks(key.workspaceID) else { return 0 }
        let generation = cache.activate(key)
        pages.activate(key, generation: generation)
        return generation
    }

    @discardableResult
    func save(_ snapshot: TranscriptWarmSnapshot, for key: TranscriptWarmKey, generation: UInt64) -> Bool {
        guard !TranscriptRefusal.blocks(key.workspaceID),
              cache.save(snapshot, for: key, generation: generation) else { return false }
        // An outgoing mount may save a final snapshot, but cannot prepare a new mount.
        if cache.isActive(generation: generation) {
            pages.prepared(snapshot.conversationID, for: key, generation: generation)
        }
        return true
    }

    func isActive(generation: UInt64) -> Bool {
        guard let key = cache.activeKey else { return false }
        return cache.isActive(generation: generation) && !TranscriptRefusal.blocks(key.workspaceID)
    }

    func isCurrent(generation: UInt64, for key: TranscriptWarmKey) -> Bool {
        cache.isCurrent(generation: generation, for: key) && !TranscriptRefusal.blocks(key.workspaceID)
    }

    func invalidate(key: TranscriptWarmKey) {
        pages.remove(workspace: key.workspaceID, name: key.conversationKey, window: key.windowID)
        cache.invalidate(key: key)
    }

    func invalidate(workspaceID: UUID, conversationKey: String) {
        pages.remove(workspace: workspaceID, name: conversationKey)
        cache.invalidate(workspaceID: workspaceID, conversationKey: conversationKey)
    }

    func invalidate(workspaceID: UUID) {
        pages.clear(workspace: workspaceID)
        cache.invalidate(workspaceID: workspaceID)
    }

    func tearDown() {
        guard !pages.isClosed else { return }
        pages.close()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        // Pressure eviction preserves the active generation. A closed window has none.
        cache = TranscriptWarmCache(capacity: cache.capacity)
    }

    isolated deinit { tearDown() }
}

/// A child can look up or activate a key before its window selects a model. Publish a refusal
/// to every window before removing any pages. Only the workspace keeps the refusal alive.
@MainActor
final class TranscriptRefusal {
    private static var blocked: [UUID: UUID] = [:]
    private let workspace: UUID
    let id = UUID()
    var sawDisconnect: Bool

    init(workspace: UUID, connected: Bool) {
        self.workspace = workspace
        sawDisconnect = !connected
        Self.blocked[workspace] = id
    }

    static func blocks(_ workspace: UUID) -> Bool {
        blocked[workspace] != nil
    }

    func end() {
        if Self.blocked[workspace] == id { Self.blocked[workspace] = nil }
    }

    isolated deinit { end() }
}
#endif

#if os(macOS)
/// One set of reservations for the entire app. SwiftUI owns the view storage in
/// each window. The budget can ask that window to unmount an inactive page.
@MainActor
private final class TranscriptResidency {
    static let shared = TranscriptResidency()
    #if DEBUG
    // Exercise normal eviction in an isolated mock launch without generating OS pressure.
    let budget = UserDefaults.standard.bool(forKey: "HERMES_L1_TINY_BUDGET")
        ? TranscriptPageBudget(limit: 1) : TranscriptPageBudget()
    #else
    let budget = TranscriptPageBudget()
    #endif
    private let pressure: any DispatchSourceMemoryPressure

    private init() {
        pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = self.pressure.data
                self.budget.setUnderPressure(event.contains(.warning) || event.contains(.critical))
            }
        }
        pressure.resume()
    }

    static func footprint() -> Int? {
        var info = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0)
            }
        }
        return status == 0 ? Int(exactly: info.ri_phys_footprint) : nil
    }
}

/// Keeps stable ForEach identities across a selection. A parked page which starts
/// working or changes identity leaves this layer and uses the normal opening path.
@MainActor @Observable
final class TranscriptPageDeck {
    private struct Page {
        let reservation = UUID()
        let model: ConversationModel
        let key: TranscriptWarmKey
        let session: String?
        let version: Int
        let turns: Int
        let cost: Int

        func reusable(in budget: TranscriptPageBudget) -> Bool {
            budget.owns(key, reservation: reservation) &&
                model.sessionID == session && model.inboxKey == key.conversationKey &&
                model.completedTurns == turns && model.lastLineVersion == version &&
                TranscriptPageDeck.eligible(model, workspace: key.workspaceID)
        }
    }
    private var parked: [Page] = []
    private var current: ConversationModel?
    private var scope: UUID?
    @ObservationIgnored private(set) var windowID: UUID?
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored private var startBytes: Int?
    @ObservationIgnored private var priorCharge = 0
    @ObservationIgnored private var ready: UUID?
    @ObservationIgnored private var activation: (key: TranscriptWarmKey, generation: UInt64, modelID: UUID?)?
    private let budget = TranscriptResidency.shared.budget

    private static func eligible(_ model: ConversationModel, workspace: UUID) -> Bool {
        // A remote turn can stop streaming while its saved rows are still in flight.
        guard model.loadState == .loaded, !model.isEmpty, !model.isBotChat, let key = model.stableKey,
              !model.isWorking, !model.isFinishing, !model.isBotTurnOpen, !model.isStopping,
              model.pendingUser == nil, model.searchFocus == nil, model.findText == nil,
              let owner = model.workspace, owner.id == workspace, owner.loadedConversation(forKey: key) === model
        else { return false }
        // The offline label may be a local route decision without any HTTP response.
        return !TranscriptRefusal.blocks(workspace)
    }

    fileprivate func activate(_ key: TranscriptWarmKey, generation: UInt64) {
        // The workspace can already own a same-key replacement before the parent selects it.
        let owner = scope == key.workspaceID ? current?.workspace?.loadedConversation(forKey: key.conversationKey) : nil
        let selected = matches(key) ? current?.id : nil
        activation = (key, generation, owner?.id ?? selected)
    }

    private func matches(_ key: TranscriptWarmKey) -> Bool {
        windowID == key.windowID && scope == key.workspaceID && current?.inboxKey == key.conversationKey
    }

    fileprivate func prepared(_ modelID: UUID, for key: TranscriptWarmKey, generation: UInt64) {
        guard let activation, activation.key == key, activation.generation == generation,
              activation.modelID == modelID, current?.id == modelID, matches(key) else { return }
        ready = modelID
    }

    // A ready model can lose its transcript subtree while the page itself stays selected.
    func forgetEmptyTranscript(_ model: ConversationModel) {
        if current === model, model.isEmpty { ready = nil }
    }

    func visible(_ incoming: ConversationModel, workspace: UUID) -> [ConversationModel] {
        guard scope == workspace else { return [incoming] }
        if let activation, activation.key.windowID != windowID { return [incoming] }
        // SwiftUI asks for identities before select runs. Never mount both owners of one key.
        let name = incoming.inboxKey
        var models = parked.filter {
            ($0.model === incoming || $0.key.conversationKey != name) && $0.reusable(in: budget)
        }.map(\.model)
        if let current, current !== incoming, current.inboxKey != name, ready == current.id,
           budget.canPark(bytes: priorCharge), Self.eligible(current, workspace: workspace) {
            models.append(current)
        }
        if !models.contains(where: { $0 === incoming }) { models.append(incoming) }
        return models
    }

    func select(_ incoming: ConversationModel, workspace: UUID, window: UUID) {
        guard !isClosed else { return }
        // A child's onAppear can precede this selection. Keep its activation only for
        // the matching selection, even when an intervening chat never mounts a transcript.
        let pending = activation
        if scope != workspace || windowID != window {
            clear()
            scope = workspace
            windowID = window
        }
        discardInvalid()
        guard incoming !== current else { return }
        let start = TranscriptResidency.footprint()
        let old = current
        let eligible = old != nil && ready == old?.id
        let previousCost = max(priorCharge, start.flatMap { end in startBytes.map { end - $0 } } ?? 0)
        let returning = parked.first(where: { $0.model === incoming })
        if let name = incoming.inboxKey {
            remove(workspace: workspace, name: name)
        }
        current = incoming
        if let pending, matches(pending.key), pending.modelID == nil || pending.modelID == incoming.id {
            activation = (pending.key, pending.generation, incoming.id)
        } else {
            activation = nil
        }
        ready = returning?.model.id
        startBytes = start
        priorCharge = returning?.cost ?? 0
        if eligible, let old, Self.eligible(old, workspace: workspace), let name = old.inboxKey,
           name != incoming.inboxKey, budget.canPark(bytes: previousCost) {
            let key = TranscriptWarmKey(windowID: window, workspaceID: workspace, conversationKey: name)
            let page = Page(model: old, key: key, session: old.sessionID,
                            version: old.lastLineVersion, turns: old.completedTurns, cost: previousCost)
            parked.append(page)
            let reservation = page.reservation
            budget.park(key, bytes: previousCost, reservation: reservation) { [weak self] in
                self?.parked.removeAll { $0.reservation == reservation }
            }
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HERMES_LOAD_LOG") {
            print("L1 hit=\(returning != nil) parked=\(parked.count) charged=\(budget.charged) limit=\(budget.limit)")
        }
        #endif
    }

    func discardInvalid() {
        // The next mount may already have activated the same model. Only retire
        // the invalid reservation, just as the budget's eviction callback does.
        for page in parked where !page.reusable(in: budget) {
            budget.take(page.key, reservation: page.reservation)
            parked.removeAll { $0.reservation == page.reservation }
        }
    }

    func remove(workspace: UUID, name: String, window: UUID? = nil) {
        // A child can activate before its parent selects. Its owner can differ from current.
        if let active = activation, active.key.workspaceID == workspace, active.key.conversationKey == name,
           window == nil || active.key.windowID == window {
            activation = nil
        }
        guard scope == workspace, window == nil || windowID == window else { return }
        if current?.inboxKey == name {
            current = nil
            ready = nil
            startBytes = nil
            priorCharge = 0
        }
        for page in parked where page.key.conversationKey == name {
            budget.take(page.key, reservation: page.reservation)
        }
        if parked.contains(where: { $0.key.conversationKey == name }) {
            parked.removeAll { $0.key.conversationKey == name }
        }
    }

    func close() {
        isClosed = true
        clear()
    }

    func clear(workspace: UUID? = nil) {
        if workspace == nil || activation?.key.workspaceID == workspace { activation = nil }
        guard workspace == nil || scope == workspace else { return }
        for page in parked { budget.take(page.key, reservation: page.reservation) }
        parked.removeAll()
        current = nil
        ready = nil
        scope = nil
        windowID = nil
        startBytes = nil
        priorCharge = 0
    }
}
#endif
