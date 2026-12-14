import Foundation

/// Tracks the width a finished reply's text view (`ReplyNSTextView`) was last laid out and placed
/// at, and decides when TextKit 2 must re-sync its container width and invalidate cached layout
/// fragments (`docs/chat.md` §3 Selection).
///
/// On macOS, AppKit's `NSTextContainer.widthTracksTextView` can defer updating
/// `textContainer.size.width` when an `NSTextView` is off-screen or resized during an animated
/// split-view transition. Stamping `placedWidth = bounds.width` while `containerWidth` still held
/// an older width laid out the document, quote bars and hosted block views at the stale width and
/// then skipped relayout permanently once AppKit later synced the container.
public struct ReplyLayoutSync: Equatable, Sendable {
    /// The layout work required for the current `boundsWidth`.
    public struct Plan: Equatable, Sendable {
        /// Whether `textContainer.size.width` differs from `width` and must be updated first.
        public let syncContainerWidth: Bool
        /// Whether TextKit 2's cached layout fragments must be invalidated before `ensureLayout`.
        public let invalidateLayout: Bool
        /// The target width for the text container and hosted subview placement.
        public let width: CGFloat

        public init(syncContainerWidth: Bool, invalidateLayout: Bool, width: CGFloat) {
            self.syncContainerWidth = syncContainerWidth
            self.invalidateLayout = invalidateLayout
            self.width = width
        }
    }

    /// The width last laid out with a matching container width, or `nil` when invalidated or zero.
    public private(set) var placedWidth: CGFloat?

    public init() {}

    /// Marks the current layout stale (after loading new text, a backing-scale change, or a hosted
    /// block changing height), so the next layout pass runs even at the same width.
    public mutating func invalidate() {
        placedWidth = nil
    }

    /// Returns the layout work needed for `boundsWidth` and the text container's current
    /// `containerWidth`, or `nil` when nothing changed (for example, on unchanged-width scroll
    /// passes or while the view has zero width).
    public mutating func plan(boundsWidth: CGFloat, containerWidth: CGFloat, force: Bool = false) -> Plan? {
        guard boundsWidth.isFinite, boundsWidth > 0 else {
            placedWidth = nil
            return nil
        }
        let containerMismatched = containerWidth != boundsWidth
        let widthChanged = placedWidth != boundsWidth
        guard force || widthChanged || containerMismatched else {
            return nil
        }
        placedWidth = boundsWidth
        return Plan(
            syncContainerWidth: containerMismatched,
            invalidateLayout: true,
            width: boundsWidth
        )
    }
}
