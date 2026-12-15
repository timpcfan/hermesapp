import Foundation

/// What the app tells its share extension about where a share can go (`docs/share.md` §3): the
/// gateways it has, each one's profiles, and which of them have a Bot Chat to send to. The
/// extension has no network and no credentials, so this is all it can offer.
///
/// It holds no address, key, token or message text: a gateway is its id and the name the person
/// gave it; a profile is its name and the name its Bot is shown under. Anything in the App Group is
/// readable by every process in the group, so nothing secret goes in.
public struct ShareSnapshot: Codable, Equatable, Sendable {
    /// The format's version. An extension that reads a newer one shows nothing rather than a
    /// picker built from fields it doesn't understand.
    public static let currentVersion = 1
    /// How long a snapshot stays good for. The app writes one whenever its gateways or profiles
    /// change, so one a week or more old means the app hasn't been opened for that long and what
    /// it says may be gone.
    public static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    public var version: Int
    public var writtenAt: Date
    /// The build of the app that wrote it (`CFBundleVersion`), for a bug report.
    public var appBuild: String?
    public var gateways: [Gateway]

    public init(version: Int = ShareSnapshot.currentVersion, writtenAt: Date, appBuild: String? = nil, gateways: [Gateway]) {
        self.version = version
        self.writtenAt = writtenAt
        self.appBuild = appBuild
        self.gateways = gateways
    }

    public struct Gateway: Codable, Equatable, Sendable {
        /// The app's id for the gateway (`BotConfiguration.id`).
        public var id: UUID
        /// The name the person gave it.
        public var name: String
        /// The profile its address serves, nil when it serves no other than the main one.
        public var homeProfile: String?
        /// The profile the last share went to on this gateway, nil for the gateway's own.
        public var lastShareProfile: String?
        /// Every profile Hermes lists for it, in the order the New Chat menu shows them (the most
        /// used last, nearest the thumb).
        public var profiles: [Profile]

        public init(id: UUID, name: String, homeProfile: String?, lastShareProfile: String? = nil, profiles: [Profile]) {
            self.id = id
            self.name = name
            self.homeProfile = homeProfile
            self.lastShareProfile = lastShareProfile
            self.profiles = profiles
        }

        /// The profile a share starts on, as the picker names it: the one the last share went to
        /// when it's still there, else the gateway's own. A gateway that names no profile of its
        /// own starts on the one marked as its own, so the picker has something to show.
        public var defaultProfile: String? {
            if let last = lastShareProfile, profiles.contains(where: { $0.name == last }) { return last }
            return homeProfile ?? profiles.first(where: \.isHome)?.name
        }

        /// The Bot Chat a share can go to in `profile`: the profile's name and the name its Bot is
        /// shown under. Nil when that profile has no Bot Chat, or isn't one this snapshot lists. A
        /// picker that names no profile is on the gateway's own.
        public func botChat(for profile: String?) -> (profile: String, title: String)? {
            let picked: Profile?
            if let profile {
                picked = profiles.first { $0.name == profile }
            } else {
                picked = profiles.first(where: \.isHome)
            }
            guard let picked, let title = picked.botTitle else { return nil }
            return (picked.name, title)
        }

        /// Where "Send to" points once the Profile row is on `profile`: a Bot Chat that was picked
        /// follows the row to that profile's Bot, and a profile without a Bot Chat goes back to a
        /// new chat. The Profile row itself is never locked: the Bot goes where the row goes.
        public func sendTo(_ destination: ShareManifest.Destination, for profile: String?) -> ShareManifest.Destination {
            guard case .botChat = destination, let bot = botChat(for: profile) else { return .newChat }
            return .botChat(bot.profile)
        }

        /// The manifest the extension writes for a share going to `profile` with "Send to" on
        /// `destination`: the destination as the row has it now, and the gateway's own profile
        /// travelling as nil, as it does everywhere else in the app.
        public func manifest(
            inbox: String,
            writtenAt: Date,
            extensionBuild: String? = nil,
            destination: ShareManifest.Destination,
            profile: String?,
            note: String,
            items: [ShareManifest.Item]
        ) -> ShareManifest {
            // A gateway that names no profile of its own still has one: the one marked as its own.
            let home = homeProfile ?? profiles.first(where: \.isHome)?.name
            return ShareManifest(
                inbox: inbox,
                writtenAt: writtenAt,
                extensionBuild: extensionBuild,
                gateway: id,
                profile: profile == home ? nil : profile,
                destination: sendTo(destination, for: profile),
                note: note,
                items: items
            )
        }
    }

