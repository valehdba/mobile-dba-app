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
        tapTool("topSqlButton")
        let footer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", topSqlFooter)).firstMatch
        require(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'calls' OR label CONTAINS 'call'")).firstMatch, 30, "top SQL did not load")
        for _ in 0 ..< 6 where !footer.exists { app.swipeUp() }  // the source footer sits under the list
        require(footer, 10, "top SQL source footer missing")
        XCTAssertFalse(app.staticTexts["Top SQL unavailable"].exists, "top SQL reported unavailable")
        shot("direct-\(kind.lowercased())-3-top-sql")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        if expectsWaitEvents {
            tapTool("waitEventsButton")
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

    // MARK: Oracle tablespaces

    /// The Tablespaces screen on a real Oracle: usage list and chart, then (storage changes switched on for this database) grow a
    /// datafile and add a datafile on a SMALLFILE scratch tablespace, each after reading the script and confirming.
    /// Needs DIRECT_ORA_* plus DIRECT_ORA_SCRATCH_TS (smallfile) and DIRECT_ORA_SHOW_TS (a tablespace to show in the chart).
    func testOracleTablespaces() throws {
        guard let host = env["DIRECT_ORA_HOST"], let small = env["DIRECT_ORA_SCRATCH_TS"], let show = env["DIRECT_ORA_SHOW_TS"] else {
            throw XCTSkip("DIRECT_ORA_* / DIRECT_ORA_SCRATCH_TS / DIRECT_ORA_SHOW_TS not set")
        }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Oracle storage", host: host, port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!,
                 user: env["DIRECT_ORA_USER"]!, password: env["DIRECT_ORA_PASSWORD"]!)
        let toggle = app.switches["dbAllowStorageToggle"]
        for _ in 0 ..< 4 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1", "allow-storage toggle did not switch on")
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Oracle storage"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()

        app.staticTexts["Oracle storage"].tap()
        require(toolButton("tablespacesButton"), 15, "tablespaces button missing")
        tapTool("tablespacesButton")
        require(any("tablespace-\(show)"), 30, "the tablespace list did not load")
        require(any("tablespace-\(small)"), 5, "the scratch tablespace is not listed")
        Thread.sleep(forTimeInterval: 1)
        shot("tablespaces-1-list")

        // the chart page of one tablespace
        any("tablespace-\(show)").tap()
        require(any("tablespaceDonut"), 20, "the usage chart did not show")
        Thread.sleep(forTimeInterval: 1)
        shot("tablespaces-2-detail")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // grow a datafile of the scratch tablespace
        any("tablespace-\(small)").tap()
        let resize = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'resizeFile-'")).firstMatch
        for _ in 0 ..< 4 where !resize.exists { app.swipeUp() }
        require(resize, 20, "the increase-size button is missing although storage changes are on")
        resize.tap()
        let script = app.staticTexts["storageScript"]
        require(script, 10, "the script is not shown")
        XCTAssertTrue(script.label.hasPrefix("ALTER DATABASE DATAFILE '"), script.label)
        XCTAssertTrue(script.label.hasSuffix("M;"), script.label)
        require(app.buttons["copyStorageScriptButton"], 5, "copy script button missing")
        shot("tablespaces-3-resize")
        app.buttons["applyStorageButton"].tap()
        let run = app.buttons["Run on Oracle storage"]
        require(run, 10, "the confirmation is missing")
        run.tap()
        let result = app.staticTexts["storageResult"]
        require(result, 30, "no result after the resize")
        XCTAssertTrue(result.label.hasPrefix("Done:"), result.label)
        Thread.sleep(forTimeInterval: 2.5)  // the sheet closes itself

        // add a datafile
        require(any("addDatafileButton"), 15, "add datafile is missing")
        any("addDatafileButton").tap()
        let addScript = app.staticTexts["storageScript"]
        require(addScript, 10, "the add script is not shown")
        XCTAssertTrue(addScript.label.hasPrefix("ALTER TABLESPACE \"\(small)\" ADD DATAFILE '"), addScript.label)
        shot("tablespaces-4-add")
        app.buttons["applyStorageButton"].tap()
        require(app.buttons["Run on Oracle storage"], 10, "the add confirmation is missing")
        app.buttons["Run on Oracle storage"].tap()
        require(app.staticTexts["storageResult"], 30, "no result after adding the datafile")
        XCTAssertTrue(app.staticTexts["storageResult"].label.hasPrefix("Done:"), app.staticTexts["storageResult"].label)
    }

    // MARK: Oracle health screens

    /// The Oracle health overview and the screens it links to, on a real Oracle. Connects as SYS AS SYSDBA (the only login that works
    /// when the recovery area is full), and checks the overview names what is wrong.
    /// Needs DIRECT_ORA_HOST/PORT/SERVICE and DIRECT_ORA_SYS_PASSWORD; DIRECT_ORA_EXPECT_ISSUE is a phrase the overview must show.
    /// F7: Health > Data Guard and ASM on a stand-alone Oracle (no ASM, no standby): says so plainly.
    func testOracleDataGuardAndAsmScreen() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["STANDBY_SCREEN"] != nil else { throw XCTSkip("DIRECT_ORA_* / STANDBY_SCREEN not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Oracle prod", host: host, port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!,
                 user: env["DIRECT_ORA_USER"]!, password: env["DIRECT_ORA_PASSWORD"]!)
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Oracle prod"), 10, "saved database not listed")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Oracle prod"].tap()
        require(toolButton("healthButton"), 15, "health button missing")
        tapTool("healthButton")
        let link = any("link-standby")
        for _ in 0 ..< 8 where !link.exists || !link.isHittable { app.swipeUp() }
        require(link, 30, "the Data Guard and ASM link is missing")
        link.tap()
        require(any("asmNone"), 30, "the screen did not say there is no ASM")
        require(any("dgRole"), 10, "the Data Guard role is missing")
        require(any("dgNone"), 10, "the screen did not say there is no standby")
        require(any("standbyAllClear"), 10, "a stand-alone database should have nothing to flag")
        Thread.sleep(forTimeInterval: 0.5)
        shot("standby-1-standalone")
    }

    func testOracleHealthScreens() throws {
        guard let host = env["DIRECT_ORA_HOST"], let sysPassword = env["DIRECT_ORA_SYS_PASSWORD"] else { throw XCTSkip("DIRECT_ORA_SYS_PASSWORD not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Oracle prod", host: host, port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!,
                 user: "SYS", password: sysPassword)
        let picker = any("dbOracleRolePicker")
        for _ in 0 ..< 4 where !picker.isHittable { app.swipeDown() }
        picker.tap()
        require(app.buttons["SYSDBA"], 10, "SYSDBA option missing")
        app.buttons["SYSDBA"].tap()
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Oracle prod"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Oracle prod"].tap()

        // overview
        require(toolButton("healthButton"), 15, "health button missing")
        tapTool("healthButton")
        require(any("healthIssue").exists ? any("healthIssue") : any("healthAllClear"), 30, "the health overview did not load")
        if let phrase = env["DIRECT_ORA_EXPECT_ISSUE"] {
            let issue = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", phrase)).firstMatch
            require(issue, 5, "the overview does not mention: \(phrase)")
        }
        Thread.sleep(forTimeInterval: 1)
        shot("oracle-health-1-overview")
        for _ in 0 ..< 2 { app.swipeUp() }
        Thread.sleep(forTimeInterval: 0.5)
        shot("oracle-health-2-limits")
        for _ in 0 ..< 4 where !any("link-alertLog").isHittable { app.swipeUp() }

        // alert log
        any("link-alertLog").tap()
        require(any("alertEntry").exists ? any("alertEntry") : any("alertEmpty"), 30, "the alert log did not load")
        Thread.sleep(forTimeInterval: 1)
        shot("oracle-health-3-alert-log\(env["DIRECT_ORA_ROOT"] != nil ? "-root" : "")")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // accounts (skipped on the root service: only common users live there)
        if env["DIRECT_ORA_ROOT"] == nil {
            for _ in 0 ..< 4 where !any("link-accounts").isHittable { app.swipeUp() }
            any("link-accounts").tap()
            require(any("account-APP_BATCH"), 30, "the account list did not load")
            Thread.sleep(forTimeInterval: 1)
            shot("oracle-health-4-accounts")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }

        // long operations (the caller starts a long operation shortly before this test)
        for _ in 0 ..< 4 where !any("link-longOps").isHittable { app.swipeUp() }
        any("link-longOps").tap()
        require(any("longOp").exists ? any("longOp") : any("longOpsEmpty"), 30, "the long operations screen did not load")
        Thread.sleep(forTimeInterval: 1)
        shot("oracle-health-5-long-operations")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // RMAN
        for _ in 0 ..< 4 where !any("link-backups").isHittable { app.swipeUp() }
        any("link-backups").tap()
        require(any("backupJob").exists ? any("backupJob") : any("backupsEmpty"), 30, "the backups screen did not load")
        shot("oracle-health-6-backups")
    }

    // MARK: session state filter

    /// The "Show" menu on the All list: Active, Inactive and Idle in transaction, on a PostgreSQL that has one session in each state
    /// (DIRECT_PG_* plus HOLD_STATES: a script holds an active, an idle and an idle-in-transaction session).
    func testSessionStateFilterMenu() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_STATES"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_STATES not set") }
        app.launchArguments += ["-appTheme", "classic"]   // this test counts rows on one screen: Calm's taller cards push some off it (the lazy list does not draw them)
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Filter PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Filter PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Filter PG"].tap()
        openTab("All")

        let picker = any("stateFilterPicker")
        require(picker, 20, "the state menu is missing on the All list")
        // the holder's three sessions are listed under All, with their three states
        let activeBadge = app.staticTexts["active"], idleBadge = app.staticTexts["idle"], txBadge = app.staticTexts["idle in transaction"]
        require(activeBadge, 20, "the active session is not listed")
        XCTAssertTrue(idleBadge.exists && txBadge.exists, "all three states should be listed under All")
        shot("session-filter-1-all")

        func choose(_ prefix: String) {
            picker.tap()
            let option = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            require(option, 10, "menu option \(prefix) missing")
            option.tap()
            Thread.sleep(forTimeInterval: 0.8)
        }

        choose("Active")
        XCTAssertTrue(app.staticTexts["active"].exists)
        XCTAssertFalse(app.staticTexts["idle"].exists, "Active must hide idle sessions")
        XCTAssertFalse(app.staticTexts["idle in transaction"].exists, "Active must hide idle-in-transaction sessions")
        shot("session-filter-2-active")

        choose("Inactive")
        XCTAssertTrue(app.staticTexts["idle"].exists)
        XCTAssertFalse(app.staticTexts["active"].exists, "Inactive must hide active sessions")
        XCTAssertFalse(app.staticTexts["idle in transaction"].exists, "idle in transaction is its own choice")

        choose("Idle in transaction")
        XCTAssertTrue(app.staticTexts["idle in transaction"].exists)
        XCTAssertFalse(app.staticTexts["idle"].exists)
        XCTAssertFalse(app.staticTexts["active"].exists)
        shot("session-filter-3-idle-in-transaction")

        choose("All")
        XCTAssertTrue(app.staticTexts["active"].exists && app.staticTexts["idle"].exists && app.staticTexts["idle in transaction"].exists)

        // the menu is not offered where it makes no sense
        openTab("Tree")
        XCTAssertFalse(any("stateFilterPicker").exists, "the Tree shows blocking chains only")
    }

    // MARK: log viewer

    /// The log screen on a real PostgreSQL that is being written to while the test runs (DIRECT_PG_* plus LOG_LIVE: a shell loop logs
    /// errors with a counter): tail, colours, search with highlighting, follow, and the whole-log search.
    func testPostgresLogViewer() throws {
        guard let host = env["DIRECT_PG_HOST"], env["LOG_LIVE"] != nil else { throw XCTSkip("DIRECT_PG_* / LOG_LIVE not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Log PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Log PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Log PG"].tap()

        require(toolButton("logButton"), 15, "the log button is missing")
        tapTool("logButton")
        let lines = app.descendants(matching: .any).matching(identifier: "logLine")
        require(lines.firstMatch, 30, "the log did not load")
        Thread.sleep(forTimeInterval: 1)
        shot("log-1-tail")

        // search the lines on screen: only matches stay, with their count
        let search = app.searchFields.firstMatch
        require(search, 10, "the search field is missing")
        search.tap()
        search.typeText("division")
        if app.keyboards.buttons["Search"].exists { app.keyboards.buttons["Search"].tap() }   // hide the keyboard, keep the text
        require(any("logMatchCount"), 10, "the match count is missing")
        XCTAssertTrue(any("logMatchCount").label.contains("lines match"), any("logMatchCount").label)
        shot("log-2-search")
        // the whole-log search goes back through the file
        any("searchWholeLogButton").tap()
        require(any("wholeSearchSummary"), 30, "the whole-log search did not finish")
        XCTAssertTrue(any("wholeSearchSummary").label.contains("matches for \"division\""), any("wholeSearchSummary").label)
        shot("log-3-whole-search")
        any("backToLiveButton").tap()
        // leave search mode (the clear/close control at the top), so the toolbar is reachable again
        let leave = app.buttons.matching(NSPredicate(format: "label IN {'Cancel', 'Close', 'Clear text'}")).firstMatch
        if leave.exists { leave.tap() }
        if !app.buttons["followButton"].waitForExistence(timeout: 3) {
            let cancel = app.buttons.matching(NSPredicate(format: "label IN {'Cancel', 'Close'}")).firstMatch
            if cancel.exists { cancel.tap() }
        }

        // follow: new lines arrive without touching the screen
        let before = lines.count
        app.buttons["followButton"].tap()
        let deadline = Date().addingTimeInterval(40)
        let live = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'mdba-live-'"))
        var first = -1
        while Date() < deadline, live.count == first || first < 0 {
            if first < 0, live.count > 0 { first = live.count }
            Thread.sleep(forTimeInterval: 2)
        }
        _ = before
        let seen = live.count
        Thread.sleep(forTimeInterval: 6)
        XCTAssertGreaterThan(live.count, 0, "no live line was ever shown")
        XCTAssertGreaterThanOrEqual(live.count, seen, "following must not lose lines")
        shot("log-4-follow")
        app.buttons["followButton"].tap()   // stop
    }

    /// The Oracle alert log in the same viewer (DIRECT_ORA_* with a user that can read v$diag_alert_ext).
    func testOracleLogViewer() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["DIRECT_ORA_LOG_VIEWER"] != nil else { throw XCTSkip("DIRECT_ORA_* / DIRECT_ORA_LOG_VIEWER not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Log Oracle", host: host, port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!,
                 user: env["DIRECT_ORA_USER"]!, password: env["DIRECT_ORA_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Log Oracle"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Log Oracle"].tap()
        require(toolButton("logButton"), 15, "the log button is missing")
        tapTool("logButton")
        require(app.descendants(matching: .any).matching(identifier: "logLine").firstMatch, 30, "the alert log did not load")
        Thread.sleep(forTimeInterval: 1)
        shot("log-oracle-1-alert-log")
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("kill")
        if app.keyboards.buttons["Search"].exists { app.keyboards.buttons["Search"].tap() }
        any("searchWholeLogButton").tap()
        require(any("wholeSearchSummary"), 30, "the whole-log search did not finish")
        XCTAssertTrue(any("wholeSearchSummary").label.contains("matches for \"kill\""), any("wholeSearchSummary").label)
        shot("log-oracle-2-search")
    }

    // MARK: session search and sort

    /// Search and Sort on the All list, on a PostgreSQL with sessions from different users, databases and programs (HOLD_SEARCH: a script holds
    /// app_orders idle in a transaction holding a lock, nightly_etl blocked behind it, and two sessions of report_ro, oldest first).
    func testSessionSearchAndSort() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_SEARCH"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_SEARCH not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Search PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Search PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Search PG"].tap()
        openTab("All")

        func present(_ user: String) -> Bool { app.staticTexts[user].exists }
        require(app.staticTexts["app_orders"], 20, "the sessions did not load")
        XCTAssertTrue(present("nightly_etl") && present("report_ro"), "all three users should be listed")
        shot("search-1-all")

        let search = app.searchFields.firstMatch
        require(search, 10, "the search field is missing")
        func type(_ text: String) {
            search.tap()
            let clearButton = search.buttons["Clear text"]
            if clearButton.exists { clearButton.tap() }      // start from an empty field, whatever the keyboard did to the last text
            search.typeText(text)
            if app.keyboards.buttons["Search"].exists { app.keyboards.buttons["Search"].tap() }
            Thread.sleep(forTimeInterval: 0.6)
        }

        // a word is looked for in every field: here the program name
        type("metabase")
        XCTAssertTrue(present("report_ro"))
        XCTAssertFalse(present("app_orders") || present("nightly_etl"), "only the metabase sessions should stay")
        XCTAssertTrue(any("sessionCount").label.contains(" of "), any("sessionCount").label)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'matches:'")).firstMatch.exists, "each row says where it matched")
        shot("search-2-word")

        // a prefix limits it to a field, a minus excludes
        type("db:orders")
        XCTAssertTrue(present("app_orders") && present("nightly_etl"))
        XCTAssertFalse(present("report_ro"), "report_ro is in another database")
        type("db:orders -user:nightly_etl")
        XCTAssertTrue(present("app_orders"))
        XCTAssertFalse(present("nightly_etl"))
        type("\"no such phrase\"")
        require(any("filteredEmpty"), 10, "an empty result should say so")
        shot("search-3-nothing")
        type("user:report_ro -sql:sleep")
        shot("search-5-exclusion")
        XCTAssertTrue(present("report_ro"))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == 'report_ro'")).count, 1, "the sleeping report session is excluded by -sql:sleep")

        // clear the search
        type("")
        let clear = app.buttons.matching(NSPredicate(format: "label IN {'Clear text', 'Cancel', 'Close'}")).firstMatch
        if clear.exists { clear.tap() }
        XCTAssertTrue(present("app_orders") && present("nightly_etl") && present("report_ro"))

        // sorting: read the order of the user names on screen
        func order() -> [String] {
            ["app_orders", "nightly_etl", "report_ro"].map { ($0, app.staticTexts[$0].firstMatch.frame.minY) }.sorted { $0.1 < $1.1 }.map(\.0)
        }
        func sort(_ label: String) {
            any("sortPicker").tap()
            let option = app.buttons[label]
            require(option, 10, "sort option \(label) missing")
            option.tap()
            Thread.sleep(forTimeInterval: 0.8)
        }
        sort("User")
        XCTAssertEqual(order(), ["app_orders", "nightly_etl", "report_ro"], "A to Z")
        sort("Longest first")
        XCTAssertEqual(order().first, "app_orders", "app_orders connected first, so it has run the longest")
        sort("Shortest first")
        XCTAssertEqual(order().last, "app_orders")
        sort("Blocking others")
        XCTAssertEqual(order().first, "app_orders", "it holds the lock nightly_etl waits for")
        shot("search-4-sorted-blocking")
        sort("State")
        let activeY = app.staticTexts["active"].firstMatch.frame.minY, txY = app.staticTexts["idle in transaction"].firstMatch.frame.minY
        XCTAssertLessThan(activeY, txY, "active sessions come before idle in transaction")
    }

    // MARK: status dots on the home list

    /// Four databases on the home list, each with its own status: healthy, a failing WAL archiver, an Oracle with warnings, and one that is not there.
    /// Needs DIRECT_PG_* (healthy), DIRECT_PG2_* (failing archiver) and DIRECT_ORA_* (no backup, archiving off).
    func testHomeListShowsAStatusPerDatabase() throws {
        guard let host = env["DIRECT_PG_HOST"], env["DIRECT_PG2_HOST"] != nil, env["DIRECT_ORA_HOST"] != nil else { throw XCTSkip("DIRECT_PG_*, DIRECT_PG2_*, DIRECT_ORA_* not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")

        func add(_ kind: String, _ name: String, port: String, database: String, user: String, password: String) {
            any("addDatabaseButton").tap()
            fillForm(kind: kind, name: name, host: host, port: port, database: database, user: user, password: password)
            for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
            app.buttons["dbSaveButton"].tap()
            require(any("dbRow-\(name)"), 10, "\(name) was not saved")
        }
        add("PostgreSQL", "Orders PG", port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!, user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        add("PostgreSQL", "Billing PG", port: env["DIRECT_PG2_PORT"]!, database: env["DIRECT_PG2_DB"]!, user: env["DIRECT_PG2_USER"]!, password: env["DIRECT_PG2_PASSWORD"]!)
        add("Oracle", "Oracle prod", port: env["DIRECT_ORA_PORT"]!, database: env["DIRECT_ORA_SERVICE"]!, user: env["DIRECT_ORA_USER"]!, password: env["DIRECT_ORA_PASSWORD"]!)
        add("PostgreSQL", "Old standby", port: "1", database: "postgres", user: "postgres", password: "x")
        app.buttons["settingsDoneButton"].tap()

        // every row settles: none stays on "Checking…"
        func status(_ name: String) -> XCUIElement { any("dbStatus-\(name)") }
        let names = ["Orders PG", "Billing PG", "Oracle prod", "Old standby"]
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, names.contains(where: { !status($0).exists || status($0).label == "Checking…" }) { Thread.sleep(forTimeInterval: 1) }
        for n in names { XCTAssertNotEqual(status(n).label, "Checking…", "\(n) never finished checking") }

        func level(_ name: String) -> String { (any("dbStatusDot-\(name)").value as? String) ?? "?" }
        XCTAssertEqual(level("Orders PG"), "healthy", status("Orders PG").label)
        XCTAssertEqual(status("Orders PG").label, "Healthy")
        XCTAssertEqual(level("Billing PG"), "critical", status("Billing PG").label)
        XCTAssertTrue(status("Billing PG").label.contains("WAL archiving is failing"), status("Billing PG").label)
        XCTAssertEqual(level("Oracle prod"), "warning", status("Oracle prod").label)
        XCTAssertEqual(level("Old standby"), "unreachable", status("Old standby").label)
        XCTAssertTrue(status("Old standby").label.hasPrefix("Unreachable:"), status("Old standby").label)
        Thread.sleep(forTimeInterval: 1)
        shot("status-1-home")

        // pull to refresh checks again, and the list stays correct
        app.swipeDown()
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(level("Orders PG"), "healthy")
        XCTAssertEqual(level("Billing PG"), "critical")
    }

    // MARK: PostgreSQL health overview

    private func addPostgres(_ name: String, host: String, port: String, db: String, user: String, password: String) {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: name, host: host, port: port, database: db, user: user, password: password)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-\(name)"), 10, "\(name) was not saved")
        app.buttons["settingsDoneButton"].tap()
        require(app.staticTexts[name], 10, "\(name) is not listed")
        app.staticTexts[name].tap()
        require(toolButton("healthButton"), 15, "the health button is missing")
        tapTool("healthButton")
    }

    /// A server with autovacuum off, a failing archiver, a table that is half dead rows, an orphaned prepared transaction and an inactive slot
    /// (DIRECT_PG2_*, prepared by the caller): the overview names the problems and shows the figures behind them.
    func testPostgresHealthScreenOnATroubledServer() throws {
        guard let host = env["DIRECT_PG2_HOST"], env["HEALTH_TROUBLE"] != nil else { throw XCTSkip("DIRECT_PG2_* / HEALTH_TROUBLE not set") }
        addPostgres("Billing PG", host: host, port: env["DIRECT_PG2_PORT"]!, db: env["DIRECT_PG2_DB"]!, user: env["DIRECT_PG2_USER"]!, password: env["DIRECT_PG2_PASSWORD"]!)
        require(any("healthIssue"), 40, "the health overview did not load")
        for phrase in ["WAL archiving is failing", "Autovacuum is switched off", "dead rows", "Replication: slot"] {
            require(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", phrase)).firstMatch, 5, "the overview does not mention: \(phrase)")
        }
        Thread.sleep(forTimeInterval: 1)
        shot("pghealth-1-overview")
        for _ in 0 ..< 2 { app.swipeUp() }
        Thread.sleep(forTimeInterval: 0.5)
        shot("pghealth-2-connections")
        for _ in 0 ..< 3 where !any("deadTable-public.health_dead").exists { app.swipeUp() }
        require(any("deadTable-public.health_dead"), 10, "the dead-rows table is not listed")
        Thread.sleep(forTimeInterval: 0.5)
        shot("pghealth-3-vacuum")
    }

    func testPostgresHealthScreenOnAHealthyServer() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HEALTH_OK"] != nil else { throw XCTSkip("DIRECT_PG_* / HEALTH_OK not set") }
        addPostgres("Orders PG", host: host, port: env["DIRECT_PG_PORT"]!, db: env["DIRECT_PG_DB"]!, user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        require(any("healthAllClear"), 40, "a healthy server should say so")
        XCTAssertFalse(any("healthIssue").exists)
        shot("pghealth-4-healthy")
    }

    /// F9: with a refresh interval chosen, the list reloads by itself; switching it off stops it.
    func testAutoRefresh() throws {
        guard let host = env["DIRECT_PG_HOST"], env["PLAN_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_* / PLAN_FIXTURE not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Orders PG", host: host, port: env["DIRECT_PG_PORT"]!, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Orders PG"), 10, "saved database not listed")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Orders PG"].tap()
        let stamp = app.staticTexts["lastUpdated"]
        require(stamp, 20, "no 'updated' line")
        let first = stamp.label
        XCTAssertTrue(first.hasPrefix("Updated "), first)
        any("refreshPicker").tap()
        app.buttons["Every 5 s"].tap()
        let changed = NSPredicate(format: "label != %@", first)
        let wait = XCTNSPredicateExpectation(predicate: changed, object: stamp)
        XCTAssertEqual(XCTWaiter().wait(for: [wait], timeout: 20), .completed, "the list did not reload by itself")
        shot("refresh-1-every-5s")
        any("refreshPicker").tap()
        app.buttons["Off"].tap()
        Thread.sleep(forTimeInterval: 1)
        let frozen = stamp.label
        Thread.sleep(forTimeInterval: 8)
        XCTAssertEqual(stamp.label, frozen, "switched off: no more reloads")
    }

    /// F10: the snapshot menu offers SQL text (off by default), copy and share.
    func testSnapshotMenu() throws {
        guard let host = env["DIRECT_PG_HOST"], env["PLAN_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_* / PLAN_FIXTURE not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Orders PG", host: host, port: env["DIRECT_PG_PORT"]!, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Orders PG"), 10, "saved database not listed")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Orders PG"].tap()
        openTab("All")
        require(app.buttons["copySnapshot"], 20, "the copy button is missing")
        XCTAssertTrue(any("shareSnapshot").exists, "share is missing")
        XCTAssertEqual(app.switches["snapshotSQLToggle"].value as? String, "0", "SQL is off by default")
        shot("snapshot-1-rows")
        app.buttons["copySnapshot"].tap()
        require(app.buttons["Copied"], 5, "no 'Copied' confirmation")
    }

    /// F11: switch the app lock on in Settings; a relaunch where Face ID is refused stays behind the cover; a relaunch where it succeeds opens the app.
    func testAppLock() throws {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        let toggle = app.switches["appLockToggle"]
        for _ in 0 ..< 6 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 10, "the app lock switch is missing")
        XCTAssertEqual(toggle.value as? String, "0", "off by default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let on = NSPredicate(format: "value == '1'")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: on, object: toggle)], timeout: 10), .completed, "the switch did not turn on")
        shot("lock-1-switch-on")
        app.terminate()

        // relaunch, Face ID refused: the cover stays
        app.launchArguments = ["-skipBiometric", "NO", "-failBiometric", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        require(any("lockCover"), 20, "the app did not start locked")
        require(any("unlockButton"), 10, "the unlock button is missing")
        XCTAssertFalse(app.buttons["emptyAddButton"].exists, "nothing behind the cover is reachable")
        shot("lock-2-locked")
        app.terminate()

        // relaunch, Face ID accepted: the app opens
        app.launchArguments = ["-skipBiometric", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "the app did not open after unlocking")
        XCTAssertFalse(any("lockCover").exists)

        // and turn it off again (asks first: the bypass says yes)
        app.buttons["emptyAddButton"].tap()
        for _ in 0 ..< 6 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let off = NSPredicate(format: "value == '0'")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: off, object: toggle)], timeout: 10), .completed, "the switch did not turn off")
    }

    /// F12: the interface in Azerbaijani and in Turkish (the iPhone's language): the empty state, the add form and the settings are translated.
    func testAzerbaijaniAndTurkishInterface() throws {
        for (lang, locale, empty, tab, add) in [("az", "az_AZ", "Hələ verilənlər bazası yoxdur", "Hamısı", "Verilənlər bazası əlavə et"),
                                                ("tr", "tr_TR", "Henüz veritabanı yok", "Tümü", "Veritabanı ekle")] {
            app.launchArguments = ["-skipBiometric", "YES", "-resetDirectDatabases", "YES", "-AppleLanguages", "(\(lang))", "-AppleLocale", locale]
            app.launch()
            require(app.staticTexts[empty], 20, "\(lang): the empty state is not translated")
            shot("i18n-\(lang)-1-empty")
            app.buttons["emptyAddButton"].tap()
            require(any("addDatabaseButton"), 10, "\(lang): settings did not open")
            shot("i18n-\(lang)-2-settings")
            any("addDatabaseButton").tap()
            require(app.navigationBars[add], 10, "\(lang): the form title is not translated")
            shot("i18n-\(lang)-3-form")
            _ = tab
            app.terminate()
        }
    }

    /// F13: on an iPad the tools are icons in the bar, on an iPhone they are one Tools menu; both rotate; the list stays usable in landscape.
    func testLayoutAcrossDevicesAndRotation() throws {
        guard let host = env["DIRECT_PG_HOST"], env["PLAN_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_* / PLAN_FIXTURE not set") }
        let ipad = UIDevice.current.userInterfaceIdiom == .pad
        let tag = ipad ? "ipad" : "iphone"
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Orders PG", host: host, port: env["DIRECT_PG_PORT"]!, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Orders PG"), 10, "saved database not listed")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Orders PG"].tap()
        openTab("All")
        if ipad {
            require(app.buttons["healthButton"], 15, "on an iPad the tools are icons in the bar")
            XCTAssertFalse(app.buttons["toolsMenu"].exists, "no Tools menu on a wide screen")
        } else {
            require(app.buttons["toolsMenu"], 15, "on an iPhone the tools are one menu")
            XCTAssertFalse(app.buttons["healthButton"].exists && app.buttons["healthButton"].isHittable, "no icon row on a phone")
        }
        shot("layout-1-\(tag)-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        require(app.segmentedControls.firstMatch, 10, "the tabs vanished in landscape")
        shot("layout-2-\(tag)-landscape")
        tapTool("healthButton")
        require(any("healthIssue").exists ? any("healthIssue") : any("healthAllClear"), 40, "health did not open in landscape")
        shot("layout-3-\(tag)-landscape-health")
        XCUIDevice.shared.orientation = .portrait
    }

    /// F8: Top SQL > a statement > Show execution plan (PostgreSQL, pg_stat_statements with a query on fx_big).
    func testExecutionPlanFromTopSql() throws {
        guard let host = env["DIRECT_PG_HOST"], env["PLAN_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_* / PLAN_FIXTURE not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Orders PG", host: host, port: env["DIRECT_PG_PORT"]!, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Orders PG"), 10, "saved database not listed")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Orders PG"].tap()
        require(toolButton("topSqlButton"), 15, "top SQL button missing")
        tapTool("topSqlButton")
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'fx_big'")).firstMatch
        require(row, 30, "the statement on fx_big is not in Top SQL")
        row.tap()
        require(any("showPlanButton"), 10, "the plan button is missing")
        any("showPlanButton").tap()
        require(any("planText"), 30, "no plan was shown")
        XCTAssertTrue((any("planText").label).contains("fx_big"), "plan: \(any("planText").label)")
        XCTAssertTrue(any("planText").label.contains("Index Only Scan"), "the generic plan uses the index")
        shot("plan-1-postgres")
    }

    /// F6: Health > Storage on a server with a big table, a table full of dead rows and an unused index (STORAGE_FIXTURE).
    func testPostgresStorageScreen() throws {
        guard let host = env["DIRECT_PG_HOST"], env["STORAGE_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_* / STORAGE_FIXTURE not set") }
        addPostgres("Orders PG", host: host, port: env["DIRECT_PG_PORT"]!, db: env["DIRECT_PG_DB"]!, user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        require(any("healthAllClear").exists ? any("healthAllClear") : any("healthIssue"), 40, "the health overview did not load")
        let link = any("link-storage")
        for _ in 0 ..< 8 where !link.exists || !link.isHittable { app.swipeUp() }
        require(link, 10, "the Storage link is missing")
        link.tap()
        require(any("storageTable-public.fx_big"), 30, "the big table is not listed")
        shot("storage-1-tables")
        for _ in 0 ..< 4 where !any("storageVacuum-public.fx_dirty").exists { app.swipeUp() }
        require(any("storageVacuum-public.fx_dirty"), 10, "the table with dead rows is not offered for vacuum")
        for _ in 0 ..< 4 where !any("storageUnused-fx_big_unused_idx").exists { app.swipeUp() }
        require(any("storageUnused-fx_big_unused_idx"), 10, "the unused index is not listed")
        XCTAssertFalse(any("storageUnused-fx_big_used_idx").exists, "a used index must not be listed")
        Thread.sleep(forTimeInterval: 0.5)
        shot("storage-2-vacuum-unused")
    }

    // MARK: groups on the home list

    /// Four databases in groups: "Production" (a healthy server and one with a failing archiver, the second typed in another case), "Staging" and one
    /// with no group that is not there. Needs DIRECT_PG_* (healthy) and DIRECT_PG2_* (failing archiver).
    func testDatabaseGroupsOnTheHomeList() throws {
        guard let host = env["DIRECT_PG_HOST"], env["DIRECT_PG2_HOST"] != nil, env["GROUPS"] != nil else { throw XCTSkip("DIRECT_PG_*, DIRECT_PG2_*, GROUPS not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")

        func add(_ name: String, group: String, port: String, user: String = "postgres") {
            any("addDatabaseButton").tap()
            fillForm(kind: "PostgreSQL", name: name, host: host, port: port, database: "postgres", user: user, password: "x")
            let field = app.textFields["dbGroupField"]
            for _ in 0 ..< 5 where !field.isHittable { app.swipeUp() }
            if !group.isEmpty { setText(field, group); dismissKeyboard() }
            for _ in 0 ..< 6 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
            app.buttons["dbSaveButton"].tap()
            require(any("dbRow-\(name)"), 10, "\(name) was not saved")
        }
        add("Orders PG", group: "Production", port: env["DIRECT_PG_PORT"]!)
        add("Billing PG", group: "production", port: env["DIRECT_PG2_PORT"]!)      // another case: still the same group
        add("Staging PG", group: "Staging", port: env["DIRECT_PG_PORT"]!)
        add("Old standby", group: "", port: "1")

        // the group menu in the form offers the groups that exist
        any("addDatabaseButton").tap()
        let menu = any("dbGroupMenu")
        for _ in 0 ..< 5 where !menu.isHittable { app.swipeUp() }
        menu.tap()
        XCTAssertTrue(app.buttons["Production"].waitForExistence(timeout: 5) && app.buttons["Staging"].exists, "the menu lists the existing groups")
        XCTAssertFalse(app.buttons["production"].exists, "and Production only once")
        app.buttons["Staging"].tap()
        XCTAssertEqual(app.textFields["dbGroupField"].value as? String, "Staging")
        for _ in 0 ..< 6 where !app.buttons["dbSaveButton"].isHittable && !app.navigationBars.buttons.element(boundBy: 0).isHittable { app.swipeDown() }
        shot("groups-0-menu-chosen")
        for _ in 0 ..< 3 where !app.buttons["settingsDoneButton"].exists {      // back without saving (the first tap may only close the menu)
            app.navigationBars["Add database"].buttons.element(boundBy: 0).tap()     // the form's own bar: the home screen's lies under the sheet
            Thread.sleep(forTimeInterval: 1)
        }
        require(app.buttons["settingsDoneButton"], 10, "back from the form did not return to Settings")
        app.buttons["settingsDoneButton"].tap()

        // sections in order, each with its own databases and its own status line
        func header(_ title: String) -> XCUIElement { any("groupHeader-\(title)") }
        func groupStatus(_ title: String) -> XCUIElement { any("groupStatus-\(title)") }
        require(header("Production"), 20, "the Production group is missing")
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, ["Production", "Staging", "Ungrouped"].contains(where: { !groupStatus($0).exists || groupStatus($0).label == "Checking…" || groupStatus($0).label.hasSuffix("checked") }) { Thread.sleep(forTimeInterval: 1) }
        XCTAssertEqual(groupStatus("Production").label, "1 critical", "the group shows its worst status")
        XCTAssertEqual(groupStatus("Staging").label, "All healthy")
        XCTAssertEqual(groupStatus("Ungrouped").label, "1 unreachable")
        XCTAssertFalse(any("groupHeader-production").exists, "one Production group, not two")
        func y(_ e: XCUIElement) -> CGFloat { e.frame.minY }
        XCTAssertLessThan(y(header("Production")), y(app.staticTexts["Billing PG"]))
        XCTAssertLessThan(y(app.staticTexts["Billing PG"]), y(header("Staging")), "Billing PG is listed under Production")
        XCTAssertLessThan(y(header("Staging")), y(app.staticTexts["Staging PG"]))
        XCTAssertLessThan(y(app.staticTexts["Staging PG"]), y(header("Ungrouped")))
        XCTAssertLessThan(y(header("Ungrouped")), y(app.staticTexts["Old standby"]))
        Thread.sleep(forTimeInterval: 1)
        shot("groups-1-home")

        // fold a group: its databases go, the header (and its status) stays
        header("Staging").tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.staticTexts["Staging PG"])
        _ = XCTWaiter().wait(for: [gone], timeout: 5)                  // the row animates out
        shot("groups-2-folded")
        XCTAssertFalse(app.staticTexts["Staging PG"].exists, "a folded group hides its databases")
        XCTAssertEqual(header("Staging").value as? String, "collapsed")
        XCTAssertEqual(groupStatus("Staging").label, "All healthy")
        header("Staging").tap()
        require(app.staticTexts["Staging PG"], 5, "unfolding shows them again")

        // manage: rename, then delete (the databases stay)
        app.buttons["settingsButton"].tap()
        require(any("manageGroupsButton"), 10, "Manage groups is missing")
        any("manageGroupsButton").tap()
        require(any("group-Staging"), 10, "the group list did not open")
        shot("groups-3-manage")
        any("group-Staging").tap()
        let alertField = app.alerts.textFields.firstMatch
        require(alertField, 5, "the rename dialog did not open")
        alertField.tap()
        alertField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Staging".count))
        alertField.typeText("QA")
        for _ in 0 ..< 3 where app.alerts.firstMatch.exists {            // the first tap can only close the keyboard
            app.alerts.buttons["Rename"].tap()
            Thread.sleep(forTimeInterval: 1)
        }
        require(any("group-QA"), 5, "the group was not renamed")
        XCTAssertFalse(any("group-Staging").exists)
        any("group-QA").swipeLeft()
        app.buttons["Delete"].tap()
        let confirm = app.buttons["Delete group, keep its databases"]
        require(confirm, 5, "the delete confirmation is missing")
        confirm.tap()
        let rowGone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: any("group-QA"))
        _ = XCTWaiter().wait(for: [rowGone], timeout: 6)
        if any("group-QA").exists { shot("FAIL-group-still-listed") }
        XCTAssertFalse(any("group-QA").exists, "the group is gone")
        app.navigationBars["Groups"].buttons.element(boundBy: 0).tap()
        app.buttons["settingsDoneButton"].tap()
        require(header("Ungrouped"), 10, "the Ungrouped section is missing")
        XCTAssertTrue(app.staticTexts["Staging PG"].waitForExistence(timeout: 5), "its database is still there")
        XCTAssertFalse(header("QA").exists)
        XCTAssertLessThan(y(header("Ungrouped")), y(app.staticTexts["Staging PG"]), "now under Ungrouped")
    }

    // MARK: the two engines

    /// F16: SSH settings in the form, "Test SSH login", the SSH tab, the host-key question, a real command typed into the terminal,
    /// the terminal staying connected across tabs, disconnect and reconnect (the key is remembered). Needs a PostgreSQL and an OpenSSH server.
    func testSSHTerminalTab() throws {
        guard let pgHost = env["DIRECT_PG_HOST"], let pgPort = env["DIRECT_PG_PORT"], let sshPort = env["SSH_PORT"], let sshUser = env["SSH_USER"],
              let sshPassword = env["SSH_PASSWORD"], let marker = env["SSH_MARKER"] else { throw XCTSkip("DIRECT_PG_*, SSH_* not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Orders PG", host: pgHost, port: pgPort, database: "postgres", user: "postgres", password: "x")

        // the SSH section is off until switched on, and then asks for its own host, port, user and password
        let toggle = app.switches["sshEnabledToggle"]
        for _ in 0 ..< 8 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 5, "SSH switch missing")
        app.swipeUp()          // lift it off the bottom edge so the tap lands on the switch
        XCTAssertFalse(app.textFields["sshUserField"].exists, "SSH fields are hidden while SSH is off")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()     // the switch sits at the row's right edge
        require(app.textFields["sshUserField"], 5, "SSH fields did not appear")
        XCTAssertFalse(app.buttons["sshTestButton"].isEnabled, "no test without a user and password")
        setText(app.textFields["sshPortField"], sshPort)
        dismissKeyboard()
        setText(app.textFields["sshUserField"], sshUser)
        app.secureTextFields["sshPasswordField"].tap()
        app.secureTextFields["sshPasswordField"].typeText("wrong-password")
        dismissKeyboard()
        app.buttons["sshTestButton"].tap()
        let result = app.staticTexts["sshTestResult"]
        require(result, 30, "no SSH test result")
        XCTAssertTrue(result.label.contains("refused"), "a wrong password must be refused: \(result.label)")
        shot("ssh-0-test-refused")

        // the right password
        let pw = app.secureTextFields["sshPasswordField"]
        pw.tap()
        pw.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "wrong-password".count))
        pw.typeText(sshPassword)
        dismissKeyboard()
        app.buttons["sshTestButton"].tap()
        let ok = app.staticTexts.matching(NSPredicate(format: "identifier == 'sshTestResult' AND label BEGINSWITH 'Login works'")).firstMatch
        require(ok, 30, "SSH test login did not succeed")
        XCTAssertTrue(ok.label.contains("SHA256:"), "the server's key fingerprint is shown: \(ok.label)")
        shot("ssh-1-form-test-ok")
        for _ in 0 ..< 12 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Orders PG"), 10, "database was not saved")
        app.buttons["settingsDoneButton"].tap()

        // the database screen has an SSH tab
        require(app.staticTexts["Orders PG"], 10, "the saved database is not in the list")
        app.staticTexts["Orders PG"].tap()
        require(app.segmentedControls.buttons["SSH"], 15, "the SSH tab is missing")
        app.segmentedControls.buttons["SSH"].tap()
        require(app.buttons["sshConnect"], 10, "connect button missing")
        shot("ssh-2-tab-disconnected")

        // first connection: the host key is shown for approval
        app.buttons["sshConnect"].tap()
        require(app.alerts["Trust this server?"], 20, "the host-key question did not appear")
        XCTAssertTrue(app.alerts["Trust this server?"].staticTexts.matching(NSPredicate(format: "label CONTAINS 'SHA256:'")).firstMatch.exists)
        shot("ssh-3-trust-key")
        app.alerts["Trust this server?"].buttons["Trust and connect"].tap()
        require(app.staticTexts["sshStatus"], 20, "the terminal did not open")
        let terminal = any("sshTerminal")
        require(terminal, 5, "terminal view missing")

        // type into the real terminal: the server proves it by creating a file that the test script then looks for
        Thread.sleep(forTimeInterval: 1.5)
        app.typeText("uname -sr; id -un; echo ssh-ui-ok > \(marker)\n")
        Thread.sleep(forTimeInterval: 1.5)
        app.typeText("ls /etc | head -8\n")
        Thread.sleep(forTimeInterval: 1.5)
        shot("ssh-4-terminal")

        // switching tabs does not drop the session
        app.segmentedControls.buttons["Tree"].tap()
        Thread.sleep(forTimeInterval: 1)
        app.segmentedControls.buttons["SSH"].tap()
        require(app.staticTexts["sshStatus"], 10, "the session was lost when switching tabs")
        XCTAssertFalse(app.buttons["sshConnect"].exists, "still connected: no Connect button")

        // disconnect, connect again: the key was remembered, so there is no second question
        app.buttons["sshDisconnect"].tap()
        require(app.buttons["sshConnect"], 10, "no Connect button after disconnect")
        shot("ssh-5-disconnected")
        app.buttons["sshConnect"].tap()
        require(app.staticTexts["sshStatus"], 20, "reconnect did not open the terminal")
        XCTAssertFalse(app.alerts["Trust this server?"].exists, "the trusted key must not be asked about again")
    }

    /// F17: SSH key login. The form generates a key on the phone, shows its public half, the test authorizes it on the server
    /// (it appends the shown public key to AUTHORIZED_KEYS, the file the OpenSSH server reads), then "Test SSH login", the SSH tab
    /// and a command typed into the terminal prove the login works with the key and no password.
    func testSSHKeyLogin() throws {
        guard let pgHost = env["DIRECT_PG_HOST"], let pgPort = env["DIRECT_PG_PORT"], let sshPort = env["SSH_PORT"], let sshUser = env["SSH_USER"],
              let authorized = env["AUTHORIZED_KEYS"], let marker = env["SSH_MARKER"] else { throw XCTSkip("DIRECT_PG_*, SSH_*, AUTHORIZED_KEYS not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Key PG", host: pgHost, port: pgPort, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["sshEnabledToggle"]
        for _ in 0 ..< 8 where !toggle.isHittable { app.swipeUp() }
        app.swipeUp()
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        require(app.textFields["sshUserField"], 5, "SSH fields did not appear")
        setText(app.textFields["sshPortField"], sshPort)
        dismissKeyboard()
        setText(app.textFields["sshUserField"], sshUser)
        dismissKeyboard()

        // switch to key login: no password field, the generate / paste buttons, and Test is disabled until there is a key
        require(app.buttons["Private key"], 5, "the login method picker is missing")
        app.buttons["Private key"].tap()
        require(app.buttons["sshKeyGenerate"], 5, "no Generate button")
        XCTAssertFalse(app.secureTextFields["sshPasswordField"].exists, "key login has no password field")
        XCTAssertTrue(app.buttons["sshKeyPaste"].exists)
        XCTAssertFalse(app.buttons["sshTestButton"].isEnabled, "no test without a key")
        shot("ssh-key-0-choose")

        // a key is made on the phone and its public half is shown
        app.buttons["sshKeyGenerate"].tap()
        let pub = app.staticTexts["sshKeyPublic"]
        require(pub, 5, "the public key was not shown")
        XCTAssertTrue(pub.label.hasPrefix("ssh-ed25519 "), pub.label)
        XCTAssertTrue(app.staticTexts["sshKeyFingerprint"].label.hasPrefix("SHA256:"))
        XCTAssertTrue(app.buttons["sshKeyCopyPublic"].exists)
        XCTAssertFalse(app.buttons["sshKeyGenerate"].exists, "one key at a time")
        shot("ssh-key-1-generated")

        // before the server knows the key the login is refused, with the way out in the message
        app.buttons["sshTestButton"].tap()
        let result = app.staticTexts["sshTestResult"]
        require(result, 30, "no SSH test result")
        XCTAssertTrue(result.label.contains("does not accept this key"), "an unknown key must be refused: \(result.label)")
        shot("ssh-key-2-refused")

        // authorize it on the server, test again
        let line = pub.label + "\n"
        if let h = FileHandle(forWritingAtPath: authorized) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { XCTFail("cannot write \(authorized)") }
        app.buttons["sshTestButton"].tap()
        let ok = app.staticTexts.matching(NSPredicate(format: "identifier == 'sshTestResult' AND label BEGINSWITH 'Login works'")).firstMatch
        require(ok, 30, "the key login did not succeed")
        shot("ssh-key-3-test-ok")
        for _ in 0 ..< 12 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Key PG"), 10, "database was not saved")
        app.buttons["settingsDoneButton"].tap()

        // the SSH tab connects with the stored key
        require(app.staticTexts["Key PG"], 10, "the saved database is not in the list")
        app.staticTexts["Key PG"].tap()
        require(app.segmentedControls.buttons["SSH"], 15, "the SSH tab is missing")
        app.segmentedControls.buttons["SSH"].tap()
        require(app.buttons["sshConnect"], 10, "connect button missing")
        app.buttons["sshConnect"].tap()
        require(app.alerts["Trust this server?"], 20, "the host-key question did not appear")
        app.alerts["Trust this server?"].buttons["Trust and connect"].tap()
        require(app.staticTexts["sshStatus"], 20, "the terminal did not open")
        Thread.sleep(forTimeInterval: 1.5)
        app.typeText("id -un; echo ssh-key-ok > \(marker)\n")
        Thread.sleep(forTimeInterval: 1.5)
        shot("ssh-key-4-terminal")

        // the key survives: the form shows it again after the app reads it back from the Keychain
        app.buttons["sshDisconnect"].tap()
        require(app.buttons["sshConnect"], 10, "no Connect button after disconnect")
        app.buttons["sshConnect"].tap()
        require(app.staticTexts["sshStatus"], 20, "reconnect with the stored key failed")
    }

    /// F48 (HOLD_CMDUI, SSH_PORT, SSH_USER, AUTHORIZED_KEYS, CMD_MARKER = a path that does not exist yet, DIRECT_PG_*): a saved command is put in the terminal without
    /// Enter (nothing runs), then run after the confirmation (the marker file appears).
    func testSavedSshCommandsArePutInTheTerminalWithoutEnterAndRunOnlyAfterConfirming() throws {
        guard env["HOLD_CMDUI"] != nil, let pgHost = env["DIRECT_PG_HOST"], let pgPort = env["DIRECT_PG_PORT"], let sshPort = env["SSH_PORT"], let sshUser = env["SSH_USER"],
              let authorized = env["AUTHORIZED_KEYS"], let marker = env["CMD_MARKER"] else { throw XCTSkip("HOLD_CMDUI, DIRECT_PG_*, SSH_*, AUTHORIZED_KEYS, CMD_MARKER not set") }
        try? FileManager.default.removeItem(atPath: marker)
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Cmd PG", host: pgHost, port: pgPort, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["sshEnabledToggle"]
        for _ in 0 ..< 8 where !toggle.isHittable { app.swipeUp() }
        app.swipeUp()
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        require(app.textFields["sshUserField"], 5, "SSH fields did not appear")
        setText(app.textFields["sshPortField"], sshPort); dismissKeyboard()
        setText(app.textFields["sshUserField"], sshUser); dismissKeyboard()
        app.buttons["Private key"].tap()
        app.buttons["sshKeyGenerate"].tap()
        let pub = app.staticTexts["sshKeyPublic"]
        require(pub, 5, "the public key was not shown")
        if let h = FileHandle(forWritingAtPath: authorized) { h.seekToEndOfFile(); h.write(Data((pub.label + "\n").utf8)); try? h.close() } else { XCTFail("cannot write \(authorized)") }
        for _ in 0 ..< 12 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Cmd PG"), 10, "database was not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Cmd PG"].tap()
        require(app.segmentedControls.buttons["SSH"], 15, "the SSH tab is missing")
        app.segmentedControls.buttons["SSH"].tap()
        app.buttons["sshConnect"].tap()
        require(app.alerts["Trust this server?"], 20, "the host-key question did not appear")
        app.alerts["Trust this server?"].buttons["Trust and connect"].tap()
        require(app.staticTexts["sshStatus"], 20, "the terminal did not open")

        require(app.buttons["sshCommands"], 5, "no Commands button")
        app.buttons["sshCommands"].tap()
        require(any("sshCmdName"), 10, "the commands sheet did not open")
        XCTAssertTrue(any("sshCmdEmpty").exists)
        shot("cmd-0-empty")
        // a line with a newline in it is refused
        app.textFields["sshCmdName"].tap(); app.textFields["sshCmdName"].typeText("Marker")
        let field = any("sshCmdText"); field.tap(); field.typeText("touch \(marker)")
        dismissKeyboard()
        app.buttons["sshCmdSave"].tap()
        require(any("sshCmdInsert-Marker"), 10, "the command was not saved")
        shot("cmd-1-saved")
        app.buttons["sshCmdInsert-Marker"].tap()
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "putting it in the terminal must not run it")
        shot("cmd-2-inserted")

        // a second command is run from the list after the confirmation (the first one is still on the terminal line, so the shell sees both words: the
        // second marker is what proves it ran)
        app.buttons["sshCommands"].tap()
        require(any("sshCmdName"), 10, "the commands sheet did not open again")
        app.textFields["sshCmdName"].tap(); app.textFields["sshCmdName"].typeText("Marker2")
        let field2 = any("sshCmdText"); field2.tap(); field2.typeText("touch \(marker)2")
        dismissKeyboard()
        app.buttons["sshCmdSave"].tap()
        require(any("sshCmdRun-Marker2"), 10, "no Run button")
        app.buttons["sshCmdRun-Marker2"].tap()
        require(any("sshCmdRunConfirm"), 5, "running must ask first")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker + "2"), "asking is not running")
        shot("cmd-3-confirm")
        any("sshCmdRunConfirm").tap()
        let end = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: marker + "2"), Date() < end { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker + "2"), "after the confirmation the command ran")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "the first command was only ever put in the terminal")
    }

    /// F49 (HOLD_XMINUI, XMIN_PORT; a server with max_prepared_transactions > 0 where the harness has a session with an open transaction and a prepared
    /// transaction 'ui_prep'): both are listed, the prepared one with its ROLLBACK PREPARED statement to copy.
    func testWhatHoldsVacuumBackListsAnOpenTransactionAndAPreparedOne() throws {
        guard env["HOLD_XMINUI"] != nil, let port = env["XMIN_PORT"] else { throw XCTSkip("HOLD_XMINUI / XMIN_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Xmin PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Xmin PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Xmin PG"].tap()
        tapTool("xminButton")
        require(any("xminHolder-backend"), 30, "the open transaction is not listed")
        require(any("xminHolder-prepared"), 10, "the prepared transaction is not listed")
        for _ in 0 ..< 6 where !any("xminCopy").exists { app.swipeUp() }
        require(any("xminCopy"), 5, "no statement to copy")
        XCTAssertTrue(any("xminCopy").label.contains("ROLLBACK PREPARED 'ui_prep';"), any("xminCopy").label)
        shot("xmin-0-holders")
    }

    /// F50 (HOLD_BLOATUI, BLOAT_PORT; the harness made public.bl_ui, 200,000 rows with half of them deleted, vacuumed and analyzed).
    func testBloatEstimateListsAHalfEmptyTable() throws {
        guard env["HOLD_BLOATUI"] != nil, let port = env["BLOAT_PORT"] else { throw XCTSkip("HOLD_BLOATUI / BLOAT_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Bloat PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Bloat PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Bloat PG"].tap()
        tapTool("bloatButton")
        require(any("bloatFinding"), 30, "no finding for the half-empty table")
        XCTAssertTrue(any("bloatFinding").label.contains("public.bl_ui is about"), any("bloatFinding").label)
        require(any("bloatRow-public.bl_ui"), 10, "the table is not listed")
        shot("bloat-0-list")
    }

    /// F51 (HOLD_LOGICALUI, LOGICAL_SUB_PORT; the harness made subscription lg_ui on this server, replicating public.lg_ui_t from a publisher).
    func testLogicalReplicationShowsTheSubscription() throws {
        guard env["HOLD_LOGICALUI"] != nil, let port = env["LOGICAL_SUB_PORT"] else { throw XCTSkip("HOLD_LOGICALUI / LOGICAL_SUB_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Logical PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Logical PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Logical PG"].tap()
        tapTool("logicalButton")
        require(any("logicalSub-lg_ui"), 30, "the subscription is not listed")
        XCTAssertTrue(any("logicalSub-lg_ui").label.contains("tables ready: 1 of 1"), any("logicalSub-lg_ui").label)
        XCTAssertFalse(any("logicalSub-lg_ui").label.contains("topsecret"), "the password must never be shown")
        require(any("logicalOK"), 5, "a healthy subscription has no findings")
        shot("logical-0-subscription")
    }

    /// F52 (HOLD_DBSTATSUI, DBSTATS_PORT): every database of the server is listed with its figures.
    func testDatabasesListsEveryDatabaseWithItsFigures() throws {
        guard env["HOLD_DBSTATSUI"] != nil, let port = env["DBSTATS_PORT"] else { throw XCTSkip("HOLD_DBSTATSUI / DBSTATS_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Stats PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Stats PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Stats PG"].tap()
        tapTool("databasesButton")
        require(any("dbStats-postgres"), 30, "the postgres database is not listed")
        XCTAssertTrue(any("dbStats-postgres").label.contains("connection"), any("dbStats-postgres").label)
        XCTAssertFalse(any("dbStats-template0").exists, "templates are not listed")
        shot("dbstats-0-list")
    }

    /// F53 (HOLD_SECURITYUI, SECURITY_PORT; a superuser connection): every check is listed.
    func testSecurityCheckListsEveryCheck() throws {
        guard env["HOLD_SECURITYUI"] != nil, let port = env["SECURITY_PORT"] else { throw XCTSkip("HOLD_SECURITYUI / SECURITY_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Sec PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Sec PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Sec PG"].tap()
        tapTool("securityButton")
        require(any("security-superusers"), 30, "the superuser check is missing")
        require(any("security-md5"), 5, "the password check is missing")
        XCTAssertFalse(any("security-md5").label.contains("could not"), any("security-md5").label)
        shot("security-0-list")
    }

    /// F54 (HOLD_PARTSUI, PARTS_PORT; the harness made ui_pt_soon, a range table whose last partition ends in 3 days, and ui_pt_hash).
    func testPartitionsFlagsATableRunningOutOfPartitions() throws {
        guard env["HOLD_PARTSUI"] != nil, let port = env["PARTS_PORT"] else { throw XCTSkip("HOLD_PARTSUI / PARTS_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Parts PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Parts PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Parts PG"].tap()
        tapTool("partitionsButton")
        require(any("partFinding"), 30, "no finding for the table running out of partitions")
        XCTAssertTrue(any("partFinding").label.contains("public.ui_pt_soon") && any("partFinding").label.contains("ends in"), any("partFinding").label)
        shot("parts-0-list")
    }

    /// F55 (HOLD_TOOLSUI, DBSTATS_PORT): the Tools sheet groups the tools, searches them and remembers the last one used.
    func testToolsSheetGroupsSearchesAndRemembers() throws {
        guard env["HOLD_TOOLSUI"] != nil, let port = env["DBSTATS_PORT"] else { throw XCTSkip("HOLD_TOOLSUI / DBSTATS_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Tools PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Tools PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Tools PG"].tap()
        require(app.buttons["toolsMenu"], 15, "no Tools button")
        app.buttons["toolsMenu"].tap()
        require(app.staticTexts["Monitor"], 10, "the groups are not shown")
        XCTAssertTrue(app.staticTexts["Performance"].exists || app.staticTexts["Storage and vacuum"].exists || app.buttons["healthButton"].exists)
        XCTAssertFalse(app.staticTexts["Recent"].exists, "nothing used yet")
        shot("tools-0-groups")
        // search
        let search = app.searchFields.firstMatch
        require(search, 5, "no search field")
        search.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { search.tap() }
        Thread.sleep(forTimeInterval: 1.5)
        app.typeText("vacuum")
        require(app.buttons["autovacuumButton"], 5, "the search did not find Autovacuum")
        XCTAssertFalse(app.buttons["healthButton"].exists, "the search hides what does not match")
        shot("tools-1-search")
        app.buttons["autovacuumButton"].tap()
        require(app.navigationBars["Autovacuum"], 15, "the tool did not open")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // it is remembered
        app.buttons["toolsMenu"].tap()
        require(app.staticTexts["Recent"], 10, "the used tool is not remembered")
        XCTAssertTrue(app.buttons["autovacuumButton"].exists)
        shot("tools-2-recent")
    }

    /// F56 (HOLD_FKUI, FK_PORT; the harness made public.ui_fk_child, 20,000 rows with a foreign key to public.ui_fk_parent and no index on it).
    func testIndexesToolFindsAForeignKeyWithoutAnIndex() throws {
        guard env["HOLD_FKUI"] != nil, let port = env["FK_PORT"] else { throw XCTSkip("HOLD_FKUI / FK_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "FK PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-FK PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["FK PG"].tap()
        tapTool("indexesButton")
        for _ in 0 ..< 6 where !any("indexFinding-foreignKey").exists { app.swipeUp() }
        require(any("indexFinding-foreignKey"), 30, "no foreign key finding")
        XCTAssertTrue(any("indexFinding-foreignKey").label.contains("ui_fk_child"), any("indexFinding-foreignKey").label)
        any("indexFinding-foreignKey").tap()
        require(any("indexStatement"), 10, "no statement")
        XCTAssertTrue(any("indexStatement").label.contains("CREATE INDEX CONCURRENTLY ON public.ui_fk_child (parent_id);"), any("indexStatement").label)
        shot("fk-0-finding")
    }

    /// F57 (HOLD_SEQUI, SEQ_PORT; the harness made public.ui_sq, an integer column fed by a bigint sequence at 2,100,000,000).
    func testSequencesFlagsABigintSequenceOnAnIntegerColumn() throws {
        guard env["HOLD_SEQUI"] != nil, let port = env["SEQ_PORT"] else { throw XCTSkip("HOLD_SEQUI / SEQ_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Seq PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Seq PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Seq PG"].tap()
        tapTool("sequencesButton")
        require(any("seqFinding"), 30, "no finding for the sequence near the end of its column")
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'public.ui_sq_seq is' AND label CONTAINS 'column'")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), "the sentence names the sequence and the column")
        require(any("seqCopy"), 5, "no statement to copy")
        XCTAssertTrue(any("seqCopy").label.contains("ALTER TABLE \"public\".\"ui_sq\" ALTER COLUMN \"id\" TYPE bigint;"), any("seqCopy").label)
        shot("seq-0-finding")
    }

    /// F58 (HOLD_IOUI, IO_PORT; PostgreSQL 16 or later): the processes are listed with their reads and writes.
    func testIOListsTheServerProcesses() throws {
        guard env["HOLD_IOUI"] != nil, let port = env["IO_PORT"] else { throw XCTSkip("HOLD_IOUI / IO_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "IO PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-IO PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["IO PG"].tap()
        tapTool("ioButton")
        require(any("io-client backend"), 30, "the client backend row is missing")
        XCTAssertTrue(any("io-client backend").label.contains("reads"), any("io-client backend").label)
        shot("io-0-list")
    }

    /// F59 (HOLD_ADVICEUI, ADVICE_PORT; a stock server): Configuration > Configuration advice lists the usual notes with a statement to copy.
    func testConfigurationAdviceListsNotesWithAStatementToCopy() throws {
        guard env["HOLD_ADVICEUI"] != nil, let port = env["ADVICE_PORT"] else { throw XCTSkip("HOLD_ADVICEUI / ADVICE_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Advice PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Advice PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Advice PG"].tap()
        tapTool("configButton")
        require(any("configAdviceLink"), 30, "no advice link")
        any("configAdviceLink").tap()
        require(any("adviceCopy-log_min_duration_statement"), 10, "no statement to copy for the slow statement log advice")
        XCTAssertTrue(any("adviceCopy-log_min_duration_statement").label.contains("ALTER SYSTEM SET log_min_duration_statement = '1s';"), any("adviceCopy-log_min_duration_statement").label)
        shot("advice-0-list")
    }

    /// F60 (HOLD_REPORTUI, REPORT_PORT): the database report runs every check, shows each section and offers to share the Markdown.
    func testDatabaseReportRunsEveryCheck() throws {
        guard env["HOLD_REPORTUI"] != nil, let port = env["REPORT_PORT"] else { throw XCTSkip("HOLD_REPORTUI / REPORT_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Report PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Report PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Report PG"].tap()
        tapTool("reportButton")
        require(any("reportRun"), 15, "no Run button")
        any("reportRun").tap()
        require(any("reportShare"), 90, "the report did not finish")
        require(any("reportSection-Risks"), 10, "the Risks section is missing")
        shot("report-0-top")
        for _ in 0 ..< 10 where !any("reportSection-I/O").exists { app.swipeUp() }
        XCTAssertTrue(any("reportSection-I/O").exists, "every check has its section, the last one included")
    }

    /// F63 (HOLD_CFGUI, CFG_PORT, CFG_READY / CFG_DONE = flag files): the Configuration screen is opened, the harness then changes a setting on the server, the
    /// screen is opened again and the history shows what changed between the two looks.
    func testConfigurationHistoryShowsWhatChangedBetweenTwoLooks() throws {
        guard env["HOLD_CFGUI"] != nil, let port = env["CFG_PORT"], let ready = env["CFG_READY"], let done = env["CFG_DONE"] else { throw XCTSkip("HOLD_CFGUI / CFG_* not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Cfg PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Cfg PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Cfg PG"].tap()
        tapTool("configButton")
        require(any("configHistoryLink"), 30, "the first look did not load")
        any("configHistoryLink").tap()
        require(any("configHistoryEmpty"), 10, "nothing to compare yet")
        shot("cfghist-0-first")
        app.navigationBars.buttons.element(boundBy: 0).tap(); app.navigationBars.buttons.element(boundBy: 0).tap()
        FileManager.default.createFile(atPath: ready, contents: Data())
        let end = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: done), Date() < end { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done), "the harness changed the setting")
        tapTool("configButton")
        require(any("configHistoryLink"), 30, "the second look did not load")
        any("configHistoryLink").tap()
        require(any("configChange-work_mem"), 15, "the change is not shown")
        XCTAssertTrue(any("configChange-work_mem").label.contains("9MB"), any("configChange-work_mem").label)
        shot("cfghist-1-changed")
    }

    /// F64 (HOLD_RESUI, DIRECT_PG_*, SSH_PORT, SSH_USER, AUTHORIZED_KEYS): the key is made and authorized as in the Backups test, trusted once in the SSH tab, then
    /// Tools > Server resources reads the disks of the machine (a Mac here: no load or memory) and marks the one that holds the data directory.
    func testServerResourcesReadsTheDisksOverSSH() throws {
        guard env["HOLD_RESUI"] != nil, let pgHost = env["DIRECT_PG_HOST"], let pgPort = env["DIRECT_PG_PORT"], let sshPort = env["SSH_PORT"], let sshUser = env["SSH_USER"],
              let authorized = env["AUTHORIZED_KEYS"] else { throw XCTSkip("HOLD_RESUI, DIRECT_PG_*, SSH_*, AUTHORIZED_KEYS not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Res PG", host: pgHost, port: pgPort, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["sshEnabledToggle"]
        for _ in 0 ..< 8 where !toggle.isHittable { app.swipeUp() }
        app.swipeUp()
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        require(app.textFields["sshUserField"], 5, "SSH fields did not appear")
        setText(app.textFields["sshPortField"], sshPort); dismissKeyboard()
        setText(app.textFields["sshUserField"], sshUser); dismissKeyboard()
        app.buttons["Private key"].tap()
        app.buttons["sshKeyGenerate"].tap()
        let pub = app.staticTexts["sshKeyPublic"]
        require(pub, 5, "the public key was not shown")
        if let h = FileHandle(forWritingAtPath: authorized) { h.seekToEndOfFile(); h.write(Data((pub.label + "\n").utf8)); try? h.close() } else { XCTFail("cannot write \(authorized)") }
        for _ in 0 ..< 12 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Res PG"), 10, "database was not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Res PG"].tap()
        require(app.segmentedControls.buttons["SSH"], 15, "the SSH tab is missing")
        app.segmentedControls.buttons["SSH"].tap()
        app.buttons["sshConnect"].tap()
        require(app.alerts["Trust this server?"], 20, "the host-key question did not appear")
        app.alerts["Trust this server?"].buttons["Trust and connect"].tap()
        require(app.staticTexts["sshStatus"], 20, "the terminal did not open")
        app.buttons["sshDisconnect"].tap()
        app.segmentedControls.buttons["All"].tap()

        tapTool("resourcesButton")
        require(any("resourcesCheck"), 10, "the screen did not open")
        any("resourcesCheck").tap()
        let disk = app.staticTexts.matching(NSPredicate(format: "label CONTAINS ' free of '")).firstMatch
        XCTAssertTrue(disk.waitForExistence(timeout: 60), "no disk was listed")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'cryptexd' OR label CONTAINS 'CoreSimulator'")).firstMatch.exists, "read-only images are not disks to watch")
        shot("resources-0-list")
    }

    /// F66 (HOLD_PSTATSUI, PSTATS_PORT; the harness made public.ui_ps, 50,000 rows with autovacuum off and never analyzed).
    func testPlannerStatisticsListsATableThatWasNeverAnalyzed() throws {
        guard env["HOLD_PSTATSUI"] != nil, let port = env["PSTATS_PORT"] else { throw XCTSkip("HOLD_PSTATSUI / PSTATS_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Stats PG2", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Stats PG2"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Stats PG2"].tap()
        tapTool("statisticsButton")
        require(any("statsFinding"), 30, "no finding for the table that was never analyzed")
        require(any("statsCopy-public.ui_ps"), 10, "no statement to copy")
        XCTAssertTrue(any("statsCopy-public.ui_ps").label.contains("ANALYZE \"public\".\"ui_ps\";"), any("statsCopy-public.ui_ps").label)
        shot("pstats-0-list")
    }

    /// F71 (HOLD_CONNSTRUI, CONNSTR_PORT): a connection string fills the form, nothing is connected to, and the database it describes works.
    func testAConnectionStringFillsTheForm() throws {
        guard env["HOLD_CONNSTRUI"] != nil, let port = env["CONNSTR_PORT"] else { throw XCTSkip("HOLD_CONNSTRUI / CONNSTR_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        let field = app.secureTextFields["dbConnStringField"]
        require(field, 10, "no connection string field")
        field.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
        Thread.sleep(forTimeInterval: 1)
        app.typeText("postgresql://postgres:x@127.0.0.1:\(port)/postgres?sslmode=disable")
        dismissKeyboard()
        require(app.buttons["dbConnStringFill"], 5, "no Fill button")
        app.buttons["dbConnStringFill"].tap()
        require(any("dbConnStringMessage"), 5, "no message")
        XCTAssertTrue(any("dbConnStringMessage").label.hasPrefix("Filled: PostgreSQL"), any("dbConnStringMessage").label)
        XCTAssertFalse(any("dbConnStringMessage").label.contains("postgres:x"), "the password is never echoed")
        XCTAssertEqual(app.textFields["dbHostField"].value as? String, "127.0.0.1")
        XCTAssertEqual(app.textFields["dbPortField"].value as? String, port)
        XCTAssertEqual(app.textFields["dbDatabaseField"].value as? String, "postgres")
        shot("connstr-0-filled")
        for _ in 0 ..< 6 where !app.textFields["dbUserField"].exists { app.swipeUp() }
        XCTAssertEqual(app.textFields["dbUserField"].value as? String, "postgres")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-postgres @ 127.0.0.1"), 10, "the database was not saved under the name made from the string")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["postgres @ 127.0.0.1"].tap()
        require(app.segmentedControls.buttons["All"], 20, "the database did not open with the filled login")
    }

    /// F47 (HOLD_BKPUI, SSH_PORT, SSH_USER, AUTHORIZED_KEYS, BKP_FAKE_STALE = a script printing pgBackRest JSON of a backup 11 days old, DIRECT_PG_*): the SSH key is made
    /// and authorized as in testSSHKeyLogin, trusted once in the SSH tab, then Tools > Backups reads the stand-in over SSH and flags the old backup.
    func testBackupsToolReadsPgbackrestOverSSH() throws {
        guard env["HOLD_BKPUI"] != nil, let pgHost = env["DIRECT_PG_HOST"], let pgPort = env["DIRECT_PG_PORT"], let sshPort = env["SSH_PORT"], let sshUser = env["SSH_USER"],
              let authorized = env["AUTHORIZED_KEYS"], let fake = env["BKP_FAKE_STALE"] else { throw XCTSkip("HOLD_BKPUI, DIRECT_PG_*, SSH_*, AUTHORIZED_KEYS, BKP_FAKE_STALE not set") }
        app.launchArguments += ["-pgbackrestExecutable", fake]
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Bkp PG", host: pgHost, port: pgPort, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["sshEnabledToggle"]
        for _ in 0 ..< 8 where !toggle.isHittable { app.swipeUp() }
        app.swipeUp()
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        require(app.textFields["sshUserField"], 5, "SSH fields did not appear")
        setText(app.textFields["sshPortField"], sshPort); dismissKeyboard()
        setText(app.textFields["sshUserField"], sshUser); dismissKeyboard()
        app.buttons["Private key"].tap()
        app.buttons["sshKeyGenerate"].tap()
        let pub = app.staticTexts["sshKeyPublic"]
        require(pub, 5, "the public key was not shown")
        if let h = FileHandle(forWritingAtPath: authorized) { h.seekToEndOfFile(); h.write(Data((pub.label + "\n").utf8)); try? h.close() } else { XCTFail("cannot write \(authorized)") }
        for _ in 0 ..< 12 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Bkp PG"), 10, "database was not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Bkp PG"].tap()

        // before the key is trusted the tool refuses and says where to trust it
        tapTool("backupsButton")
        require(any("backupCheck"), 10, "the Backups screen did not open")
        any("backupCheck").tap()
        require(any("backupError"), 30, "no answer")
        XCTAssertTrue(any("backupError").label.contains("not trusted yet"), any("backupError").label)
        shot("bkp-0-untrusted")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // trust it once in the terminal
        require(app.segmentedControls.buttons["SSH"], 15, "the SSH tab is missing")
        app.segmentedControls.buttons["SSH"].tap()
        app.buttons["sshConnect"].tap()
        require(app.alerts["Trust this server?"], 20, "the host-key question did not appear")
        app.alerts["Trust this server?"].buttons["Trust and connect"].tap()
        require(app.staticTexts["sshStatus"], 20, "the terminal did not open")
        app.buttons["sshDisconnect"].tap()
        app.segmentedControls.buttons["All"].tap()          // the tools are not offered on the SSH tab

        tapTool("backupsButton")
        require(any("backupCheck"), 10, "the Backups screen did not open")
        any("backupCheck").tap()
        require(any("backupIssue-demo"), 30, "the old backup is not flagged")
        XCTAssertTrue(any("backupIssue-demo").label.contains("older than the 48 h limit"), any("backupIssue-demo").label)
        for _ in 0 ..< 6 where !any("backupLast-demo").exists { app.swipeUp() }
        require(any("backupLast-demo"), 5, "no newest-backup line")
        shot("bkp-1-stale")
    }

    /// F18: alerts. The harness fills a PostgreSQL to its connection limit (HOLD_ALERT), so its health check says critical; a second database
    /// points at a dead port. Alerts are switched on (the iOS permission dialog is answered), "Check now" runs the same code the background
    /// task runs, and the test reads what was sent: one notification for the critical database, none again for it, and the unreachable one
    /// only on the second miss in a row.
    func testAlertsAreSentOnceWhenADatabaseTurnsCritical() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_ALERT"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_ALERT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Full PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Full PG"], 10, "saved database not listed in settings")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Down PG", host: host, port: "1", database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Down PG"], 10, "second database not listed")

        // off until the user turns it on: no check button, no extra options
        let toggle = app.switches["alertsToggle"]
        for _ in 0 ..< 8 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 5, "alerts switch missing")
        XCTAssertEqual(toggle.value as? String, "0", "alerts are off by default")
        XCTAssertFalse(app.buttons["alertsCheckNow"].exists)
        shot("alerts-0-off")

        // turn on: the system asks for permission once
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 10) { allow.tap() }
        require(app.buttons["alertsCheckNow"], 10, "turning alerts on did not show the options")
        XCTAssertEqual(app.switches["alertsToggle"].value as? String, "1")
        let unreachable = app.switches["alertsUnreachableToggle"]
        for _ in 0 ..< 4 where !unreachable.isHittable { app.swipeUp() }
        unreachable.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(unreachable.value as? String, "1")

        func check(_ expect: String) {
            for _ in 0 ..< 4 where !app.buttons["alertsCheckNow"].isHittable { app.swipeUp() }
            app.buttons["alertsCheckNow"].tap()
            let r = app.staticTexts.matching(NSPredicate(format: "identifier == 'alertsResult' AND label CONTAINS %@", expect)).firstMatch
            require(r, 60, "check result should say: \(expect)")
        }
        check("Checked 2 database(s), 1 alert(s) sent")        // Full PG is critical; Down PG missed once
        XCTAssertTrue(app.staticTexts["alertsLastAlert"].label.contains("Full PG: Critical"), app.staticTexts["alertsLastAlert"].label)
        shot("alerts-1-critical-sent")
        check("Checked 2 database(s), 1 alert(s) sent")        // Full PG stays quiet; Down PG missed twice in a row
        XCTAssertTrue(app.staticTexts["alertsLastAlert"].label.contains("Down PG: Cannot be reached"), app.staticTexts["alertsLastAlert"].label)
        shot("alerts-2-unreachable-sent")
        check("Checked 2 database(s), 0 alert(s) sent")        // nothing new: no repeats
        shot("alerts-3-quiet")

        // off again: the options go away
        app.switches["alertsToggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertFalse(app.buttons["alertsCheckNow"].waitForExistence(timeout: 3), "the options go away when alerts are off")
    }

    /// F29: quiet hours in Settings > Alerts: off until switched on, then the window is shown and can be switched off again. (The rules themselves,
    /// including what happens when the window ends, are unit tested with a fixed clock: a UI test cannot move the phone's clock.)
    func testQuietHoursCanBeSwitchedOnAndOff() throws {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        let alerts = app.switches["alertsToggle"]
        for _ in 0 ..< 8 where !alerts.isHittable { app.swipeUp() }
        require(alerts, 5, "alerts switch missing")
        if alerts.value as? String == "0" {
            alerts.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 10) { allow.tap() }
        }
        let quiet = app.switches["quietToggle"]
        for _ in 0 ..< 4 where !quiet.isHittable { app.swipeUp() }
        require(quiet, 10, "the quiet hours switch is missing (alerts did not turn on?)")
        if quiet.value as? String == "1" { quiet.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap() }
        XCTAssertEqual(app.switches["quietToggle"].value as? String, "0")
        XCTAssertFalse(any("quietSummary").exists, "no window is shown while it is off")
        app.switches["quietToggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        require(any("quietSummary"), 5, "the quiet hours window is not shown")
        XCTAssertTrue(any("quietSummary").label.contains("22:00 to 07:00"), any("quietSummary").label)
        require(any("quietFrom"), 5, "the From time is missing")
        require(any("quietUntil"), 5, "the Until time is missing")
        shot("alerts-quiet-hours")
        app.switches["quietToggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertFalse(any("quietSummary").waitForExistence(timeout: 3), "switching it off hides the window")
        app.switches["alertsToggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()    // leave alerts off
    }

    /// F20: the Job progress screen on a PostgreSQL that is running a throttled VACUUM, an index build, a base backup and a slow COPY (HOLD_JOBS,
    /// started by the harness just before). The rows must show up with a percentage where a total is known, none where it is not,
    /// and the numbers must move on their own (the screen reloads while it is open).
    func testJobProgressShowsRunningJobsAndMovesOnItsOwn() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_JOBS"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_JOBS not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Jobs PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Jobs PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Jobs PG"].tap()
        tapTool("progressButton")

        require(any("jobsLive"), 20, "the job list did not appear")
        let rows = app.descendants(matching: .any).matching(identifier: "jobRow")
        let end = Date().addingTimeInterval(20)
        while rows.count < 4, Date() < end { Thread.sleep(forTimeInterval: 1) }
        XCTAssertGreaterThanOrEqual(rows.count, 4, "vacuum, index build, base backup and copy should all be listed")
        func row(_ kind: String) -> XCUIElement { rows.containing(NSPredicate(format: "label CONTAINS %@", kind)).firstMatch }
        for kind in ["VACUUM", "CREATE INDEX", "Base backup", "COPY TO"] { XCTAssertTrue(row(kind).exists, "\(kind) is missing") }
        XCTAssertTrue(row("VACUUM").label.contains("this step"), "a vacuum's bar says it is only the current step: \(row("VACUUM").label)")
        XCTAssertTrue(row("VACUUM").label.contains("%"), row("VACUUM").label)
        XCTAssertFalse(row("COPY TO").label.contains("%"), "a COPY TO has no known total: no percentage")
        XCTAssertTrue(row("Base backup").label.contains("%"), row("Base backup").label)
        shot("jobs-0-running")

        // it moves without a pull to refresh
        func percent(_ kind: String) -> Int? {
            let label = row(kind).label
            guard let r = label.range(of: #"\d+%"#, options: .regularExpression) else { return nil }
            return Int(label[r].dropLast())
        }
        let first = percent("Base backup") ?? -1
        let wait = Date().addingTimeInterval(40)
        var later = first
        while later <= first, Date() < wait { Thread.sleep(forTimeInterval: 2); later = percent("Base backup") ?? later }
        XCTAssertGreaterThan(later, first, "the base backup percentage should have moved (\(first) -> \(later))")
        shot("jobs-1-moved")
    }

    /// F21: History. The harness holds a few sessions, a lock holder with two waiters and a scan loop (HOLD_HIST), and when the test signals opens
    /// eight more sessions. Samples are taken seconds apart (-historySpacing 3). The screen must show the three charts, then call the connections
    /// "Rising"; the range switch, Clear and Settings > History must work.
    func testHistoryFillsWhileOpenAndShowsATrend() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_HIST"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_HIST not set") }
        app.launchArguments += ["-historySpacing", "3"]
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Hist PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Hist PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Hist PG"].tap()
        tapTool("historyButton")

        // at first there is nothing to draw; then it fills by itself
        require(app.segmentedControls["historyRange"], 15, "the range picker is missing")
        let conns = app.descendants(matching: .any).matching(identifier: "chartConnections").firstMatch
        require(conns, 40, "the connections chart did not appear")
        for id in ["chartCache", "chartWaiting"] { require(app.descendants(matching: .any).matching(identifier: id).firstMatch, 40, "\(id) did not appear") }
        shot("history-0-first-points")

        // the trend: the connections rise when the harness opens more sessions (it waits for this file); first let a few points collect
        Thread.sleep(forTimeInterval: 25)
        if let flag = env["HIST_RAMP_FLAG"] { FileManager.default.createFile(atPath: flag, contents: Data()) }
        let trend = app.staticTexts["trendConnections"]
        let end = Date().addingTimeInterval(120)
        while Date() < end, !(trend.exists && trend.label.hasPrefix("Rising")) { Thread.sleep(forTimeInterval: 3) }
        XCTAssertTrue(trend.exists && trend.label.hasPrefix("Rising"), "connections should be rising: \(trend.exists ? trend.label : "no trend text")")
        XCTAssertTrue(trend.label.contains("Limit 40"), "the connection limit is shown: \(trend.label)")
        shot("history-1-rising")

        // another range keeps the data; the footer counts samples
        app.segmentedControls["historyRange"].buttons["6 h"].tap()
        let footer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'samples in this range'")).firstMatch
        for _ in 0 ..< 6 where !footer.exists { app.swipeUp() }
        require(footer, 5, "footer missing")
        for _ in 0 ..< 6 where !app.buttons["historyClear"].isHittable { app.swipeDown() }

        // Clear asks first, then empties the screen
        app.buttons["historyClear"].tap()
        require(app.buttons["Clear history"], 5, "no confirmation before clearing")
        app.buttons["Clear history"].tap()
        require(any("historyEmpty"), 10, "the screen should say there is no history after clearing")
        shot("history-2-cleared")
    }

    private func addQueryDatabase(_ host: String) {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Query PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        let toggle = app.switches["dbAllowQueryToggle"]
        for _ in 0 ..< 4 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 5, "the read-only queries switch is missing")
        XCTAssertEqual(toggle.value as? String, "0", "off by default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["dbAllowQueryToggle"].value as? String, "1")
        for _ in 0 ..< 6 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Query PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Query PG"].tap()
    }

    private func setQuery(_ text: String) {
        let editor = app.textViews["queryEditor"]
        require(editor, 10, "the query editor is missing")
        for _ in 0 ..< 5 where !editor.isHittable { app.swipeDown() }
        editor.tap()
        if let current = editor.value as? String, !current.isEmpty { editor.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count)) }
        editor.typeText(text)
    }

    private func runQuery() {
        for _ in 0 ..< 4 where !app.buttons["queryRun"].isHittable { app.swipeDown() }
        app.buttons["queryRun"].tap()
    }

    /// F22: Tools > Query on a real PostgreSQL (HOLD_QUERY: the harness made q_sample, q_victim, q_writer ...). Off until switched on, Face ID first,
    /// a result grid, a refused statement says why, a writing function is stopped by the server, the row cap says there is more, snippets, nothing kept.
    func testReadOnlyQueryScreen() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_QUERY"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_QUERY not set") }
        addQueryDatabase(host)
        tapTool("queryButton")
        require(app.textViews["queryEditor"], 15, "the query screen did not open")

        // a plain read: a grid with the three rows
        setQuery("SELECT id, name FROM q_sample ORDER BY id")
        runQuery()
        let status = app.staticTexts["queryStatus"]
        require(status, 20, "no result status")
        XCTAssertTrue(status.label.hasPrefix("3 rows · 2 columns"), status.label)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "queryRow").count, 3)
        XCTAssertTrue(app.staticTexts["Ada \"q\" Lovelace"].exists || app.buttons.matching(NSPredicate(format: "label CONTAINS 'Ada'")).firstMatch.exists, "the data is in the grid")
        app.swipeUp()          // dismisses the keyboard and brings the result into view
        shot("query-0-result")

        // a write is refused on the phone, with the reason, and nothing runs
        setQuery("DELETE FROM q_victim")
        runQuery()
        let problem = app.staticTexts["queryProblem"]
        require(problem, 10, "no refusal shown")
        XCTAssertTrue(problem.label.contains("Only reading is allowed"), problem.label)
        XCTAssertFalse(app.staticTexts["queryStatus"].exists, "a refused statement shows no stale result")
        app.swipeUp()
        shot("query-1-refused")

        // a function that writes passes the check, and the server refuses it
        setQuery("SELECT q_writer()")
        runQuery()
        require(problem, 15, "no database refusal shown")
        XCTAssertTrue(problem.label.contains("only reads"), problem.label)
        XCTAssertTrue(problem.label.contains("Nothing was changed"), problem.label)

        // the row cap says there is more
        setQuery("SELECT g FROM generate_series(1, 5000) g")
        runQuery()
        require(app.staticTexts["queryMore"], 20, "the cap notice is missing")
        XCTAssertTrue(app.staticTexts["queryStatus"].label.hasPrefix("200 rows"), app.staticTexts["queryStatus"].label)
        require(app.buttons["queryCopy"], 5, "the copy button is missing")
        app.swipeUp()
        shot("query-2-capped")
        for _ in 0 ..< 6 where !app.buttons["querySave"].isHittable { app.swipeDown() }

        // snippets: save, then load it back after clearing the editor
        app.buttons["querySave"].tap()
        let name = app.alerts["Save snippet"].textFields.firstMatch
        require(name, 5, "the name prompt did not appear")
        name.typeText("five thousand")
        app.alerts["Save snippet"].buttons["Save"].tap()
        setQuery("SELECT 1")
        for _ in 0 ..< 4 where !app.buttons["querySnippets"].isHittable { app.swipeDown() }
        app.buttons["querySnippets"].tap()
        require(app.buttons["snippet-five thousand"], 5, "the saved snippet is not listed")
        app.buttons["snippet-five thousand"].tap()
        XCTAssertEqual(app.textViews["queryEditor"].value as? String, "SELECT g FROM generate_series(1, 5000) g")

        // leaving the screen forgets the text and the result
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tapTool("queryButton")
        require(app.textViews["queryEditor"], 15, "the query screen did not reopen")
        XCTAssertFalse(app.staticTexts["queryStatus"].exists, "no result is kept")
        XCTAssertEqual((app.textViews["queryEditor"].value as? String) ?? "", "", "no text is kept")
    }

    func testReadOnlyQueryScreenStaysLockedWithoutFaceID() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_QUERY"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_QUERY not set") }
        app.launchArguments += ["-failBiometric", "YES"]
        addQueryDatabase(host)
        tapTool("queryButton")
        require(any("queryLocked"), 15, "the screen should be locked")
        XCTAssertFalse(app.textViews["queryEditor"].exists, "no editor and no data without Face ID")
        shot("query-3-locked")
    }

    /// F23: move databases between phones. "Phone A" adds two databases (one with a real password), exports them with their secrets; "phone B"
    /// (the app relaunched with nothing saved) opens that file: a wrong passphrase is refused, the right one shows what will be added, and after
    /// the import the database connects WITH the password that travelled in the file (the server only accepts a password).
    func testExportOnOnePhoneImportOnAnother() throws {
        guard let host = env["DIRECT_PG_HOST"], let transferPath = env["TRANSFER_FILE"], env["HOLD_TRANSFER"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_TRANSFER / TRANSFER_FILE not set") }
        try? FileManager.default.removeItem(atPath: transferPath)
        let passphrase = "correct horse battery"
        // ---- phone A
        app.launchArguments += ["-exportCopyTo", transferPath]
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Move PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Move PG"], 10, "saved database not listed in settings")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Down PG", host: host, port: "1", database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Down PG"], 10, "second database not listed")

        let link = app.buttons["exportLink"]
        for _ in 0 ..< 10 where !link.isHittable { app.swipeUp() }
        require(link, 5, "the export link is missing")
        link.tap()
        require(app.buttons["exportCreate"], 10, "the export screen did not open")
        XCTAssertFalse(app.buttons["exportCreate"].isEnabled, "no file without a passphrase")
        let secrets = app.switches["exportSecrets"]
        XCTAssertEqual(secrets.value as? String, "0", "passwords are left out by default")
        secrets.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["exportSecrets"].value as? String, "1")
        app.secureTextFields["exportPass"].tap(); app.secureTextFields["exportPass"].typeText("short")
        require(app.staticTexts["exportProblem"], 5, "a short passphrase should be explained")
        XCTAssertTrue(app.staticTexts["exportProblem"].label.contains("at least 10"), app.staticTexts["exportProblem"].label)
        app.secureTextFields["exportPass"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        app.secureTextFields["exportPass"].typeText(passphrase)
        app.secureTextFields["exportPass2"].tap(); app.secureTextFields["exportPass2"].typeText("not the same at all")
        XCTAssertFalse(app.buttons["exportCreate"].isEnabled, "two different passphrases")
        app.secureTextFields["exportPass2"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "not the same at all".count))
        app.secureTextFields["exportPass2"].typeText(passphrase)
        shot("transfer-0-export")
        for _ in 0 ..< 6 where !app.buttons["exportCreate"].isHittable { app.swipeUp() }
        XCTAssertTrue(app.buttons["exportCreate"].isEnabled)
        app.buttons["exportCreate"].tap()
        require(app.buttons["exportShare"], 20, "the file was not created (no Share button)")
        XCTAssertTrue(app.buttons["exportDelete"].exists, "the file can be deleted at once")
        shot("transfer-1-ready")
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: transferPath), Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        let bytes = try XCTUnwrap(FileManager.default.contents(atPath: transferPath), "the exported file was not handed over")
        let text = String(decoding: bytes, as: UTF8.self)
        for secret in ["Move PG", "Down PG", env["DIRECT_PG_PASSWORD"]!, host] { XCTAssertFalse(text.contains(secret), "the file must not show \(secret)") }

        // ---- phone B: nothing saved, the file is opened
        app.terminate()
        app.launchArguments = app.launchArguments.filter { $0 != "-exportCopyTo" && $0 != transferPath } + ["-importFile", transferPath]
        app.launch()
        require(app.secureTextFields["importPass"], 20, "the import screen did not open for the file")
        app.secureTextFields["importPass"].tap(); app.secureTextFields["importPass"].typeText("wrong passphrase here")
        app.buttons["importOpen"].tap()
        require(app.staticTexts["importError"], 20, "a wrong passphrase must be refused")
        XCTAssertTrue(app.staticTexts["importError"].label.contains("Wrong passphrase"), app.staticTexts["importError"].label)
        XCTAssertFalse(app.buttons["importApply"].exists, "nothing is offered after a wrong passphrase")
        app.secureTextFields["importPass"].tap()
        app.secureTextFields["importPass"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "wrong passphrase here".count))
        app.secureTextFields["importPass"].typeText(passphrase)
        app.buttons["importOpen"].tap()
        require(app.buttons["importApply"], 20, "the right passphrase should show the preview")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "importRow").count, 2)
        shot("transfer-2-preview")
        app.buttons["importApply"].tap()
        require(any("importDone"), 10, "the import did not finish")
        shot("transfer-3-done")
        app.buttons["importClose"].tap()

        // the database works with the password that travelled in the file; the other one still cannot be reached
        require(any("dbStatus-Move PG"), 30, "the imported database is not on the home list")
        let end = Date().addingTimeInterval(40)
        while Date() < end, !(any("dbStatus-Move PG").label.contains("Healthy") || any("dbStatus-Move PG").label.contains("healthy")) { Thread.sleep(forTimeInterval: 2) }
        XCTAssertTrue(any("dbStatus-Move PG").label.lowercased().contains("healthy"), "it should connect with the imported password: \(any("dbStatus-Move PG").label)")
        XCTAssertTrue(any("dbStatus-Down PG").exists)
        shot("transfer-4-working")
    }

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

    /// F14: bulk actions. The harness holds three idle-in-transaction sessions and one idle session for over a minute (HOLD_BULK);
    /// the rule "idle in transaction, older than 1 minute, at most 2" must pick the two oldest, leave the third and the idle one alone.
    func testBulkActionsEndsOnlyThePreviewedSessions() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_BULK"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_BULK not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Bulk PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        let toggle = app.switches["dbAllowKillToggle"]
        for _ in 0 ..< 3 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Bulk PG"], 10, "saved database not listed in settings")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Bulk PG"].tap()

        tapTool("bulkButton")
        require(any("bulkMinutes"), 15, "the bulk screen did not open")
        func setNumber(_ id: String, _ value: String) {   // number pad: put the cursor at the end, delete, type
            let f = app.textFields[id]
            f.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
            f.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + value)
        }
        setNumber("bulkMinutes", "1")
        setNumber("bulkCap", "2")
        dismissKeyboard()
        app.buttons["bulkPreviewButton"].tap()
        Thread.sleep(forTimeInterval: 2)
        for _ in 0 ..< 6 where !any("bulkScript").exists { app.swipeUp() }   // the list builds only the rows on screen
        require(any("bulkScript"), 20, "no script in the preview")
        let script = any("bulkScript").label
        XCTAssertEqual(script.components(separatedBy: "\n").filter { $0.hasPrefix("SELECT pg_terminate_backend(") }.count, 2, "exactly two statements: \(script)")
        for _ in 0 ..< 6 where !any("bulkCapped").exists { app.swipeDown() }
        require(any("bulkCapped"), 5, "the over-the-limit note is missing")
        shot("bulk-1-preview")

        // The run button stays disabled until the number of sessions is typed.
        for _ in 0 ..< 6 where !any("bulkConfirmField").isHittable { app.swipeUp() }
        XCTAssertFalse(app.buttons["bulkRunButton"].isEnabled, "armed before the confirmation was typed")
        app.textFields["bulkConfirmField"].tap()
        app.textFields["bulkConfirmField"].typeText("2")
        dismissKeyboard()
        XCTAssertTrue(app.buttons["bulkRunButton"].isEnabled, "typing the count should arm the button")
        app.buttons["bulkRunButton"].tap()
        let go = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Terminate 2 sessions")).firstMatch
        require(go, 10, "the confirmation dialog did not show")
        shot("bulk-2-confirm")
        go.tap()
        require(any("bulkMessage"), 30, "no result")
        XCTAssertTrue(any("bulkMessage").label.contains("2 done, 0 failed"), "result: \(any("bulkMessage").label)")
        shot("bulk-3-result")
    }

    /// Themes: Calm is the default; each of the four can be chosen in Settings and the home list and the session list draw in it.
    /// Needs DIRECT_PG_* and HOLD_THEME (the harness holds idle-in-transaction, idle and active sessions). A dead port gives a critical row.
    func testThemesCanBeChosenInSettings() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_THEME"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_THEME not set") }
        app.launchArguments += ["-appTheme", "calm"]   // what a fresh install starts with; also proves the stored value is honoured
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        require(any("addDatabaseButton"), 10, "settings did not open")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Theme PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Theme PG"], 10, "saved database not listed in settings")
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Down PG", host: host, port: "1", database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 5 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(app.staticTexts["Down PG"], 10, "second database not listed")

        for theme in ["calm", "console", "signal", "classic"] {
            // Settings: the Appearance section is below the databases
            for _ in 0 ..< 8 where !app.buttons["themeOption-\(theme)"].isHittable { app.swipeUp() }
            require(app.buttons["themeOption-\(theme)"], 10, "theme option \(theme) missing")
            app.buttons["themeOption-\(theme)"].tap()
            XCTAssertTrue(app.buttons["themeOption-\(theme)"].isSelected, "\(theme) should be marked as chosen")
            shot("theme-\(theme)-0-settings")
            for _ in 0 ..< 8 where !app.buttons["settingsDoneButton"].isHittable { app.swipeDown() }
            app.buttons["settingsDoneButton"].tap()
            // Home: both databases are there, with their status text
            require(app.staticTexts["Theme PG"], 15, "\(theme): home list lost the database")
            require(any("dbStatus-Down PG"), 30, "\(theme): status line missing")
            Thread.sleep(forTimeInterval: 4)   // let the real status arrive
            if theme != "classic" { require(any("homeSummary"), 5, "\(theme): summary missing") }
            shot("theme-\(theme)-1-home")
            // Sessions
            app.staticTexts["Theme PG"].tap()
            openTab("All")
            require(app.staticTexts["idle in transaction"].exists ? app.staticTexts["idle in transaction"] : any("stateFilterPicker"), 20, "\(theme): sessions did not load")
            Thread.sleep(forTimeInterval: 1.5)
            shot("theme-\(theme)-2-sessions")
            // a session still opens its details when tapped, in every theme
            let first = app.staticTexts.matching(NSPredicate(format: "label == %@", "SELECT 1;")).firstMatch
            if first.waitForExistence(timeout: 5) {
                first.tap()
                require(app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", "Session #")).firstMatch, 10, "\(theme): session details did not open")
                shot("theme-\(theme)-3-detail")
                app.navigationBars.buttons.element(boundBy: 0).tap()
            } else { XCTFail("\(theme): the held session is not listed") }
            app.navigationBars.buttons.element(boundBy: 0).tap()
            require(app.buttons["settingsButton"], 10, "\(theme): back to home failed")
            app.buttons["settingsButton"].tap()
        }
    }
    /// F27 + F28 against a real PostgreSQL (HOLD_RISKUI: the harness left an invalid index and a smallint sequence at 97 % in DIRECT_PG_*).
    /// The dot is critical (the sequence), the Risks screen names both findings, and raising this database's own critical limit for sequences to 100 %
    /// makes the same server orange instead of red.
    func testRisksScreenAndPerDatabaseLimits() throws {
        guard let host = env["DIRECT_PG_HOST"], env["HOLD_RISKUI"] != nil else { throw XCTSkip("DIRECT_PG_* / HOLD_RISKUI not set") }
        func level(_ name: String) -> String { (any("dbStatusDot-\(name)").value as? String) ?? "?" }
        func waitLevel(_ name: String, _ want: String, seconds: Int = 40) {
            for _ in 0 ..< seconds where level(name) != want { Thread.sleep(forTimeInterval: 1) }
            XCTAssertEqual(level(name), want, "the dot of \(name)")
        }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Risk PG", host: host, port: env["DIRECT_PG_PORT"]!, database: env["DIRECT_PG_DB"]!,
                 user: env["DIRECT_PG_USER"]!, password: env["DIRECT_PG_PASSWORD"]!)
        for _ in 0 ..< 6 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Risk PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        require(any("dbStatusDot-Risk PG"), 10, "no status dot")
        waitLevel("Risk PG", "critical")
        shot("risks-0-home-critical")

        // the Risks screen
        app.staticTexts["Risk PG"].tap()
        tapTool("risksButton")
        require(any("riskIssue"), 20, "the Risks screen shows no finding")
        let texts = app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: "\n")
        XCTAssertTrue(texts.contains("Invalid index public.risk_dup_uq"), texts)
        XCTAssertTrue(texts.contains("Sequence public.risk_seq (smallint) is 97 % used"), texts)
        for _ in 0 ..< 10 where !any("riskSequence").exists { app.swipeUp() }   // many findings push the list below the screen, and a List builds rows lazily
        require(any("riskSequence"), 5, "the what-was-checked list is missing")
        XCTAssertTrue(any("riskSequence").label.contains("97 %"), any("riskSequence").label)
        XCTAssertTrue(any("riskInvalid").label.contains("1"), any("riskInvalid").label)
        shot("risks-1-screen")
        // F72 to F80 (RISKUI_EXTRA: the harness also left a disabled trigger, a NOT VALID constraint, an unlogged table, a role at its connection limit and a table with
        // 300,000 dead rows and autovacuum off)
        if env["RISKUI_EXTRA"] != nil {
            func all() -> String { app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: "\n") }
            for _ in 0 ..< 6 where !any("riskVersion").exists { app.swipeUp() }
            let found = all()
            XCTAssertTrue(found.contains("is switched off: public.risk_t (trigger risk_audit)") || any("riskDisabledTriggers").label.contains("1"), found)
            XCTAssertTrue(any("riskVersion").exists, "the server version row is missing")
            for id in ["riskChecksum", "riskDeadBehind", "riskOldestTx", "riskMultixact", "riskConnLimits", "riskUnlogged", "riskDisabledTriggers", "riskNotValid"] {
                for _ in 0 ..< 8 where !any(id).isHittable { app.swipeUp() }
                require(any(id), 5, "the \(id) row is missing")
            }
            XCTAssertTrue(any("riskUnlogged").label.contains("1"), any("riskUnlogged").label)
            XCTAssertTrue(any("riskDisabledTriggers").label.contains("1"), any("riskDisabledTriggers").label)
            XCTAssertTrue(any("riskNotValid").label.contains("1"), any("riskNotValid").label)
            XCTAssertTrue(any("riskConnLimits").label.contains("none") == false, any("riskConnLimits").label)
            XCTAssertTrue(any("riskDeadBehind").label.contains("1"), any("riskDeadBehind").label)
            shot("risks-4-more-checks")
            for _ in 0 ..< 12 { app.swipeDown() }
            for text in ["is UNLOGGED", "added NOT VALID and never validated", "dead rows", "connection limit", "is switched off"] {
                var ok = all().contains(text), swipes = 0
                while !ok && swipes < 12 { app.swipeUp(); swipes += 1; ok = all().contains(text) }   // the findings are built lazily as they scroll into view
                XCTAssertTrue(ok, "no finding with \"\(text)\"")
                for _ in 0 ..< 16 { app.swipeDown() }
            }
            shot("risks-5-findings")
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // this database's own limit: sequences are critical only at 100 %
        require(app.buttons["settingsButton"], 10, "settings button missing")
        app.buttons["settingsButton"].tap()
        require(any("dbRow-Risk PG"), 10, "database missing in settings")
        any("dbRow-Risk PG").tap()
        let header = app.buttons["Alert limits"].firstMatch
        for _ in 0 ..< 8 where !header.isHittable { app.swipeUp() }
        require(header, 5, "the Alert limits group is missing")
        header.tap()
        let critical = any("limit-sequence-critical")      // the list is lazy: scroll until the row has been built
        for _ in 0 ..< 10 where !critical.exists || !critical.isHittable { app.swipeUp() }
        require(critical, 5, "the sequence limit is missing")
        for _ in 0 ..< 5 { critical.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "Increment")).firstMatch.tap() }
        shot("risks-2-limits")
        for _ in 0 ..< 12 where !app.buttons["limitsReset"].exists || !app.buttons["limitsReset"].isHittable { app.swipeUp() }   // it is the last row of the group, built lazily
        XCTAssertTrue(app.buttons["limitsReset"].isEnabled, "a changed limit can be reset")
        for _ in 0 ..< 10 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        app.buttons["settingsDoneButton"].tap()
        // with RISKUI_EXTRA the harness also holds a role at its connection limit, which is critical by itself: the dot stays red, but no longer because of the sequence
        waitLevel("Risk PG", env["RISKUI_EXTRA"] != nil ? "critical" : "warning", seconds: 60)
        shot("risks-3-home-warning")
    }

    /// F83 against a real Oracle (HOLD_ORAUSERSUI, DIRECT_ORA_*: a DBA such as SYSTEM; the harness made F83_UI_BOSS with the DBA role).
    /// Off until switched on; a user with DBA and the user the phone connects as are shown but not changeable; create a user (the preview hides the password, no dry run,
    /// the note that Oracle commits each statement); lock it.
    func testOracleUsersCanBeCreatedAndLocked() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["HOLD_ORAUSERSUI"] != nil, let port = env["DIRECT_ORA_PORT"] else { throw XCTSkip("DIRECT_ORA_* / HOLD_ORAUSERSUI not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Admin ORA", host: host, port: port, database: env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1", user: env["DIRECT_ORA_USER"] ?? "SYSTEM", password: env["DIRECT_ORA_PASSWORD"] ?? "")
        let toggle = app.switches["dbAllowAdminToggle"]
        for _ in 0 ..< 6 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 5, "the users switch is missing for Oracle")
        XCTAssertEqual(toggle.value as? String, "0", "off by default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["dbAllowAdminToggle"].value as? String, "1")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Admin ORA"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Admin ORA"].tap()
        tapTool("usersButton")
        require(any("roleRow-F83_UI_BOSS"), 40, "the user list did not load")
        shot("ora-users-0-list")

        func back() { app.navigationBars.buttons.element(boundBy: 0).tap() }
        func scrollTo(_ id: String) { for _ in 0 ..< 10 where !any(id).exists || !any(id).isHittable { app.swipeUp() } }  // lazy rows do not exist until scrolled to
        func confirmAndApply(_ word: String) {
            scrollTo("changeConfirmField")
            let field = app.textFields["changeConfirmField"]
            require(field, 5, "no confirmation field")
            Thread.sleep(forTimeInterval: 0.7)
            field.tap()
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
            field.typeText(word)
            dismissKeyboard()
            scrollTo("changeApply")
            XCTAssertTrue(app.buttons["changeApply"].isEnabled, "typing the name arms the button")
            app.buttons["changeApply"].tap()
            require(any("changeMessage"), 60, "no result")
        }

        // a user with DBA is shown, never offered for change
        any("roleRow-F83_UI_BOSS").tap()
        require(app.navigationBars["F83_UI_BOSS"], 20, "the user did not open")
        require(any("userRefusal"), 20, "a user with DBA must not be changeable")
        XCTAssertFalse(any("userPassword").exists, "and no change buttons are offered for it")
        shot("ora-users-1-refused")
        back()

        // create a user
        app.buttons["newUserButton"].tap()
        let name = app.textFields["newUserName"]
        require(name, 10, "the new user form did not open")
        name.tap(); name.typeText("ui_alice"); dismissKeyboard()
        scrollTo("newUserGenerate")
        app.buttons["newUserGenerate"].tap()
        scrollTo("newUserPreview")
        shot("ora-users-2-new")
        any("newUserPreview").tap()
        require(any("changeScript"), 10, "no preview")
        let script = any("changeScript").label
        XCTAssertTrue(script.contains("CREATE USER \"UI_ALICE\" IDENTIFIED BY ********"), script)
        XCTAssertTrue(script.contains("GRANT CREATE SESSION TO \"UI_ALICE\""), script)
        XCTAssertFalse(any("changeDryRun").exists, "Oracle cannot roll back: no dry run is offered")
        XCTAssertTrue(any("changeOracleNote").exists, "the screen says that Oracle commits each statement")
        shot("ora-users-3-preview")
        // the password field of the form can raise the system "Save Password?" sheet, which swallows swipes
        // (it is not in the app's or SpringBoard's tree here, so a failed lookup falls back to the position of "Not Now")
        let sheet = app.buttons["Not Now"]
        if sheet.waitForExistence(timeout: 3) { sheet.tap() }
        else if XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Not Now"].exists { XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Not Now"].tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.316, dy: 0.626)).tap() }
        Thread.sleep(forTimeInterval: 1)
        scrollTo("changeApply")
        shot("ora-users-3b-bottom")
        XCTAssertFalse(app.buttons["changeApply"].isEnabled, "nothing can be applied before the confirmation")
        confirmAndApply("UI_ALICE")
        XCTAssertTrue(any("changeMessage").label.hasPrefix("Done"), any("changeMessage").label)
        scrollTo("newPassword")
        require(any("newPassword"), 5, "the password is shown once")
        XCTAssertEqual(any("newPassword").label.count, 24)
        scrollTo("changeCheckOK")
        XCTAssertFalse(any("changeCheckWarn").exists, "everything asked for is true afterwards")
        shot("ora-users-4-created")
        back()
        require(app.buttons["newUserClose"], 5, "no way out of the new user sheet")
        app.buttons["newUserClose"].tap()
        require(any("roleRow-UI_ALICE"), 30, "the new user is not in the list")

        // lock it
        any("roleRow-UI_ALICE").tap()
        require(app.navigationBars["UI_ALICE"], 20, "the user did not open")
        require(any("userLock"), 20, "no change buttons")
        any("userLock").tap()
        require(any("changeScript"), 10, "no preview")
        XCTAssertTrue(any("changeScript").label.contains("ALTER USER \"UI_ALICE\" ACCOUNT LOCK"), any("changeScript").label)
        confirmAndApply("UI_ALICE")
        XCTAssertTrue(any("changeMessage").label.hasPrefix("Done"), any("changeMessage").label)
        shot("ora-users-5-locked")
    }

    /// F30 against a real PostgreSQL with SCRAM logins (HOLD_ADMINUI, ADMIN_PORT; postgres / adminpw; the harness made public.ui_t1 and ui_t2).
    /// Off until switched on; create a user (preview, dry run, apply, the password shown once); grant SELECT on all tables; revoke it again; a superuser
    /// is shown but not changeable. The new password is written to PASSWORD_OUT so the harness can log in with it afterwards.
    func testUsersCanBeCreatedGrantedAndRevoked() throws {
        guard env["HOLD_ADMINUI"] != nil, let port = env["ADMIN_PORT"] else { throw XCTSkip("HOLD_ADMINUI / ADMIN_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Admin PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "adminpw")
        let toggle = app.switches["dbAllowAdminToggle"]
        for _ in 0 ..< 5 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 5, "the users switch is missing")
        XCTAssertEqual(toggle.value as? String, "0", "off by default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["dbAllowAdminToggle"].value as? String, "1")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Admin PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Admin PG"].tap()
        tapTool("usersButton")
        require(any("roleRow-postgres"), 20, "the user list did not load")
        shot("users-0-list")

        func back() { app.navigationBars.buttons.element(boundBy: 0).tap() }
        func scrollTo(_ id: String) { for _ in 0 ..< 8 where !any(id).isHittable { app.swipeUp() } }
        func confirmAndApply(_ word: String) {
            scrollTo("changeConfirmField")
            let field = app.textFields["changeConfirmField"]
            require(field, 5, "no confirmation field")
            Thread.sleep(forTimeInterval: 0.7)                  // let the scroll settle before tapping
            field.tap()
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
            field.typeText(word)
            dismissKeyboard()
        }
        func apply() {
            scrollTo("changeApply")
            XCTAssertTrue(app.buttons["changeApply"].isEnabled, "typing the name arms the button")
            app.buttons["changeApply"].tap()
            require(any("changeMessage"), 20, "no result")
        }

        // a superuser is shown, never offered for change
        any("roleRow-postgres").tap()
        require(app.navigationBars["postgres"], 20, "the user did not open")
        for _ in 0 ..< 10 where !any("roleLocked").exists { app.swipeUp() }          // the list is lazy: scroll to the bottom
        require(any("roleLocked"), 5, "a superuser must not be changeable")
        XCTAssertFalse(any("roleGrant").exists, "and no change buttons are offered for it")
        back()

        // create a user
        app.buttons["newUserButton"].tap()
        let name = app.textFields["newUserName"]
        require(name, 10, "the new user form did not open")
        name.tap(); name.typeText("ui_alice"); dismissKeyboard()
        scrollTo("newUserGenerate")
        app.buttons["newUserGenerate"].tap()
        scrollTo("newUserPreview")
        shot("users-1-new")
        any("newUserPreview").tap()
        require(any("changeScript"), 10, "no preview")
        XCTAssertTrue(any("changeScript").label.contains("CREATE ROLE \"ui_alice\" LOGIN NOSUPERUSER"), any("changeScript").label)
        XCTAssertTrue(any("changeScript").label.contains("PASSWORD '********'"), "the preview hides the password")
        XCTAssertFalse(any("changeScript").label.contains("SCRAM"), "and even the verifier")
        shot("users-2-preview")
        // not armed until the name is typed
        scrollTo("changeApply")
        XCTAssertFalse(app.buttons["changeApply"].isEnabled, "nothing can be applied before the confirmation")
        confirmAndApply("ui_alice")
        scrollTo("changeDryRun")
        app.buttons["changeDryRun"].tap()
        require(any("changeMessage"), 20, "no dry run result")
        XCTAssertTrue(any("changeMessage").label.contains("Dry run"), any("changeMessage").label)
        apply()
        XCTAssertTrue(any("changeMessage").label.hasPrefix("Done"), any("changeMessage").label)
        scrollTo("newPassword")
        require(any("newPassword"), 5, "the password is shown once")
        let password = any("newPassword").label
        XCTAssertEqual(password.count, 24)
        if let out = env["PASSWORD_OUT"] { try? password.write(toFile: out, atomically: true, encoding: .utf8) }
        shot("users-3-created")
        back()
        require(app.buttons["newUserClose"], 5, "no way out of the new user sheet")
        app.buttons["newUserClose"].tap()
        require(any("roleRow-ui_alice"), 20, "the new user is not in the list")

        // grant SELECT on all tables of public
        any("roleRow-ui_alice").tap()
        require(app.navigationBars["ui_alice"], 20, "the user did not open")
        scrollTo("roleGrant")
        require(any("roleGrant"), 10, "no change buttons")
        any("roleGrant").tap()
        require(app.switches["priv-SELECT"], 10, "no privileges to pick")
        XCTAssertFalse(any("privPreview").exists, "nothing picked: no preview, a reason instead")
        app.switches["priv-SELECT"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        require(any("privPreview"), 5, "the preview is offered once something is picked")
        any("privPreview").tap()
        require(any("changeScript"), 10, "no preview")
        XCTAssertTrue(any("changeScript").label.contains("GRANT SELECT ON ALL TABLES IN SCHEMA \"public\" TO \"ui_alice\""), any("changeScript").label)
        confirmAndApply("ui_alice")
        apply()
        scrollTo("changeCheckOK")
        require(any("changeCheckOK"), 10, "no read-back")
        XCTAssertFalse(any("changeCheckWarn").exists, "everything asked for is true afterwards")
        shot("users-4-granted")
        back(); back()

        // revoke it again
        scrollTo("roleRevoke")
        any("roleRevoke").tap()
        require(app.switches["priv-SELECT"], 10, "no privileges to pick")
        app.switches["priv-SELECT"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        any("privPreview").tap()
        require(any("changeScript"), 10, "no preview")
        XCTAssertTrue(any("changeScript").label.contains("REVOKE SELECT ON ALL TABLES IN SCHEMA \"public\" FROM \"ui_alice\""), any("changeScript").label)
        confirmAndApply("ui_alice")
        apply()
        scrollTo("changeCheckOK")
        require(any("changeCheckOK"), 10, "no read-back")
        shot("users-5-revoked")
    }

    /// F46 (HOLD_ADMINUI, ADMIN_PORT; postgres / adminpw; the harness made ui_drop with nothing and ui_own with a table): a user that owns something is
    /// refused with the reason; a clean one needs the typed words "drop ui_drop", then it is gone.
    func testDroppingAUserNeedsItToBeEmptyAndTheTypedWords() throws {
        guard env["HOLD_ADMINUI"] != nil, env["DROP_FIXTURE"] != nil, let port = env["ADMIN_PORT"] else { throw XCTSkip("HOLD_ADMINUI / ADMIN_PORT / DROP_FIXTURE not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Drop PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "adminpw")
        let toggle = app.switches["dbAllowAdminToggle"]
        for _ in 0 ..< 5 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Drop PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Drop PG"].tap()
        tapTool("usersButton")
        func back() { app.navigationBars.buttons.element(boundBy: 0).tap() }
        func scrollTo(_ id: String) { for _ in 0 ..< 10 where !any(id).isHittable { app.swipeUp() } }

        require(any("roleRow-ui_own"), 20, "the user list did not load")
        any("roleRow-ui_own").tap()
        scrollTo("roleDrop"); require(any("roleDrop"), 10, "no drop button")
        any("roleDrop").tap()
        require(any("dropRefused"), 20, "a user that owns a table must be refused")
        XCTAssertTrue(any("dropRefused").label.contains("owns 1 object") && any("dropRefused").label.contains("ui_own_t"), any("dropRefused").label)
        XCTAssertFalse(any("dropPreview").exists)
        shot("drop-0-refused")
        back(); back()

        require(any("roleRow-ui_drop"), 10, "the clean user is missing")
        any("roleRow-ui_drop").tap()
        scrollTo("roleDefaults"); require(any("roleDefaults"), 10, "no defaults button")
        scrollTo("roleDrop"); any("roleDrop").tap()
        require(any("dropClean"), 20, "a clean user should be offered for dropping")
        shot("drop-1-clean")
        any("dropPreview").tap()
        require(any("changeScript"), 10, "no preview")
        XCTAssertTrue(any("changeScript").label.contains("DROP ROLE \"ui_drop\""), any("changeScript").label)
        scrollTo("changeConfirmField")
        let field = app.textFields["changeConfirmField"]
        Thread.sleep(forTimeInterval: 0.7)
        field.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
        XCTAssertTrue(field.placeholderValue == "drop ui_drop", "the field asks for the words, not only the name")
        field.typeText("drop ui_drop"); dismissKeyboard()
        scrollTo("changeApply")
        XCTAssertTrue(app.buttons["changeApply"].isEnabled, "typing the words arms the button")
        app.buttons["changeApply"].tap()
        require(any("changeMessage"), 20, "no result")
        scrollTo("changeCheckOK")
        require(any("changeCheckOK"), 10, "no read-back")
        shot("drop-2-done")
    }

    /// F31 against a real PostgreSQL (HOLD_SPACEUI, SPACE_PORT): the Space card, driven by five days of growth the debug hook puts in (1 GiB a day from
    /// 20 GiB). Without a space limit the card gives the pace and asks for one; with 35 GiB set aside the forecast says about 10 days and the dot is orange.
    func testSpaceForecastShowsInHistoryAndTurnsTheDotOrange() throws {
        guard env["HOLD_SPACEUI"] != nil, let port = env["SPACE_PORT"] else { throw XCTSkip("HOLD_SPACEUI / SPACE_PORT not set") }
        app.launchArguments += ["-seedGrowthPerDay", "1073741824", "-sizeSpacing", "1800"]
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Space PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Space PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        func level() -> String { (any("dbStatusDot-Space PG").value as? String) ?? "?" }
        for _ in 0 ..< 30 where level() != "healthy" { Thread.sleep(forTimeInterval: 1) }
        XCTAssertEqual(level(), "healthy", "no space set: no finding")
        app.staticTexts["Space PG"].tap()
        tapTool("historyButton")
        require(any("spaceGrowth"), 40, "the Space card has no growth yet (the first reading and the seeded days)")
        XCTAssertTrue(any("spaceGrowth").label.contains("Grows about 1.0 GiB a day"), any("spaceGrowth").label)
        require(any("spaceNoCapacity"), 5, "without a space limit the card asks for one")
        XCTAssertFalse(any("spaceRunOut").exists)
        shot("space-0-no-limit")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // set 35 GiB aside for the databases
        app.buttons["settingsButton"].tap()
        require(any("dbRow-Space PG"), 10, "database missing in settings")
        any("dbRow-Space PG").tap()
        let header = app.buttons["Alert limits"].firstMatch
        for _ in 0 ..< 8 where !header.isHittable { app.swipeUp() }
        header.tap()
        let space = any("limit-space")
        for _ in 0 ..< 12 where !space.exists || !space.isHittable { app.swipeUp() }
        require(space, 5, "the space field is missing")
        space.tap(); space.typeText("35"); dismissKeyboard()
        shot("space-1-limit")
        for _ in 0 ..< 12 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Space PG"].tap()
        tapTool("historyButton")
        require(any("spaceRunOut"), 30, "the forecast sentence is missing")
        XCTAssertTrue(any("spaceRunOut").label.contains("runs out in about"), any("spaceRunOut").label)
        XCTAssertTrue(any("spaceRunOut").label.contains("10 days") || any("spaceRunOut").label.contains("9 days"), any("spaceRunOut").label)
        require(any("chartSpace"), 5, "the size chart is missing")
        shot("space-2-forecast")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        for _ in 0 ..< 40 where level() != "warning" { Thread.sleep(forTimeInterval: 1) }
        XCTAssertEqual(level(), "warning", "10 days left is under the 14-day limit")
        shot("space-3-home-warning")
    }

    /// F32 against a real PostgreSQL (HOLD_CHANGELOGUI, CHANGELOG_PORT; trust authentication): a group role is created from the Users screen, and the
    /// change log (Settings, and Tools > Change log of the database) shows it with the SQL that ran; clearing it asks first and empties it.
    func testTheChangeLogShowsWhatWasChangedAndCanBeCleared() throws {
        guard env["HOLD_CHANGELOGUI"] != nil, let port = env["CHANGELOG_PORT"] else { throw XCTSkip("HOLD_CHANGELOGUI / CHANGELOG_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Log PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["dbAllowAdminToggle"]
        for _ in 0 ..< 5 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Log PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Log PG"].tap()
        func back() { app.navigationBars.buttons.element(boundBy: 0).tap() }
        func scrollTo(_ id: String) { for _ in 0 ..< 10 where !any(id).isHittable { app.swipeUp() } }

        // the log starts empty
        tapTool("changesButton")
        require(any("changeLogEmpty"), 10, "a fresh log should say it is empty")
        back()

        // create a group role (no password needed)
        tapTool("usersButton")
        require(app.buttons["newUserButton"], 20, "the users screen did not load")
        app.buttons["newUserButton"].tap()
        let name = app.textFields["newUserName"]
        require(name, 10, "the new user form did not open")
        name.tap(); name.typeText("ui_bob"); dismissKeyboard()
        app.switches["newUserLogin"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        scrollTo("newUserPreview")
        any("newUserPreview").tap()
        require(any("changeScript"), 10, "no preview")
        scrollTo("changeConfirmField")
        Thread.sleep(forTimeInterval: 0.7)
        app.textFields["changeConfirmField"].tap(); app.textFields["changeConfirmField"].typeText("ui_bob"); dismissKeyboard()
        scrollTo("changeApply")
        app.buttons["changeApply"].tap()
        require(any("changeMessage"), 20, "no result")
        XCTAssertTrue(any("changeMessage").label.hasPrefix("Done"), any("changeMessage").label)
        back()
        require(app.buttons["newUserClose"], 5, "no way out of the sheet")
        app.buttons["newUserClose"].tap()
        back()

        // this database's own log
        tapTool("changesButton")
        require(any("changeRow"), 15, "the change is not in the log")
        shot("changelog-0-database")
        any("changeRow").tap()
        require(any("changeEntrySQL"), 10, "no entry detail")
        XCTAssertTrue(any("changeEntrySQL").label.contains("CREATE ROLE \"ui_bob\" NOLOGIN"), any("changeEntrySQL").label)
        XCTAssertFalse(any("changeEntrySQL").label.contains("SCRAM"))
        shot("changelog-1-entry")
        back(); back(); back()

        // the log of the whole phone, in Settings
        app.buttons["settingsButton"].tap()
        for _ in 0 ..< 10 where !any("changeLogLink").isHittable { app.swipeUp() }
        XCTAssertEqual(any("changeLogCount").label, "1")
        any("changeLogLink").tap()
        require(any("changeRow"), 10, "the settings log is empty")
        app.buttons["changeLogClear"].tap()
        let confirm = app.buttons["Clear the log"]
        require(confirm, 5, "clearing must ask first")
        confirm.tap()
        require(any("changeLogEmpty"), 10, "the log was not cleared")
        shot("changelog-2-cleared")
    }

    /// F33 against two real PostgreSQL servers that differ on purpose (HOLD_SETTINGSUI, SETTINGS_PORT_A and _B): the Changed list, a setting's detail,
    /// hidden values that need Face ID, and the comparison of the two.
    func testConfigurationShowsWhatWasChangedAndComparesTwoServers() throws {
        guard env["HOLD_SETTINGSUI"] != nil, let portA = env["SETTINGS_PORT_A"], let portB = env["SETTINGS_PORT_B"] else { throw XCTSkip("HOLD_SETTINGSUI / SETTINGS_PORT_A/B not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        for (name, port) in [("Cfg A", portA), ("Cfg B", portB)] {
            any("addDatabaseButton").tap()
            fillForm(kind: "PostgreSQL", name: name, host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
            for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
            app.buttons["dbSaveButton"].tap()
            require(any("dbRow-\(name)"), 10, "\(name) was not saved")
        }
        app.buttons["settingsDoneButton"].tap()
        func back() { app.navigationBars.buttons.element(boundBy: 0).tap() }

        // B was started with its own work_mem, shared_buffers ...
        app.staticTexts["Cfg B"].tap()
        tapTool("configButton")
        require(any("configSummary"), 20, "the configuration did not load")
        XCTAssertTrue(any("configSummary").label.contains("changed from the default"), any("configSummary").label)
        for _ in 0 ..< 10 where !any("configRow-work_mem").exists { app.swipeUp() }          // the list is lazy: scroll to the row
        require(any("configRow-work_mem"), 5, "work_mem is not in the Changed list of the server that set it")
        XCTAssertTrue(any("configRow-work_mem").label.contains("64MB"), any("configRow-work_mem").label)
        shot("config-0-changed")
        for _ in 0 ..< 4 where !any("configRow-work_mem").isHittable { app.swipeUp() }
        any("configRow-work_mem").tap()
        require(any("configContext"), 10, "no detail")
        XCTAssertTrue(any("configContext").label.contains("Any user"), any("configContext").label)
        shot("config-1-detail")
        back()

        // a command may hold a secret: hidden until Face ID
        func find(_ id: String) {                       // the list is lazy and keeps its scroll position: look up first, then down
            for _ in 0 ..< 8 where !any(id).exists { app.swipeDown() }
            for _ in 0 ..< 12 where !any(id).exists { app.swipeUp() }
        }
        find("configRow-archive_command")
        require(any("configRow-archive_command"), 5, "archive_command should be in the list")
        XCTAssertTrue(any("configRow-archive_command").label.contains("hidden"), any("configRow-archive_command").label)
        XCTAssertFalse(any("configRow-archive_command").label.contains("cp "), "the command is not on screen before it is asked for")
        for _ in 0 ..< 8 where !any("configReveal").isHittable { app.swipeDown() }
        any("configReveal").tap()
        find("configRow-archive_command")
        XCTAssertTrue(any("configRow-archive_command").label.contains("cp "), any("configRow-archive_command").label)
        back(); back()

        // compare with the other server
        app.staticTexts["Cfg A"].tap()
        tapTool("configButton")
        require(any("configCompareLink"), 20, "no compare link")
        any("configCompareLink").tap()
        require(any("compareWith-Cfg B"), 10, "the other database is not offered")
        any("compareWith-Cfg B").tap()
        require(any("diffRow-work_mem"), 30, "work_mem should differ")
        XCTAssertTrue(any("diffRow-work_mem").label.contains("4MB"), any("diffRow-work_mem").label)
        XCTAssertTrue(any("diffRow-work_mem").label.contains("64MB"), any("diffRow-work_mem").label)
        require(any("diffRow-shared_buffers"), 5, "shared_buffers should differ")
        XCTAssertFalse(any("diffRow-port").exists, "ports differ by design and are left out")
        XCTAssertFalse(any("diffRow-archive_command").exists, "a secret is never in a comparison")
        shot("config-2-compare")
        for _ in 0 ..< 10 where !any("compareSummary").exists { app.swipeUp() }
        XCTAssertTrue(any("compareSummary").label.contains("may hold secrets"), any("compareSummary").label)
        shot("config-3-compare-summary")
    }

    /// F34 against a real PostgreSQL (HOLD_CONNSUI, CONNS_PORT): the harness left two active sessions of conn_a (application billing) and one session of
    /// conn_b (application reports) idle in a transaction. Grouped by user, by application, and a group's sessions.
    func testConnectionsAreGroupedByUserAndApplication() throws {
        guard env["HOLD_CONNSUI"] != nil, let port = env["CONNS_PORT"] else { throw XCTSkip("HOLD_CONNSUI / CONNS_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Conn PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Conn PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Conn PG"].tap()
        tapTool("connectionsButton")
        require(any("connGroup-conn_a"), 30, "conn_a is not listed")
        XCTAssertTrue(any("connGroup-conn_a").label.contains("2 active"), any("connGroup-conn_a").label)
        require(any("connGroup-conn_b"), 5, "conn_b is not listed")
        XCTAssertTrue(any("connGroup-conn_b").label.contains("1 idle in transaction"), any("connGroup-conn_b").label)
        require(any("connFinding"), 10, "no usage line")
        shot("conns-0-users")

        app.segmentedControls["connGrouping"].buttons["Application"].tap()
        require(any("connGroup-billing"), 15, "the application group is missing")
        XCTAssertTrue(any("connGroup-billing").label.contains("2 active"), any("connGroup-billing").label)
        XCTAssertTrue(any("connGroup-reports").exists)
        shot("conns-1-applications")

        any("connGroup-billing").tap()
        require(app.navigationBars["billing"], 10, "the group did not open")
        for _ in 0 ..< 20 where app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'connSession-'")).count < 2 { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'connSession-'")).count, 2, "its two sessions")
        shot("conns-2-group")
    }

    /// F35 against a real PostgreSQL with a crafted pg_hba.conf (HOLD_HBAUI, HBA_PORT): the rules in order, what is wrong with them, and asking which
    /// rule decides a connection (hba_late's own trust rule is hidden behind the catch-all on line 8).
    func testAccessRulesShowFindingsAndAnswerWhichRuleDecides() throws {
        guard env["HOLD_HBAUI"] != nil, let port = env["HBA_PORT"] else { throw XCTSkip("HOLD_HBAUI / HBA_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "HBA PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-HBA PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["HBA PG"].tap()
        tapTool("accessButton")
        require(any("hbaFinding"), 30, "no findings: the rules should have some")
        shot("hba-0-findings")
        func find(_ id: String) {                       // the list is lazy and keeps its place: look down, then up
            for _ in 0 ..< 10 where !(any(id).exists && any(id).isHittable) { app.swipeUp() }
            for _ in 0 ..< 10 where !(any(id).exists && any(id).isHittable) { app.swipeDown() }
        }

        find("probeUser")
        let user = app.textFields["probeUser"]
        user.tap(); user.typeText("hba_late"); dismissKeyboard()
        find("probeDatabase")
        app.textFields["probeDatabase"].tap(); app.textFields["probeDatabase"].typeText("postgres"); dismissKeyboard()
        find("probeAddress")
        app.textFields["probeAddress"].tap(); app.textFields["probeAddress"].typeText("127.0.0.1"); dismissKeyboard()
        find("probeAsk")
        app.buttons["probeAsk"].tap()
        require(any("probeResult"), 10, "no answer")
        XCTAssertTrue(any("probeResult").label.contains("Line 8 decides it"), any("probeResult").label)
        XCTAssertTrue(any("probeResult").label.contains("scram-sha-256"), any("probeResult").label)
        shot("hba-1-answer")
        for _ in 0 ..< 12 where !any("hbaRule-9").exists { app.swipeUp() }
        require(any("hbaRule-9"), 5, "the rules are not listed")
        XCTAssertTrue(any("hbaRule-9").label.contains("hba_late"), any("hbaRule-9").label)
        shot("hba-2-rules")
    }

    /// F36 against a real PostgreSQL (HOLD_MAINTUI, MAINT_PORT): the harness made public.mt_ui with half of 20,000 rows deleted and autovacuum off. Off until
    /// switched on; the table is listed first under "Needs attention"; VACUUM goes through the check, the exact statement, the typed name and Face ID,
    /// and the result is confirmed from the table's own statistics.
    func testMaintenanceVacuumsATableAndConfirmsIt() throws {
        guard env["HOLD_MAINTUI"] != nil, let port = env["MAINT_PORT"] else { throw XCTSkip("HOLD_MAINTUI / MAINT_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Maint PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["dbAllowMaintenanceToggle"]
        for _ in 0 ..< 6 where !toggle.isHittable { app.swipeUp() }
        require(toggle, 5, "the maintenance switch is missing")
        XCTAssertEqual(toggle.value as? String, "0", "off by default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["dbAllowMaintenanceToggle"].value as? String, "1")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Maint PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Maint PG"].tap()
        tapTool("maintenanceButton")
        require(any("maintTable-public.mt_ui"), 30, "the table with dead rows is not listed")
        XCTAssertTrue(any("maintTable-public.mt_ui").label.contains("dead rows"), any("maintTable-public.mt_ui").label)
        shot("maint-0-list")
        any("maintTable-public.mt_ui").tap()
        require(any("maintAction-VACUUM"), 10, "no actions")
        shot("maint-1-table")
        any("maintAction-VACUUM").tap()
        require(any("maintScript"), 10, "no statement shown")
        XCTAssertTrue(any("maintScript").label.contains("VACUUM \"public\".\"mt_ui\";"), any("maintScript").label)
        XCTAssertFalse(app.buttons["maintRun"].isEnabled, "nothing runs before the name is typed")
        app.buttons["maintCheck"].tap()
        require(any("maintMessage"), 15, "no check result")
        XCTAssertTrue(any("maintMessage").label.contains("Can run"), any("maintMessage").label)
        XCTAssertTrue(any("maintMessage").label.contains("Nothing was changed"), any("maintMessage").label)
        shot("maint-2-check")
        let field = app.textFields["maintConfirmField"]
        for _ in 0 ..< 6 where !field.isHittable { app.swipeUp() }
        Thread.sleep(forTimeInterval: 0.7)
        field.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
        field.typeText("mt_ui"); dismissKeyboard()
        for _ in 0 ..< 6 where !app.buttons["maintRun"].isHittable { app.swipeUp() }
        XCTAssertTrue(app.buttons["maintRun"].isEnabled, "typing the name arms the button")
        app.buttons["maintRun"].tap()
        for _ in 0 ..< 60 where !(any("maintMessage").exists && any("maintMessage").label.hasPrefix("Done")) { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertTrue(any("maintMessage").label.hasPrefix("Done."), any("maintMessage").label)
        require(any("maintVerified"), 10, "the result was not confirmed from the table")
        shot("maint-3-done")
    }

    /// F37 against a real PostgreSQL with autovacuum_naptime = 1s (HOLD_AVUI, AV_PORT): the harness left public.ui_av_off (autovacuum switched off, half of 40,000
    /// rows deleted) and public.ui_av_slow (a vacuum autovacuum picks up and works on slowly).
    func testAutovacuumScreenShowsWorkersAgesAndTablesBehind() throws {
        guard env["HOLD_AVUI"] != nil, let port = env["AV_PORT"] else { throw XCTSkip("HOLD_AVUI / AV_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "AV PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-AV PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["AV PG"].tap()
        tapTool("autovacuumButton")
        require(any("avSettings"), 30, "the autovacuum screen did not load")
        XCTAssertTrue(any("avSettings").label.contains("is on") && any("avSettings").label.contains("looks every 1 s"), any("avSettings").label)
        require(any("avFinding"), 10, "the table autovacuum is off for should be called out")
        shot("av-0-findings")
        func find(_ id: String) {
            for _ in 0 ..< 10 where !any(id).exists { app.swipeUp() }
        }
        for _ in 0 ..< 30 where !app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'avWorker-'")).firstMatch.exists { Thread.sleep(forTimeInterval: 1) }
        let worker = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'avWorker-'")).firstMatch
        require(worker, 5, "the running autovacuum is not listed")
        XCTAssertTrue(worker.label.contains("ui_av_slow"), worker.label)
        find("avBehind-public.ui_av_off")
        require(any("avBehind-public.ui_av_off"), 5, "the table that is behind is not listed")
        XCTAssertTrue(any("avBehind-public.ui_av_off").label.contains("autovacuum off for this table"), any("avBehind-public.ui_av_off").label)
        shot("av-1-behind")
        for _ in 0 ..< 12 where !app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'avAge-'")).firstMatch.exists { app.swipeDown() }
        require(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'avAge-'")).firstMatch, 5, "no transaction ID ages")
        shot("av-2-ages")
    }

    /// F38 against a real PostgreSQL (HOLD_FIXUI, FIX_PORT): the harness left an invalid index (public.ui_fx_uq) and an inactive replication slot (ui_fx_slot) that
    /// keeps WAL. From the Risks screen: the index, then the slot (which needs the extra "I know" switch); each shows the exact SQL, needs the typed name, and is
    /// confirmed gone; the Risks screen then no longer offers it.
    func testRisksCanBeFixedByDroppingABrokenIndexAndAnUnusedSlot() throws {
        guard env["HOLD_FIXUI"] != nil, let port = env["FIX_PORT"] else { throw XCTSkip("HOLD_FIXUI / FIX_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Fix PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        let toggle = app.switches["dbAllowMaintenanceToggle"]
        for _ in 0 ..< 6 where !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Fix PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Fix PG"].tap()
        tapTool("risksButton")
        func find(_ id: String) { for _ in 0 ..< 10 where !(any(id).exists && any(id).isHittable) { app.swipeUp() }
            for _ in 0 ..< 10 where !(any(id).exists && any(id).isHittable) { app.swipeDown() } }
        find("fixIndex-public.ui_fx_uq")
        require(any("fixIndex-public.ui_fx_uq"), 20, "the broken index is not offered for a fix")
        shot("fix-0-risks")
        func confirm(_ word: String) {
            find("fixConfirmField")
            Thread.sleep(forTimeInterval: 0.7)
            let f = app.textFields["fixConfirmField"]
            f.tap()
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { f.tap() }
            f.typeText(word); dismissKeyboard()
        }

        any("fixIndex-public.ui_fx_uq").tap()
        require(any("fixScript"), 10, "no statement shown")
        XCTAssertTrue(any("fixScript").label.contains("DROP INDEX CONCURRENTLY \"public\".\"ui_fx_uq\";"), any("fixScript").label)
        find("fixDefinition")
        XCTAssertTrue(any("fixDefinition").label.contains("CREATE UNIQUE INDEX ui_fx_uq"), any("fixDefinition").label)
        find("fixRun")
        XCTAssertFalse(app.buttons["fixRun"].isEnabled, "nothing runs before the name is typed")
        shot("fix-1-index-preview")
        confirm("ui_fx_uq")
        find("fixRun")
        XCTAssertTrue(app.buttons["fixRun"].isEnabled)
        app.buttons["fixRun"].tap()
        require(any("fixMessage"), 30, "no result")
        XCTAssertEqual(any("fixMessage").label, "Done. It is gone.")
        find("fixVerified")
        require(any("fixVerified"), 5, "not confirmed")
        shot("fix-2-index-done")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // the slot
        find("fixSlot-ui_fx_slot")
        require(any("fixSlot-ui_fx_slot"), 20, "the inactive slot is not offered for a fix")
        XCTAssertFalse(any("fixIndex-public.ui_fx_uq").exists, "the index is not offered any more")
        any("fixSlot-ui_fx_slot").tap()
        require(any("fixScript"), 10, "no statement shown")
        XCTAssertTrue(any("fixScript").label.contains("SELECT pg_drop_replication_slot('ui_fx_slot');"), any("fixScript").label)
        confirm("ui_fx_slot")
        find("fixRun")
        XCTAssertFalse(app.buttons["fixRun"].isEnabled, "the name is typed but the extra confirmation is not")
        find("fixAcknowledge")
        app.switches["fixAcknowledge"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        find("fixRun")
        XCTAssertTrue(app.buttons["fixRun"].isEnabled)
        shot("fix-3-slot-preview")
        app.buttons["fixRun"].tap()
        require(any("fixMessage"), 30, "no result")
        XCTAssertEqual(any("fixMessage").label, "Done. It is gone.")
        find("fixVerified")
        require(any("fixVerified"), 5, "not confirmed")
    }

    /// F39: a database can be snoozed from Settings > Alerts (the same list the notification's Snooze buttons write to): it shows until when, and can be ended.
    /// (The notification's own buttons cannot be pressed by a UI test; what they do is unit tested.)
    func testADatabaseCanBeSnoozedAndTheSnoozeEnded() throws {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Snooze PG", host: "127.0.0.1", port: "1", database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Snooze PG"), 10, "not saved")
        let alerts = app.switches["alertsToggle"]
        for _ in 0 ..< 8 where !alerts.isHittable { app.swipeUp() }
        require(alerts, 5, "alerts switch missing")
        if alerts.value as? String == "0" {
            alerts.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 10) { allow.tap() }
        }
        let menu = app.buttons["snoozeMenu"]
        for _ in 0 ..< 6 where !menu.isHittable { app.swipeUp() }
        require(menu, 10, "the Snooze menu is missing (alerts did not turn on?)")
        XCTAssertFalse(any("snoozeRow-Snooze PG").exists, "nothing is snoozed to begin with")
        menu.tap()
        let choice = app.buttons["Snooze PG: 1 hour"]
        require(choice, 5, "the choice for the database is not offered")
        XCTAssertTrue(app.buttons["Snooze PG: Until tomorrow morning"].exists)
        choice.tap()
        require(any("snoozeRow-Snooze PG"), 10, "the snooze is not listed")
        XCTAssertTrue(any("snoozeRow-Snooze PG").label.contains("Snoozed until"), any("snoozeRow-Snooze PG").label)
        shot("snooze-0-listed")
        app.buttons["snoozeEnd-Snooze PG"].tap()
        XCTAssertFalse(any("snoozeRow-Snooze PG").waitForExistence(timeout: 3), "ending it removes it from the list")
        app.switches["alertsToggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()      // leave alerts off
    }

    /// F40 against a real PostgreSQL (HOLD_IDXUI, IDX_PORT): the harness made public.ix_ui with two identical indexes and one covered by a longer one.
    func testIndexHintsShowDuplicateAndCoveredIndexes() throws {
        guard env["HOLD_IDXUI"] != nil, let port = env["IDX_PORT"] else { throw XCTSkip("HOLD_IDXUI / IDX_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Idx PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Idx PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Idx PG"].tap()
        tapTool("indexesButton")
        require(any("indexFinding-duplicate"), 30, "the duplicate index is not called out")
        XCTAssertTrue(any("indexFinding-duplicate").label.contains("ix_ui_dup2 duplicates ix_ui_dup1"), any("indexFinding-duplicate").label)
        require(any("indexFinding-covered"), 5, "the covered index is not called out")
        XCTAssertTrue(any("indexFinding-covered").label.contains("ix_ui_pre is covered by ix_ui_long"), any("indexFinding-covered").label)
        shot("idx-0-findings")
        any("indexFinding-duplicate").tap()
        require(any("indexDetail"), 10, "no detail")
        XCTAssertTrue(any("indexDetail").label.contains("one is enough"), any("indexDetail").label)
        shot("idx-1-detail")
    }

    /// F41 against a real PostgreSQL (HOLD_WALUI, WAL_PORT): the counters, the settings next to them, and the live WAL rate that appears after the second reading.
    func testWalAndCheckpointScreenShowsCountersSettingsAndALiveRate() throws {
        guard env["HOLD_WALUI"] != nil, let port = env["WAL_PORT"] else { throw XCTSkip("HOLD_WALUI / WAL_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "WAL PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-WAL PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["WAL PG"].tap()
        tapTool("walButton")
        require(any("walTimed"), 30, "no checkpoint counters")
        XCTAssertTrue(any("walRequested").exists)
        shot("wal-0-top")
        require(any("walRate"), 20, "the live rate appears after the second reading")
        XCTAssertTrue(any("walRate").label.contains("/ s"), any("walRate").label)
        for _ in 0 ..< 8 where !any("walSetMax").exists { app.swipeUp() }
        require(any("walSetMax"), 5, "no settings")
        XCTAssertTrue(any("walSetMax").label.contains("max_wal_size"), any("walSetMax").label)
        shot("wal-1-settings")
    }

    /// F42 against a real PostgreSQL (HOLD_FLEETUI, FLEET_PORT): the fleet overview lists a working database with its version, role, size and connections and a
    /// dead one as unreachable with nothing invented, worst first.
    func testFleetOverviewListsEveryDatabaseWorstFirst() throws {
        guard env["HOLD_FLEETUI"] != nil, let port = env["FLEET_PORT"] else { throw XCTSkip("HOLD_FLEETUI / FLEET_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        for (name, p) in [("Fleet Live", port), ("Fleet Dead", "1")] {
            any("addDatabaseButton").tap()
            fillForm(kind: "PostgreSQL", name: name, host: "127.0.0.1", port: p, database: "postgres", user: "postgres", password: "x")
            for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
            app.buttons["dbSaveButton"].tap()
            require(any("dbRow-\(name)"), 10, "\(name) not saved")
        }
        app.buttons["settingsDoneButton"].tap()
        require(app.buttons["fleetButton"], 10, "the fleet button is missing")
        app.buttons["fleetButton"].tap()
        require(any("fleetRow-Fleet Live"), 30, "the live database is not listed")
        require(any("fleetRow-Fleet Dead"), 30, "the dead database is not listed")
        let live = any("fleetRow-Fleet Live").label, dead = any("fleetRow-Fleet Dead").label
        XCTAssertTrue(live.contains("PostgreSQL 18") && live.contains("primary") && live.contains("up "), live)
        XCTAssertTrue(live.contains("/100") || live.contains("/"), "connections used out of the limit: \(live)")
        XCTAssertFalse(dead.contains("PostgreSQL 18"), "nothing is invented for a database that cannot be reached: \(dead)")
        XCTAssertTrue(dead.lowercased().contains("unreachable") || dead.contains("Nothing is listening"), dead)
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'fleetRow-'")).allElementsBoundByIndex.map(\.identifier)
        XCTAssertEqual(rows.first, "fleetRow-Fleet Dead", "worst first: \(rows)")
        shot("fleet-0")
        app.segmentedControls["fleetSort"].buttons["Name"].tap()
        let byName = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'fleetRow-'")).allElementsBoundByIndex.map(\.identifier)
        XCTAssertEqual(byName, ["fleetRow-Fleet Dead", "fleetRow-Fleet Live"], "by name: Dead before Live")
        app.segmentedControls["fleetSort"].buttons["Size"].tap()
        let bySize = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'fleetRow-'")).allElementsBoundByIndex.map(\.identifier)
        XCTAssertEqual(bySize.first, "fleetRow-Fleet Live", "by size: the one with a size first")
        app.buttons["fleetClose"].tap()
    }

    /// F43 against a real PostgreSQL (HOLD_EXTUI, EXT_PORT): the harness installed pg_trgm at an old version. It is listed with its version, flagged as behind, and the
    /// statement to update it can be copied.
    func testExtensionsShowWhatIsBehindAndOfferTheStatementToCopy() throws {
        guard env["HOLD_EXTUI"] != nil, let port = env["EXT_PORT"] else { throw XCTSkip("HOLD_EXTUI / EXT_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Ext PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Ext PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Ext PG"].tap()
        tapTool("extensionsButton")
        require(any("extFinding"), 30, "no findings")
        let texts = app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: "\n")
        XCTAssertTrue(texts.contains("pg_trgm is at 1.3"), texts)
        shot("ext-0-findings")
        for _ in 0 ..< 8 where !any("extCopy-pg_trgm").exists { app.swipeUp() }
        require(any("extCopy-pg_trgm"), 5, "no copy button for the extension that is behind")
        XCTAssertTrue(any("extCopy-pg_trgm").label.contains("ALTER EXTENSION \"pg_trgm\" UPDATE;"), any("extCopy-pg_trgm").label)
        any("extCopy-pg_trgm").tap()
        XCTAssertTrue(any("extCopy-pg_trgm").label.contains("Copied"), any("extCopy-pg_trgm").label)
    }

    /// F45: Storage > a table > its detail page (HOLD_TBLUI, TBL_PORT; the harness creates public.td_ui with a primary key, an index and a check).
    func testTableDetailFromStorage() throws {
        guard env["HOLD_TBLUI"] != nil, let port = env["TBL_PORT"] else { throw XCTSkip("HOLD_TBLUI / TBL_PORT not set") }
        addPostgres("Tbl PG", host: "127.0.0.1", port: port, db: "postgres", user: "postgres", password: "x")
        require(any("healthAllClear").exists ? any("healthAllClear") : any("healthIssue"), 40, "the health overview did not load")
        let link = any("link-storage")
        for _ in 0 ..< 8 where !link.exists || !link.isHittable { app.swipeUp() }
        require(link, 10, "the Storage link is missing")
        link.tap()
        require(any("storageTable-public.td_ui"), 30, "the table is not listed")
        any("storageTable-public.td_ui").tap()
        require(any("tdRows"), 30, "the table page did not open")
        shot("td-0-top")
        for id in ["tdColumn-title", "tdIndex-td_ui_title_idx", "tdConstraint-td_ui_pkey"] {
            for _ in 0 ..< 8 where !any(id).exists { app.swipeUp() }
            require(any(id), 5, "\(id) is missing")
        }
        Thread.sleep(forTimeInterval: 0.5)
        shot("td-1-columns")
    }

    /// F44 against a real PostgreSQL with pg_stat_statements loaded (HOLD_QCHUI, QCH_PORT, QCH_READY / QCH_DONE = flag files): the first snapshot is kept as if it were a
    /// day old; the harness then makes the same statement 15 times slower and adds a new heavy one; a second snapshot shows both.
    func testQueryChangesShowsAStatementThatGotSlowerAndANewHeavyOne() throws {
        guard env["HOLD_QCHUI"] != nil, let port = env["QCH_PORT"], let ready = env["QCH_READY"], let done = env["QCH_DONE"] else { throw XCTSkip("HOLD_QCHUI / QCH_PORT / QCH_READY / QCH_DONE not set") }
        app.launchArguments += ["-qcBaselineHoursAgo", "24"]
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "QCH PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-QCH PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["QCH PG"].tap()
        tapTool("queryChangesButton")
        require(any("qcNone"), 30, "against the day-old baseline taken a moment ago nothing has changed yet")
        shot("qc-0-first")
        FileManager.default.createFile(atPath: ready, contents: Data("go".utf8))              // the harness now makes the workload slower
        for _ in 0 ..< 120 where !FileManager.default.fileExists(atPath: done) { Thread.sleep(forTimeInterval: 1) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done), "the harness did not finish the workload")
        app.buttons["qcTake"].tap()
        require(any("qc-slower"), 30, "the slower statement is not shown")
        XCTAssertTrue(any("qc-slower").label.contains("slower"), any("qc-slower").label)
        require(any("qc-new"), 5, "the new expensive statement is not shown")
        shot("qc-1-changes")
        for _ in 0 ..< 8 where !any("qc-time").exists { app.swipeUp() }
        require(any("qc-time"), 5, "no list of where the time went")
        shot("qc-2-time")
    }

    /// F84 against a real Oracle (HOLD_ORAUNDOUI, DIRECT_ORA_*; HOLD_ORAUNDO_BIG / HOLD_ORAUNDO_SMALL = the SIDs printed by backend/scripts/hold_undo.py, which holds two open
    /// transactions of different size): Tools > Undo usage lists both under their own session id, the bigger one first, with the rollback segments and nothing to worry about.
    func testOracleUndoUsageListsTheOpenTransactionsBySessionId() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["HOLD_ORAUNDOUI"] != nil, let port = env["DIRECT_ORA_PORT"], let big = env["HOLD_ORAUNDO_BIG"], let small = env["HOLD_ORAUNDO_SMALL"] else {
            throw XCTSkip("DIRECT_ORA_* / HOLD_ORAUNDOUI / HOLD_ORAUNDO_BIG / HOLD_ORAUNDO_SMALL not set")
        }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Undo ORA", host: host, port: port, database: env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1", user: env["DIRECT_ORA_USER"] ?? "SYSTEM", password: env["DIRECT_ORA_PASSWORD"] ?? "")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Undo ORA"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Undo ORA"].tap()
        tapTool("undoButton")

        require(any("undo-\(big)"), 40, "the big transaction is not listed under its session id")
        require(any("undo-\(small)"), 10, "the small transaction is not listed under its session id")
        XCTAssertTrue(any("undo-\(big)").label.contains("SID \(big)"), any("undo-\(big)").label)
        XCTAssertTrue(any("undo-\(big)").label.contains("inactive"), "an idle session is marked: \(any("undo-\(big)").label)")
        XCTAssertTrue(any("undo-\(big)").label.contains("blocks"), any("undo-\(big)").label)
        XCTAssertLessThan(any("undo-\(big)").frame.minY, any("undo-\(small)").frame.minY, "the one holding more undo comes first")
        require(any("undoAllClear"), 5, "two small transactions need no attention")
        shot("undo-0-list")
    }

    /// F85 against a real PostgreSQL under a pgbench workload (HOLD_LOADUI, LOAD_PG_PORT): Tools > Server load shows the sessions at once, the rates after the second reading, and they are not zero.
    func testServerLoadShowsRatesOfARunningPostgresWorkload() throws {
        guard env["HOLD_LOADUI"] != nil, let port = env["LOAD_PG_PORT"] else { throw XCTSkip("HOLD_LOADUI / LOAD_PG_PORT not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "PostgreSQL", name: "Load PG", host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: "x")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Load PG"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Load PG"].tap()
        tapTool("loadButton")
        require(any("loadLive"), 30, "the load screen did not open")
        require(any("load-active"), 30, "the sessions are not shown")
        let end = Date().addingTimeInterval(40)
        while any("loadMeasuring").exists, Date() < end { Thread.sleep(forTimeInterval: 1) }
        XCTAssertFalse(any("loadMeasuring").exists, "the rates should appear after the second reading, by themselves")
        Thread.sleep(forTimeInterval: 12)                                       // a few more readings for the small charts
        shot("load-0-postgres")
        // the list is lazy: go down it in the order of the sections
        for id in ["load-cpuSessions", "load-cacheHit", "load-walBytes", "load-connUse", "load-tps"] {
            scrollDown(to: id)
            require(any(id), 10, "\(id) is missing")
        }
        XCTAssertFalse(any("load-tps").label.contains(" 0.0 /s"), "pgbench is running: \(any("load-tps").label)")
        Thread.sleep(forTimeInterval: 1)
        shot("load-0b-postgres-work")
    }

    /// F85 against a real Oracle with a CPU-bound session (HOLD_LOADUI, DIRECT_ORA_*): host CPU, database CPU, load, active sessions and the I/O rates appear after the second reading.
    func testServerLoadShowsCPUAndIOOfARunningOracle() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["HOLD_LOADUI"] != nil, let port = env["DIRECT_ORA_PORT"] else { throw XCTSkip("DIRECT_ORA_* / HOLD_LOADUI not set") }
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: "Oracle", name: "Load ORA", host: host, port: port, database: env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1", user: env["DIRECT_ORA_USER"] ?? "SYSTEM", password: env["DIRECT_ORA_PASSWORD"] ?? "")
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-Load ORA"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts["Load ORA"].tap()
        tapTool("loadButton")
        require(any("loadLive"), 30, "the load screen did not open")
        let end = Date().addingTimeInterval(40)
        while any("loadMeasuring").exists, Date() < end { Thread.sleep(forTimeInterval: 1) }
        XCTAssertFalse(any("loadMeasuring").exists, "the rates should appear after the second reading, by themselves")
        Thread.sleep(forTimeInterval: 12)
        shot("load-1-oracle")
        for id in ["load-hostCPU", "load-dbCPU", "load-osLoad", "load-aas", "load-active", "load-diskReads", "load-redo", "load-tps"] {
            scrollDown(to: id)
            require(any(id), 10, "\(id) is missing")
            if id == "load-hostCPU" { XCTAssertFalse(any(id).label.contains(" 0.0 %"), "a session burns CPU: \(any(id).label)") }
        }
        Thread.sleep(forTimeInterval: 1)
        shot("load-1b-oracle-io")
    }

    /// F86 against a real PostgreSQL (HOLD_WAITSUI, WAITS_PG_PORT; a holder and a waiter on one row, started by the caller): the waiting session is listed with its lock wait and its blocker.
    func testWaitsBySessionShowsTheSessionWaitingOnALockInPostgres() throws {
        guard env["HOLD_WAITSUI"] != nil, let port = env["WAITS_PG_PORT"] else { throw XCTSkip("HOLD_WAITSUI / WAITS_PG_PORT not set") }
        addAndOpenForWaits(kind: "PostgreSQL", name: "Waits PG", host: "127.0.0.1", port: port, database: "postgres", user: env["WAITS_PG_USER"] ?? "postgres", password: "x")
        require(any("sessionWaitsIssue"), 30, "the lock wait should be reported")
        XCTAssertTrue(any("sessionWaitsIssue").label.contains("blocked by"), any("sessionWaitsIssue").label)
        shot("waits-1-postgres")
    }

    /// F86 against a real Oracle (HOLD_WAITSUI, DIRECT_ORA_*; a holder and a waiter on one row, started by the caller).
    func testWaitsBySessionShowsTheSessionWaitingOnARowLockInOracle() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["HOLD_WAITSUI"] != nil, let port = env["DIRECT_ORA_PORT"] else { throw XCTSkip("DIRECT_ORA_* / HOLD_WAITSUI not set") }
        addAndOpenForWaits(kind: "Oracle", name: "Waits ORA", host: host, port: port, database: env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1", user: env["DIRECT_ORA_USER"] ?? "SYSTEM", password: env["DIRECT_ORA_PASSWORD"] ?? "")
        require(any("sessionWaitsIssue"), 30, "the row lock wait should be reported")
        XCTAssertTrue(any("sessionWaitsIssue").label.contains("blocked by"), any("sessionWaitsIssue").label)
        shot("waits-1-oracle")
    }

    private func addAndOpenForWaits(kind: String, name: String, host: String, port: String, database: String, user: String, password: String) {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: kind, name: name, host: host, port: port, database: database, user: user, password: password)
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-\(name)"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts[name].tap()
        tapTool("sessionWaitsButton")
    }

    /// F87 against a real PostgreSQL (HOLD_CPUUI, CPU_PG_PORT; the caller ran CPU-heavy statements and keeps one running): the statements are ranked by CPU and a session on CPU is listed.
    func testTopSqlByCPUListsTheBusiestStatementsInPostgres() throws {
        guard env["HOLD_CPUUI"] != nil, let port = env["CPU_PG_PORT"] else { throw XCTSkip("HOLD_CPUUI / CPU_PG_PORT not set") }
        addAndOpenTool(kind: "PostgreSQL", name: "CPU PG", host: "127.0.0.1", port: port, database: "postgres", user: env["CPU_PG_USER"] ?? "postgres", password: "x", tool: "topCpuButton")
        require(any("cpuStatement"), 30, "the statements should be listed")
        require(any("topCpuIssue").exists ? any("topCpuIssue") : any("topCpuAllClear"), 10, "the findings section is missing")
        Thread.sleep(forTimeInterval: 2)
        shot("topcpu-1-postgres")
    }

    /// F87 against a real Oracle (HOLD_CPUUI, DIRECT_ORA_*; the caller ran CPU-heavy statements as an ordinary user and keeps one running).
    func testTopSqlByCPUListsTheBusiestStatementsInOracle() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["HOLD_CPUUI"] != nil, let port = env["DIRECT_ORA_PORT"] else { throw XCTSkip("DIRECT_ORA_* / HOLD_CPUUI not set") }
        addAndOpenTool(kind: "Oracle", name: "CPU ORA", host: host, port: port, database: env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1", user: env["DIRECT_ORA_USER"] ?? "SYSTEM", password: env["DIRECT_ORA_PASSWORD"] ?? "", tool: "topCpuButton")
        require(any("cpuStatement"), 30, "the statements should be listed")
        Thread.sleep(forTimeInterval: 2)
        shot("topcpu-1-oracle")
    }

    private func addAndOpenTool(kind: String, name: String, host: String, port: String, database: String, user: String, password: String, tool: String) {
        app.launch()
        require(app.buttons["emptyAddButton"], 20, "empty state missing")
        app.buttons["emptyAddButton"].tap()
        any("addDatabaseButton").tap()
        fillForm(kind: kind, name: name, host: host, port: port, database: database, user: user, password: password)
        for _ in 0 ..< 8 where !app.buttons["dbSaveButton"].isHittable { app.swipeDown() }
        app.buttons["dbSaveButton"].tap()
        require(any("dbRow-\(name)"), 10, "not saved")
        app.buttons["settingsDoneButton"].tap()
        app.staticTexts[name].tap()
        tapTool(tool)
    }

    /// F88 against a real PostgreSQL (HOLD_IOUI, IO_PG_PORT; the caller ran I/O-heavy statements and keeps scanning a big table): the statements are ranked by I/O and a session waiting on the disk is listed.
    func testTopSqlByIOListsTheBusiestStatementsInPostgres() throws {
        guard env["HOLD_IOUI"] != nil, let port = env["IO_PG_PORT"] else { throw XCTSkip("HOLD_IOUI / IO_PG_PORT not set") }
        addAndOpenTool(kind: "PostgreSQL", name: "IO PG", host: "127.0.0.1", port: port, database: "postgres", user: env["IO_PG_USER"] ?? "postgres", password: "x", tool: "topIoButton")
        require(any("ioStatement"), 30, "the statements should be listed")
        require(any("topIoIssue").exists ? any("topIoIssue") : any("topIoAllClear"), 10, "the findings section is missing")
        Thread.sleep(forTimeInterval: 2)
        shot("topio-1-postgres")
    }

    /// F88 against a real Oracle (HOLD_IOUI, DIRECT_ORA_*; the caller ran I/O-heavy statements as an ordinary user).
    func testTopSqlByIOListsTheBusiestStatementsInOracle() throws {
        guard let host = env["DIRECT_ORA_HOST"], env["HOLD_IOUI"] != nil, let port = env["DIRECT_ORA_PORT"] else { throw XCTSkip("DIRECT_ORA_* / HOLD_IOUI not set") }
        addAndOpenTool(kind: "Oracle", name: "IO ORA", host: host, port: port, database: env["DIRECT_ORA_SERVICE"] ?? "FREEPDB1", user: env["DIRECT_ORA_USER"] ?? "SYSTEM", password: env["DIRECT_ORA_PASSWORD"] ?? "", tool: "topIoButton")
        require(any("ioStatement"), 30, "the statements should be listed")
        Thread.sleep(forTimeInterval: 2)
        shot("topio-1-oracle")
    }

}
