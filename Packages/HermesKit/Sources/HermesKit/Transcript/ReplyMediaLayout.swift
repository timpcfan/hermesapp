import CoreGraphics

/// The size of a single picture's tile in a reply (`docs/chat.md` §3a). The picture is fitted
/// into the offered width (up to `maxSide`) and `maxSide` tall, keeping its shape.
public enum ReplyMediaLayout {
    public static let maxSide: CGFloat = 480

    /// A video poster shares its tile with the play button and duration, which may need more room.
    public static func usesPictureFrame(kind: ReplyAttachment.Kind, single: Bool) -> Bool {
        single && kind == .picture
    }

    /// The tile's size for a picture of `pixelSize`, drawn at `displayScale`, in the width and
    /// height offered by its container. A missing or unbounded proposal uses `maxSide`.
    public static func singleTileSize(pixelSize: CGSize, displayScale: CGFloat, availableWidth: CGFloat? = nil,
                                      availableHeight: CGFloat? = nil) -> CGSize {
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let width = pixelSize.width / scale
        let height = pixelSize.height / scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return .zero }
        let widthLimit = limit(availableWidth)
        let heightLimit = limit(availableHeight)
        let factor = min(widthLimit / width, heightLimit / height)
        return CGSize(width: width * factor, height: height * factor)
    }

    private static func limit(_ proposed: CGFloat?) -> CGFloat {
        guard let proposed, proposed.isFinite else { return maxSide }
        return min(max(proposed, 0), maxSide)
    }
}
