import Foundation

/// Isolates a warm transcript render-state slot to one window, one workspace and one conversation.
/// Holds only identifiers so cached state never retains models, views or message text.
public struct TranscriptWarmKey: Hashable, Sendable {
    public let windowID: UUID
    public let workspaceID: UUID
    public let conversationKey: String

    public init(windowID: UUID, workspaceID: UUID, conversationKey: String) {
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.conversationKey = conversationKey
    }
}

/// One dropped-above batch remembered for `aboveRoom` restoration.
public struct TranscriptWarmDroppedBatch: Equatable, Sendable {
    /// Captured with the frames, before a later save can see different rows.
    public struct Measurement: Equatable, Sendable {
        public let range: Range<Int>
        public let content: TranscriptWarmContent

        public init(range: Range<Int>, content: TranscriptWarmContent) {
            self.range = range
            self.content = content
        }
    }

    public let key: String
    public let height: Double
    public let measurement: Measurement?

    public init(key: String, height: Double, measurement: Measurement? = nil) {
        self.key = key
        self.height = height
        self.measurement = measurement
    }
}

/// The rows that contributed to a parked offset, including the room above the window.
/// The body-only initializer reports the model revision beyond its budget. A revision
/// that does not cover display identities cannot validate a parked measurement alone.
public enum TranscriptWarmContent: Equatable, Sendable {
    case digest(Int)
    case revision(Int)
    /// The app could not bind every measured row to its display identity and layout.
    case unverified

    public static let maxRows = 256
    private static let maxBytes = 256 * 1024

    public enum LeadingSeparator: Hashable, Sendable {
        case opening, continuous, gap, day
    }

    /// Only the first dated row can depend on a row outside the measurement.
    /// Match TranscriptSeparators.marks without walking an unbounded run of notices.
    public static func leadingSeparator<Row>(
        in rows: [Row], range: Range<Int>, calendar: Calendar = .current, date: (Row) -> Date?
    ) -> LeadingSeparator? {
        guard range.lowerBound >= 0, range.upperBound <= rows.count, range.count <= maxRows else { return nil }
        for row in rows[range] {
            guard let first = date(row) else { continue }
            let start = max(0, range.lowerBound - maxRows)
            for prior in rows[start..<range.lowerBound].reversed() {
                guard let previous = date(prior) else { continue }
                if !calendar.isDate(first, inSameDayAs: previous) { return .day }
                return first.timeIntervalSince(previous) > 3600 ? .gap : .continuous
            }
            return start == 0 ? .opening : nil
        }
        return .continuous
    }

    /// A caller supplying display IDs as rows can project identical bodies.
    /// Include the original order even when called through a generic helper.
    public init<Row>(_ rows: ArraySlice<Row>, revision: Int, body: (Row) -> String) {
        guard rows.count <= Self.maxRows else {
            self = .revision(revision)
            return
        }
        var budget = Self.maxBytes
        var hasher = Hasher()
        hasher.combine(rows.startIndex)
        for row in rows {
            var text = body(row)
            let count = text.utf8.count
            budget -= count
            guard budget >= 0 else {
                self = .revision(revision)
                return
            }
            hasher.combine(count)
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
        if let keys = rows as? ArraySlice<String> {
            hasher.combine(TranscriptWarmSnapshot.digest(of: keys))
        }
        self = .digest(hasher.finalize())
    }
}

/// Lightweight render and window state for a recently viewed transcript (`docs/chat.md` §4).
/// Stores only IDs, geometry measurements, counts and layout digests — never images, snapshots,
/// `ConversationModel` references or message text.
public struct TranscriptWarmSnapshot: Equatable, Sendable {
    public let conversationID: UUID
    public let sessionID: String?
    public let stableKey: String?
    public let isFollowing: Bool
    public let firstShownKey: String?
    public let lastShownKey: String?
    public let topOffset: Double
    public let anchorKey: String?
    public let visibleKeys: [String]
    public let aboveRoom: Double
    public let droppedAbove: [TranscriptWarmDroppedBatch]
    public let droppedAboveWidth: Double?
    public let columnWidth: Double
    public let containerHeight: Double
    public let isScrolledPastTop: Bool
    public let pageDue: Bool
    public let openCalls: Set<UUID>
    public let rowCount: Int
    public let firstRowID: String?
    public let lastRowID: String?
    public let windowFirstIndex: Int
    public let windowEndIndex: Int
    public let windowKeysDigest: UInt64
    public let measuredContent: TranscriptWarmContent?
    public let completedTurns: Int
    public let disclosureRevision: UInt64

