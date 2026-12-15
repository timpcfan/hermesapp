import Foundation
import Testing
@testable import HermesKit

/// Core rules View Agent relies on: locking a sheet to one profile, choosing the Automation
/// source on Bot Mode and gateway-only connections, and keeping a hidden profile's "Use in Chat"
/// in that profile.
@Suite("View Agent core")
struct ViewAgentCoreTests {
    @Test func profileLocksAnExplicitHiddenProfile() {
        #expect(ViewAgentProfile.locked(explicit: "researcher", selected: "default") == "researcher")
        #expect(ViewAgentProfile.locked(explicit: "  researcher  ", selected: "default") == "researcher")
    }

    @Test func blankExplicitProfileFallsBackToSelected() {
        #expect(ViewAgentProfile.locked(explicit: nil, selected: "researcher") == "researcher")
        #expect(ViewAgentProfile.locked(explicit: "", selected: "researcher") == "researcher")
        #expect(ViewAgentProfile.locked(explicit: "   ", selected: "researcher") == "researcher")
    }

    @Test @MainActor func automationLoadsRoutinesWithRoster() async {
        var loaded: [String] = []
        await ViewAgentAutomation.load(
            hasRoster: true,
            loadRoutines: { loaded.append("routines") },
            loadTasks: { loaded.append("tasks") }
        )
        #expect(loaded == ["routines"])
    }

    @Test @MainActor func automationLoadsTasksWithoutRoster() async {
        var loaded: [String] = []
        await ViewAgentAutomation.load(
            hasRoster: false,
            loadRoutines: { loaded.append("routines") },
            loadTasks: { loaded.append("tasks") }
        )
        #expect(loaded == ["tasks"])
    }

    @Test func automationSummaryCoversLoadingEmptyAndCounts() {
        #expect(ViewAgentAutomation.summary(active: 0, failing: 0, total: 0, isLoading: true, isOnline: true) == .loading(isOnline: true))
        #expect(ViewAgentAutomation.summary(active: 0, failing: 0, total: 0, isLoading: true, isOnline: false) == .loading(isOnline: false))
        #expect(ViewAgentAutomation.summary(active: 0, failing: 0, total: 0, isLoading: false, isOnline: true) == .none)
        #expect(ViewAgentAutomation.summary(active: 1, failing: 1, total: 2, isLoading: false, isOnline: true) == .active(active: 1, failing: 1))
        #expect(ViewAgentAutomation.summary(active: 2, failing: 0, total: 2, isLoading: true, isOnline: true) == .active(active: 2, failing: 0))
    }

    @Test func visibleProfileUsesRailFlow() {
        let destination = ViewAgentSkillUse.destination(
            profile: "researcher",
            home: "default",
            visibleProfiles: ["default", "researcher"],
            remembered: .item(.session("p:researcher:existing")),
            sessionExists: { _ in true }
        )
        #expect(destination == .rail(profile: "researcher"))
    }

    @Test func hiddenProfileUsesItsRememberedSession() {
        let destination = ViewAgentSkillUse.destination(
            profile: "researcher",
            home: "default",
            visibleProfiles: ["default"],
            remembered: .item(.session("p:researcher:existing")),
            sessionExists: { $0 == "p:researcher:existing" }
        )
        #expect(destination == .session(key: "p:researcher:existing"))
    }

    @Test func hiddenProfileUsesItsOwnDraftWhenItsChatIsGone() {
        let destination = ViewAgentSkillUse.destination(
            profile: "researcher",
            home: "default",
            visibleProfiles: ["default"],
            remembered: .item(.session("p:researcher:gone")),
            sessionExists: { _ in false }
        )
        #expect(destination == .draft(profile: "researcher"))
    }

    @Test func hiddenProfileWithoutMemoryUsesItsOwnDraft() {
        let destination = ViewAgentSkillUse.destination(
            profile: "researcher",
            home: "default",
            visibleProfiles: ["default"],
            remembered: nil,
            sessionExists: { _ in false }
        )
        #expect(destination == .draft(profile: "researcher"))
    }

    @Test func homeProfileNameUsesRailFlow() {
        let destination = ViewAgentSkillUse.destination(
            profile: "studio",
            home: "studio",
            visibleProfiles: ["studio", "researcher"],
            remembered: nil,
            sessionExists: { _ in false }
        )
        #expect(destination == .rail(profile: "studio"))
    }
}
