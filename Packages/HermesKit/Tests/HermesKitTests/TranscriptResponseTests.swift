import Foundation
import Testing
@testable import HermesKit

@Suite("Transcript response integrity")
struct TranscriptResponseTests {
    private func read(_ rows: String, backend: Bool, offset: Int = 0) async throws -> SessionTranscript {
        let host = "rows-\(UUID().uuidString.lowercased()).test"
        let key = backend ? "messages" : "data"
        let body = Data("{\"session_id\":\"s\",\"\(key)\":\(rows)}".utf8)
        StubProtocol.lock.withLock {
            StubProtocol.routes[host] = { _ in .init(status: 200, body: body) }
        }
        defer { StubProtocol.removeRoute(host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://\(host)"))
        if backend {
            let client = BackendClient(baseURL: url, credential: .sessionToken("test-only"), session: session)
            return try await client.transcript(storedSessionID: "s", profile: nil, offset: offset)
        }
        let client = HermesClient(baseURL: url, apiKey: "", session: session)
        return try await client.transcript(sessionID: "s", offset: offset)
    }

    @Test(arguments: [true, false], [0, 200])
    func unreadableRowsCannotConfirmEmptyHistory(backend: Bool, offset: Int) async throws {
        do {
            let page = try await read(#"[{"id":1},null,{"role":false}]"#, backend: backend, offset: offset)
            Issue.record("Unreadable data was accepted as \(page.messages.count) rows at offset \(offset)")
        } catch HermesError.invalidResponse where !backend {
            // The gateway wraps decoding errors.
        } catch is DecodingError where backend {
            // Bot Mode surfaces the decoder error.
        }
    }

    @Test(arguments: [true, false])
    func emptyHistoryIsStillAuthoritative(backend: Bool) async throws {
        let page = try await read("[]", backend: backend)
        #expect(page.sessionID == "s")
        #expect(page.messages.isEmpty)
        #expect(!page.hasEarlier)
    }

    @Test(arguments: [true, false])
    func mixedHistoryKeepsItsReadableRows(backend: Bool) async throws {
        let rows = #"[{"id":1,"role":"user","content":"A"},null,{"id":2},{"id":3,"role":"assistant","content":"B"}]"#
        let page = try await read(rows, backend: backend)
        #expect(page.messages.compactMap(\.id) == [1, 3])
    }
}
