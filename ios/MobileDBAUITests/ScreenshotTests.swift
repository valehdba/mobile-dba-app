import XCTest

/// Drives the app against the demo lab (backend/scripts/demo_lab.py: a PostgreSQL primary + standby with realistic trouble) and
/// saves the README screenshots. The two servers are added through the app's own add-database form, exactly as a user would.
/// Needs (TEST_RUNNER_* env vars): DEMO_HOST, DEMO_PRIMARY_PORT, DEMO_STANDBY_PORT, SCREENSHOT_DIR. See scripts/take_screenshots.sh.
final class ScreenshotTests: DirectUITestCase {
    private func settle(_ seconds: TimeInterval = 1.5) { Thread.sleep(forTimeInterval: seconds) }

    private func addDatabase(name: String, port: String, allowKill: Bool) throws {
        let host = try XCTUnwrap(env["DEMO_HOST"], "set TEST_RUNNER_DEMO_HOST")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: name, host: host, port: port, database: "postgres", user: "postgres", password: "demo")
        if allowKill {
            let toggle = app.switches["dbAllowKillToggle"]
            for _ in 0 ..< 3 where !toggle.isHittable { app.swipeUp() }
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()  // the switch sits at the row's right edge
        }
        for _ in 0 ..< 4 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-\(name)"), 10, "saved database not listed in settings")
    }

    func testCaptureScreenshots() throws {
        let primaryPort = try XCTUnwrap(env["DEMO_PRIMARY_PORT"], "set TEST_RUNNER_DEMO_PRIMARY_PORT")
        let standbyPort = try XCTUnwrap(env["DEMO_STANDBY_PORT"], "set TEST_RUNNER_DEMO_STANDBY_PORT")
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        try addDatabase(name: "Demo primary", port: primaryPort, allowKill: true)
        try addDatabase(name: "Demo standby", port: standbyPort, allowKill: false)
        settle()
        shot("14-settings")  // the databases kept on the phone
        app.buttons["settingsDoneButton"].tap()

        // 1. Databases list
        let primary = app.staticTexts["Demo primary"]
        require(primary, 20, "databases did not load")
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
