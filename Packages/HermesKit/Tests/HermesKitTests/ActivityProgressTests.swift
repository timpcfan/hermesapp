import CryptoKit
import Foundation
import Testing
@testable import HermesPush

@Suite("Signed Live Activity progress")
struct ActivityProgressTests {
    typealias Content = TurnActivityAttributes.ContentState

    private struct Fixture {
        let gateway = UUID()
        let nonce = UUID()
        let signing = Curve25519.Signing.PrivateKey()
        let device = PushDeviceKey()
        let sealed: PushEnvelope
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        init() throws {
            sealed = try device.seal(TurnActivityState(phase: .working, title: "Private", version: 2, sessionID: "private"))
        }

        var output: String {
            let publicKey = signing.publicKey.rawRepresentation.base64EncodedString()
            return #"{"ok":true,"progress_nonce":"\#(nonce.uuidString.lowercased())","progress_key":"\#(publicKey)"}"#
        }

        func pin(_ app: PushShared, output: String? = nil) {
            app.pinActivityProgress(output: output ?? self.output, installation: "fixture", gateway: gateway, nonce: nonce)
        }

        func read(_ content: Content, _ widget: PushShared, age: TimeInterval = 0, stale: Bool = false) -> TurnActivityState? {
            widget.readOnlyProgress(content, gateway: gateway, nonce: nonce, isStale: stale, now: now.addingTimeInterval(age))
        }

        func withGroup(pinned: Bool = true, _ body: (PushShared, PushShared) throws -> Void) rethrows {
            let suite = "pilot.progress.\(UUID().uuidString)"
            let app = PushShared(suiteName: suite)
            defer { app.defaults.removePersistentDomain(forName: suite) }
            app.remember(installationID: "fixture", appID: gateway, name: "Fixture")
            app.preferences.progressMode = .balanced
            if pinned { pin(app) }
            try body(app, PushShared(suiteName: suite))
        }

        func content(phase: String = "working", mode: String = "balanced", kind: String = "read",
                     at: Int = 1_800_000_000, start: Int = 1_799_999_880, rev: Int = 5,
                     completed: Int = 2, total: Int = 4, others: Int = 1,
                     change: (inout [String: Any]) -> Void = { _ in }) throws -> Content {
            let message = [
                "pilot-basic-v1", nonce.uuidString.lowercased(), phase, mode, kind, String(at),
                String(start), String(rev), String(completed), String(total), String(others),
                String(sealed.v), sealed.epk, sealed.box,
            ].joined(separator: "\n")
            let basic: [String: Any] = [
                "v": 1, "mode": mode, "kind": kind, "at": at, "start": start, "rev": rev,
                "completed": completed, "total": total, "others": others,
                "sig": try signing.signature(for: Data(message.utf8)).base64EncodedString(),
            ]
            var wire: [String: Any] = [
                "phase": phase, "basic": basic,
                "sealed": ["v": sealed.v, "epk": sealed.epk, "box": sealed.box],
            ]
            change(&wire)
            return try JSONDecoder().decode(Content.self, from: JSONSerialization.data(withJSONObject: wire))
        }
    }

