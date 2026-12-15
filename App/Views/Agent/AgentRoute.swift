import Foundation
import HermesKit

/// Destinations pushed from View Agent's Layer 1 Overview into Layer 2 (`AGENT-DESIGN.md` §1.3).
enum AgentRoute: Hashable {
    case identity
    case instructions
    case voice
    case memory
    case connectedApps
    case skills
    case builtInTools
    case plugins
    case websiteLogins
    case browser
    case routines(focus: String? = nil)
}

/// Identifies a View Agent sheet presentation, capturing the target profile and optional initial
/// subpage (e.g. `Edit Bot…` -> `.identity`, `Routines…` -> `.routines()`).
struct AgentSheetTarget: Identifiable, Hashable {
    let profile: String
    var initialRoute: AgentRoute?

    var id: String {
        "\(profile)#\(initialRoute.map { String(describing: $0) } ?? "overview")"
    }

    /// Resolves the immutable profile to lock when View Agent opens.
    ///
    /// Once View Agent is open, its target profile stays fixed even if the rail switches in the
    /// background, preventing edits from landing on a different agent (`AGENT-DESIGN.md` §5.2).
    @MainActor
    static func resolveLockedProfile(explicit: String?, workspace: BotWorkspace) -> String {
        ViewAgentProfile.locked(
            explicit: explicit,
            selected: workspace.lockedAgentProfile() ?? workspace.selectedProfile
        )
    }
}
