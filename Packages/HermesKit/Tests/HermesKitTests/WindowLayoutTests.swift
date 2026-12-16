import Testing
@testable import HermesKit

@Suite("Window layout")
struct WindowLayoutTests {
    private func layout(at width: Double) -> WindowLayout {
        var layout = WindowLayout()
        layout.resize(to: width)
        return layout
    }

    @Test func anUnmeasuredWindowCountsAsWide() {
        let layout = WindowLayout()
        #expect(!layout.isNarrow)
        #expect(layout.inspectorOverlays)
        #expect(layout.docksSidebar)
    }

    @Test func theSidebarStepsAsideBelowSevenHundred() {
        #expect(layout(at: 700).docksSidebar)
        #expect(!layout(at: 700).isNarrow)
        #expect(layout(at: 699).isNarrow)
        #expect(!layout(at: 699).docksSidebar)
        #expect(!layout(at: 480).showsSidebar)
    }

    @Test(arguments: [0.0, 480, 699, 700, 839, 840, 1000, 1399, 1400, 1600])
    func openingAndClosingTheInspectorPreservesTheSidebar(width: Double) {
        var layout = layout(at: width)
        let before = layout
        layout.inspectorChanged(open: true)
        #expect(layout.inspectorOverlays)
        #expect(layout.inspectorIsOpen)
        #expect(layout.docksSidebar == before.docksSidebar)
        #expect(layout.showsSidebar == before.showsSidebar)
        #expect(layout.personHidSidebar == before.personHidSidebar)
        layout.inspectorChanged(open: false)
        #expect(layout == before)
    }

    @Test func theButtonShowsTheSidebarOverANarrowWindow() {
        var layout = layout(at: 600)
        layout.toggleSidebar()
        #expect(layout.showsSidebarOver)
        #expect(layout.showsSidebar)
        #expect(!layout.docksSidebar)
        layout.toggleSidebar()
        #expect(!layout.showsSidebarOver)
    }

    @Test func pickingAChatPutsTheSidebarAway() {
        var layout = layout(at: 600)
        layout.toggleSidebar()
        layout.closeSidebarOver()
        #expect(!layout.showsSidebarOver)
    }

    @Test func growingBackPastTheCutoffDocksTheSidebar() {
        var layout = layout(at: 1000)
        layout.resize(to: 600)
        #expect(!layout.docksSidebar)
        layout.toggleSidebar()
        layout.resize(to: 701)
        // The sidebar over the chat goes; the one beside it comes back.
        #expect(!layout.showsSidebarOver)
        #expect(layout.docksSidebar)
    }

    @Test func aSidebarThePersonHidStaysHidden() {
        var layout = layout(at: 1000)
        layout.toggleSidebar()
        #expect(!layout.docksSidebar)
        layout.resize(to: 600)
        layout.resize(to: 1000)
        #expect(!layout.docksSidebar)
        #expect(!layout.showsSidebar)
        layout.toggleSidebar()
        #expect(layout.docksSidebar)
    }

    @Test func theSystemButtonCountsAsThePersonsChoice() {
        var layout = layout(at: 1000)
        layout.sidebarChanged(shown: false)
        #expect(layout.personHidSidebar)
        layout.resize(to: 600)
        layout.resize(to: 1000)
        #expect(!layout.docksSidebar)
        layout.sidebarChanged(shown: true)
        #expect(layout.docksSidebar)
    }

    @Test func aNarrowWindowIgnoresTheSplitViewsOwnReports() {
        var layout = layout(at: 600)
        // The split view hiding its sidebar as the window narrows is not the person's choice.
        layout.sidebarChanged(shown: false)
        layout.resize(to: 1000)
        #expect(layout.docksSidebar)
    }

    @Test func aReportThatMatchesChangesNothing() {
        var layout = layout(at: 1000)
        layout.sidebarChanged(shown: true)
        #expect(!layout.personHidSidebar)
    }

    @Test func closingTheInspectorLeavesASidebarThePersonHidHidden() {
        var layout = layout(at: 1000)
        layout.toggleSidebar()
        layout.inspectorChanged(open: true)
        #expect(!layout.showsSidebar)
        layout.inspectorChanged(open: false)
        #expect(!layout.docksSidebar)
    }

    @Test(arguments: [true, false])
    func resizingWithTheInspectorOpenKeepsTheSameSidebarAsChatAlone(hidden: Bool) {
        var chat = WindowLayout()
        if hidden { chat.toggleSidebar() }
        var withInspector = chat
        withInspector.inspectorChanged(open: true)
        for width in [1440.0, 1399, 840, 839, 700, 600, 900, 1400] {
            chat.resize(to: width)
            withInspector.resize(to: width)
            #expect(withInspector.inspectorOverlays)
            #expect(withInspector.docksSidebar == chat.docksSidebar)
            #expect(withInspector.showsSidebar == chat.showsSidebar)
        }
        withInspector.inspectorChanged(open: false)
        #expect(withInspector == chat)
    }

    @Test func closingTheInspectorKeepsThePersonsLatestSidebarChoice() {
        var layout = layout(at: 1000)
        layout.inspectorChanged(open: true)
        layout.toggleSidebar()
        layout.inspectorChanged(open: false)
        #expect(layout.personHidSidebar)
        #expect(!layout.showsSidebar)

        layout.inspectorChanged(open: true)
        layout.sidebarChanged(shown: true)
        layout.resize(to: 900)
        layout.inspectorChanged(open: false)
        #expect(layout.docksSidebar)
    }

    @Test func theInspectorOverTheChatPutsTheSidebarOverItAway() {
        var layout = layout(at: 600)
        layout.toggleSidebar()
        layout.inspectorChanged(open: true)
        #expect(!layout.showsSidebarOver)
    }
}
