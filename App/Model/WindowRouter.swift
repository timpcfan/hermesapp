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
