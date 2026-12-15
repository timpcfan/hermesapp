import Foundation
import Testing
@testable import HermesKit

/// The App Group inbox the share extension writes and the app reads (`docs/share.md` §2): the
/// folder layout, the 20 MB limit, what a bad manifest does, and that nothing leaves the inbox
/// until the share has landed in the composer.
@Suite("Share inbox")
struct ShareInboxTests {
    private let inboxID = "f824bf5c-467b-4284-816e-a72a294a7b5c"
    private let otherID = "6b15b089-5fb4-4aa4-bc03-8a127794e8be"
    private let gateway = UUID(uuidString: "6F1D2C3B-4A59-4E8F-9A1B-2C3D4E5F6A7B")!

    /// A container of its own, gone when the test ends.
    private final class Container {
        let url = FileManager.default.temporaryDirectory.appending(path: "hermes-share-inbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        var inbox: ShareInbox { ShareInbox(container: url) }

        init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        func exists(_ inbox: String) -> Bool {
            FileManager.default.fileExists(atPath: self.inbox.folder(inbox)!.path(percentEncoded: false))
        }

        func write(_ text: String, to relativePath: String) throws {
            let destination = url.appending(path: relativePath)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: destination)
        }

        /// Writes a manifest into a share's folder without going through `finish`, which only
        /// writes into the share the manifest names.
        func write(_ manifest: ShareManifest, to inbox: String) throws {
            try manifest.encoded().write(to: self.inbox.folder(inbox)!.appending(path: "manifest.json"))
        }

