import Foundation

/// Core rules View Agent uses to keep a sheet locked to one profile and to route its writes there
/// (`AGENT-DESIGN.md` §2 & §5.2).
public enum ViewAgentProfile {
    /// Resolves the profile a View Agent sheet locks when it opens: an explicit profile (trimmed)
    /// when one is given, else the profile the rail has selected.
    public static func locked(explicit: String?, selected: String) -> String {
        if let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return selected
    }
}

/// View Agent's Automation summary: Bot Mode lists per-profile routines, while a gateway-only
/// (legacy) connection has only the gateway's scheduled jobs (`docs/tasks.md` §5).
public enum ViewAgentAutomation {
    public enum Source: Equatable, Sendable {
        case routines
        case tasks
    }

    /// Which list View Agent loads for Automation.
    public static func source(hasRoster: Bool) -> Source {
        hasRoster ? .routines : .tasks
    }

    /// Runs the load for the chosen source. A gateway-only connection must load tasks; asking the
    /// absent roster for a backend client leaves the summary empty forever.
    @MainActor
    public static func load(
        hasRoster: Bool,
        loadRoutines: () async -> Void,
        loadTasks: () async -> Void
    ) async {
        switch source(hasRoster: hasRoster) {
        case .routines:
            await loadRoutines()
        case .tasks:
            await loadTasks()
        }
    }

    public enum Summary: Equatable, Sendable {
        case loading(isOnline: Bool)
        case none
        case active(active: Int, failing: Int)
    }

    /// The count summary for either list: loading shows only while there are no rows yet.
    public static func summary(active: Int, failing: Int, total: Int, isLoading: Bool, isOnline: Bool) -> Summary {
        if isLoading && total == 0 { return .loading(isOnline: isOnline) }
        if total == 0 { return .none }
        return .active(active: active, failing: failing)
    }
}

/// Where a View Agent → Skills "Use in Chat" attaches its skill. A profile shown in the rail is
/// selected first (the existing flow); a hidden profile keeps the rail's selection and uses its
/// own remembered chat or new-chat draft instead.
public enum ViewAgentSkillUse {
    public enum Destination: Equatable, Sendable {
        case rail(profile: String)
        case session(key: String)
        case draft(profile: String)
    }

    public static func destination(
        profile: String,
        home: String?,
        visibleProfiles: [String],
        remembered: ProfileSessionMemory.Entry?,
        sessionExists: (String) -> Bool
    ) -> Destination {
        let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = ProfileRows.profileName(trimmed.isEmpty ? nil : trimmed, home: home)
        if visibleProfiles.contains(name) { return .rail(profile: name) }
        if case .item(.session(let key)) = remembered, sessionExists(key) {
            return .session(key: key)
        }
        return .draft(profile: name)
    }
}
