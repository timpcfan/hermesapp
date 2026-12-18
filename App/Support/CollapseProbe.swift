import Foundation
import HermesKit
import os

/// Records every composer-collapse decision while `HERMES_COLLAPSE_PROBE` is set, so the real
/// per-frame sequence on a device can be read back with `devicectl device copy from`.
///
/// The collapse decision is driven by `onScrollGeometryChange`, which fires on every frame of the
/// bar's height animation. Unit tests feed a fixed distance and cannot see that sequence, so a
/// change that looks sound in the tests can still flip state every frame. This probe exists to
/// read what actually happens before touching the decision.
///
/// Each line carries every gate `decide` reads, not only the distances: a replay that models just
/// the distances drops `keyboardUp`, `settled` and the glide gate, and then reports flips that
/// never happened.
///
/// Off unless asked for: one file in Application Support, capped, nothing leaves the device.
nonisolated final class CollapseProbe: @unchecked Sendable {
    static let shared = CollapseProbe()
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "co.caffeinatedcode.hermes", category: "collapse-probe")

    /// `-HERMES_COLLAPSE_PROBE YES` on launch.
    static let isOn = UserDefaults.standard.bool(forKey: "HERMES_COLLAPSE_PROBE")
    /// Newest last, about 512 KB at most, so a long session cannot fill the container.
    private static let limit = 524_288
    private let writing = DispatchQueue(label: "co.caffeinatedcode.hermes.collapse-probe")

    /// Where the decisions are kept: this build's own Application Support folder on the Mac (the
    /// app's container on iOS).
    static var file: URL? {
        HermesStorage.layout.diagnosticsFile("collapse-probe.log")
    }

    /// One decision: every field `decide` reads, and what it answered. `callSite` says which of the
    /// several callers asked, so a per-frame caller can be told apart from a one-shot one.
    ///
    /// The gates are written as `key=value` pairs so a replay can read them back without knowing
    /// their order. `isWorking` is not a gate: it is recorded so a reply that is still streaming can
    /// be told apart from a finished one, since the room under the last row differs between them.
    func record(callSite: String, state: ComposerCollapse.State, isWorking: Bool, decided: Bool) {
        guard Self.isOn else { return }
        let raw = state.rawDistance ?? -9999
        let line = String(
            format: "%@ site=%@ was=%@ eff=%.4f delta=%.4f later=%@ elapsed=%@ "
                + "phone=%@ settled=%@ empty=%@ fills=%@ kb=%@ card=%@ listen=%@ dict=%@ glide=%@ user=%@ inter=%@ "
                + "raw=%.4f inset=%.4f cont=%.4f working=%@ -> %@",
            Date.now.formatted(.iso8601), callSite, state.isCollapsed ? "collapsed" : "expanded",
            state.effectiveDistance, state.collapseDelta,
            state.hasLaterRows ? "yes" : "no", state.scrollElapsedMs.map(String.init) ?? "nil",
            state.isPhoneCompact ? "1" : "0", state.settled ? "1" : "0",
            state.isEmpty ? "1" : "0", state.fillsScreen ? "1" : "0",
            state.keyboardUp ? "1" : "0", state.hasBlockingCard ? "1" : "0",
            state.isListening ? "1" : "0", state.isDictatingOrRecording ? "1" : "0",
            state.isLandingOrGliding ? "1" : "0", state.userExpanded ? "1" : "0",
            state.isInteracting ? "1" : "0",
            raw, state.inset, state.container,
            isWorking ? "1" : "0",
            decided ? "COLLAPSE" : "expand"
        )
        writing.async {
            Self.logger.notice("collapse-probe: \(line, privacy: .public)")
            guard let file = Self.file else { return }
            do {
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                var text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                text += line + "\n"
                if text.utf8.count > Self.limit {
                    text = String(text.suffix(Self.limit / 2))
                    // Keep from a line boundary so the first entry stays readable.
                    if let cut = text.firstIndex(of: "\n") { text = String(text[text.index(after: cut)...]) }
                }
                try text.write(to: file, atomically: true, encoding: .utf8)
            } catch let error as NSError {
                Self.logger.error("collapse-probe: couldn't keep the decision (\(error.domain, privacy: .public) \(error.code))")
            }
        }
    }
}
