import Foundation
import Testing
@testable import HermesKit

/// Diagnostics logs follow the same per-build folder as the rest of the app's storage on the Mac,
/// so Release and Debug never append to one another's files; iOS keeps its app container.
@Suite("Storage layout diagnostics")
struct StorageLayoutDiagnosticsTests {
    private func layout(bundle: String?, isMac: Bool) -> StorageLayout {
        StorageLayout(
            applicationSupport: URL(fileURLWithPath: "/tmp/app-support", isDirectory: true),
            caches: URL(fileURLWithPath: "/tmp/caches", isDirectory: true),
            bundleIdentifier: bundle,
            isMac: isMac
        )
    }

    @Test func macBuildsKeepDiagnosticsInTheirOwnSupportFolder() {
        let releaseLog = layout(bundle: "site.timpcfan.hermesapp", isMac: true).diagnosticsFile("hangs.log")
        let debugLog = layout(bundle: "site.timpcfan.hermesapp.dev", isMac: true).diagnosticsFile("hangs.log")

        #expect(releaseLog.path(percentEncoded: false)
            == "/tmp/app-support/site.timpcfan.hermesapp/Diagnostics/hangs.log")
        #expect(debugLog.path(percentEncoded: false)
            == "/tmp/app-support/site.timpcfan.hermesapp.dev/Diagnostics/hangs.log")
        #expect(releaseLog != debugLog)
    }

    @Test func iosDiagnosticsStayInTheAppContainer() {
        let first = layout(bundle: "site.timpcfan.hermesapp", isMac: false)
        let second = layout(bundle: "site.timpcfan.hermesapp.dev", isMac: false)
        let probe = first.diagnosticsFile("collapse-probe.log")

        #expect(probe.path(percentEncoded: false) == "/tmp/app-support/Diagnostics/collapse-probe.log")
        #expect(probe == second.diagnosticsFile("collapse-probe.log"))
        #expect(first.diagnosticsFile("hangs.log") == first.supportRoot.appending(path: "Diagnostics/hangs.log"))
    }
}
