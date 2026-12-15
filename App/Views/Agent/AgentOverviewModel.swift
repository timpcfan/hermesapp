import Foundation
import HermesKit
import Observation
import SwiftUI

/// Coordinator model for one locked `targetProfile` inside View Agent (`AGENT-DESIGN.md` §2 & §5.2).
///
/// Created once per locked profile (or recreated if the user explicitly picks another agent in the
/// Overview header switcher). It never tracks `workspace.selectedProfile` in the background, so
/// switching the rail while View Agent is open cannot drift writes to another agent.
@MainActor
@Observable
final class AgentOverviewModel {
    /// An actionable alert rendered in Overview's conditional `Needs your attention` section
    /// (`AGENT-DESIGN.md` §2.2).
    struct AttentionItem: Identifiable, Hashable {
        enum Kind: Hashable {
            case missingProvider
            case failedRoutine(title: String)
            case capabilityIssue(route: AgentRoute)
        }

        let id: String
        let kind: Kind
        let title: String
        let detail: String
        let badge: String
        let isDanger: Bool
    }

    let workspace: BotWorkspace
    /// Immutable profile this model is bound to.
    let targetProfile: String

    // Per-agent sub-models (instantiated once and passed into Layer 2 subpages so summaries stay
    // live when returning to Overview).
    let memory: MemoryModel
    let voice: BotVoiceModel?
    let appsAndTools: AppsAndToolsModel
    let passwords: PasswordsModel
    let browser: BrowserSettingsModel
    let routines: RoutinesModel?
    let tasks: TasksModel

    // Instructions (SOUL.md) Phase 1 read-only state
    private(set) var soulText: String?
    private(set) var hasLoadedSoul = false
    private(set) var soulError: String?

    // Per-profile skills state (loaded via BackendClient.skills(profile: targetProfile))
    private(set) var skills: [Skill] = []
    private(set) var hasLoadedSkills = false
    private(set) var isLoadingSkills = false
    private(set) var skillsError: String?
    private(set) var togglingSkills: Set<String> = []
    var skillActionError: String?

    private(set) var isLoadingOverview = false

    init(workspace: BotWorkspace, targetProfile: String) {
        self.workspace = workspace
        self.targetProfile = targetProfile

        // Bind MemoryModel explicitly to `targetProfile`. When `targetProfile` is the default/home
        // profile, `MemoryModel(workspace:profile:)` resolves to `.hermes` — which is the default
        // profile (a peer profile alongside other profiles, not a cross-profile global layer).
        self.memory = MemoryModel(workspace: workspace, profile: targetProfile)

        if let roster = workspace.roster {
            let title = roster.bot(named: targetProfile)?.title ?? targetProfile
            self.voice = BotVoiceModel(backend: roster.backendClient, profile: targetProfile, title: title)
            self.routines = RoutinesModel(roster: roster, botName: targetProfile)
        } else {
            self.voice = nil
            self.routines = nil
        }

        self.appsAndTools = AppsAndToolsModel(workspace: workspace, profile: targetProfile)
        self.passwords = PasswordsModel(workspace: workspace, profile: targetProfile)
        self.browser = BrowserSettingsModel(workspace: workspace, profile: targetProfile)
        self.tasks = TasksModel(profile: targetProfile)
    }

    // MARK: Identity & Status

    var roster: BotRoster? { workspace.roster }
    var bot: BotProfile? { roster?.bot(named: targetProfile) }
    var serverName: String { workspace.bot.name }

    var isDefaultProfile: Bool {
        bot?.isDefault == true || workspace.isHomeProfile(named: targetProfile)
    }

    var isOnline: Bool {
        if let roster { return roster.isConnected }
        return workspace.connection.isOnline
    }

    var title: String {
        if let bot, !bot.title.isEmpty { return bot.title }
        if isDefaultProfile { return "Hermes" }
        return targetProfile
    }

    var handle: String {
        bot?.mentionTag ?? (isDefaultProfile ? "hermes" : targetProfile)
    }

    var appearance: BotAppearance {
        if let roster, let bot { return roster.appearance(for: bot) }
        return BotAppearance(profile: targetProfile)
    }

    var canOpenBotChat: Bool {
        roster?.bot(named: targetProfile) != nil
    }

    // MARK: Loading

    func loadOverview() async {
        guard isOnline else { return }
        isLoadingOverview = true
        defer { isLoadingOverview = false }

        async let soulTask: Void = loadInstructions()
        async let voiceTask: Void = loadVoice()
        async let memoryTask: Void = memory.load(includingPending: true)
        async let appsTask: Void = appsAndTools.load()
        async let skillsTask: Void = loadSkills()
        async let passwordsTask: Void = passwords.load()
        async let browserTask: Void = browser.load()
        async let routinesTask: Void = loadRoutines()
        _ = await (soulTask, voiceTask, memoryTask, appsTask, skillsTask, passwordsTask, browserTask, routinesTask)
    }