    public init(
        conversationID: UUID,
        sessionID: String?,
        stableKey: String?,
        isFollowing: Bool,
        firstShownKey: String?,
        lastShownKey: String?,
        topOffset: Double,
        anchorKey: String?,
        visibleKeys: [String],
        aboveRoom: Double,
        droppedAbove: [TranscriptWarmDroppedBatch],
        droppedAboveWidth: Double?,
        columnWidth: Double,
        containerHeight: Double,
        isScrolledPastTop: Bool,
        pageDue: Bool,
        openCalls: Set<UUID>,
        rowCount: Int,
        firstRowID: String?,
        lastRowID: String?,
        windowFirstIndex: Int,
        windowEndIndex: Int,
        windowKeysDigest: UInt64,
        measuredContent: TranscriptWarmContent? = nil,
        completedTurns: Int,
        disclosureRevision: UInt64
    ) {
        self.conversationID = conversationID
        self.sessionID = sessionID
        self.stableKey = stableKey
        self.isFollowing = isFollowing
        self.firstShownKey = firstShownKey
        self.lastShownKey = lastShownKey
        self.topOffset = topOffset
        self.anchorKey = anchorKey
        self.visibleKeys = visibleKeys
        self.aboveRoom = aboveRoom
        self.droppedAbove = droppedAbove
        self.droppedAboveWidth = droppedAboveWidth
        self.columnWidth = columnWidth
        self.containerHeight = containerHeight
        self.isScrolledPastTop = isScrolledPastTop
        self.pageDue = pageDue
        self.openCalls = openCalls
        self.rowCount = rowCount
        self.firstRowID = firstRowID
        self.lastRowID = lastRowID
        self.windowFirstIndex = windowFirstIndex
        self.windowEndIndex = windowEndIndex
        self.windowKeysDigest = windowKeysDigest
        self.measuredContent = measuredContent
        self.completedTurns = completedTurns
        self.disclosureRevision = disclosureRevision
    }

    /// Deterministic 64-bit FNV-1a digest of row display IDs in the rendered window.
    public static func digest(of keys: ArraySlice<String>) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        for key in keys {
            for byte in key.utf8 {
                hash ^= UInt64(byte)
                hash &*= prime
            }
            // Length-delimit each key so adjacent splits never collide.
            hash ^= 0xFF
            hash &*= prime
        }
        return hash
    }

    /// A read divider vanishes on warm return. Only deduct its span above the viewport.
    public static func readingOffset(top: Double, dividerTop: Double?, dividerHeight: Double, spacing: Double) -> Double {
        guard let dividerTop, dividerHeight > 0, top > dividerTop else { return max(0, top) }
        return max(0, top - min(top - dividerTop, dividerHeight + spacing))
    }

    /// The divider also contributed to one frame difference. Remove it from the
    /// snapshot's room and the batch that will be subtracted when those rows return.
    public static func removingDivider(
        at row: Int, height: Double, spacing: Double, from room: Double, batches: inout [TranscriptWarmDroppedBatch]
    ) -> Double? {
        let span = height + spacing
        guard height > 0, spacing >= 0, room.isFinite, room >= span,
              batches.count <= TranscriptWarmContent.maxRows,
              let index = batches.firstIndex(where: { $0.measurement?.range.contains(row) == true }) else { return nil }
        let batch = batches[index]
        guard batch.height.isFinite, batch.height > span else { return nil }
        batches[index] = .init(key: batch.key, height: batch.height - span, measurement: batch.measurement)
        return room - span
    }

    public static func digest(of keys: [String]) -> UInt64 {
        digest(of: keys[...])
    }
}

/// Live state of a conversation being opened, used to validate whether a cached entry is safe.
public struct TranscriptWarmProbe: Sendable {
    public let key: TranscriptWarmKey
    public let conversationID: UUID
    public let sessionID: String?
    public let stableKey: String?
    public let isLoaded: Bool
    public let rowKeys: [String]
    /// Only a parked candidate with matching IDs needs to inspect the measured rows.
    public let measuredContent: (@Sendable (Range<Int>) -> TranscriptWarmContent)?
    public let completedTurns: Int
    public let disclosureRevision: UInt64
    public let currentColumnWidth: Double?
    public let hasPendingUnread: Bool
    public let hasSearchFocus: Bool
    public let hasPendingSend: Bool

