import Foundation

/// `<scheme>://chat?gateway=<id>&session=<id>[&profile=<name>]`: a tap on a turn's Live Activity
/// opens its chat (`docs/notifications.md` §4). It lives here, not in HermesKit, because the widget
/// builds it.
///
/// It names a chat and nothing more: no title, message, address or key. Any app or page can send
/// it, so opening it only shows a chat the gateway already has, and never sends, answers or starts
/// anything.
public struct ChatLink: Equatable, Sendable {
    public var gateway: UUID
    public var session: String
    /// Optional Bot/profile scope so sessions sharing an id across profiles open the right one.
    public var profile: String?

    public init(gateway: UUID, session: String, profile: String? = nil) {
        self.gateway = gateway
        self.session = session
        self.profile = TurnActivityState.normalizeProfile(profile)
    }

    /// The link in the scheme this build answers (the widget has no `PairingLink`).
    public func url(scheme: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "chat"
        // Encoded by hand: `URLQueryItem` leaves `&`, `=` and `+` in a value as they are, and a
        // session id is the gateway's to choose, so only unreserved characters go unencoded.
        let encoded = session.addingPercentEncoding(withAllowedCharacters: Self.valueCharacters) ?? ""
        var query = "gateway=\(gateway.uuidString)&session=\(encoded)"
        if let profile, !profile.isEmpty,
           let encodedProfile = profile.addingPercentEncoding(withAllowedCharacters: Self.valueCharacters) {
            query += "&profile=\(encodedProfile)"
        }
        components.percentEncodedQuery = query
        // Every part is valid by construction, so the components always make a URL.
        return components.url!
    }

    /// Reads a link in one of `acceptedSchemes` (the app passes `PairingLink.acceptedSchemes`).
    /// Anything else, or a link missing either id, is nil; items it doesn't know are ignored.
    public init?(url: URL, acceptedSchemes: Set<String>) {
        guard let scheme = url.scheme?.lowercased(), acceptedSchemes.contains(scheme),
              url.host()?.lowercased() == "chat",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let gateway = items.first(where: { $0.name == "gateway" })?.value.flatMap(UUID.init(uuidString:)),
              let session = items.first(where: { $0.name == "session" })?.value, !session.isEmpty
        else { return nil }
        let profile = items.first(where: { $0.name == "profile" })?.value
        self.init(gateway: gateway, session: session, profile: profile)
    }

    /// What a query value may carry unencoded: the unreserved characters.
    private static let valueCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
}

/// `<scheme>://activities?gateway=<id>`: a tap on the Live Activity's multi-task footer opens
/// Pilot's active-tasks list for that gateway (`docs/notifications.md` §4).
///
/// Carries only the gateway UUID; never sends, approves, focuses or mutates state on open.
public struct ActivityListLink: Equatable, Sendable {
    public var gateway: UUID

    public init(gateway: UUID) {
        self.gateway = gateway
    }

    public func url(scheme: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "activities"
        components.percentEncodedQuery = "gateway=\(gateway.uuidString)"
        return components.url!
    }

    public init?(url: URL, acceptedSchemes: Set<String>) {
        guard let scheme = url.scheme?.lowercased(), acceptedSchemes.contains(scheme),
              url.host()?.lowercased() == "activities",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let gateway = items.first(where: { $0.name == "gateway" })?.value.flatMap(UUID.init(uuidString:))
        else { return nil }
        self.init(gateway: gateway)
    }
}
