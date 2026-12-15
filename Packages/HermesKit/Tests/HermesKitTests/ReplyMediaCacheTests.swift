import CoreGraphics
import Foundation
import Testing
@testable import HermesKit

@Suite("Reply media cache isolation")
struct ReplyMediaCacheTests {
    private func gateway(
        id: UUID = UUID(),
        endpoint: String = "https://gateway-a.example:9119"
    ) -> ReplyMediaGateway {
        ReplyMediaGateway(id: id, endpoint: URL(string: endpoint)!)
    }

    private func key(
        gateway: ReplyMediaGateway,
        profile: String? = "research",
        path: String = "/srv/files/chart.png",
        kind: ReplyAttachment.Kind = .picture,
        scale: Double = 3
    ) -> ReplyMediaCacheKey {
        ReplyMediaCacheKey(gateway: gateway, profile: profile, path: path, kind: kind, scale: scale)
    }

    @Test func cacheKeyIsolatesGatewayProfileResourceAndScale() {
        let baseGateway = gateway()
        let base = key(gateway: baseGateway)
        let others = [
            key(gateway: gateway(id: baseGateway.id, endpoint: "https://gateway-b.example:9119")),
            key(gateway: gateway(id: UUID(), endpoint: baseGateway.endpoint.absoluteString)),
            key(gateway: baseGateway, profile: nil),
            key(gateway: baseGateway, profile: ""),
            key(gateway: baseGateway, profile: "other"),
            key(gateway: baseGateway, path: "/srv/files/other.png"),
            key(gateway: baseGateway, kind: .video),
            key(gateway: baseGateway, scale: 2),
            key(gateway: baseGateway, scale: 3.5),
        ]
        for other in others {
            #expect(other != base)
            #expect(other.cacheKey != base.cacheKey)
        }
        #expect(key(gateway: baseGateway).cacheKey == base.cacheKey)
        #expect(Set([base, key(gateway: baseGateway)]).count == 1)
    }

    @Test func sameSourceReusesCachedEntryAndOtherSourcesMiss() {
        let baseGateway = gateway()
        let source = key(gateway: baseGateway)
        let same = key(gateway: baseGateway)
        let others = [
            key(gateway: gateway(id: baseGateway.id, endpoint: "https://gateway-b.example:9119")),
            key(gateway: gateway(id: UUID(), endpoint: baseGateway.endpoint.absoluteString)),
            key(gateway: baseGateway, profile: nil),
            key(gateway: baseGateway, profile: ""),
            key(gateway: baseGateway, profile: "other"),
            key(gateway: baseGateway, path: "/srv/files/other.png"),
            key(gateway: baseGateway, kind: .video),
            key(gateway: baseGateway, scale: 3.5),
        ]
        let entry = ReplyMediaCache.Entry(image: nil, duration: 7.25)
        ReplyMediaCache.keep(entry, for: source)
        #expect(ReplyMediaCache.entry(same) === entry)
        for other in others {
            #expect(ReplyMediaCache.entry(other) == nil)
        }
    }

    @Test func sizeCacheIsolatesSourcesAndReusesSameSource() {
        let baseGateway = gateway()
        let source = key(gateway: baseGateway)
        let same = key(gateway: baseGateway)
        let others = [
            key(gateway: gateway(id: baseGateway.id, endpoint: "https://gateway-b.example:9119")),
            key(gateway: gateway(id: UUID(), endpoint: baseGateway.endpoint.absoluteString)),
            key(gateway: baseGateway, profile: nil),
            key(gateway: baseGateway, profile: ""),
            key(gateway: baseGateway, path: "/srv/files/other.png"),
            key(gateway: baseGateway, kind: .video),
            key(gateway: baseGateway, scale: 3.5),
        ]
        ReplyMediaCache.keepSize(4096, for: source)
        #expect(ReplyMediaCache.size(same) == 4096)
        for other in others {
            #expect(ReplyMediaCache.size(other) == nil)
        }
    }