    public init(
        key: TranscriptWarmKey,
        conversationID: UUID,
        sessionID: String?,
        stableKey: String?,
        isLoaded: Bool,
        rowKeys: [String],
        measuredContent: (@Sendable (Range<Int>) -> TranscriptWarmContent)? = nil,
        completedTurns: Int,
        disclosureRevision: UInt64,
        currentColumnWidth: Double?,
        hasPendingUnread: Bool,
        hasSearchFocus: Bool,
        hasPendingSend: Bool
    ) {
        self.key = key
        self.conversationID = conversationID
        self.sessionID = sessionID
        self.stableKey = stableKey
        self.isLoaded = isLoaded
        self.rowKeys = rowKeys
        self.measuredContent = measuredContent
        self.completedTurns = completedTurns
        self.disclosureRevision = disclosureRevision
        self.currentColumnWidth = currentColumnWidth
        self.hasPendingUnread = hasPendingUnread
        self.hasSearchFocus = hasSearchFocus
        self.hasPendingSend = hasPendingSend
    }
}

public enum TranscriptWarmScrollTarget: Equatable, Sendable {
    case bottom
    case offset(Double)
}

public struct TranscriptWarmRestore: Equatable, Sendable {
    public let isFollowing: Bool
    public let firstShownKey: String?
    public let lastShownKey: String?
    public let scrollTarget: TranscriptWarmScrollTarget
    public let anchorKey: String?
    public let visibleKeys: [String]
    public let aboveRoom: Double
    public let droppedAbove: [TranscriptWarmDroppedBatch]
    public let droppedAboveWidth: Double?
    public let columnWidth: Double
    public let containerHeight: Double
    public let isScrolledPastTop: Bool
    public let pageDue: Bool
    public let openCalls: Set<UUID>

    public init(
        isFollowing: Bool,
        firstShownKey: String?,
        lastShownKey: String?,
        scrollTarget: TranscriptWarmScrollTarget,
        anchorKey: String?,
        visibleKeys: [String],
        aboveRoom: Double,
        droppedAbove: [TranscriptWarmDroppedBatch],
        droppedAboveWidth: Double?,
        columnWidth: Double = 0,
        containerHeight: Double = 0,
        isScrolledPastTop: Bool,
        pageDue: Bool,
        openCalls: Set<UUID>
    ) {
        self.isFollowing = isFollowing
        self.firstShownKey = firstShownKey
        self.lastShownKey = lastShownKey
        self.scrollTarget = scrollTarget
        self.anchorKey = anchorKey
        self.visibleKeys = visibleKeys
        self.aboveRoom = aboveRoom
        self.droppedAbove = droppedAbove
        self.droppedAboveWidth = droppedAboveWidth
        self.columnWidth = columnWidth
        self.containerHeight = containerHeight
        self.isScrolledPastTop = isScrolledPastTop
        self.pageDue = pageDue
        self.openCalls = openCalls
    }
}

public enum TranscriptWarmMissReason: Equatable, Sendable {
    case notCached
    case notLoaded
    case empty
    case unreadOpening
    case searchFocus
    case pendingSend
    case identityChanged
    case widthChanged
    case contentChanged
    case invalidOffset
}

public enum TranscriptWarmDecision: Equatable, Sendable {
    case hit(TranscriptWarmRestore)
    case miss(TranscriptWarmMissReason)

    public var restore: TranscriptWarmRestore? {
        if case .hit(let restore) = self { return restore }
        return nil
    }
}

/// Bounded LRU warm-switch cache for recently read Mac conversations.
///
/// Capacity counts the active conversation alongside cached inactive ones (default 5 on Mac).
/// Lookup is pure and read-only so SwiftUI `View.init` can query it safely without mutating state;
/// lifecycle transitions (`activate`, `save`, `invalidate`, `evictForMemoryPressure`) carry
/// monotonic generations so stale async callbacks from rapid switches cannot pollute newer chats.
public struct TranscriptWarmCache: Sendable {
    public static let defaultCapacity = 5
    private static let tailPageSize = 20
    private static let maxTailWindowRows = 40

    public let capacity: Int
    public private(set) var activeKey: TranscriptWarmKey?
    public private(set) var activeGeneration: UInt64 = 0
    private var latestGenerationByKey: [TranscriptWarmKey: UInt64] = [:]
    /// Oldest (LRU) first, most recently used last.
    private var order: [TranscriptWarmKey] = []
    private var entries: [TranscriptWarmKey: TranscriptWarmSnapshot] = [:]

