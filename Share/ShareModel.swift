import HermesKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// What the share extension is doing (`docs/share.md` §2): reading the snapshot the app left in the
/// App Group, copying what the share sheet handed over into the inbox, and the gateway and profile
/// the person says it goes to. It never reaches the network and holds no credential.
@MainActor
@Observable
final class ShareModel {
    /// One thing the share sheet handed over, as the list shows it.
    struct Row: Identifiable {
        let id = UUID()
        var name: String
        var detail: String
        var symbol: String
        var isAdded: Bool
        /// Still being copied.
        var isLoading: Bool
    }

    /// What the extension shows once the share is saved, instead of the form.
    enum Phase: Equatable {
        case choosing
        case saving
        /// Saved, and the app was asked to open at the share. When neither route opens it, this is
        /// what the person sees.
        case saved(appOpened: Bool)
        case failed(String)
    }

    private(set) var rows: [Row] = []
    private(set) var phase: Phase = .choosing
    /// What the app's snapshot gives the extension at launch: the gateways it can offer, or why
    /// there are none.
    private(set) var availability: ShareSnapshotStore.Availability = .missing
    /// The gateways the app's snapshot offers; empty when it has none or it is too old to trust.
    private(set) var gateways: [ShareSnapshot.Gateway] = []
    var gatewayID: UUID? {
        didSet { profile = gateway?.defaultProfile }
    }
    /// The profile the share goes to. It is never locked: a Bot Chat is the picked profile's, so
    /// changing this moves the Bot with it, and a profile without a Bot Chat goes back to a new
    /// chat (`ShareSnapshot.Gateway.sendTo`).
    var profile: String? {
        didSet { destination = gateway?.sendTo(destination, for: profile) ?? .newChat }
    }
    /// Where the share goes: a new chat, or the picked profile's Bot Chat.
    var destination = ShareManifest.Destination.newChat
    var note = ""

    private let providers: ShareItemLoader.Providers
    private let scheme: String
    /// Asks the app to open at the share; false when it won't.
    private let openApp: (URL) async -> Bool
    private let inbox = UUID().uuidString.lowercased()
    private let inboxStore: ShareInbox?
    private var items: [ShareManifest.Item] = []

    init(providers: [NSItemProvider], scheme: String, openApp: @escaping (URL) async -> Bool) {
        self.providers = ShareItemLoader.Providers(providers)
        self.scheme = scheme
        self.openApp = openApp
        let group = Bundle.main.object(forInfoDictionaryKey: "HermesAppGroup") as? String
        if let group, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            inboxStore = ShareInbox(container: container)
        } else {
            inboxStore = nil
        }
        rows = providers.map { provider in
            Row(
                name: provider.suggestedName ?? String(localized: "Attachment"),
                detail: String(localized: "Loading…"),
                symbol: ShareItemLoader.symbol(for: ShareItemLoader.offered(provider)),
                isAdded: true,
                isLoading: true
            )
        }
        let defaults = group.flatMap { UserDefaults(suiteName: $0) }
        let availability = defaults.map { ShareSnapshotStore.availability(in: $0) } ?? .missing
        #if DEBUG
        let raw = defaults?.data(forKey: "share.snapshot")
        ShareProbe.log("snapshot: group=\(group ?? "nil") raw=\(raw?.count ?? -1) gateways=\(availability.gateways.count)")
        #endif
        self.availability = availability
        gateways = availability.gateways
        if let first = gateways.first {
            gatewayID = first.id
            profile = first.defaultProfile
        }
    }

    // MARK: What the picker offers

    var gateway: ShareSnapshot.Gateway? {
        gateways.first { $0.id == gatewayID }
    }

    /// The profiles in the order the app's New Chat menu shows them, the most used last. The
    /// snapshot keeps that order.
    var profiles: [ShareSnapshot.Profile] {
        gateway?.profiles ?? []
    }

    /// The Bot Chat "Send to" offers for the picked profile: that profile's name and the name its
    /// Bot is shown under. Nil when the profile has no Bot Chat, and only a new chat is left.
    var botChat: (profile: String, title: String)? {
        gateway?.botChat(for: profile)
    }

    /// Why there is nowhere to send the share, when the snapshot has no gateway to offer. Shown in
    /// place of the pickers so a disabled Continue says what to do.
    var snapshotNotice: String? {
        guard gateways.isEmpty else { return nil }
        return switch availability {
        case .stale:
            String(localized: "This list is out of date. Open Hermes once to refresh it, then try again.")
        case .missing, .unreadable:
            String(localized: "Open Hermes once so it can list where shares can go, then try again.")
        case .ready:
            String(localized: "Add a gateway in Hermes, then try sharing again.")
        }
    }

    /// Whether the share can be saved: a gateway to send it to, something to share, and every item
    /// read.
    var canContinue: Bool {
        phase == .choosing && gateway != nil && rows.contains(where: \.isAdded) && !rows.contains(where: \.isLoading)
    }

    // MARK: Reading what was shared

    /// Copies each shared file into the inbox and reads each link and text. Rows fill in as they
    /// land, so a long list doesn't sit blank.
    func load() async {
        guard let inboxStore else {
            phase = .failed(String(localized: "Hermes can't save this share on this device."))
            return
        }
        let folder: URL
        do {
            folder = try inboxStore.begin(inbox)
        } catch {
            phase = .failed(String(localized: "Hermes can't save this share on this device."))
            return
        }
        #if DEBUG
        ShareProbe.log("load start; \(providers.values.count) item(s); footprint \(ShareProbe.footprint())")
        #endif
        let loaded = await ShareItemLoader.load(providers, into: folder) { [weak self] index, item in
            self?.rows[index] = Row(name: item.name, detail: item.detail, symbol: item.symbol, isAdded: item.isAdded, isLoading: false)
        }
        items = loaded.flatMap(\.items)
        #if DEBUG
        ShareProbe.log("load done; \(items.count) item(s) kept; footprint \(ShareProbe.footprint())")
        #endif
    }

    // MARK: Saving

    /// Writes the manifest, then asks the system to open the app. Returns whether it did; either
    /// way the share is saved and the person is told where it is.
    func save() async -> Bool {
        guard canContinue, let gateway, let inboxStore else { return false }
        phase = .saving
        let manifest = gateway.manifest(
            inbox: inbox,
            writtenAt: Date(),
            extensionBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            destination: destination,
            profile: profile,
            note: note,
            items: items
        )
        do {
            try inboxStore.finish(manifest)
        } catch {
            phase = .failed(String(localized: "Hermes couldn't save this share. Try again."))
            return false
        }
        let opened = await openApp(ShareLink(inbox: inbox).url(scheme: scheme))
        // Written again with the result, for a bug report: the app never reads it to decide what to
        // do. This goes into the share's own folder and does nothing if the app has taken it out.
        var updated = manifest
        updated.openedApp = opened
        try? inboxStore.finish(updated)
        phase = .saved(appOpened: opened)
        return opened
    }

    /// The share was cancelled: nothing is kept.
    func discard() {
        inboxStore?.remove(inbox)
    }
}
