import Foundation

/// A size hint for the empty frame while the actual image decodes off the main thread.
public enum InlineImageLayout {
    public static func aspectRatio(for source: String) -> Double? {
        // The first 44 Base64 characters cover the PNG signature and the complete IHDR chunk.
        // Bound both work and memory here, even for a multi-megabyte inline image.
        let prefix = "data:image/png;base64,"
        let bytes = source.utf8
        guard bytes.starts(with: prefix.utf8) else { return nil }
        let encoded = bytes.dropFirst(prefix.utf8.count).prefix(44)
        guard let header = Data(base64Encoded: Data(encoded)), header.count == 33,
              header.starts(with: [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]) else { return nil }

        let width = header[16..<20].reduce(0 as UInt32) { ($0 << 8) | UInt32($1) }
        let height = header[20..<24].reduce(0 as UInt32) { ($0 << 8) | UInt32($1) }
        // Decline implausible hints. The image view still constrains the result to its 480 pt box.
        guard (1...65_535).contains(width), (1...65_535).contains(height) else { return nil }
        let ratio = Double(width) / Double(height)
        return (1.0 / 64...64).contains(ratio) ? ratio : nil
    }
}
