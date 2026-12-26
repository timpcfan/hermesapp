import Foundation

/// Shared by all Mac windows. Only parked pages consume a reservation. The visible
/// transcript in each window is outside this budget and can never be an eviction victim.
@MainActor
public final class TranscriptPageBudget {
    private struct Entry {
        let key: TranscriptWarmKey
        let reservation: UUID?
        let bytes: Int
        let evict: @MainActor () -> Void
    }

    public let limit: Int
    public private(set) var charged = 0
    private static let minimumCharge = 150 * 1024 * 1024
    private var oldestFirst: [Entry] = []
    private var underPressure = false

    /// A window builds its list of pages before the selection change commits.
    public func canPark(bytes: Int) -> Bool {
        !underPressure && max(bytes, Self.minimumCharge) <= limit
    }

    public func setUnderPressure(_ active: Bool) {
        underPressure = active
        guard active else { return }
        let entries = oldestFirst
        oldestFirst.removeAll()
        charged = 0
        for entry in entries { entry.evict() }
    }

    public init(limit: Int = 1536 * 1024 * 1024) {
        self.limit = max(0, limit)
    }

    /// Each resident page reserves at least 150 MiB to allow for reused heap blocks,
    /// decoded media and layer allocations that a process footprint delta can miss.
    public func park(_ key: TranscriptWarmKey, bytes: Int, reservation: UUID? = nil,
                     evict: @escaping @MainActor () -> Void) {
        guard canPark(bytes: bytes) else {
            take(key, reservation: reservation)
            evict()
            return
        }
        let estimate = max(bytes, Self.minimumCharge)
        // Commit all charges before notifying windows. A callback can reenter the
        // budget, including to flush it or replace this very reservation.
        var victims: [Entry] = []
        if let index = oldestFirst.firstIndex(where: { $0.key == key }) {
            let previous = oldestFirst.remove(at: index)
            charged -= previous.bytes
            // Repricing the same page replaces its callback. A different page must unmount.
            if previous.reservation != reservation { victims.append(previous) }
        }
        while charged > limit - estimate {
            let oldest = oldestFirst.removeFirst()
            charged -= oldest.bytes
            victims.append(oldest)
        }
        oldestFirst.append(Entry(key: key, reservation: reservation, bytes: estimate, evict: evict))
        charged += estimate
        for victim in victims { victim.evict() }
    }

    /// An earlier victim may reenter a deck before its own eviction callback runs.
    public func owns(_ key: TranscriptWarmKey, reservation: UUID) -> Bool {
        oldestFirst.contains { $0.reservation == reservation && $0.key == key }
    }

    /// Promote, invalidate or close only the calling page's reservation.
    @discardableResult
    public func take(_ key: TranscriptWarmKey, reservation: UUID? = nil) -> Int? {
        guard let index = oldestFirst.firstIndex(where: { $0.reservation == reservation && $0.key == key })
        else { return nil }
        let entry = oldestFirst.remove(at: index)
        charged -= entry.bytes
        return entry.bytes
    }
}
