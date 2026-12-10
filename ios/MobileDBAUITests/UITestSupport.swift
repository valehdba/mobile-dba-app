import XCTest

/// Shared by the UI tests: a fresh app with no saved databases, no Face ID prompt, and helpers to fill in the add-database form.
class DirectUITestCase: XCTestCase {
    let env = ProcessInfo.processInfo.environment
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        // a system dialog (e.g. "Save Password?") must never wedge the test: dismiss it and carry on
        addUIInterruptionMonitor(withDescription: "system alerts") { alert in
            for label in ["Not Now", "Don’t Allow", "Don't Allow", "Cancel", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                return true
            }
            return false
        }
        app = XCUIApplication()
        app.launchArguments = ["-skipBiometric", "YES", "-resetDirectDatabases", "YES",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    // MARK: helpers

    func shot(_ name: String) {
        guard let dir = env["SCREENSHOT_DIR"] else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    func require(_ element: XCUIElement, _ timeout: TimeInterval, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard !element.waitForExistence(timeout: timeout) else { return }
        shot("FAIL-" + message.replacingOccurrences(of: " ", with: "-"))
        XCTFail(message, file: file, line: line)
    }

    func any(_ identifier: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: identifier).firstMatch }

    /// Replace whatever is in a text field.
    func setText(_ field: XCUIElement, _ text: String) {
        // a tap on a fresh Simulator sometimes does not give the field the keyboard focus: wait for it, and tap once more if it did not come
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0 ..< 3 {
            field.tap()
            let wait = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: focused, object: field)], timeout: 3)
            if wait == .completed { break }
        }
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
    }

    func dismissKeyboard() {
        let done = app.buttons["keyboardDoneButton"]
        if done.waitForExistence(timeout: 2) { done.tap() }
    }

    func fillForm(kind: String, name: String, host: String, port: String, database: String, user: String, password: String) {
        require(any("dbNameField"), 10, "the add-database form did not open")
        app.segmentedControls["dbTypePicker"].buttons[kind].tap()
        setText(app.textFields["dbNameField"], name)
        setText(app.textFields["dbHostField"], host)
        setText(app.textFields["dbPortField"], port)
        dismissKeyboard()
        setText(app.textFields["dbDatabaseField"], database)
        dismissKeyboard()
        // the form is a lazy list: on a small screen the user and password rows do not exist until scrolled to
        for _ in 0 ..< 6 where !app.textFields["dbUserField"].exists || !app.textFields["dbUserField"].isHittable { app.swipeUp() }
        setText(app.textFields["dbUserField"], user)
        dismissKeyboard()
        for _ in 0 ..< 6 where !app.secureTextFields["dbPasswordField"].exists || !app.secureTextFields["dbPasswordField"].isHittable { app.swipeUp() }
        app.secureTextFields["dbPasswordField"].tap()
        app.secureTextFields["dbPasswordField"].typeText(password)
        dismissKeyboard()
    }

    func testConnection(expecting expected: String) {
        for _ in 0 ..< 4 where !app.buttons["dbTestButton"].isHittable { app.swipeUp() }
        app.buttons["dbTestButton"].tap()
        let result = app.staticTexts["dbTestResult"]
        for _ in 0 ..< 3 where !result.waitForExistence(timeout: 10) { app.swipeUp() }
        require(result, 30, "no test-connection result")
        XCTAssertTrue(result.label.contains(expected), "test connection said: \(result.label)")
    }

    /// A tool of the database screen (health, Top SQL ...): a toolbar icon on a wide screen, an item of the Tools menu on a phone.
    func toolButton(_ id: String) -> XCUIElement { app.buttons[id].exists ? app.buttons[id] : app.buttons["toolsMenu"] }

    func tapTool(_ id: String) {
        // a tool opened before is listed twice in the sheet (Recent and its group): use the first match
        let tool = app.buttons.matching(identifier: id).firstMatch
        if !tool.exists || !tool.isHittable {
            require(app.buttons["toolsMenu"], 15, "the tools menu is missing")
            app.buttons["toolsMenu"].tap()
        }
        // the tools sheet is a list grouped by purpose: scroll to the tool if it is below the fold
        for _ in 0 ..< 8 where !tool.exists || !tool.isHittable { app.swipeUp() }
        require(tool, 10, "tool \(id) is missing")
        tool.tap()
    }

    /// Scroll a lazy list down in half-screen steps until the row exists and can be tapped (a full swipe can jump over a row on a small screen).
    func scrollDown(to id: String, maxSteps: Int = 16) {
        for _ in 0 ..< maxSteps where !(any(id).exists && any(id).isHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
        }
    }

    func openTab(_ name: String) {
        require(app.segmentedControls.buttons[name], 15, "tab \(name) missing")
        app.segmentedControls.buttons[name].tap()
    }

    func scrollToKillControls() {
        for _ in 0 ..< 5 where !app.buttons["Dry run"].exists { app.swipeUp() }
    }
}