    private func loadVoice() async {
        guard let voice else { return }
        await voice.load()
    }

    private func loadRoutines() async {
        await ViewAgentAutomation.load(
            hasRoster: roster != nil,
            loadRoutines: {
                if let routines { await routines.load() }
            },
            loadTasks: {
                await tasks.load(source: workspace.tasksSource(for: targetProfile))
            }
        )
    }

    /// Reads the profile's `SOUL.md` read-only via the dedicated profiles endpoint
    /// (`GET /api/profiles/{name}/soul`), which resolves the file inside `targetProfile`'s own
    /// directory. A relative `SOUL.md` through `/api/fs/read-text` would land on the gateway
    /// process's cwd — the launch profile — for every profile (issue #10).
    func loadInstructions() async {
        guard let backend = roster?.backendClient, roster?.isConnected == true else { return }
        do {
            let soul = try await backend.profileSoul(targetProfile)
            soulText = soul.exists ? soul.content : nil
            soulError = nil
            hasLoadedSoul = true
        } catch BackendClient.Failure.http(404, _) {
            // Unknown profile on an older gateway: the same settled-empty state as a missing file.
            soulText = nil
            soulError = nil
            hasLoadedSoul = true
        } catch {
            // Keep prior text if any; fall back gracefully when the endpoint isn't available.
            soulError = error.localizedDescription
            hasLoadedSoul = true
        }
    }

    /// Loads skills scoped strictly to `targetProfile` via `BackendClient.skills(profile:)`.
    func loadSkills() async {
        guard let backend = roster?.backendClient, roster?.isConnected == true else { return }
        isLoadingSkills = true
        defer { isLoadingSkills = false }
        do {
            skills = try await backend.skills(profile: targetProfile)
            skillsError = nil
            hasLoadedSkills = true
        } catch {
            skillsError = BotRoster.describe(error)
            hasLoadedSkills = true
        }
    }

    /// Toggles a single skill on or off for `targetProfile` (`PUT /api/skills/toggle`).
    func setSkillEnabled(_ skill: Skill, enabled: Bool) async {
        guard let backend = roster?.backendClient, roster?.isConnected == true else { return }
        guard !togglingSkills.contains(skill.name) else { return }
        togglingSkills.insert(skill.name)
        defer { togglingSkills.remove(skill.name) }

        let previous = skills
        if let idx = skills.firstIndex(where: { $0.name == skill.name }) {
            skills[idx].enabled = enabled
        }
        do {
            try await backend.setSkillEnabled(enabled, name: skill.name, profile: targetProfile)
        } catch {
            skills = previous
            skillActionError = BotRoster.describe(error)
        }
    }

    // MARK: Needs Your Attention (`AGENT-DESIGN.md` §2.2)

    var attentionItems: [AttentionItem] {
        guard isOnline else { return [] }
        var items: [AttentionItem] = []

        if let bot, bot.model == nil, workspace.modelOptions?.providers.isEmpty == true {
            items.append(AttentionItem(
                id: "missing-provider",
                kind: .missingProvider,
                title: String(localized: "AI Providers & Keys"),
                detail: String(localized: "No AI provider is set up. Add one in Hermes Web."),
                badge: String(localized: "Fix"),
                isDanger: false
            ))
        }

        if let failing = routines?.routines.first(where: \.hasFailed) {
            items.append(AttentionItem(
                id: "failed-routine-\(failing.id)",
                kind: .failedRoutine(title: failing.title),
                title: failing.title,
                detail: String(localized: "Failed on its last run."),
                badge: String(localized: "Failed"),
                isDanger: true
            ))
        }

        if let attentionApp = appsAndTools.apps.first(where: \.needsAttention) {
            items.append(AttentionItem(
                id: "app-\(attentionApp.id)",
                kind: .capabilityIssue(route: .connectedApps),
                title: attentionApp.name,
                detail: String(localized: "Needs reconnection or an API key to work."),
                badge: String(localized: "Set up"),
                isDanger: false
            ))
        } else if let failedServer = appsAndTools.servers.first(where: { $0.enabled && $0.status == .failed }) {
            items.append(AttentionItem(
                id: "mcp-\(failedServer.name)",
                kind: .capabilityIssue(route: .connectedApps),
                title: failedServer.name,
                detail: String(localized: "Needs reconnection or an API key to work."),
                badge: String(localized: "Set up"),
                isDanger: false
            ))
        } else if let missingKeyToolset = appsAndTools.toolsetsWithoutKeys.sorted().first {
            let label = BuiltInToolsetInfo.info(missingKeyToolset, gateway: serverName)?.title ?? missingKeyToolset
            items.append(AttentionItem(
                id: "toolset-\(missingKeyToolset)",
                kind: .capabilityIssue(route: .builtInTools),
                title: label,
                detail: String(localized: "Needs reconnection or an API key to work."),
                badge: String(localized: "Set up"),
                isDanger: false
            ))
        }

        return Array(items.prefix(3))
    }

