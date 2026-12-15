import Foundation

/// The gateway's warm-up lease for Talk (`tts-lease` `app:talk`, `docs/voice.md` §4.1): one call
/// owns it at a time. A call that ended never clears a newer call's lease, and requests are sent
/// in order so a late activation can't outlive the deactivation that followed it.
@MainActor
public final class TalkTTsLease {
    public typealias Send = @MainActor (_ active: Bool, _ profile: String?) async -> Void

    private struct Request {
        var active: Bool
        var profile: String?
        var send: Send
    }

    public static let shared = TalkTTsLease()

    private var owner: UUID?
    private var last: (profile: String?, send: Send)?
    /// Calls that ended: a start still arriving late for one of them can't take the lease again.
    private var retired: Set<UUID> = []
    private var requested: Request?
    private var sending = false

    public init() {}

    public func activate(owner: UUID, profile: String?, send: @escaping Send) {
        guard !retired.contains(owner) else { return }
        self.owner = owner
        last = (profile, send)
        requested = Request(active: true, profile: profile, send: send)
        pump()
    }

    public func deactivate(owner: UUID) {
        retired.insert(owner)
        guard self.owner == owner else { return }
        self.owner = nil
        guard let last else { return }
        self.last = nil
        requested = Request(active: false, profile: last.profile, send: last.send)
        pump()
    }

    private func pump() {
        guard !sending, let next = requested else { return }
        requested = nil
        sending = true
        Task { @MainActor [weak self] in
            await next.send(next.active, next.profile)
            guard let self else { return }
            self.sending = false
            self.pump()
        }
    }
}
