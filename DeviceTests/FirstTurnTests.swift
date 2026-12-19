#if CLANKY_LIVE_UI_TEST && targetEnvironment(simulator)
import XCTest

final class FirstTurnTests: XCTestCase {
    @MainActor
    func testLicensesAreAvailableBeforeSetup() {
        let app = XCUIApplication()
        app.launchArguments = ["--live-ui-test"]
        app.launchEnvironment["CLANKY_LIVE_UI_TEST_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }

        let licenses = app.buttons["licenses-and-source"]
        guard licenses.waitForExistence(timeout: 10) else {
            return XCTFail("Missing Licenses and Source in Model settings")
        }
        licenses.tap()
        XCTAssertTrue(app.links["project-source"].waitForExistence(timeout: 5))
        app.buttons["GNU GPL version 2"].tap()
        XCTAssertTrue(app.staticTexts["license-text"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["license-text"].label.contains("Version 2, June 1991"))
    }

    @MainActor
    func testFamilyLinkShowsDestinationAndRequiresNewCredential() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--live-ui-test"]
        app.launchEnvironment["CLANKY_LIVE_UI_TEST_ID"] = UUID().uuidString
        app.launch()
        let link = try XCTUnwrap(URL(string: "clanky://setup?endpoint=https%3A%2F%2Ffamily.example%2Fv1&model=%20family-model%20"))
        app.open(link)
        XCTAssertTrue(app.staticTexts["https://family.example/v1"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["family-model"].exists)
        XCTAssertTrue(app.secureTextFields["api-key"].exists)
        XCTAssertFalse(app.buttons["save-settings"].isEnabled)
        app.secureTextFields["api-key"].tap()
        app.secureTextFields["api-key"].typeText("family-test-key")
        app.buttons["save-settings"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.allElementsBoundByIndex.contains { $0.label.contains("family.example") })
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(app.secureTextFields["api-key"].exists)
    }

    @MainActor
    func testClarificationFillsAnEditableReply() throws {
        continueAfterFailure = false
        let key = "clanky-loopback-acceptance-key"
        let model = "clanky-responses-fixture"
        let server = try LoopbackResponsesServer(key: key, model: model, exchanges: [
            .init(accept: { $0.hasPrompt("Plan dinner.") }, body: response([
                "type": "clarify", "question": "How many people?", "choices": ["Two", "Four"]
            ])),
            .init(accept: { $0.hasPrompt("Two adults") }, body: response([
                "type": "clarify", "question": "What would you like?"
            ])),
            .init(accept: { $0.hasPrompt("Soup") }, body: done("Soup for two adults.")),
        ])
        defer { server.stop() }
        let endpoint = try server.start()
        let app = XCUIApplication()
        app.launchArguments = ["--live-ui-test"]
        app.launchEnvironment["CLANKY_LIVE_UI_TEST_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }

        try configure(app, endpoint: endpoint, model: model, key: key)
        waitForLabel("Ready", on: app.staticTexts["turn-status"])
        let prompt = app.descendants(matching: .any)["prompt"]
        let answer = app.staticTexts["final-answer"]
        let two = app.buttons["Two"]
        submit("Plan dinner.", in: app)
        server.releaseFirstResponse()
        waitForLabel("How many people?", on: answer)
        XCTAssertFalse(app.staticTexts["turn-status"].exists)
        XCTAssertTrue(two.exists)
        XCTAssertTrue(app.buttons["Four"].exists)

        prompt.tap()
        prompt.typeText("3")
        XCTAssertFalse(two.exists)
        XCTAssertFalse(app.buttons["Four"].exists)
        XCTAssertEqual(prompt.value as? String, "3")
        prompt.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(two.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Four"].exists)

        two.tap()
        XCTAssertEqual(prompt.value as? String, "Two")
        XCTAssertFalse(two.exists)
        XCTAssertFalse(app.buttons["Four"].exists)
        prompt.typeText(" adults")
        XCTAssertEqual(prompt.value as? String, "Two adults")
        app.buttons["run"].tap()
        waitForLabel("What would you like?", on: answer)
        XCTAssertFalse(app.staticTexts["turn-status"].exists)
        XCTAssertFalse(two.exists)
        XCTAssertFalse(app.buttons["Four"].exists)
        XCTAssertTrue(app.staticTexts["How many people?"].exists)
        submit("Soup", in: app)
        waitForLabel("Soup for two adults.", on: answer)
        server.verifyExchanges()
    }

    @MainActor
    func testLiveResponsesRunsBashAndCancelsGuestProcesses() throws {
        continueAfterFailure = false
        let key = "clanky-loopback-acceptance-key"
        let model = "clanky-responses-fixture"
        let statePrompt = "Save and read guest state"
        let cancelPrompt = "Start guest child"
        let cleanupPrompt = "Verify guest cleanup"
        let stdout = "live state: /tmp/clanky live\nfirst\nsecond"
        let stderr = "live stderr"
        let stateSummary = "Live guest state verified."
        let cleanupSummary = "Live guest cleanup verified."

        let server = try LoopbackResponsesServer(key: key, model: model, exchanges: [
            .init(accept: { $0.hasPrompt(statePrompt) }, body: command("save", Self.saveState)),
            .init(accept: { $0.hasResult("save", stdout: "live state saved") }, body: command("read", Self.readState)),
            .init(accept: { $0.hasResult("read", stdout: stdout, stderr: stderr, exitCode: 7) },
                  body: done(stateSummary)),
            .init(accept: { $0.hasPrompt(cancelPrompt) }, body: command("start", Self.startChild)),
            .init(accept: { $0.hasPrompt(cleanupPrompt) }, body: command("cleanup", Self.checkCleanup)),
            .init(accept: { $0.hasResult("cleanup", stdout: "live parent and child stopped") },
                  body: done(cleanupSummary)),
            .init(accept: { $0.hasPrompt("Multiply") }, body: command("multiply", "printf %s $((765 * 43))")),
            .init(accept: { $0.hasResult("multiply", stdout: "32895") }, body: Data(), status: "400 Bad Request"),
            .init(accept: { $0.hasPrompt("Try again") }, body: done("Ready again.")),
        ])
        defer { server.stop() }
        let endpoint = try server.start()

        let app = XCUIApplication()
        app.launchArguments = ["--live-ui-test"]
        app.launchEnvironment["CLANKY_LIVE_UI_TEST_ID"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        let status = app.staticTexts["turn-status"]
        let robot = app.staticTexts["Waiting for model"]

        try configure(app, endpoint: endpoint, model: model, key: key)
        waitForLabel("Ready", on: status)
        submit(statePrompt, in: app)
        XCTAssertTrue(robot.waitForExistence(timeout: 7))
        XCTAssertTrue(app.buttons["cancel"].isEnabled)
        server.releaseFirstResponse()
        waitForLabel("Turn complete", on: status)
        XCTAssertFalse(robot.exists)
        XCTAssertFalse(app.staticTexts["stdout-0"].exists)
        app.buttons["developer-mode"].tap()
        waitForLabel("live state saved", on: app.staticTexts["stdout-0"])
        waitForLabel(stdout, on: app.staticTexts["stdout-1"])
        waitForLabel(stderr, on: app.staticTexts["stderr-1"])
        waitForLabel("Exit status 7", on: app.staticTexts["outcome-1"])
        waitForLabel(stateSummary, on: app.staticTexts["final-answer"])

        submit(cancelPrompt, in: app)
        XCTAssertTrue(app.staticTexts["active-command"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["active-command"].label.contains("sleep 120"))
        Thread.sleep(forTimeInterval: 1)
        app.buttons["cancel"].tap()
        waitForLabelStartingWith("Stopped", on: status)
        waitForLabel("live guest child started", on: app.staticTexts["stdout-0"])
        waitForLabel("Cancelled", on: app.staticTexts["outcome-0"])
        XCTAssertFalse(robot.exists)

        submit(cleanupPrompt, in: app)
        waitForLabel("Turn complete", on: status)
        waitForLabel("live parent and child stopped", on: app.staticTexts["stdout-0"])
        waitForLabel("Exit status 0", on: app.staticTexts["outcome-0"])
        waitForLabel(cleanupSummary, on: app.staticTexts["final-answer"])
        app.buttons["developer-mode"].tap()
        submit("Multiply", in: app)
        waitForLabel("Clanky couldn’t finish the reply. Last output:\n32895", on: app.staticTexts["final-answer"])
        XCTAssertFalse(app.staticTexts["stdout-0"].exists)
        XCTAssertFalse(app.textFields["endpoint"].exists)
        submit("Try again", in: app)
        waitForLabel("Ready again.", on: app.staticTexts["final-answer"])
        app.buttons["model-settings"].tap()
        app.buttons["privacy-policy"].tap()
        XCTAssertTrue(app.navigationBars["Privacy Policy"].waitForExistence(timeout: 5))
        app.navigationBars["Privacy Policy"].buttons["BackButton"].tap()
        app.buttons["stop-sharing"].tap()
        waitForLabelStartingWith("Sharing is off.", on: status)
        let prompt = app.descendants(matching: .any)["prompt"]
        prompt.tap()
        prompt.typeText("Stay offline")
        XCTAssertFalse(app.buttons["run"].isEnabled)
        app.buttons["model-settings"].tap()
        app.buttons["save-settings"].tap()
        let resume = app.alerts.buttons.matching(identifier: "approve-sharing").firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.tap()
        waitForLabel("Ready", on: status)
        XCTAssertTrue(app.buttons["run"].isEnabled)
        server.verifyExchanges()
    }

    @MainActor
    private func configure(_ app: XCUIApplication, endpoint: String, model: String, key: String) throws {
        let address = app.textFields["endpoint"]
        XCTAssertTrue(address.waitForExistence(timeout: 15))
        address.tap()
        let current = try XCTUnwrap(address.value as? String)
        address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + endpoint)
        let modelID = app.textFields["model-id"]
        modelID.tap()
        modelID.typeText(model)
        let apiKey = app.secureTextFields["api-key"]
        apiKey.tap()
        apiKey.typeText(key)
        let save = app.buttons["save-settings"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        save.tap()
        let approve = app.alerts.buttons.matching(identifier: "approve-sharing").firstMatch
        XCTAssertTrue(approve.waitForExistence(timeout: 5))
        approve.tap()
        let skipPasswordSave = app.buttons["Not Now"]
        if skipPasswordSave.waitForExistence(timeout: 8) {
            XCTAssertTrue(skipPasswordSave.wait(for: \.isHittable, toEqual: true, timeout: 5))
            skipPasswordSave.tap()
            XCTAssertTrue(skipPasswordSave.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    private func submit(_ text: String, in app: XCUIApplication) {
        let prompt = app.descendants(matching: .any)["prompt"]
        prompt.tap()
        prompt.typeText(text)
        app.buttons["run"].tap()
    }

    @MainActor
    private func waitForLabel(_ value: String, on element: XCUIElement) {
        waitForLabel(matching: NSPredicate(format: "label == %@", value), on: element, expected: value)
    }

    @MainActor
    private func waitForLabelStartingWith(_ value: String, on element: XCUIElement) {
        waitForLabel(matching: NSPredicate(format: "label BEGINSWITH %@", value), on: element, expected: value)
    }

    @MainActor
    private func waitForLabel(matching predicate: NSPredicate, on element: XCUIElement, expected: String) {
        let match = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 15), .completed, "Expected \(expected)")
    }

    private func command(_ id: String, _ script: String) throws -> Data {
        let arguments = try JSONSerialization.data(withJSONObject: ["command": script, "workdir": NSNull()])
        return try JSONSerialization.data(withJSONObject: ["output": [[
            "type": "function_call", "name": "bash", "call_id": id,
            "arguments": String(decoding: arguments, as: UTF8.self),
        ]]])
    }

    private func done(_ summary: String) throws -> Data {
        let turn: [String: Any] = [
            "type": "done", "summary": summary, "known_risks": [],
            "verification": ["status": "verified", "checks": [[
                "command": "Read the guest tool result", "outcome": "passed",
                "evidence": "The tool result contained the expected exit status and output.",
            ]]],
        ]
        return try response(turn)
    }

    private func response(_ turn: [String: Any]) throws -> Data {
        let text = try JSONSerialization.data(withJSONObject: ["turn": turn])
        return try JSONSerialization.data(withJSONObject: ["output": [[
            "type": "message", "role": "assistant",
            "content": [["type": "output_text", "text": String(decoding: text, as: UTF8.self)]],
        ]]])
    }

    private static let saveState = """
        /bin/busybox mkdir -p '/tmp/clanky live' && cd '/tmp/clanky live' || exit 8
        export CLANKY_LIVE_FIXTURE=$'first\\nsecond'
        printf 'live state saved'
        """

    private static let readState = """
        [[ $PWD == '/tmp/clanky live' && $CLANKY_LIVE_FIXTURE == $'first\\nsecond' ]] || exit 8
        forbidden=$(printf '%s%s' clanky-loopback- acceptance-key)
        [[ $(export -p) != *"$forbidden"* ]] || exit 9
        printf 'live state: %s\\n%s' "$PWD" "$CLANKY_LIVE_FIXTURE"
        printf 'live stderr' >&2
        exit 7
        """

    private static let startChild = """
        /bin/busybox sleep 120 &
        child=$!
        kill -0 "$child" || exit 8
        printf '%s %s\\n' "$$" "$child" >/tmp/clanky-live-child.pid
        printf 'live guest child started'
        wait "$child"
        """

    private static let checkCleanup = """
        read -r parent child </tmp/clanky-live-child.pid || exit 8
        if kill -0 "$parent" 2>/dev/null || kill -0 "$child" 2>/dev/null; then
            printf 'a guest process still runs' >&2
            exit 9
        fi
        printf 'live parent and child stopped'
        """
}
#endif