    public init(capacity: Int = Self.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    /// Stored entries plus the active conversation if it has not saved a snapshot yet.
    public var occupiedSlots: Int {
        guard let activeKey, entries[activeKey] == nil else { return entries.count }
        return entries.count + 1
    }

    public var cachedKeys: [TranscriptWarmKey] { order }

    public func isActive(generation: UInt64) -> Bool {
        generation != 0 && generation == activeGeneration
    }

    public func isCurrent(generation: UInt64, for key: TranscriptWarmKey) -> Bool {
        generation != 0 && latestGenerationByKey[key] == generation
    }

    /// Marks `key` as the window's active conversation and returns its fresh switch generation.
    @discardableResult
    public mutating func activate(_ key: TranscriptWarmKey) -> UInt64 {
        activeGeneration &+= 1
        if activeGeneration == 0 { activeGeneration = 1 }
        // A chat switched away before layout has no entry to evict. Keep only the
        // immediately outgoing mount eligible for a final onDisappear save.
        let outgoing = activeKey
        latestGenerationByKey = latestGenerationByKey.filter { entries[$0.key] != nil || $0.key == outgoing }
        activeKey = key
        latestGenerationByKey[key] = activeGeneration
        if entries[key] != nil {
            touch(key)
        }
        enforceCapacity()
        return activeGeneration
    }

    /// Records a settled snapshot if `generation` is still the latest mount for `key`.
    @discardableResult
    public mutating func save(
        _ snapshot: TranscriptWarmSnapshot,
        for key: TranscriptWarmKey,
        generation: UInt64
    ) -> Bool {
        guard isCurrent(generation: generation, for: key) else { return false }
        guard snapshot.rowCount > 0,
              snapshot.topOffset.isFinite, snapshot.topOffset >= 0,
              snapshot.aboveRoom.isFinite, snapshot.aboveRoom >= 0,
              snapshot.columnWidth.isFinite, snapshot.columnWidth > 0,
              snapshot.containerHeight.isFinite, snapshot.containerHeight > 0 else {
            return false
        }
        entries[key] = snapshot
        touch(key)
        // If this save came from an outgoing chat's `onDisappear` after the new chat activated,
        // keep the active chat at MRU so it is never evicted ahead of the outgoing one.
        if let activeKey, activeKey != key, entries[activeKey] != nil {
            touch(activeKey)
        }
        enforceCapacity()
        return true
    }

    /// Pure read-only validation of whether `probe` can restore immediately without cold hiding.
    public func lookup(_ probe: TranscriptWarmProbe) -> TranscriptWarmDecision {
        guard let entry = entries[probe.key] else { return .miss(.notCached) }
        guard probe.isLoaded else { return .miss(.notLoaded) }
        guard !probe.rowKeys.isEmpty else { return .miss(.empty) }
        guard !probe.hasPendingUnread else { return .miss(.unreadOpening) }
        guard !probe.hasSearchFocus else { return .miss(.searchFocus) }
        guard !probe.hasPendingSend else { return .miss(.pendingSend) }
        guard entry.conversationID == probe.conversationID,
              entry.sessionID == probe.sessionID,
              entry.stableKey == probe.stableKey else {
            return .miss(.identityChanged)
        }

        if entry.isFollowing {
            return validateFollowing(entry, against: probe)
        }
        return validateParked(entry, against: probe)
    }

    private func validateFollowing(
        _ entry: TranscriptWarmSnapshot,
        against probe: TranscriptWarmProbe
    ) -> TranscriptWarmDecision {
        let rows = probe.rowKeys
        let rowSet = Set(rows)
        let restoredFirst: String?
        let restoredPageDue: Bool
        if let savedFirst = entry.firstShownKey,
           let index = rows.firstIndex(of: savedFirst),
           rows.count - index <= Self.maxTailWindowRows,
           entry.aboveRoom == 0 {
            restoredFirst = savedFirst
            restoredPageDue = entry.pageDue
        } else if rows.count >= entry.rowCount, entry.firstRowID == rows.first {
            restoredFirst = rows[max(0, rows.count - Self.tailPageSize)]
            restoredPageDue = true
        } else {
            return .miss(.contentChanged)
        }

        return .hit(TranscriptWarmRestore(
            isFollowing: true,
            firstShownKey: restoredFirst,
            lastShownKey: nil,
            scrollTarget: .bottom,
            anchorKey: nil,
            visibleKeys: entry.visibleKeys.filter { rowSet.contains($0) },
            aboveRoom: 0,
            droppedAbove: [],
            droppedAboveWidth: nil,
            columnWidth: probe.currentColumnWidth ?? entry.columnWidth,
            containerHeight: entry.containerHeight,
            isScrolledPastTop: entry.isScrolledPastTop,
            pageDue: restoredPageDue,
            openCalls: entry.openCalls
        ))
    }

    private func validateParked(
        _ entry: TranscriptWarmSnapshot,
        against probe: TranscriptWarmProbe
    ) -> TranscriptWarmDecision {
        guard entry.topOffset.isFinite, entry.topOffset >= 0,
              entry.aboveRoom.isFinite, entry.aboveRoom >= 0,
              entry.columnWidth.isFinite, entry.columnWidth > 0 else {
            return .miss(.invalidOffset)
        }
        let activeWidth = probe.currentColumnWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let activeWidth,
           !TranscriptWindow.keepsDroppedAboveRoom(measuredAt: entry.columnWidth, currentWidth: activeWidth) {
            return .miss(.widthChanged)
        }
        if case .revision = entry.measuredContent { return .miss(.contentChanged) }
        guard entry.disclosureRevision == probe.disclosureRevision,
              entry.measuredContent != .unverified,
              entry.aboveRoom == 0 || !entry.droppedAbove.isEmpty else {
            return .miss(.contentChanged)
        }

        let rows = probe.rowKeys
        let firstIndex: Int
        if let firstKey = entry.firstShownKey {
            guard let index = rows.firstIndex(of: firstKey) else { return .miss(.contentChanged) }
            firstIndex = index
        } else {
            guard entry.windowFirstIndex == 0 else { return .miss(.contentChanged) }
            firstIndex = 0
        }

        let endIndex: Int
        if let lastKey = entry.lastShownKey {
            guard let lastIndex = rows.firstIndex(of: lastKey), lastIndex >= firstIndex else {
                return .miss(.contentChanged)
            }
            endIndex = lastIndex + 1
        } else {
            guard entry.completedTurns == probe.completedTurns else {
                return .miss(.contentChanged)
            }
            endIndex = rows.count
        }

        var measuredStart = firstIndex
        if entry.aboveRoom > 0 || !entry.droppedAbove.isEmpty {
            guard firstIndex == entry.windowFirstIndex else { return .miss(.contentChanged) }
            let comparisonWidth = activeWidth ?? entry.columnWidth
            guard TranscriptWindow.keepsDroppedAboveRoom(measuredAt: entry.droppedAboveWidth, currentWidth: comparisonWidth) else {
                return .miss(.widthChanged)
            }
            // Work backwards from the window. Each height must span exactly the
            // interval removed by that step, including a short final batch.
            let hasMeasurements = entry.droppedAbove.first?.measurement != nil
            for batch in entry.droppedAbove.reversed() {
                guard batch.height.isFinite, batch.height > 0 else { return .miss(.contentChanged) }
                if let measurement = batch.measurement {
                    let range = measurement.range
                    guard hasMeasurements, !range.isEmpty, range.lowerBound >= 0,
                          range.upperBound == measuredStart, rows[range.lowerBound] == batch.key,
                          case .digest = measurement.content else { return .miss(.contentChanged) }
                    measuredStart = range.lowerBound
                } else {
                    guard !hasMeasurements, let index = rows[..<measuredStart].lastIndex(of: batch.key) else {
                        return .miss(.contentChanged)
                    }
                    measuredStart = index
                }
            }
        }

        // A second occurrence anywhere makes a measured display ID ambiguous. Check
        // on return, when the probe already has the IDs, never on a scroll callback.
        let measured = rows[measuredStart..<endIndex]
        guard measured.count <= TranscriptWarmContent.maxRows else { return .miss(.contentChanged) }
        let keys = Set(measured)
        guard keys.count == measured.count,
              keys.isDisjoint(with: rows[..<measuredStart]),
              keys.isDisjoint(with: rows[endIndex...]) else { return .miss(.contentChanged) }

        let slice = rows[firstIndex..<endIndex]
        guard TranscriptWarmSnapshot.digest(of: slice) == entry.windowKeysDigest else {
            return .miss(.contentChanged)
        }
        if let anchorKey = entry.anchorKey, !slice.contains(anchorKey) {
            return .miss(.contentChanged)
        }
        guard probe.measuredContent?(measuredStart..<endIndex) == entry.measuredContent else {
            return .miss(.contentChanged)
        }
        for batch in entry.droppedAbove {
            if let measured = batch.measurement, probe.measuredContent?(measured.range) != measured.content {
                return .miss(.contentChanged)
            }
        }

        return .hit(TranscriptWarmRestore(
            isFollowing: false,
            firstShownKey: entry.firstShownKey,
            lastShownKey: entry.lastShownKey,
            scrollTarget: .offset(entry.topOffset),
            anchorKey: entry.anchorKey,
            visibleKeys: entry.visibleKeys,
            aboveRoom: entry.aboveRoom,
            droppedAbove: entry.droppedAbove,
            droppedAboveWidth: entry.droppedAboveWidth,
            columnWidth: activeWidth ?? entry.columnWidth,
            containerHeight: entry.containerHeight,
            isScrolledPastTop: entry.isScrolledPastTop,
            pageDue: entry.pageDue,
            openCalls: entry.openCalls
        ))
    }

    public mutating func invalidate(key: TranscriptWarmKey) {
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
        latestGenerationByKey.removeValue(forKey: key)
        if activeKey == key { activeKey = nil }
    }

    public mutating func invalidate(workspaceID: UUID, conversationKey: String) {
        let matching = entries.keys.filter { $0.workspaceID == workspaceID && $0.conversationKey == conversationKey }
        for key in matching { invalidate(key: key) }
        let staleGens = latestGenerationByKey.keys.filter { $0.workspaceID == workspaceID && $0.conversationKey == conversationKey }
        for key in staleGens { latestGenerationByKey.removeValue(forKey: key) }
        if let activeKey, activeKey.workspaceID == workspaceID, activeKey.conversationKey == conversationKey {
            self.activeKey = nil
        }
    }

    public mutating func invalidate(workspaceID: UUID, conversationID: UUID) {
        let matching = entries.compactMap { key, snapshot in
            key.workspaceID == workspaceID && snapshot.conversationID == conversationID ? key : nil
        }
        for key in matching { invalidate(key: key) }
    }

    public mutating func invalidate(workspaceID: UUID) {
        let matching = entries.keys.filter { $0.workspaceID == workspaceID }
        for key in matching { invalidate(key: key) }
        let staleGens = latestGenerationByKey.keys.filter { $0.workspaceID == workspaceID }
        for key in staleGens { latestGenerationByKey.removeValue(forKey: key) }
        if activeKey?.workspaceID == workspaceID { activeKey = nil }
    }

    public mutating func invalidate(windowID: UUID) {
        let matching = entries.keys.filter { $0.windowID == windowID }
        for key in matching { invalidate(key: key) }
        let staleGens = latestGenerationByKey.keys.filter { $0.windowID == windowID }
        for key in staleGens { latestGenerationByKey.removeValue(forKey: key) }
        if activeKey?.windowID == windowID { activeKey = nil }
    }

    /// Releases cached inactive entries under memory pressure.
    public mutating func evictForMemoryPressure(keepingActive: Bool = false) {
        if keepingActive, let activeKey, let kept = entries[activeKey] {
            entries = [activeKey: kept]
            order = [activeKey]
            if let gen = latestGenerationByKey[activeKey] {
                latestGenerationByKey = [activeKey: gen]
            } else {
                latestGenerationByKey.removeAll()
            }
        } else {
            entries.removeAll()
            order.removeAll()
            if let activeKey, let gen = latestGenerationByKey[activeKey] {
                latestGenerationByKey = [activeKey: gen]
            } else {
                latestGenerationByKey.removeAll()
            }
        }
    }

    private mutating func touch(_ key: TranscriptWarmKey) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private mutating func enforceCapacity() {
        let reservedForActive = (activeKey != nil && entries[activeKey!] == nil) ? 1 : 0
        let maxStored = max(0, capacity - reservedForActive)
        while order.count > maxStored {
            guard let victimIndex = order.firstIndex(where: { $0 != activeKey }) else { break }
            let victim = order.remove(at: victimIndex)
            entries.removeValue(forKey: victim)
            latestGenerationByKey.removeValue(forKey: victim)
        }
    }
}
