import Foundation
import Testing
@testable import HermesMarkdown

@Suite("Inline image layout")
struct InlineImageLayoutTests {
    private let png = "data:image/png;base64,"
    private let landscape = "iVBORw0KGgoAAAANSUhEUgAAAAYAAAAECAIAAAAiZtkUAAAAE0lEQVR4nGOUlHFlQAVMaHyihQAklACCXAsBcAAAAABJRU5ErkJggg=="
    private let portrait = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAGCAAAAADBUmCpAAAAC0lEQVR4nGNgwAcAAB4AAfb96ZYAAAAASUVORK5CYII="

    @Test func reservesTheDisplayedProportionsBeforePixelsArrive() {
        #expect(InlineImageLayout.aspectRatio(for: png + landscape) == 1.5)
        #expect(InlineImageLayout.aspectRatio(for: png + portrait) == 4.0 / 6)
    }

    @Test func leavesUnknownSourcesToTheExistingPlaceholder() {
        for input in ["", "https://example.invalid/image.png", "file:///image.png",
                      "data:image/jpeg;base64," + landscape, png + "AA", png + String(landscape.prefix(32)),
                      png + String(repeating: "!", count: 64)] {
            #expect(InlineImageLayout.aspectRatio(for: input) == nil)
        }
    }

    @Test func rejectsInvalidHeadersAndExtremeSizes() throws {
        let data = try #require(Data(base64Encoded: landscape))
        for index in [0, 11, 12, 16, 19, 23] {
            var invalid = data
            invalid[index] = index == 16 ? 255 : 0
            #expect(InlineImageLayout.aspectRatio(for: png + invalid.base64EncodedString()) == nil)
        }
        let strip = "iVBORw0KGgoAAAANSUhEUgAAAAEAAACACAAAAADvklwoAAAADElEQVR4nGNgGNkAAAEAAAGD+ne6AAAAAElFTkSuQmCC"
        #expect(InlineImageLayout.aspectRatio(for: png + strip) == nil)
    }
}
