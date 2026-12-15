import Foundation

/// An outside request for Settings to open a page (`docs/connections.md` §2, §5): the Skills
/// page's Tools and Apps row, or a `hermesapp://plugin/install?catalog=` link. Settings takes the
/// destination once; a plugin link's catalog name stays until Apps and Tools resolves it.
public struct SettingsOpenRequest: Equatable, Sendable {
    /// Bumped on every request, so an already-open Settings reacts to a new one.
    public private(set) var revision = 0
    /// Settings should show Apps and Tools (not yet taken by the Settings screen).
    public private(set) var opensAppsAndTools = false
    /// The catalog plugin a `plugin/install` link asked for, until Apps and Tools consumes it.
    public private(set) var pluginInstallRequest: String?

    public init() {}

    /// Settings still has to navigate to Apps and Tools. A link's name waiting for the page to
    /// resolve it doesn't ask Settings to open the page again.
    public var wantsAppsAndTools: Bool {
        opensAppsAndTools
    }

    public mutating func openAppsAndTools() {
        opensAppsAndTools = true
        revision += 1
    }

    public mutating func openPluginInstall(_ catalogName: String) {
        pluginInstallRequest = catalogName
        opensAppsAndTools = true
        revision += 1
    }

    /// Settings takes the Apps and Tools destination. Returns whether it should show the page.
    /// With a workspace the plugin link's name stays for that page to resolve and review: the
    /// link only opens the review, and nothing installs without the person's consent. Without a
    /// workspace there is no page to show, so the name is dropped rather than lingering for a
    /// later Settings open.
    @discardableResult
    public mutating func takeAppsAndTools(workspaceAvailable: Bool = true) -> Bool {
        guard wantsAppsAndTools else { return false }
        opensAppsAndTools = false
        guard workspaceAvailable else {
            pluginInstallRequest = nil
            return false
        }
        return true
    }

    /// Apps and Tools resolved the link it was asked to open, or left before resolving it.
    public mutating func consumePluginInstall(_ catalogName: String) {
        guard pluginInstallRequest == catalogName else { return }
        pluginInstallRequest = nil
        opensAppsAndTools = false
    }
}
