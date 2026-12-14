import Foundation
import Testing
@testable import HermesKit

@Suite("Reply text layout width sync on resize")
struct ReplyLayoutSyncTests {
    @Test("Zero or non-finite width skips layout and clears placed width")
    func ignoresZeroAndNonFiniteWidths() {
        var sync = ReplyLayoutSync()
        #expect(sync.plan(boundsWidth: 0, containerWidth: 0) == nil)
        #expect(sync.plan(boundsWidth: -10, containerWidth: 0) == nil)
        #expect(sync.plan(boundsWidth: .nan, containerWidth: 0) == nil)
        #expect(sync.plan(boundsWidth: .infinity, containerWidth: 0) == nil)
        #expect(sync.placedWidth == nil)

        #expect(sync.plan(boundsWidth: 760, containerWidth: 0) == .init(
            syncContainerWidth: true, invalidateLayout: true, width: 760
        ))
        #expect(sync.plan(boundsWidth: 0, containerWidth: 760) == nil)
        #expect(sync.placedWidth == nil)
    }

    @Test("Unchanged width with synced container is a no-op during scrolling")
    func skipsRedundantRelayoutAtUnchangedWidth() {
        var sync = ReplyLayoutSync()
        #expect(sync.plan(boundsWidth: 760, containerWidth: 0) == .init(
            syncContainerWidth: true, invalidateLayout: true, width: 760
        ))
        #expect(sync.plan(boundsWidth: 760, containerWidth: 760) == nil)
        #expect(sync.plan(boundsWidth: 760, containerWidth: 760) == nil)
    }

    @Test("Off-screen resize with lagging container width always re-syncs and invalidates")
    func offScreenAnimatedResizeSyncsLaggingContainer() {
        var sync = ReplyLayoutSync()
        // Initial wide layout at 760 pt.
        #expect(sync.plan(boundsWidth: 760, containerWidth: 0) == .init(
            syncContainerWidth: true, invalidateLayout: true, width: 760
        ))
        // Window narrows and sidebar collapses: 760 -> 218 -> 221 -> 254 -> 493 -> 565 -> 580.
        // Even if AppKit left containerWidth stuck at 218 while off-screen, every step must sync.
        for width: CGFloat in [218, 221, 254, 493, 565, 580] {
            let plan = sync.plan(boundsWidth: width, containerWidth: 218)
            #expect(plan == .init(
                syncContainerWidth: width != 218,
                invalidateLayout: true,
                width: width
            ))
            #expect(sync.placedWidth == width)
        }
        // Once containerWidth matches 580, subsequent scroll-time calls at 580 are no-ops.
        #expect(sync.plan(boundsWidth: 580, containerWidth: 580) == nil)
    }

    @Test("Container width drift at the same bounds width still triggers repair")
    func repairsContainerDriftAtSameBoundsWidth() {
        var sync = ReplyLayoutSync()
        #expect(sync.plan(boundsWidth: 580, containerWidth: 580) == .init(
            syncContainerWidth: false, invalidateLayout: true, width: 580
        ))
        // If AppKit's container later diverged from boundsWidth, plan still catches and repairs it.
        #expect(sync.plan(boundsWidth: 580, containerWidth: 218) == .init(
            syncContainerWidth: true, invalidateLayout: true, width: 580
        ))
    }

    @Test("Repeated resizes back and forth relayout every transition")
    func repeatedResizes() {
        var sync = ReplyLayoutSync()
        let widths: [CGFloat] = [760, 580, 760, 480, 640, 760]
        var container: CGFloat = 0
        for width in widths {
            let plan = sync.plan(boundsWidth: width, containerWidth: container)
            #expect(plan == .init(syncContainerWidth: true, invalidateLayout: true, width: width))
            container = width
            #expect(sync.plan(boundsWidth: width, containerWidth: container) == nil)
        }
    }

    @Test("Invalidation or force triggers relayout even when width is unchanged")
    func invalidateAndForceRelayoutAtSameWidth() {
        var sync = ReplyLayoutSync()
        _ = sync.plan(boundsWidth: 580, containerWidth: 0)
        #expect(sync.plan(boundsWidth: 580, containerWidth: 580) == nil)

        sync.invalidate()
        #expect(sync.placedWidth == nil)
        #expect(sync.plan(boundsWidth: 580, containerWidth: 580) == .init(
            syncContainerWidth: false, invalidateLayout: true, width: 580
        ))
        #expect(sync.plan(boundsWidth: 580, containerWidth: 580) == nil)

        #expect(sync.plan(boundsWidth: 580, containerWidth: 580, force: true) == .init(
            syncContainerWidth: false, invalidateLayout: true, width: 580
        ))
    }
}
