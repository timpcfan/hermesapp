import Foundation

/// Sends a gateway TTS warm lease's changes in the order they were asked for
/// (`POST /api/audio/tts-lease`, `docs/voice.md` §3, §4.1).
///
/// A stop asks for `active: false` and is followed by a new reading or call asking `true`. Sent
/// as independent tasks, the slower `false` can land after the new `true` and cool the voice
/// down mid-reply. One queue for every lease keeps the latest state the one the gateway ends on,
/// even across a call that ends as the next one starts.
@MainActor
public final class TTSWarmLease {
    public typealias Send = @Sendable (_ lease: String, _ active: Bool, _ profile: String?) async -> Void

    private struct Request {
        var lease: String
        var active: Bool
        var profile: String?
        var send: Send
    }

    public static let shared = TTSWarmLease()

    private var requests: [Request] = []
    private var sending = false

    public init() {}

    /// Queues the change behind the ones asked for before it. The sender is the gateway call, so
    /// a caller that has gone away doesn't hold up the queue any longer than its request does.
    public func set(_ lease: String, active: Bool, profile: String?, send: @escaping Send) {
        requests.append(Request(lease: lease, active: active, profile: profile, send: send))
        guard !sending else { return }
        sending = true
        Task { await drain() }
    }

    private func drain() async {
        while !requests.isEmpty {
            let request = requests.removeFirst()
            await request.send(request.lease, request.active, request.profile)
        }
        sending = false
    }
}