    // MARK: Overview Row Summaries (`AGENT-DESIGN.md` §2.3)

    var identityValue: String { title }

    var instructionsValue: String {
        if let text = soulText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return String(localized: "\(text.count.formatted()) chars")
        }
        if let role = bot?.role, !role.isEmpty {
            return String(localized: "Custom")
        }
        if hasLoadedSoul { return String(localized: "Default") }
        return isOnline ? "…" : String(localized: "Offline")
    }

    var voiceValue: String {
        guard let voice else { return String(localized: "Unavailable") }
        guard !voice.isLoading else { return isOnline ? "…" : String(localized: "Offline") }
        return "\(voice.realtimeTitle) · \(voice.provider.title)"
    }

    var memoryValue: String {
        if memory.settings?.isOff == true { return String(localized: "Off") }
        if memory.list != nil { return memory.summary }
        return isOnline ? "…" : String(localized: "Offline")
    }

    var connectedAppsValue: String {
        guard appsAndTools.hasLoaded else { return isOnline ? "…" : String(localized: "Offline") }
        var parts: [String] = []
        if appsAndTools.appsAvailable {
            parts.append(appsAndTools.apps.count == 1
                         ? String(localized: "1 app")
                         : String(localized: "\(appsAndTools.apps.count) apps"))
        }
        parts.append("\(appsAndTools.servers.count) MCP")
        return parts.joined(separator: " · ")
    }

    var connectedAppsAttentionSubtitle: String? {
        if let app = appsAndTools.apps.first(where: \.needsAttention) {
            return String(localized: "\(app.name) needs reconnection")
        }
        if let server = appsAndTools.servers.first(where: { $0.enabled && $0.status == .failed }) {
            return String(localized: "\(server.name) needs reconnection")
        }
        return nil
    }

    var skillsValue: String {
        guard hasLoadedSkills else { return isOnline ? "…" : String(localized: "Offline") }
        guard !skills.isEmpty else { return String(localized: "None") }
        let enabledCount = skills.count { $0.enabled != false }
        return String(localized: "\(enabledCount) of \(skills.count) on")
    }

    var builtInToolsValue: String {
        guard appsAndTools.hasLoaded else { return isOnline ? "…" : String(localized: "Offline") }
        let enabledCount = BuiltInToolsetInfo.main.count { name in
            appsAndTools.toolsets.contains { $0.name == name && $0.enabled }
        }
        return String(localized: "\(enabledCount) on")
    }

    var builtInToolsAttentionSubtitle: String? {
        guard let name = appsAndTools.toolsetsWithoutKeys.sorted().first else { return nil }
        let label = BuiltInToolsetInfo.info(name, gateway: serverName)?.title ?? name
        return String(localized: "\(label) needs a key")
    }

    var pluginsValue: String {
        guard appsAndTools.hasLoaded else { return isOnline ? "…" : String(localized: "Offline") }
        let count = appsAndTools.installedPlugins.count
        return count == 0 ? String(localized: "None") : String(localized: "\(count) installed")
    }

    var websiteLoginsValue: String {
        guard passwords.hasLoaded else { return isOnline ? "…" : String(localized: "Offline") }
        return passwords.summary
    }

    var browserValue: String {
        guard browser.hasLoaded else { return isOnline ? "…" : String(localized: "Offline") }
        return browser.summary
    }

    var routinesValue: String {
        let summary: ViewAgentAutomation.Summary
        if let routines {
            let list = routines.routines
            summary = ViewAgentAutomation.summary(
                active: list.count { !$0.isPaused },
                failing: list.count { $0.hasFailed },
                total: list.count,
                isLoading: routines.phase == .loading,
                isOnline: isOnline
            )
        } else {
            let jobs = tasks.jobs
            summary = ViewAgentAutomation.summary(
                active: jobs.count { !$0.isPaused },
                failing: 0,
                total: jobs.count,
                isLoading: false,
                isOnline: isOnline
            )
        }
        switch summary {
        case .loading(let online):
            return online ? "…" : String(localized: "Offline")
        case .none:
            return String(localized: "None")
        case .active(let active, let failing):
            let base = active == 1 ? String(localized: "1 active") : String(localized: "\(active) active")
            if failing > 0 {
                return String(localized: "\(base) · \(failing) failing")
            }
            return base
        }
    }
}
