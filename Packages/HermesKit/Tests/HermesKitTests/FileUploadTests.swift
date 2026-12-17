import Foundation
import Testing
@testable import HermesKit

/// How large a file may go to Hermes, and under what name (`docs/composer.md` §2).
@Suite("Files going to Hermes")
struct FileUploadTests {
    /// A Hermes before 0.23.1 closes its socket on a frame over 16 MiB, and a file goes whole in one
    /// frame as base64: a file it can't take is refused before it leaves, never sent into a closed socket.
    @Test func anOlderHermesTakesWhatFitsInOneFrame() {
        #expect(FileUpload.limit(hermesVersion: "0.22.4") == FileUpload.olderHermesLimit)
        #expect(FileUpload.limit(hermesVersion: "0.23.0") == FileUpload.olderHermesLimit)
        let largestFrame = 4 * ((FileUpload.olderHermesLimit + 2) / 3)
        #expect(largestFrame + 4096 < 16 * 1024 * 1024)
    }

    @Test func hermes0231AndLaterTakesTheAppsWholeLimit() {
        #expect(FileUpload.limit(hermesVersion: "0.23.1") == FileUpload.appLimit)
        #expect(FileUpload.limit(hermesVersion: "v0.24.0") == FileUpload.appLimit)
        #expect(FileUpload.limit(hermesVersion: "0.23.1rc3") == FileUpload.appLimit)
        #expect(FileUpload.limit(hermesVersion: "1.0") == FileUpload.appLimit)
    }

    /// Not known yet, or not a version: taken to be older, so nothing can close the socket.
    @Test func anUnknownVersionIsTakenToBeOlder() {
        #expect(FileUpload.limit(hermesVersion: nil) == FileUpload.olderHermesLimit)
        #expect(FileUpload.limit(hermesVersion: "dev") == FileUpload.olderHermesLimit)
        #expect(FileUpload.limit(hermesVersion: "") == FileUpload.olderHermesLimit)
    }

    @Test func aFolderGoesAsAZipNamedForIt() {
        #expect(FileUpload.uploadName("Trip.pages", isFolder: true) == "Trip.pages.zip")
        #expect(FileUpload.uploadName("Sample Invoice.pdf", isFolder: false) == "Sample Invoice.pdf")
    }

    @Test func onlyAKnownSizeOverTheLimitIsTooLarge() {
        #expect(FileUpload.isOver(FileUpload.appLimit + 1, limit: FileUpload.appLimit))
        #expect(!FileUpload.isOver(FileUpload.appLimit, limit: FileUpload.appLimit))
        #expect(!FileUpload.isOver(nil, limit: FileUpload.appLimit))
        #expect(!FileUpload.isOver(Int.max, limit: nil))
    }
}

@Suite("Video uploads")
struct VideoUploadTests {
    private static let denied = GatewayRPCError(
        code: 4001, message: "permission_denied", data: .object(["reason": .string("permission_denied")])
    )