    @Test func signedProgressSurvivesActivityKitCodingWithoutBecomingVerifiedState() throws {
        let fixture = try Fixture()
        let content = try fixture.content()
        #expect(content.verifiedState(keys: [], token: nil) == nil)
        #expect(content.verifiedState(keys: [fixture.device], token: nil)?.title == "Private")
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(content)) as? [String: Any]
        #expect((wire?["basic"] as? [String: Any])?["kind"] as? String == "read")
    }

    @Test func widgetRecoversFromKeychainUnavailableButAlwaysPrefersVerifiedState() throws {
        let f = try Fixture()
        try f.withGroup { _, widget in
            let content = try f.content()
            var attributes = TurnActivityAttributes(gatewayID: f.gateway, gatewayName: "Private",
                                                    sessionID: "launch", chatTitle: "Private", bot: "Private")
            attributes.displayNonce = f.nonce
            func render(_ keys: [PushDeviceKey], _ status: Int32?) -> TurnActivityState? {
                try? widget.activityForDisplay(content, attributes: attributes, keys: keys, keyStatus: status,
                                              expectedToken: nil, isStale: false, now: f.now).get()
            }
            #expect(render([], -25291)?.basicKind == .read)
            // A wrong but readable key must never turn a decryption failure into a signed display.
            #expect(render([PushDeviceKey()], -25291) == nil)
            #expect(render([], -26275) == nil) // errSecDecode is a malformed key, not a locked keychain.
            #expect(render([f.device], nil)?.title == "Private")
            #expect(render([f.device], -25291)?.basicKind == nil)
            #expect(render([PushDeviceKey()], nil) == nil)
            #expect(render([], nil) == nil)
            attributes.displayNonce = nil
            #expect(render([], -25291) == nil)
        }
    }

    @Test func readableKeyAdvancesReplayProtectionForLaterLockedRenders() throws {
        let f = try Fixture()
        try f.withGroup { _, widget in
            var attributes = TurnActivityAttributes(gatewayID: f.gateway, gatewayName: "Fixture",
                                                    sessionID: "launch", chatTitle: "Private")
            attributes.displayNonce = f.nonce
            let current = try f.content(rev: 25)
            let opened = try widget.activityForDisplay(current, attributes: attributes, keys: [f.device],
                                                       keyStatus: nil, expectedToken: nil, isStale: false, now: f.now).get()
            #expect(opened.title == "Private")
            #expect(try f.read(f.content(rev: 24), widget) == nil)
            #expect(f.read(current, widget)?.basicKind == .read)
        }
    }

    @Test func tokenlessFocusRequiresPriorOptIn() throws {
        let f = try Fixture()
        f.withGroup(pinned: false) { app, _ in
            #expect(!app.canRequestProgress(gateway: f.gateway, nonce: f.nonce, hasToken: false))
            #expect(app.canRequestProgress(gateway: f.gateway, nonce: f.nonce, hasToken: true))
            #expect(!app.canRequestProgress(gateway: f.gateway, nonce: nil, hasToken: true))
            f.pin(app)
            #expect(app.canRequestProgress(gateway: f.gateway, nonce: f.nonce, hasToken: false))
            #expect(!app.canRequestProgress(gateway: f.gateway, nonce: UUID(), hasToken: false))
            app.preferences.showDetails = .never
            #expect(!app.canRequestProgress(gateway: f.gateway, nonce: f.nonce, hasToken: true))
        }
    }

    @Test func lockedDisplayHasNoPrivateDetailsOrAuthority() throws {
        let f = try Fixture()
        try f.withGroup { _, widget in
            let content = try f.content()
            let display = try #require(f.read(content, widget))
            #expect(display.basicKind == .read && display.phase == .working)
            #expect(display.progress == .init(done: 2, total: 4))
            #expect(display.startedAt == f.now.addingTimeInterval(-120))
            #expect(display.effectiveOtherCount == 1 && display.others == nil)
            #expect(display.title == nil && display.bot == nil && display.face == nil)
            #expect(display.sessionID == nil && display.resolvedSessionID(fallback: "launch") == nil)
            #expect(display.answer == nil && display.requestID == nil && display.answerable == false)
            #expect(display.openOnly == true && !display.canRefreshProgress)
            #expect(!display.canQuickApprove(fallbackSessionID: "launch", hidesDetails: false, isStale: false))
            #expect(content.verifiedState(keys: [], token: nil) == nil)
            #expect(try JSONDecoder().decode(TurnActivityState.self, from: JSONEncoder().encode(display)).basicKind == nil)
        }
    }

    @Test func pinsOnlyMatchingSuccessfulRPCAndDoesNotRotateOnFocus() throws {
        let f = try Fixture(), other = try Fixture()
        try f.withGroup(pinned: false) { app, widget in
            let content = try f.content()
            let key = f.signing.publicKey.rawRepresentation.base64EncodedString()
            for bad in [
                #"{"ok":true}"#, #"{"ok":true,"output":{}}"#, other.output,
                f.output.replacingOccurrences(of: "true", with: "false"),
                f.output.replacingOccurrences(of: "true", with: "1"),
                f.output.replacingOccurrences(of: key, with: String(key.dropLast())),
                f.output.replacingOccurrences(of: key, with: "AAAA"),
                f.output.replacingOccurrences(of: f.nonce.uuidString.lowercased(), with: UUID().uuidString),
            ] {
                f.pin(app, output: bad)
                #expect(f.read(content, widget) == nil)
            }
            f.pin(app, output: "plugin\n" + f.output + "\n")
            #expect(f.read(content, widget) != nil)
            f.pin(app, output: f.output.replacingOccurrences(of: key, with: other.signing.publicKey.rawRepresentation.base64EncodedString()))
            #expect(f.read(content, widget) != nil)
            for nonce: UUID? in [nil, UUID()] {
                #expect(widget.readOnlyProgress(content, gateway: f.gateway, nonce: nonce, isStale: false, now: f.now) == nil)
            }
            #expect(widget.readOnlyProgress(content, gateway: UUID(), nonce: f.nonce, isStale: false, now: f.now) == nil)
            app.clearActivityProgress(gateway: f.gateway, nonce: UUID())
            #expect(f.read(content, widget) != nil)
            app.remember(installationID: "replacement", appID: f.gateway, name: "Fixture")
            #expect(f.read(content, widget) == nil)
        }
    }

    @Test func respectsPrivacyAndFreshnessOnEachRender() throws {
        let f = try Fixture()
        try f.withGroup { app, widget in
            let content = try f.content()
            #expect(f.read(content, widget, stale: true) == nil)
            for age in [-61.0, 901] { #expect(f.read(content, widget, age: age) == nil) }
            for age in [-60.0, 900] { #expect(f.read(content, widget, age: age) != nil) }
            app.preferences.progressMode = .strict
            #expect(f.read(content, widget) == nil)
            app.preferences.progressMode = .balanced
            app.preferences.showDetails = .never
            #expect(f.read(content, widget) == nil)
            app.preferences.showDetails = .always
            app.preferences.liveActivity = false
            #expect(f.read(content, widget) == nil)
            app.defaults.set(Data([0xff]), forKey: "push.preferences")
            #expect(f.read(content, widget) == nil)
            app.defaults.set(Data(#"{"show_details":"unknown","progress_mode":"balanced"}"#.utf8), forKey: "push.preferences")
            #expect(f.read(content, widget) == nil)
        }
    }

    @Test func replayWindowAllowsTwoSurfacesButNoRollbackOrConflictingRevision() throws {
        let f = try Fixture()
        try f.withGroup { app, widget in
            let current = try f.content()
            #expect(f.read(current, widget) != nil)
            #expect(f.read(current, app) != nil)
            f.pin(app)
            #expect(try f.read(f.content(rev: 4), widget) == nil)
            #expect(try f.read(f.content(kind: "search"), widget) == nil)
            let next = try f.content(kind: "test", start: 0, rev: 6, completed: 0, total: 0, others: 0)
            let display = try #require(f.read(next, widget))
            #expect(display.startedAt == nil && !display.hasPlan && display.effectiveOtherCount == 0)
            #expect(f.read(current, widget) == nil)
            app.clearActivityProgress(gateway: f.gateway, nonce: f.nonce)
            #expect(f.read(next, widget) == nil)
        }
    }

    @Test func rejectsAlteredSignaturesCiphertextAndMixedUpdatesWithoutBreakingSealed() throws {
        let f = try Fixture()
        try f.withGroup { _, widget in
            let invalid: [String: Any] = [
                "v": 2, "mode": "full", "kind": "write", "at": 1_800_000_001, "start": 1, "rev": 7,
                "completed": 1, "total": 3, "others": 2, "sig": "AAAA", "text": "private",
            ]
            for (key, value) in invalid {
                let mutated = try f.content { wire in
                    var basic = wire["basic"] as? [String: Any]
                    basic?[key] = value
                    wire["basic"] = basic
                }
                #expect(f.read(mutated, widget) == nil)
                #expect(mutated.verifiedState(keys: [f.device], token: nil)?.title == "Private")
            }
            for key in ["v", "mode", "kind", "at", "start", "rev", "completed", "total", "others", "sig"] {
                let missing = try f.content { wire in
                    var basic = wire["basic"] as? [String: Any]
                    basic?[key] = nil
                    wire["basic"] = basic
                }
                #expect(f.read(missing, widget) == nil)
            }
            for key in ["local", "token", "progress_key", "request_id"] {
                let mixed = try f.content { $0[key] = NSNull() }
                #expect(f.read(mixed, widget) == nil)
            }
            let badSignature = try f.content { wire in
                var basic = wire["basic"] as? [String: Any]
                basic?["sig"] = Data(repeating: 0, count: 64).base64EncodedString()
                wire["basic"] = basic
            }
            #expect(f.read(badSignature, widget) == nil)
            let malformed = try f.content { $0["basic"] = "invalid" }
            #expect(malformed.verifiedState(keys: [f.device], token: nil)?.title == "Private")
            let legacy = try f.content { $0["basic"] = nil }
            #expect(legacy.verifiedState(keys: [f.device], token: nil)?.title == "Private")
            #expect(f.read(legacy, widget) == nil)
            var tampered = try f.content()
            tampered.sealed = try f.device.seal(TurnActivityState(phase: .working))
            #expect(f.read(tampered, widget) == nil)
            #expect(try f.read(f.content(), widget) != nil)
        }
    }

    @Test func rejectsEvenCorrectlySignedInvalidValuesAndIneligiblePhases() throws {
        let f = try Fixture()
        try f.withGroup { _, widget in
            let invalid = try [
                f.content(phase: "needsYou"), f.content(kind: "done"), f.content(phase: "done"),
                f.content(kind: "runTests"), f.content(kind: "secret"), f.content(mode: "strict"),
                f.content(start: -1), f.content(start: 1_800_000_001), f.content(rev: 0),
                f.content(rev: 2_147_483_648), f.content(completed: -1), f.content(completed: 5),
                f.content(total: 10_000), f.content(others: 1000), f.content(others: -1),
            ]
            for content in invalid { #expect(f.read(content, widget) == nil) }
            let done = try f.content(phase: "done", kind: "done")
            #expect(f.read(done, widget, age: 50)?.endedAt == f.now)
        }
    }

    @Test func fullAllowsOnlyKnownAdditionalKindsAndFinishedPlans() throws {
        let f = try Fixture()
        try f.withGroup { app, widget in
            #expect(try f.read(f.content(mode: "full", kind: "buildApp"), widget) == nil)
            app.preferences.progressMode = .full
            for (index, kind) in ["inspectCode", "runTests", "fetchPage", "editFile", "planTasks", "buildApp"].enumerated() {
                let content = try f.content(mode: "full", kind: kind, rev: index + 1)
                #expect(f.read(content, widget)?.basicKind?.rawValue == kind)
            }
            let incomplete = try f.content(phase: "done", mode: "full", kind: "donePlan", rev: 7)
            #expect(f.read(incomplete, widget) == nil)
            let done = try f.content(phase: "done", mode: "full", kind: "donePlan", rev: 7, completed: 4)
            #expect(f.read(done, widget)?.basicKind == .donePlan)
        }
    }
}
