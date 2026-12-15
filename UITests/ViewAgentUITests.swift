import XCTest

/// View Agent (`AGENT-DESIGN.md`): Overview opens from the chat header/footer, its Layer 2 pages
/// push, and Automation reads the gateway's jobs when Bot Mode is absent. Start the mocks first:
/// `python3 -I Tools/mock-hermes/backend.py --port 19119 --gateway-port 18642`.
final class ViewAgentUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testOverviewRowsOpenSkillsAndRoutines() {
        let app = launch()
        openViewAgent(in: app)

        let skills = app.descendants(matching: .any).matching(identifier: "agent.row.Skills").firstMatch
        XCTAssertTrue(skills.waitForExistence(timeout: 60), "no Skills row in View Agent")
        let routines = app.descendants(matching: .any).matching(identifier: "agent.row.Routines").firstMatch
        XCTAssertTrue(routines.waitForExistence(timeout: 5), "no Routines row in View Agent")

        skills.tap()
        XCTAssertTrue(app.navigationBars["Skills"].waitForExistence(timeout: 15), "Skills didn't push")
        let back = app.navigationBars["Skills"].buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5), "no back button")
        back.tap()
        XCTAssertTrue(routines.waitForExistence(timeout: 10), "Skills didn't return to Overview")

        routines.tap()
        XCTAssertTrue(app.navigationBars["Routines"].waitForExistence(timeout: 15), "Routines didn't push")
    }

    @MainActor
    func testAutomationUsesGatewayJobsWithoutBotMode() {
        let app = launch(botMode: false)
        openViewAgent(in: app)

        // The mock gateway lists one scheduled job and one paused job: the legacy Automation row
        // must load them instead of staying empty.
        let summary = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS '1 active'")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 60), "Routines stayed empty without Bot Mode")
    }

    // MARK: Helpers

    @MainActor
    private func openViewAgent(in app: XCUIApplication) {
        let identifier = UIDevice.current.userInterfaceIdiom == .phone
            ? "chat.header.viewAgent" : "sidebar.footer.agent"
        let entry = app.buttons[identifier].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 60), "no View Agent entry")
        entry.tap()
    }

    @MainActor
    private func launch(botMode: Bool = true) -> XCUIApplication {
        let bundle = Bundle(for: ViewAgentUITests.self)
        func setting(_ key: String, _ fallback: String) -> String {
            (bundle.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        }
        let app = XCUIApplication()
        app.launchArguments = [
            "-HERMES_BOOTSTRAP_URL", setting("HermesMockGateway", "http://127.0.0.1:18642"),
            "-HERMES_BOOTSTRAP_KEY", "dev-key-0123456789abcdef",
            "-HERMES_BOOTSTRAP_BACKEND", botMode ? setting("HermesMockBackend", "http://127.0.0.1:19119") : "none",
            "-HERMES_TIPS", "hide", "-HERMES_WHATS_NEW", "NO", "-push.primeDeclines", "2",
            "-welcome.checklist.hidden", "YES",
        ]
        app.launch()
        // The ask to install the app's plugin, on a fresh install.
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 5) { notNow.tap() }
        return app
    }
}