    @Test func nativeVideosShareAnAuthorityPromptWithPhotosAndSurviveResume() async throws {
        var staged = StagedImages()
        let photo: JSONValue = .object(["path": .string("/photo.jpg"), "mime": .string("image/jpeg")])
        staged.staged(photo)
        let scope: [String: JSONValue] = ["session_id": .string("old"), "profile": .string("writer")]
        let data = Data([0, 1, 2])
        var expected = [photo]
        for name in ["A.MOV", "B.mov"] {
            try await staged.attachVideo(name: name, data: data, scope: scope, sessionAuthority: true) { call in
                #expect(call.method == "media.attach_bytes")
                #expect(call.params == ["session_id": .string("old"), "profile": .string("writer"),
                                        "filename": .string(name), "ext": .string("mov"),
                                        "content_base64": .string(data.base64EncodedString())])
                let ref: [String: JSONValue] = ["path": .string("/" + name), "mime": .string("video/quicktime")]
                expected.append(.object(ref))
                return .object(ref.merging(["kind": .string("video"), "attached": .bool(true),
                                            "bytes": .number(3)]) { $1 })
            }
        }
        let message = PromptSubmitContract(sessionID: "old", text: "", submissionID: "same",
                                           profile: "writer", images: staged)
        let params = try await PromptSubmitContract.submittingOnce(message) { attempt in
            if attempt.sessionID == "old" { throw Self.denied }
            return attempt.params(sessionAuthority: true)
        } resume: { "new" }
        #expect(params["attachments"] == .array(expected))
        #expect(params["submission_id"] == .string("same"))
        #expect(params["profile"] == .string("writer"))
        #expect(params["queued"] == .bool(true))
        #expect(params["text"] == .string(""))
        #expect(throws: FileRefusal.self) { try staged.checkVideoRoute(sessionAuthority: false) }
    }

    @Test func aLegacyVideoHasAPathForDetachAndNoExplicitReference() async throws {
        var staged = StagedImages()
        try await staged.attachVideo(name: "clip.mp4", data: Data([1]), scope: [:], sessionAuthority: false) { _ in
            .object(["attached": .bool(true), "kind": .string("video"),
                     "path": .string("/clip.mp4"), "bytes": .number(1)])
        }
        #expect(staged.paths == ["/clip.mp4"])
        #expect(staged.references.isEmpty)
        #expect(staged.videoAuthority == false)
        #expect(throws: FileRefusal.self) { try staged.checkVideoRoute(sessionAuthority: true) }
    }

    @Test func invalidVideoReceiptsNeverBecomePromptReferences() async {
        let good: [String: JSONValue] = ["attached": .bool(true), "kind": .string("video"), "bytes": .number(1),
                                         "path": .string("/clip.mp4"), "mime": .string("video/mp4")]
        for (key, value) in [("attached", JSONValue.bool(false)), ("kind", .string("audio")), ("path", .string(" ")),
                             ("mime", .null), ("mime", .string("image/jpeg")), ("bytes", .number(2))] {
            var staged = StagedImages()
            let refusal = await #expect(throws: FileRefusal.self) {
                try await staged.attachVideo(name: "clip.mp4", data: Data([1]), scope: [:],
                                             sessionAuthority: true) { _ in
                    .object(good.merging([key: value]) { $1 })
                }
            }
            #expect(refusal?.reason == .videoUnconfirmed)
            #expect(staged.references.isEmpty)
        }
    }

    @Test func oldGatewaysRefuseVideoButAStaleSessionCanResume() async {
        var staged = StagedImages()
        let refusal = await #expect(throws: FileRefusal.self) {
            try await staged.attachVideo(name: "v.mp4", data: Data([1]), scope: [:], sessionAuthority: false) { _ in
                throw GatewayRPCError(code: -32601, message: "unknown method")
            }
        }
        #expect(refusal?.reason == .videoUnsupported)
        #expect(refusal?.errorDescription?.contains("1.0.6") == true)
        let stale = await #expect(throws: GatewayRPCError.self) {
            try await staged.attachVideo(name: "v.mp4", data: Data([1]), scope: [:], sessionAuthority: true) { _ in
                throw Self.denied
            }
        }
        #expect(stale.map(PromptSubmitContract.isStaleSession) == true)
        #expect(staged.isEmpty)
    }

    @Test func unsupportedEmptyAndOversizedVideosNeverLeaveTheDevice() async {
        for (name, data) in [("bad.ts", Data([0])), ("empty.mp4", Data()),
                             ("big.mov", Data(count: FileUpload.appLimit + 1))] {
            var staged = StagedImages()
            let error = await #expect(throws: FileRefusal.self) {
                try await staged.attachVideo(name: name, data: data, scope: [:], sessionAuthority: true) { _ in
                    Issue.record("An invalid video reached the socket")
                    return .null
                }
            }
            #expect(error?.name == name)
            #expect(staged.isEmpty)
        }
        #expect(PromptSubmitContract.mediaLimitRefusal.isRefusal)
        #expect(!PromptSubmitContract.mediaLimitRefusal.refusalOffersRetry)
    }

    /// Start the loopback mock as 1.0.6 with `--session-authority`. Set HERMES_MOCK_VIDEO_FILE
    /// to a synthetic MP4 to exercise a real socket upload and a queued turn in another profile.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HERMES_MOCK_VIDEO_FILE"] != nil), .timeLimit(.minutes(1)))
    func videoWaitsForItsPromptOnTheSelectedProfile() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["HERMES_MOCK_VIDEO_FILE"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let address = try #require(ProcessInfo.processInfo.environment["HERMES_MOCK_BACKEND"])
        let url = try #require(URL(string: address))
        try #require(url.host == "127.0.0.1")
        let client = BackendClient(baseURL: url, credential: nil)
        _ = try await client.discoverSessionToken()
        let socket = GatewaySocket(url: try await client.gatewaySocketURL())
        try await socket.connect()
        defer { Task { await socket.close() } }
        let profile = "writer"
        let created = try await socket.request("session.create", ["profile": .string(profile)])
        let runtime = try #require(created["session_id"]?.stringValue)
        let stored = try #require(created["stored_session_id"]?.stringValue)
        let scope: [String: JSONValue] = ["session_id": .string(runtime), "profile": .string(profile)]
        let events = await socket.messages()
        var iterator = events.makeAsyncIterator()
        let first = PromptSubmitContract(sessionID: runtime, text: "slow: first", profile: profile)
        let authority = await socket.sessionAuthority
        try #require(authority)
        _ = try await socket.request("prompt.submit", first.params(sessionAuthority: authority))
        while let message = await iterator.next() {
            if case .frame(.event(let event)) = message, event.sessionID == runtime,
               event.type == "message.start" { break }
        }
        var staged = StagedImages()
        try await staged.attachVideo(name: "sample.mp4", data: data, scope: scope,
                                     sessionAuthority: authority) { call in
            try await socket.request(call.method, call.params)
        }
        let clip = try #require(staged.paths.first)
        let next = PromptSubmitContract(sessionID: runtime, text: "second", profile: profile, images: staged)
        let receipt = try await socket.request("prompt.submit", next.params(sessionAuthority: authority))
        #expect(receipt["status"] == .string("queued"))
        var completed = 0
        while let message = await iterator.next() {
            guard case .frame(.event(let event)) = message, event.sessionID == runtime,
                  event.type == "message.complete" else { continue }
            completed += 1
            if completed == 2 { break }
        }
        #expect(completed == 2)
        let snapshot = try await socket.request("session.resume", ["session_id": .string(stored),
                                                                  "profile": .string(profile)])
        guard case .array(let rows)? = snapshot["messages"] else { Issue.record("No stored rows"); return }
        let users = rows.filter { $0["role"] == .string("user") }.compactMap { $0["content"]?.stringValue }
        #expect(users.contains("slow: first"))
        #expect(users.contains {
            $0.contains("second") && $0.contains("[Video attached at: \(clip)]") && !$0.contains("@file:")
        })
    }
}