    @Test func loadGateRejectsLateTickets() {
        var gate = ReplyMediaLoadGate()
        #expect(!gate.accepts(0))
        let first = gate.begin()
        #expect(gate.accepts(first))
        let second = gate.begin()
        #expect(!gate.accepts(first))
        #expect(gate.accepts(second))
        let third = gate.begin()
        #expect(!gate.accepts(second))
        #expect(gate.accepts(third))
    }

    @Test func presentationHidesOldRequestAndRejectsLateWrites() {
        struct Request: Hashable {
            var path: String
            var profile: String?
        }
        let old = Request(path: "/srv/files/chart.png", profile: "research")
        let new = Request(path: old.path, profile: "other")
        var presentation = ReplyMediaPresentation<Request, String>()
        presentation.begin(old)
        presentation.show("old", for: old)
        #expect(presentation.value(for: old) == "old")
        // A different context never reads the old request's displayed value.
        #expect(presentation.value(for: new) == nil)

        presentation.begin(new)
        #expect(presentation.value(for: old) == nil)
        #expect(presentation.value(for: new) == nil)
        presentation.show("new", for: new)
        // A late response for the old context is ignored.
        presentation.show("late", for: old)
        #expect(presentation.value(for: new) == "new")
        #expect(presentation.value(for: old) == nil)

        // Switching back to the old context doesn't show the old value before it reloads.
        presentation.begin(old)
        #expect(presentation.value(for: old) == nil)
        #expect(presentation.value(for: new) == nil)
        presentation.show("old again", for: old)
        presentation.show("late new", for: new)
        #expect(presentation.value(for: old) == "old again")
        #expect(presentation.value(for: new) == nil)
    }

    @Test func lateResponseIsRejectedAcrossContextSwitch() {
        var gate = ReplyMediaLoadGate()
        var presentation = ReplyMediaPresentation<ReplyMediaCacheKey, String>()
        let baseGateway = gateway()
        let oldKey = key(gateway: baseGateway, profile: "research")
        let newKey = key(gateway: baseGateway, profile: "other")

        let oldTicket = gate.begin()
        presentation.begin(oldKey)
        presentation.show("old", for: oldKey)

        let newTicket = gate.begin()
        presentation.begin(newKey)
        presentation.show("new", for: newKey)

        // The old request's network answer arrives after the switch.
        if gate.accepts(oldTicket) {
            presentation.show("late old", for: oldKey)
        }
        #expect(!gate.accepts(oldTicket))
        #expect(gate.accepts(newTicket))
        #expect(presentation.value(for: newKey) == "new")
        #expect(presentation.value(for: oldKey) == nil)
    }
}

@Suite("Reply media cache budget")
struct ReplyMediaCacheBudgetTests {
    private func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    @Test func entryCostCountsDecodedPixels() {
        let pixels = image(width: 12, height: 7)
        let entry = ReplyMediaCache.Entry(image: pixels, duration: nil)
        #expect(entry.cost == pixels.bytesPerRow * pixels.height)
        #expect(entry.cost >= 12 * 7 * 4)
        let poster = ReplyMediaCache.Entry(image: nil, duration: 5)
        #expect(poster.cost > 0)
    }

    @Test func cacheBudgetIsCountedInDecodedPixels() {
        #expect(ReplyMediaCache.countLimit == 60)
        #expect(ReplyMediaCache.totalCostLimit == 64 * 1024 * 1024)
        let pixels = image(width: 100, height: 100)
        let entry = ReplyMediaCache.Entry(image: pixels, duration: nil)
        let cache = ReplyMediaCache.makeEntries(countLimit: 60, totalCostLimit: entry.cost * 2)
        #expect(cache.countLimit == 60)
        #expect(cache.totalCostLimit == entry.cost * 2)
        let source = ReplyMediaCacheKey(
            gateway: ReplyMediaGateway(id: UUID(), endpoint: URL(string: "https://gateway-a.example:9119")!),
            profile: "research",
            path: "/srv/files/chart.png",
            kind: .picture,
            scale: 3
        )
        ReplyMediaCache.keep(entry, for: source, in: cache)
        #expect(cache.object(forKey: source.cacheKey as NSString) != nil)
    }
}
