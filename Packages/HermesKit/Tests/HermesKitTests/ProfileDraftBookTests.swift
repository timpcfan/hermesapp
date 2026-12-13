import Testing
@testable import HermesKit

struct ProfileDraftBookTests {
    @Test func temporarySendDoesNotReplaceDraftWhenSwitchingProfiles() {
        var book = ProfileDraftBook<String>()
        book["A"] = "A original"
        book["B"] = "B original"
        book.remember("A temporary", for: "A", isTemporary: true)
        #expect(book["A"] == "A original")
        book.remember("B edited", for: "B", isTemporary: false)
        book.remember("A temporary", for: "A", isTemporary: true)
        #expect(book["A"] == "A original")
        #expect(book["B"] == "B edited")
    }
}