        func touch(_ inbox: String, ago: TimeInterval) throws {
            let date = Date().addingTimeInterval(-ago)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: self.inbox.folder(inbox)!.path(percentEncoded: false))
        }
    }

    @MainActor
    private final class ConsumeRace {
        var places = 0
        var started = false
        var release: CheckedContinuation<Void, Never>?
    }

    /// Every string a decoded JSON value holds, wherever it sits.
    private func strings(in value: Any) -> [String] {
        switch value {
        case let text as String: [text]
        case let array as [Any]: array.flatMap { strings(in: $0) }
        case let object as [String: Any]: object.values.flatMap { strings(in: $0) }
        default: []
        }
    }

    private func file(_ name: String, size: Int? = 12, kind: ShareManifest.Item.StoredFile.Kind = .file) -> ShareManifest.Item.StoredFile {
        .init(name: name, storedName: name, size: size, kind: kind)
    }

    private func manifest(
        inbox: String? = nil,
        writtenAt: Date = Date(timeIntervalSince1970: 1_796_450_000),
        gateway: UUID? = nil,
        profile: String? = nil,
        destination: ShareManifest.Destination = .newChat,
        note: String = "",
        items: [ShareManifest.Item] = [],
        openedApp: Bool? = nil
    ) -> ShareManifest {
        ShareManifest(
            inbox: inbox ?? inboxID,
            writtenAt: writtenAt,
            extensionBuild: "1",
            gateway: gateway ?? self.gateway,
            profile: profile,
            destination: destination,
            note: note,
            items: items,
            openedApp: openedApp
        )
    }

    // MARK: Layout

    @Test func aShareIsAFolderHoldingItsManifestAndFiles() throws {
        let container = Container()
        let folder = try container.inbox.begin(inboxID)
        try Data("report".utf8).write(to: folder.appending(path: "report.pdf"))
        try container.inbox.finish(manifest(items: [.file(file("report.pdf", size: 6, kind: .pdf))]))
        #expect(container.inbox.pending() == [inboxID])
        #expect(container.inbox.root.lastPathComponent == "ShareInbox")
        #expect(folder.lastPathComponent == inboxID)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "manifest.json").path(percentEncoded: false)))
    }

    @Test func pendingListsTheSharesOldestFirstAndNothingElse() throws {
        let container = Container()
        try container.inbox.begin(otherID)
        try container.inbox.finish(manifest(inbox: otherID, writtenAt: Date(timeIntervalSince1970: 1_796_440_000)))
        try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest())
        try container.write("[]", to: "ShareInbox/not-an-inbox/manifest.json")
        try container.write("[]", to: "ShareInbox/../../escape/manifest.json")
        #expect(container.inbox.pending() == [otherID, inboxID])
    }

    @Test func sharesWrittenInTheSameSecondAreListedById() throws {
        let container = Container()
        try container.inbox.begin(otherID)
        try container.inbox.finish(manifest(inbox: otherID))
        try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest())
        #expect(container.inbox.pending() == [otherID, inboxID])
    }

    @Test func pendingForGatewaysSkipsAShareWhoseGatewayWasRemovedAndKeepsItInTheInbox() throws {
        let container = Container()
        let gone = UUID()
        try container.inbox.begin(otherID)
        try container.inbox.finish(manifest(inbox: otherID, writtenAt: Date(timeIntervalSince1970: 1_796_440_000), gateway: gone))
        try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest())
        #expect(container.inbox.pending() == [otherID, inboxID])
        #expect(container.inbox.pending(forGateways: [gateway]) == [inboxID])
        #expect(container.exists(otherID))
    }

    @Test func aFolderWithoutAManifestIsNotAShare() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        #expect(container.inbox.pending().isEmpty)
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.read(inboxID) }
        // A share with nothing but its folder is left alone: the extension may still be writing it.
        #expect(container.inbox.abandoned().isEmpty)
    }

    @Test func aFolderTheExtensionNeverFinishedIsClearedAfterAWhile() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.touch(inboxID, ago: ShareInbox.unfinishedLifetime + 60)
        #expect(container.inbox.abandoned() == [inboxID])
        #expect(container.inbox.removeAbandoned() == [inboxID])
        #expect(!container.exists(inboxID))
    }

    @Test func aManifestThisBuildCannotReadIsLeftForTheExtensionThatWroteIt() throws {
        // A newer extension's share: the app can't land it, so it isn't cleared as unfinished.
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        var newer = manifest()
        newer.version = ShareManifest.currentVersion + 1
        try container.inbox.finish(newer)
        try container.touch(inboxID, ago: ShareInbox.unfinishedLifetime + 60)
        #expect(container.inbox.pending().isEmpty)
        #expect(container.inbox.abandoned().isEmpty)
        #expect(container.exists(inboxID))
    }

    @Test func aManifestNamingAnotherInboxIsStillAFileThatIsThere() throws {
        // The folder holds a manifest; it just isn't this share's. It's reported, never cleared.
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.write(manifest(inbox: otherID), to: inboxID)
        try container.touch(inboxID, ago: ShareInbox.unfinishedLifetime + 60)
        #expect(container.inbox.pending().isEmpty)
        #expect(container.inbox.abandoned().isEmpty)
        #expect(container.exists(inboxID))
    }

    @Test func anIdThatIsNotAnInboxIdNamesNoFolder() {
        let container = Container()
        #expect(container.inbox.folder("../..") == nil)
        #expect(container.inbox.folder("") == nil)
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.read("../../etc") }
    }

    @Test func aManifestGoesOnlyIntoAFolderThatIsThere() throws {
        let container = Container()
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.finish(manifest()) }
        #expect(!container.exists(inboxID))
    }

    // MARK: Manifests

    @Test func aManifestReadsBackAsItWasWritten() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        let written = manifest(
            profile: "money",
            destination: .session("p:money:s1"),
            note: "look at this",
            items: [.file(file("report.pdf", size: 6, kind: .pdf)), .link("https://example.com/a"), .text("some words")],
            openedApp: false
        )
        try container.inbox.finish(written)
        let read = try container.inbox.read(inboxID)
        #expect(read == written)
        #expect(read.fileCount == 1)
        #expect(read.text == "https://example.com/a\nsome words")
        #expect(read.fieldText == "look at this\nhttps://example.com/a\nsome words")
        #expect(read.isEmpty == false)
    }

    @Test func theFieldTextIsTheNoteThenTheLinksAndTexts() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(note: "  summarise it  ", items: [.link("https://example.com/a"), .file(file("a.txt"))]))
        let read = try container.inbox.read(inboxID)
        #expect(read.fieldText == "summarise it\nhttps://example.com/a")
    }

    @Test func aManifestWithNothingInItIsEmpty() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest())
        #expect(try container.inbox.read(inboxID).isEmpty)
        #expect(try container.inbox.read(inboxID).text.isEmpty)
        #expect(try container.inbox.read(inboxID).fieldText.isEmpty)
    }

    @Test func aBrokenManifestIsRefused() throws {
        let container = Container()
        try container.write("{ not json", to: "ShareInbox/\(inboxID)/manifest.json")
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.read(inboxID) }
    }

    @Test func aManifestFromAnotherInboxIsRefused() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.write(manifest(inbox: otherID), to: inboxID)
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.read(inboxID) }
    }

    @Test func aManifestFromANewerExtensionIsRefused() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        var newer = manifest()
        newer.version = ShareManifest.currentVersion + 1
        try container.inbox.finish(newer)
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.read(inboxID) }
    }

    @Test func aManifestNamingAFileOutsideItsFolderIsRefused() throws {
        let container = Container()
        for stored in ["../secret.txt", "/etc/passwd", "a/b.txt", "..", ".hidden", "manifest.json", ""] {
            _ = try container.inbox.begin(inboxID)
            try container.inbox.finish(manifest(items: [.file(.init(name: "ok.txt", storedName: stored, size: 1, kind: .file))]))
            #expect(throws: ShareInbox.Failure.badManifest, "stored name \(stored)") { try container.inbox.read(inboxID) }
            container.inbox.remove(inboxID)
        }
    }

    @Test func aManifestNamingTheFileBySomethingElseIsRefused() throws {
        // The name shown in the composer is sent to Hermes and written into the share's folder.
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(items: [.file(.init(name: "../secret.txt", storedName: "ok.txt", size: 1, kind: .file))]))
        #expect(throws: ShareInbox.Failure.badManifest) { try container.inbox.read(inboxID) }
    }

    @Test func fileNamesThatAreNotPlainNamesAreRefused() {
        #expect(ShareManifest.isSafeFileName("report.pdf"))
        #expect(ShareManifest.isSafeFileName("IMG_2041.JPG"))
        #expect(ShareManifest.isSafeFileName("a b (1).txt"))
        for unsafe in ["", ".", "..", ".hidden", "a/b", "a\u{0}b", "a:b", "manifest.json", String(repeating: "a", count: 256)] {
            #expect(!ShareManifest.isSafeFileName(unsafe), "name \(unsafe)")
        }
    }

    // MARK: The size limit

    @MainActor @Test func aFileOverTwentyMegabytesIsRefused() async throws {
        let container = Container()
        let folder = try container.inbox.begin(inboxID)
        try Data(count: ShareInbox.sizeLimit + 1).write(to: folder.appending(path: "big.bin"))
        try container.inbox.finish(manifest(items: [.file(file("big.bin", size: ShareInbox.sizeLimit + 1))]))
        #expect(ShareInbox.sizeLimit == 20 * 1024 * 1024)
        var placed = false
        await #expect(throws: ShareInbox.Failure.tooLarge("big.bin")) {
            try await container.inbox.consume(inboxID) { _, _ in placed = true }
        }
        // Refused before anything was placed, so the share is still there.
        #expect(!placed)
        #expect(container.exists(inboxID))
    }

    @MainActor @Test func aFileOfExactlyTwentyMegabytesIsTaken() async throws {
        let container = Container()
        let folder = try container.inbox.begin(inboxID)
        try Data(count: ShareInbox.sizeLimit).write(to: folder.appending(path: "big.bin"))
        try container.inbox.finish(manifest(items: [.file(file("big.bin", size: ShareInbox.sizeLimit))]))
        var bytes = 0
        try await container.inbox.consume(inboxID) { _, stored in
            bytes = try Data(contentsOf: stored[0].url).count
        }
        #expect(bytes == ShareInbox.sizeLimit)
        #expect(!container.exists(inboxID))
    }

    @Test func theLimitIsAskedOfTheSizeTheSystemGave() {
        #expect(ShareInbox.isOverLimit(20 * 1024 * 1024 + 1))
        #expect(!ShareInbox.isOverLimit(20 * 1024 * 1024))
        // A size the system didn't give is never over: the read checks again.
        #expect(!ShareInbox.isOverLimit(nil))
    }

    @MainActor @Test func aFileTheFolderDoesNotHoldIsRefused() async throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(items: [.file(file("gone.txt"))]))
        await #expect(throws: ShareInbox.Failure.missingFile("gone.txt")) {
            try await container.inbox.consume(inboxID) { _, _ in }
        }
        #expect(container.exists(inboxID))
    }

    // MARK: Consuming

    @MainActor @Test func aShareLeavesTheInboxOnlyOnceItHasLanded() async throws {
        let container = Container()
        let folder = try container.inbox.begin(inboxID)
        try Data("hello".utf8).write(to: folder.appending(path: "note.txt"))
        try container.inbox.finish(manifest(items: [.file(file("note.txt", size: 5)), .text("words")]))

        var seen: ShareManifest?
        var bytes: Data?
        try await container.inbox.consume(inboxID) { manifest, stored in
            seen = manifest
            bytes = try Data(contentsOf: stored[0].url)
            // Still there while it is being placed.
            #expect(container.exists(inboxID))
        }
        #expect(seen?.items.count == 2)
        #expect(bytes.map { String(decoding: $0, as: UTF8.self) } == "hello")
        #expect(!container.exists(inboxID))
        #expect(container.inbox.pending().isEmpty)
    }

    @MainActor @Test func aShareThatCouldNotBePlacedStaysForTheNextLaunch() async throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(items: [.text("words")]))
        struct NotYet: Error {}
        await #expect(throws: NotYet.self) {
            try await container.inbox.consume(inboxID) { _, _ in throw NotYet() }
        }
        #expect(container.exists(inboxID))
        #expect(container.inbox.pending() == [inboxID])
    }

    @MainActor @Test func consumingTwiceFindsNothingTheSecondTime() async throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(items: [.text("words")]))
        try await container.inbox.consume(inboxID) { _, _ in }
        await #expect(throws: ShareInbox.Failure.badManifest) {
            try await container.inbox.consume(inboxID) { _, _ in }
        }
    }

    @MainActor @Test func twoConsumesOfOneSharePlaceItOnlyOnce() async throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(items: [.text("words")]))
        let race = ConsumeRace()
        let inbox = container.inbox
        let first = Task { @MainActor in
            try await inbox.consume(inboxID) { _, _ in
                race.places += 1
                await withCheckedContinuation { continuation in
                    race.release = continuation
                    race.started = true
                }
            }
        }
        while !race.started { await Task.yield() }
        var secondError: (any Error)?
        do {
            try await inbox.consume(inboxID) { _, _ in race.places += 1 }
        } catch {
            secondError = error
        }
        #expect(secondError as? ShareInbox.Failure == .busy)
        race.release?.resume()
        _ = try await first.value
        #expect(race.places == 1)
        #expect(!container.exists(inboxID))
    }

    @Test func removeTakesOutOneShareAndNothingElse() throws {
        let container = Container()
        for id in [inboxID, otherID] {
            _ = try container.inbox.begin(id)
            try container.inbox.finish(manifest(inbox: id, items: [.text("words")]))
        }
        container.inbox.remove(inboxID)
        #expect(!container.exists(inboxID))
        #expect(container.inbox.pending() == [otherID])
        container.inbox.remove("../../escape")
        #expect(container.inbox.pending() == [otherID])
    }

    // MARK: Names

    @Test func twoFilesSharedUnderOneNameBothStay() {
        let taken: Set<String> = ["report.pdf"]
        #expect(ShareInbox.storedName(for: "report.pdf", taken: []) == "report.pdf")
        #expect(ShareInbox.storedName(for: "report.pdf", taken: taken) == "report 2.pdf")
        #expect(ShareInbox.storedName(for: "report.pdf", taken: ["report.pdf", "report 2.pdf"]) == "report 3.pdf")
        #expect(ShareInbox.storedName(for: "notes", taken: ["notes"]) == "notes 2")
    }

    @Test func aNameThatIsNotPlainGetsAPlainOne() {
        #expect(ShareInbox.storedName(for: "../secret", taken: []) == "file")
        #expect(ShareInbox.storedName(for: "", taken: []) == "file")
    }

    @Test func aFolderGoesAsAZipOfItselfNamedForIt() {
        #expect(ShareInbox.uploadName("Quarterly.key", isFolder: true) == "Quarterly.key.zip")
        #expect(ShareInbox.uploadName("report.pdf", isFolder: false) == "report.pdf")
    }

    // MARK: Credentials

    @Test func aManifestCarriesNoAddressOrKey() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest(profile: "money", note: "look at this", items: [.link("https://example.com/a")]))
        let data = try Data(contentsOf: container.inbox.folder(inboxID)!.appending(path: "manifest.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["version", "inbox", "writtenAt", "extensionBuild", "gateway", "profile", "destination", "note", "items"])
        // The one address in it is the link the person shared; nothing of the gateway's is there.
        #expect(strings(in: json).filter { $0.contains("://") } == ["https://example.com/a"])
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["127.0.0.1", "localhost", "apiKey", "api_key", "token", "Bearer", "password", "http:"] {
            #expect(!text.contains(secret), "manifest holds \(secret)")
        }
    }

    @Test func aManifestThatOpenedTheAppSaysSo() throws {
        let container = Container()
        _ = try container.inbox.begin(inboxID)
        try container.inbox.finish(manifest())
        #expect(try container.inbox.read(inboxID).openedApp == nil)
        var opened = try container.inbox.read(inboxID)
        opened.openedApp = false
        try container.inbox.finish(opened)
        #expect(try container.inbox.read(inboxID).openedApp == false)
    }
}