    public struct Profile: Codable, Equatable, Sendable {
        public var name: String
        /// The gateway's own profile, marked "Default" in the picker.
        public var isHome: Bool
        /// The name its Bot is shown under, when the profile has a Bot Chat to send a share to;
        /// nil when it has none, and the extension then offers only a new chat.
        public var botTitle: String?

        public init(name: String, isHome: Bool, botTitle: String? = nil) {
            self.name = name
            self.isHome = isHome
            self.botTitle = botTitle
        }
    }

    /// Whether this build's extension can read the snapshot.
    public var isReadable: Bool { version == Self.currentVersion }

    /// Whether the snapshot is still to be trusted at `now`. A snapshot from the future is as
    /// suspect as an old one (a clock that moved back), so it counts as stale too.
    public func isStale(at now: Date) -> Bool {
        let age = now.timeIntervalSince(writtenAt)
        return age < 0 || age >= Self.lifetime
    }

    /// What the picker offers at `now`: nothing once the snapshot is stale or unreadable, so the
    /// extension says the app needs opening rather than offering a gateway that may be gone.
    public func offeredGateways(at now: Date) -> [Gateway] {
        guard isReadable, !isStale(at: now) else { return [] }
        return gateways
    }

    public func gateway(_ id: UUID) -> Gateway? {
        gateways.first { $0.id == id }
    }

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    /// Reads a snapshot, refusing one this build's extension can't read.
    public static func decode(_ data: Data) throws -> ShareSnapshot {
        let snapshot: ShareSnapshot
        do {
            snapshot = try JSONDecoder().decode(ShareSnapshot.self, from: data)
        } catch {
            throw ShareSnapshotStore.Failure.unreadable
        }
        guard snapshot.isReadable else { throw ShareSnapshotStore.Failure.unreadable }
        return snapshot
    }
}

/// Where the snapshot lives in the App Group's shared defaults, and the last profile a share went
/// to on each gateway (`docs/share.md` §3): that choice is the share's own, kept apart from the
/// profile New Chat starts in.
public enum ShareSnapshotStore {
    static let snapshotKey = "share.snapshot"
    static let lastProfileKey = "share.lastProfile."

    public enum Failure: Error, Equatable, Sendable {
        case unreadable
        case notFound
    }

    /// What the extension has to work with from the App Group's snapshot (`docs/share.md` §3):
    /// fresh gateways it can offer, a stale one it won't offer gateways from, or none it can read.
    public enum Availability: Equatable, Sendable {
        /// A fresh snapshot's gateways, in the snapshot's order.
        case ready([ShareSnapshot.Gateway])
        /// The snapshot is older than `ShareSnapshot.lifetime`, or written in the future.
        case stale(writtenAt: Date)
        /// There is a snapshot, but this build's extension can't read it.
        case unreadable
        /// The app has never written a snapshot.
        case missing

        /// The gateways the extension can offer; empty unless the snapshot is fresh.
        public var gateways: [ShareSnapshot.Gateway] {
            if case .ready(let gateways) = self { return gateways }
            return []
        }
    }

    public static func write(_ snapshot: ShareSnapshot, to defaults: UserDefaults) throws {
        defaults.set(try snapshot.encoded(), forKey: snapshotKey)
    }

    /// The snapshot as the extension reads it, or nil when there is none or this build's extension
    /// can't read it.
    public static func read(from defaults: UserDefaults) -> ShareSnapshot? {
        guard let data = defaults.data(forKey: snapshotKey) else { return nil }
        return try? ShareSnapshot.decode(data)
    }

    /// What the extension can offer at `now`, and when it can't, why not: the extension shows
    /// this so a disabled Continue says what to do instead of leaving the person guessing.
    public static func availability(in defaults: UserDefaults, at now: Date = Date()) -> Availability {
        guard let data = defaults.data(forKey: snapshotKey) else { return .missing }
        guard let snapshot = try? ShareSnapshot.decode(data) else { return .unreadable }
        guard !snapshot.isStale(at: now) else { return .stale(writtenAt: snapshot.writtenAt) }
        return .ready(snapshot.gateways)
    }

    public static func lastShareProfile(for gateway: UUID, in defaults: UserDefaults) -> String? {
        defaults.string(forKey: lastProfileKey + gateway.uuidString)
    }

    public static func rememberLastShareProfile(_ profile: String?, for gateway: UUID, in defaults: UserDefaults) {
        let key = lastProfileKey + gateway.uuidString
        if let profile, !profile.isEmpty {
            defaults.set(profile, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
