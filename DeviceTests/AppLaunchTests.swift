#if CLANKY_SYNTHETIC && targetEnvironment(simulator)
import XCTest

final class AppLaunchTests: XCTestCase {
    @MainActor
    func testSimulatorRequiresExplicitLaunchArgument() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Model setup is unavailable."].exists)
        XCTAssertFalse(app.buttons["Run"].exists)
    }

    @MainActor
    func testBareRootfsReportsMissingBash() {
        let app = XCUIApplication()
        app.launchArguments = ["--synthetic-simulator"]
        app.launch()
        let status = app.staticTexts["turn-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        waitForLabel("Guest setup failed. Guest launch failed (-2).", on: status)
        XCTAssertFalse(app.buttons["Run"].isEnabled)
    }

    @MainActor
    func testGuestStateOutputAndModelAnimation() {
        let app = launchReadyApp()
        let robot = app.staticTexts["Waiting for model"]
        XCTAssertFalse(robot.exists)
        app.buttons["Run"].tap()
        XCTAssertTrue(app.buttons["Cancel"].isEnabled)
        XCTAssertTrue(robot.waitForExistence(timeout: 5))
        waitForLabel("Guest state verified.", on: app.staticTexts["turn-status"])
        XCTAssertFalse(robot.exists)
        XCTAssertFalse(app.staticTexts["active-command"].exists)
        XCTAssertTrue(app.staticTexts["command-0"].label.contains("export CLANKY_FIXTURE"))
        XCTAssertTrue(app.staticTexts["command-1"].label.contains("exit 7"))
        XCTAssertEqual(app.staticTexts["stdout-0"].label, "state saved")
        XCTAssertEqual(app.staticTexts["stdout-1"].label, "guest stdout: /tmp/clanky state\nfirst\nsecond")
        XCTAssertEqual(app.staticTexts["stderr-1"].label, "guest stderr")
        XCTAssertEqual(app.staticTexts["outcome-1"].label, "Exit status 7")
        XCTAssertFalse(app.buttons["Cancel"].isEnabled)
    }

    @MainActor
    func testCancelStopsGuestParentAndChildAndNextTurnRuns() {
        let app = launchReadyApp()
        select("Start guest child", in: app)
        app.buttons["Run"].tap()
        let status = app.staticTexts["turn-status"]
        waitForLabel("Running guest command", on: status)

        XCTAssertTrue(app.staticTexts["active-command"].label.contains("sleep 120"))

        // The shell writes both live PIDs before it blocks. The follow-up requires that file.
        Thread.sleep(forTimeInterval: 1)
        app.buttons["Cancel"].tap()
        waitForLabel("Turn cancelled", on: status)
        XCTAssertFalse(app.staticTexts["active-command"].exists)
        XCTAssertTrue(app.staticTexts["command-0"].label.contains("sleep 120"))
        XCTAssertEqual(app.staticTexts["stdout-0"].label, "guest child started")
        XCTAssertEqual(app.staticTexts["outcome-0"].label, "Cancelled")

        select("Check guest cleanup", in: app)
        app.buttons["Run"].tap()
        waitForLabel("Guest cleanup verified.", on: status)
        XCTAssertEqual(app.staticTexts["stdout-0"].label, "guest parent and child stopped")
        XCTAssertEqual(app.staticTexts["outcome-0"].label, "Exit status 0")
    }

    @MainActor
    func testUnsupportedPromptShowsOfflineLimit() {
        let app = launchReadyApp()
        let status = app.staticTexts["turn-status"]
        let prompt = app.textFields["prompt"]
        prompt.tap()
        prompt.typeText(" \n")
        waitForLabel("Guest state verified.", on: status)
        prompt.tap()
        prompt.typeText(" please\n")
        waitForLabel("The offline model supports the example prompts. Choose one to run.",
                     on: app.staticTexts["turn-status"])
        XCTAssertEqual(app.staticTexts["stdout-0"].label, "state saved")
        XCTAssertTrue(app.buttons["Run"].isEnabled)
    }

    @MainActor
    func testCancelDuringModelWaitStopsAnimation() {
        let app = launchReadyApp()
        app.buttons["Run"].tap()
        let robot = app.staticTexts["Waiting for model"]
        XCTAssertTrue(robot.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        waitForLabel("Turn cancelled", on: app.staticTexts["turn-status"])
        XCTAssertFalse(robot.exists)
        XCTAssertFalse(app.staticTexts["stdout-0"].exists)
    }

    @MainActor
    private func launchReadyApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--synthetic-simulator"]
        app.launch()
        waitForLabel("Guest ready", on: app.staticTexts["turn-status"])
        return app
    }

    @MainActor
    private func select(_ scenario: String, in app: XCUIApplication) {
        app.buttons["scenario"].tap()
        app.buttons[scenario].tap()
    }

    @MainActor
    private func waitForLabel(_ text: String, on element: XCUIElement) {
        let matching = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [matching], timeout: 15), .completed, "Expected \(text)")
    }
}
#endif
