import CryptoKit
import Foundation

/// Only these labels may be rendered without opening the encrypted state.
public enum ActivityProgressKind: String, Codable, Sendable {
    case work, search, read, write, build, test, think, done
    case inspectCode, runTests, fetchPage, editFile, planTasks, buildApp, donePlan
}

private struct ActivityField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(intValue: Int) { return nil }
    init(stringValue: String) { self.stringValue = stringValue }
}

extension Decoder {
    func hasActivityFields(_ fields: Set<String>) -> Bool {
        guard let container = try? container(keyedBy: ActivityField.self) else { return false }
        return Set(container.allKeys.map(\.stringValue)) == fields
    }
}

struct ActivityBasicProgress: Codable, Hashable, Sendable {
    let v: Int
    let mode: String
    let kind: ActivityProgressKind
    let at, start, rev, completed, total, others: Int
    let sig: String

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard decoder.hasActivityFields(["v", "mode", "kind", "at", "start", "rev", "completed", "total", "others", "sig"])
        else { throw PushCryptoError.malformed }
        v = try c.decode(Int.self, forKey: .v)
        mode = try c.decode(String.self, forKey: .mode)
        kind = try c.decode(ActivityProgressKind.self, forKey: .kind)
        at = try c.decode(Int.self, forKey: .at)
        start = try c.decode(Int.self, forKey: .start)
        rev = try c.decode(Int.self, forKey: .rev)
        completed = try c.decode(Int.self, forKey: .completed)
        total = try c.decode(Int.self, forKey: .total)
        others = try c.decode(Int.self, forKey: .others)
        sig = try c.decode(String.self, forKey: .sig)
        guard v == 1, mode == "balanced" || mode == "full",
              (1...4_102_444_800).contains(at), (0...at).contains(start),
              (1...2_147_483_647).contains(rev), (0...9999).contains(total),
              (0...total).contains(completed), (0...999).contains(others)
        else { throw PushCryptoError.malformed }
    }

    private var phase: TurnActivityState.Phase? {
        switch kind {
        case .work, .search, .read, .write, .build, .test, .think: .working
        case .done: .done
        case .inspectCode, .runTests, .fetchPage, .editFile, .planTasks, .buildApp:
            mode == "full" ? .working : nil
        case .donePlan:
            mode == "full" && completed == total && total > 0 ? .done : nil
        }
    }

    static func canonicalBase64(_ text: String, bytes: Int) -> Data? {
        guard let data = Data(base64Encoded: text), data.count == bytes,
              data.base64EncodedString() == text else { return nil }
        return data
    }

    func display(phase: TurnActivityState.Phase, sealed: PushEnvelope, nonce: UUID,
                 publicKey: Data, now: Date) -> TurnActivityState? {
        let updated = Date(timeIntervalSince1970: TimeInterval(at))
        guard self.phase == phase, (-60...900).contains(now.timeIntervalSince(updated)),
              sealed.v == 1, Self.canonicalBase64(sealed.epk, bytes: 32) != nil,
              let box = Data(base64Encoded: sealed.box), box.count > 28, box.base64EncodedString() == sealed.box,
              let signature = Self.canonicalBase64(sig, bytes: 64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return nil }
        let message = [
            "pilot-basic-v1", nonce.uuidString.lowercased(), phase.rawValue, mode, kind.rawValue,
            String(at), String(start), String(rev), String(completed), String(total), String(others),
            String(sealed.v), sealed.epk, sealed.box,
        ].joined(separator: "\n")
        guard key.isValidSignature(signature, for: Data(message.utf8)) else { return nil }

        var state = TurnActivityState(
            phase: phase, startedAt: start > 0 ? Date(timeIntervalSince1970: TimeInterval(start)) : nil,
            progress: total > 0 ? .init(done: completed, total: total) : nil,
            endedAt: phase == .done ? updated : nil, version: 2, openOnly: true, answerable: false,
            routeUncertain: true, otherCount: others, revision: rev, updatedAt: updated
        )
        state.basicKind = kind
        return state
    }
}
