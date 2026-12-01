import XCTest

/// Drives the app against a running gateway and saves README screenshots.
/// Needs (passed as TEST_RUNNER_* env vars to xcodebuild): GATEWAY_URL, GATEWAY_TOKEN, SCREENSHOT_DIR,
/// and a target named "Demo primary" served by the gateway. See backend/scripts/demo_lab.py.
final class ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private let env = ProcessInfo.processInfo.environment

    override func setUpWithError() throws {
        continueAfterFailure = false
        let url = try XCTUnwrap(env["GATEWAY_URL"], "set TEST_RUNNER_GATEWAY_URL")
        let token = try XCTUnwrap(env["GATEWAY_TOKEN"], "set TEST_RUNNER_GATEWAY_TOKEN")
        app = XCUIApplication()
        app.launchArguments = ["-baseURL", url, "-debugToken", token, "-skipPush", "YES",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = env["SCREENSHOT_DIR"] {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    private func settle(_ seconds: TimeInterval = 1.5) { Thread.sleep(forTimeInterval: seconds) }

    /// Waits for an element; on failure saves a screenshot and the UI hierarchy first, so the cause is visible.
    private func require(_ element: XCUIElement, _ timeout: TimeInterval, _ message: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        guard !element.waitForExistence(timeout: timeout) else { return }
        shot("FAIL-" + message.replacingOccurrences(of: " ", with: "-"))
        if let dir = env["SCREENSHOT_DIR"] {
            try? app.debugDescription.write(toFile: dir + "/FAIL-hierarchy.txt", atomically: true, encoding: .utf8)
        }
        XCTFail(message, file: file, line: line)
    }

    func testCaptureScreenshots() throws {
        // 1. Databases list
        let primary = app.staticTexts["Demo primary"]
        require(primary, 20, "targets did not load")
        settle()
        shot("01-databases")

        // 2. Long-running sessions (the default tab)
        primary.tap()
        require(app.segmentedControls.buttons["Long"], 10, "element did not appear")
        require(app.staticTexts["etl_job"].firstMatch, 15, "no long-running sessions yet")  // needs the demo lab to age 60 s
        settle()
        shot("02-long-running")

        // 3. Blocking sessions: blockers first
        app.segmentedControls.buttons["Blocking"].tap()
        require(app.staticTexts["app_orders"].firstMatch, 15, "blocking list is empty")
        settle()
        shot("03-blocking")

        // 4. Lock tree
        app.segmentedControls.buttons["Tree"].tap()
        require(app.staticTexts["app_orders"].firstMatch, 15, "lock tree is empty")
        settle()
        shot("04-lock-tree")

        // 5. Session detail with the kill controls
        app.staticTexts["app_orders"].firstMatch.tap()  // the root blocker: the session you would terminate
        // The Action section sits below the fold and List builds off-screen rows lazily: scroll to it.
        for _ in 0 ..< 4 where !app.buttons["Dry run"].exists { app.swipeUp() }
        require(app.buttons["Dry run"], 10, "kill controls missing (operator + allow_kill)")
        settle(1)
        let script = app.staticTexts["killScript"]  // the exact SQL, readable and copyable before anything runs
        require(script, 10, "kill script is not shown")
        XCTAssertTrue(script.label.hasPrefix("SELECT pg_cancel_backend("), script.label)
        require(app.buttons["copyKillScriptButton"], 5, "copy script button missing")
        shot("05-session-detail")

        // 6. The confirmation before a real kill (cancelled: nothing is killed)
        app.buttons["Cancel query…"].tap()
        settle(1)
        shot("06-kill-confirm")
        if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap() } else { app.tap() }
        settle(1)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // 7. Wait events
        app.buttons["waitEventsButton"].tap()
        require(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Average active sessions'")).firstMatch, 20, "wait events did not load")
        settle(2)
        shot("07-wait-events")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // 8. Replication
        app.buttons["replicationButton"].tap()
        require(app.staticTexts["Replication slots"], 20, "replication did not load")
        settle(2)
        shot("08-replication")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // 9. Top SQL
        app.buttons["topSqlButton"].tap()
        require(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'orders_archive'")).firstMatch, 20,
                "top sql did not load")
        settle(2)
        shot("09-top-sql")

        // 10. Statement detail (the most expensive statement)
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'orders_archive'")).firstMatch.tap()
        require(app.staticTexts["Rows and I/O"], 10, "statement detail did not open")
        settle(1)
        shot("10-statement-detail")
    }
}
