import XCTest

/// End to end through the real app UI: add a database from Settings (address, port, database, user, password),
/// test the connection, browse sessions and a live lock tree, check that kill is off by default, turn it on, terminate a real
/// session, and open Top SQL / wait events. Needs real databases and a pile-up held on them: run scripts/direct_e2e.sh.
final class DirectAccessTests: DirectUITestCase {
    /// The common journey, for one engine. `ids` are the pile-up's session ids (S1 root ... S4 a leaf waiting on S1).
    private func journey(kind: String, name: String, host: String, port: String, database: String, user: String, password: String,
                         leafId: String, topSqlFooter: String, expectsWaitEvents: Bool) {
        app.launch()

        // 1. nothing configured: the app says what to do
        require(app.staticTexts["No databases yet"], 20, "empty state missing")
        shot("direct-0-empty")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()

        // 2. fill in the form, and test the connection before saving
        fillForm(kind: kind, name: name, host: host, port: port, database: database, user: user, password: password)
        testConnection(expecting: "Connected to \(kind)")
        for _ in 0 ..< 3 { app.swipeUp() }  // the result is at the very bottom of the form
        shot("direct-\(kind.lowercased())-1c-test-ok")
        for _ in 0 ..< 4 where !app.segmentedControls["dbTypePicker"].isHittable { app.swipeDown() }  // stop at the top: one swipe too many would dismiss the sheet
        shot("direct-\(kind.lowercased())-1-form")
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts[name], 10, "saved database not listed in settings")
        shot("direct-\(kind.lowercased())-1b-settings-list")
        app.buttons["settingsDoneButton"].tap()

        // 3. the database is listed, and its live lock tree shows the pile-up
        require(app.staticTexts[name], 10, "the saved database is not in the list")
        app.staticTexts[name].tap()
        openTab("Tree")
        require(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '3 waiting'")).firstMatch, 30, "lock tree does not show the 3 waiting sessions")
        shot("direct-\(kind.lowercased())-2-lock-tree")

        // 4. kill is OFF by default: opening a session says so, and offers no kill controls
        require(any("treeRow-\(leafId)"), 10, "leaf session row missing")
        any("treeRow-\(leafId)").tap()
        let killOff = app.staticTexts["Cancel / terminate is turned off for this database. Turn it on in Settings > edit the database."]
        for _ in 0 ..< 5 where !killOff.exists { app.swipeUp() }  // it sits below the session details
        require(killOff, 10, "kill-off message missing")
        XCTAssertFalse(app.buttons["Dry run"].exists, "kill controls must not exist while kill is off")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // 5. Top SQL and wait events work straight from the database
        app.buttons["topSqlButton"].tap()
        let footer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", topSqlFooter)).firstMatch
        require(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'calls' OR label CONTAINS 'call'")).firstMatch, 30, "top SQL did not load")
        for _ in 0 ..< 6 where !footer.exists { app.swipeUp() }  // the source footer sits under the list
        require(footer, 10, "top SQL source footer missing")
        XCTAssertFalse(app.staticTexts["Top SQL unavailable"].exists, "top SQL reported unavailable")
        shot("direct-\(kind.lowercased())-3-top-sql")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        if expectsWaitEvents {
            app.buttons["waitEventsButton"].tap()
            require(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Average active sessions'")).firstMatch, 30, "wait events did not load")
            XCTAssertTrue(app.staticTexts["Lock"].waitForExistence(timeout: 5), "the pile-up's lock waits are not in the summary")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()  // back to the database list

        // 6. turn kill on for this database
        app.buttons["settingsButton"].tap()
        require(any("dbRow-\(name)"), 10, "database missing in settings")
        any("dbRow-\(name)").tap()
        require(any("dbAllowKillToggle"), 10, "edit form did not open")
        let toggle = app.switches["dbAllowKillToggle"]
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()  // the switch sits at the row's right edge
        XCTAssertEqual(toggle.value as? String, "1", "allow-kill toggle did not switch on")
        app.buttons["dbSaveButton"].tap()
        app.buttons["settingsDoneButton"].tap()

        // 7. terminate the leaf for real (Face ID is skipped in the Simulator by a debug switch)
        app.staticTexts[name].tap()
        openTab("Tree")
        require(any("treeRow-\(leafId)"), 20, "leaf session row missing")
        any("treeRow-\(leafId)").tap()
        scrollToKillControls()
        require(app.buttons["Dry run"], 10, "kill controls missing although kill is on")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Mode'")).firstMatch.tap()
        app.buttons["Terminate session"].tap()
        app.buttons["Terminate session…"].tap()
        let confirm = app.buttons["Terminate session on \(name)"]
        require(confirm, 10, "confirmation dialog missing")
        confirm.tap()

        // 8. back on the tree: the session is gone and the waiting count dropped
        require(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '2 waiting'")).firstMatch, 30, "the tree still shows 3 waiting after the kill")
        XCTAssertFalse(any("treeRow-\(leafId)").exists, "the killed session is still in the tree")
        shot("direct-\(kind.lowercased())-4-after-kill")
    }

    // MARK: Oracle as SYSDBA

    /// SYS can only log in with its privilege: without "Connect as SYSDBA" the app says so, with it the connection works.
    func testOracleSysAsSysdba() throws {
        guard let host = env["DIRECT_ORA_HOST"], let sysPassword = env["DIRECT_ORA_SYS_PASSWORD"] else { throw XCTSkip("DIRECT_ORA_SYS_PASSWORD not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Oracle SYS", host: host, port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!,
                 user: "SYS", password: sysPassword)

        // as a normal user SYS is refused, and the form already says what to change
        testConnection(expecting: "28009")
        XCTAssertTrue(app.staticTexts["dbTestResult"].label.contains("Connect as"), app.staticTexts["dbTestResult"].label)

        let picker = any("dbOracleRolePicker")
        for _ in 0 ..< 3 where !picker.isHittable { app.swipeDown() }
        picker.tap()
        require(app.buttons["SYSDBA"], 10, "SYSDBA option missing")
        app.buttons["SYSDBA"].tap()
        shot("direct-oracle-sysdba-form")
        for _ in 0 ..< 3 { app.swipeUp() }
        testConnection(expecting: "as SYS AS SYSDBA")
        shot("direct-oracle-sysdba-connected")
    }

    // MARK: the two engines

    func testPostgresDirectEndToEnd() throws {
        guard let host = env["DIRECT_PG_HOST"], let leaf = env["HOLD_PG_LEAF"] else { throw XCTSkip("DIRECT_PG_* / HOLD_PG_LEAF not set") }
        journey(kind: "PostgreSQL", name: "Local PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!, leafId: leaf,
                topSqlFooter: "Normalized statements", expectsWaitEvents: true)
    }

    func testOracleDirectEndToEnd() throws {
        guard let host = env["DIRECT_ORA_HOST"], let leaf = env["HOLD_ORA_LEAF"] else { throw XCTSkip("DIRECT_ORA_* / HOLD_ORA_LEAF not set") }
        journey(kind: "Oracle", name: "Local Oracle", host: host, port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!,
                user: env["DIRECT_ORA_USER"]!, password: env["DIRECT_ORA_PASSWORD"]!, leafId: leaf,
                topSqlFooter: "From v$sqlstats", expectsWaitEvents: false)
    }
}
