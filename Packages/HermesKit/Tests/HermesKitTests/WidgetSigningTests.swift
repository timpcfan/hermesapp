import Foundation
import Testing
@testable import HermesKit

/// Signed answers (`docs/widgets.md` §6): the key fingerprint the gateway answers, and the
/// wording a bubble shows before the gateway confirms an approval.
@Suite("Widget signing")
struct WidgetSigningTests {
    private let publicKey = "BAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0+P0A="
    private let fingerprint = "0ed3a6ab957ff6f5"

    @Test func requestForHostConfirmationIsDistinctFromAnInvalidKey() async {
        let client = AppWidgetsClient { _, _ in
            ["type": "plugin", "output": #"{"ok":false,"reason":"pairing_required","error":"Confirm on host"}"#]
        }
        await #expect(throws: AppWidgetsClient.Failure.refused("pairing_required")) {
            try await client.registerKey(deviceID: "d1", publicKey: self.publicKey, name: "iPhone")
        }
    }

    @Test func fingerprintMatchesThePlugin() {
        #expect(WidgetSignature.fingerprint(of: publicKey) == fingerprint)
        #expect(WidgetSignature.fingerprint(of: " \n" + publicKey + "\t ") == fingerprint)
        #expect(WidgetSignature.fingerprint(of: "not base64!") == nil)
    }

    @Test func registerKeyRefusesAnotherKeysFingerprint() async {
        let client = AppWidgetsClient { _, _ in
            ["type": "plugin", "output": #"{"ok":true,"device_id":"d1","fingerprint":"0000000000000000","devices":1}"#]
        }
        await #expect(throws: AppWidgetsClient.Failure.malformed) {
            try await client.registerKey(deviceID: "d1", publicKey: self.publicKey, name: "iPhone")
        }
    }

    @Test func registerKeyRefusesAnUnreadableFingerprint() async {
        let client = AppWidgetsClient { _, _ in
            ["type": "plugin", "output": #"{"ok":true,"device_id":"d1","devices":1}"#]
        }
        await #expect(throws: AppWidgetsClient.Failure.malformed) {
            try await client.registerKey(deviceID: "d1", publicKey: self.publicKey, name: "iPhone")
        }
    }

    @Test func onlyMatchingSuccessfulResolutionConfirms() throws {
        let answer = WidgetAnswer(widgetID: "w_lunch1011", rev: 2, action: "approve")
        func label(_ state: String, action: String = "approve", revision: Int = 3) throws -> String {
            let json = #"{"state":"\#(state)","action":"\#(action)","at":"2026-12-22T12:00:00Z"}"#
            let resolution = try JSONDecoder().decode(WidgetResolution.self, from: Data(json.utf8))
            return answer.approvalLabel(revision: revision, resolution: resolution)
        }
        #expect(try label("done") == "Approved")
        #expect(try label("done", revision: 4) == "Superseded")
        #expect(try label("done", action: "reject") != "Approved")
        for state in ["failed", "rejected", "cancelled", "expired", "elsewhere"] {
            #expect(try label(state) != "Approved")
        }
    }

    @Test func approvalsAwaitConfirmation() {
        #expect(WidgetAnswer.pastTense("approve") == "Approved")
        #expect(WidgetAnswer.pastTense("approve", confirmed: true) == "Approved")
        #expect(WidgetAnswer.pastTense("approve", confirmed: false) == "Pending verification")
        #expect(WidgetAnswer.pastTense("reject", confirmed: false) == "Rejected")
        #expect(WidgetAnswer.pastTense("answer", confirmed: false) == "Answered")
    }

    @Test func lastLineShowsPendingVerificationForAnApproval() {
        let answer = WidgetAnswer(widgetID: "w_lunch1011", rev: 1, action: "approve", mid: "m-9", device: "iPhone")
        let items: [TranscriptItem] = [.user(UserEntry(id: "u1", text: answer.message, timestamp: .now))]
        #expect(LastLine.of(items)?.text == "Pending verification")
    }
}
