import Testing
@testable import HermesKit

private final class Draft { let name: String; init(_ name: String) { self.name = name } }

struct ProfileDraftBookTests {
    @Test func draftsRemainSelectableAcrossProfilesAndRepeatedReconstruction() {
        var book = ProfileDraftBook<Draft>()
        let old = Draft("old"), first = Draft("first"), second = Draft("second"), other = Draft("other")
        book["A"] = old
        book["B"] = other
        book["A"] = first
        book["A"] = second
        #expect(book.all(for: "A").map(\.name) == ["old", "first", "second"])
        book["A"] = old
        #expect(book["A"] === old)
        #expect(book.all(for: "A").count == 3)
        #expect(book["B"] === other)
        book.remove(second, for: "A")
        #expect(book.all(for: "A").map(\.name) == ["first", "old"])
        book["A"] = second // a failed send returns its editable draft
        #expect(book.all(for: "A").count == 3)
    }
}
