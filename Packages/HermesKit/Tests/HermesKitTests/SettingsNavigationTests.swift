import Testing
@testable import HermesKit

/// Settings opening Apps and Tools from Skills and plugin links (`docs/connections.md` §2, §5).
@Suite("Settings navigation")
struct SettingsNavigationTests {
    @Test func aPluginLinkOpensAppsAndToolsAndKeepsTheNameForTheReview() {
        var request = SettingsOpenRequest()
        request.openPluginInstall("xcode")
        #expect(request.revision == 1)
        #expect(request.wantsAppsAndTools)
        #expect(request.pluginInstallRequest == "xcode")

        // Settings takes the destination; the catalog name stays for Apps and Tools to resolve.
        request.takeAppsAndTools()
        #expect(!request.opensAppsAndTools)
        #expect(request.pluginInstallRequest == "xcode")

        request.consumePluginInstall("xcode")
        #expect(request.pluginInstallRequest == nil)
        #expect(!request.wantsAppsAndTools)
    }

    @Test func skillsOpensAppsAndToolsOnce() {
        var request = SettingsOpenRequest()
        request.openAppsAndTools()
        #expect(request.wantsAppsAndTools)
        request.takeAppsAndTools()
        #expect(!request.wantsAppsAndTools)
        #expect(request.revision == 1)
    }

    @Test func aNewerLinkReplacesAnOlderName() {
        var request = SettingsOpenRequest()
        request.openPluginInstall("xcode")
        request.openPluginInstall("github")
        #expect(request.revision == 2)
        #expect(request.pluginInstallRequest == "github")
        request.consumePluginInstall("xcode")
        #expect(request.pluginInstallRequest == "github")
        #expect(request.wantsAppsAndTools)
    }

    @Test func aPendingLinkDoesNotAskSettingsToOpenAgainWhileItResolves() {
        var request = SettingsOpenRequest()
        request.openPluginInstall("xcode")
        let opened = request.takeAppsAndTools(workspaceAvailable: true)
        #expect(opened)
        #expect(!request.wantsAppsAndTools)
        #expect(request.pluginInstallRequest == "xcode")

        // Backing out or closing Settings has no navigation request to reopen the page with
        // while Apps and Tools resolves the link.
        let reopened = request.takeAppsAndTools(workspaceAvailable: true)
        #expect(!reopened)
        #expect(request.pluginInstallRequest == "xcode")
    }

    @Test func cancellingAppsAndToolsConsumesTheLink() {
        var request = SettingsOpenRequest()
        request.openPluginInstall("xcode")
        let opened = request.takeAppsAndTools(workspaceAvailable: true)
        #expect(opened)

        // The page's task ends early (Back, another pane, closing Settings): its defer consumes
        // the name so a later Settings open doesn't jump to Apps and Tools.
        request.consumePluginInstall("xcode")
        #expect(request.pluginInstallRequest == nil)
        #expect(!request.wantsAppsAndTools)
        let reopened = request.takeAppsAndTools(workspaceAvailable: true)
        #expect(!reopened)

        // A later link still opens the page and resolves its own name.
        request.openPluginInstall("github")
        #expect(request.wantsAppsAndTools)
        let openedAgain = request.takeAppsAndTools(workspaceAvailable: true)
        #expect(openedAgain)
        #expect(request.pluginInstallRequest == "github")

        // Consuming a link before Settings takes it (the Mac hands it to its window) leaves no
        // navigation request behind.
        request.openPluginInstall("slack")
        request.consumePluginInstall("slack")
        #expect(!request.wantsAppsAndTools)
        #expect(request.pluginInstallRequest == nil)
    }

    @Test func withoutAWorkspaceRequestsDoNotOpenAnEmptyPageOrLinger() {
        var request = SettingsOpenRequest()
        request.openPluginInstall("xcode")
        let opened = request.takeAppsAndTools(workspaceAvailable: false)
        #expect(!opened)
        #expect(!request.wantsAppsAndTools)
        #expect(request.pluginInstallRequest == nil)
        let reopened = request.takeAppsAndTools(workspaceAvailable: true)
        #expect(!reopened)

        // Skills' Tools and Apps row doesn't push the empty page either.
        request.openAppsAndTools()
        let skillsOpened = request.takeAppsAndTools(workspaceAvailable: false)
        #expect(!skillsOpened)
        #expect(!request.wantsAppsAndTools)
    }
}
