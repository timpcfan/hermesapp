import CoreGraphics
import Foundation

/// The gateway a reply's media belongs to: the workspace and the backend address it reads from.
/// The address can change while a workspace stays open, so both take part in the cache key.
public struct ReplyMediaGateway: Hashable, Sendable {
    public var id: UUID
    public var endpoint: URL

    public init(id: UUID, endpoint: URL) {
        self.id = id
        self.endpoint = endpoint
    }
}

/// Everything a reply media entry depends on: the gateway, the profile the file is read with, the
/// file and its kind, and the display scale the picture is decoded at (`docs/chat.md` §3a).
public struct ReplyMediaCacheKey: Hashable, Sendable {
    public var gateway: ReplyMediaGateway
    public var profile: String?
    public var path: String
    public var kind: ReplyAttachment.Kind
    public var scale: Double

    public init(gateway: ReplyMediaGateway, profile: String?, path: String, kind: ReplyAttachment.Kind, scale: Double) {
        self.gateway = gateway
        self.profile = profile
        self.path = path
        self.kind = kind
        self.scale = scale
    }

    public var cacheKey: String {
        let normalizedScale = scale == 0 ? 0 : scale
        return [
            "v1",
            Self.field(gateway.id.uuidString),
            Self.field(gateway.endpoint.absoluteString),
            profile.map { "p" + Self.field($0) } ?? "n",
            Self.field(path),
            Self.field(kind.rawValue),
            Self.field(String(normalizedScale.bitPattern, radix: 16)),
        ].joined(separator: "|")
    }

    /// Length-prefixed, so no field's contents can look like another field's boundary.
    private static func field(_ value: String) -> String {
        "\(value.utf8.count):\(value)"
    }
}

/// Decoded pictures and video posters of files replies sent, kept in memory only (never on disk),
/// so a reply scrolled back into view doesn't read its files again. The system takes them back
/// under memory pressure.
public enum ReplyMediaCache {
    public final class Entry: @unchecked Sendable {
        public let image: CGImage?
        public let duration: Double?
        /// The decoded picture's pixels, as the cache budgets them.
        public let cost: Int

        public init(image: CGImage?, duration: Double?) {
            self.image = image
            self.duration = duration
            cost = image.map { max(1, $0.bytesPerRow * $0.height) } ?? 1
        }
    }

    /// Decoded pixels: 64 MB, at most 60 entries (a 1440 px picture is about 8 MB of pixels).
    public static let countLimit = 60
    public static let totalCostLimit = 64 * 1024 * 1024

    nonisolated(unsafe) private static let entries = makeEntries(countLimit: countLimit, totalCostLimit: totalCostLimit)

    static func makeEntries(countLimit: Int, totalCostLimit: Int) -> NSCache<NSString, Entry> {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
        return cache
    }

    public static func entry(_ key: ReplyMediaCacheKey) -> Entry? {
        entries.object(forKey: key.cacheKey as NSString)
    }

    public static func keep(_ entry: Entry, for key: ReplyMediaCacheKey) {
        keep(entry, for: key, in: entries)
    }

    static func keep(_ entry: Entry, for key: ReplyMediaCacheKey, in cache: NSCache<NSString, Entry>) {
        cache.setObject(entry, forKey: key.cacheKey as NSString, cost: entry.cost)
    }

    /// Cards' sizes, so a card scrolled back into view doesn't ask the gateway again.
    nonisolated(unsafe) private static let sizes: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 200
        return cache
    }()

    public static func size(_ key: ReplyMediaCacheKey) -> Int64? {
        sizes.object(forKey: key.cacheKey as NSString)?.int64Value
    }

    public static func keepSize(_ size: Int64, for key: ReplyMediaCacheKey) {
        sizes.setObject(NSNumber(value: size), forKey: key.cacheKey as NSString)
    }
}

/// The newest load allowed to write a tile's or card's state. A reply that finishes after its
/// context changed sees an older ticket and is dropped.
public struct ReplyMediaLoadGate: Sendable, Equatable {
    private var generation: UInt64 = 0

    public init() {}

    @discardableResult
    public mutating func begin() -> UInt64 {
        generation &+= 1
        return generation
    }

    public func accepts(_ ticket: UInt64) -> Bool {
        ticket != 0 && ticket == generation
    }
}

/// What a tile or card shows for one request. A request change hides the old value at once, and
/// a late answer for an older request is ignored even if it arrives after the change.
public struct ReplyMediaPresentation<Request: Hashable, Value> {
    private var request: Request?
    private var value: Value?

    public init() {}

    public mutating func begin(_ request: Request) {
        guard self.request != request else { return }
        self.request = request
        value = nil
    }

    public mutating func show(_ value: Value, for request: Request) {
        guard self.request == request else { return }
        self.value = value
    }

    public func value(for request: Request) -> Value? {
        guard self.request == request else { return nil }
        return value
    }

    public mutating func clear() {
        request = nil
        value = nil
    }
}
