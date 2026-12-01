import XCTest

/// End to end through the real app UI: enroll this (simulated) iPhone with a one-time code, then terminate a session on a
/// database that requires a signed approval. Run it with:
///   UI_TEST=KillProofTests DEMO_ARGS=--require-proof SHOW_AUDIT=1 WARMUP=5 scripts/take_screenshots.sh
/// The Simulator has no Secure Enclave or Face ID, so the key is an ordinary Keychain key: this checks the protocol (enrol,
/// challenge, sign, verify on the gateway, kill), not the hardware binding. See the README for what that leaves unproven.
final class KillProofTests: XCTestCase {
    private var app: XCUIApplication!
    private let env = ProcessInfo.processInfo.environment

    private func shot(_ name: String) {
        guard let dir = env["SCREENSHOT_DIR"] else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    private func require(_ element: XCUIElement, _ timeout: TimeInterval, _ message: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        guard !element.waitForExistence(timeout: timeout) else { return }
        shot("FAIL-" + message.replacingOccurrences(of: " ", with: "-"))
        XCTFail(message, file: file, line: line)
    }

    func testTerminateWithSignedApproval() throws {
        continueAfterFailure = false
        let url = try XCTUnwrap(env["GATEWAY_URL"])
        let token = try XCTUnwrap(env["GATEWAY_TOKEN"])
        let code = try XCTUnwrap(env["GATEWAY_ENROLL_CODE"], "start the lab with --require-proof")
        app = XCUIApplication()
        app.launchArguments = ["-baseURL", url, "-debugToken", token, "-skipPush", "YES", "-AppleLanguages", "(en)"]
        app.launch()

        // 1. The list says this database needs approval from an enrolled iPhone.
        require(app.staticTexts["PostgreSQL · Face ID approval"], 20, "protected database not listed")

        // 2. Enroll this phone with the admin's one-time code.
        app.buttons["settingsButton"].tap()
        let field = app.textFields["enrollCodeField"]
        require(field, 10, "enrollment field missing")
        field.tap()
        field.typeText(code)
        app.buttons["enrollButton"].tap()
        require(app.staticTexts["This iPhone is enrolled"], 20, "enrollment did not succeed")
        app.buttons["Done"].tap()

        // 3. Pick a victim: the idle-in-transaction session.
        app.staticTexts["Demo primary"].tap()
        require(app.segmentedControls.buttons["All"], 10, "tabs missing")
        app.segmentedControls.buttons["All"].tap()
        let victim = app.staticTexts["idle in transaction"].firstMatch
        require(victim, 20, "no idle-in-transaction session")
        victim.tap()

        // 4. Terminate it. The app asks the gateway for a challenge, signs it, and sends the proof.
        for _ in 0 ..< 4 where !app.buttons["Dry run"].exists { app.swipeUp() }
        require(app.buttons["Dry run"], 10, "kill controls missing")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Mode'")).firstMatch.tap()
        app.buttons["Terminate session"].tap()
        app.buttons["Terminate session…"].tap()
        let confirm = app.buttons["Terminate session on Demo primary"]
        require(confirm, 10, "confirmation dialog missing")
        confirm.tap()

        // 5. It worked: back on the list, and that session is gone.
        require(app.segmentedControls.buttons["All"], 20, "did not return to the list after the kill")
        XCTAssertTrue(app.staticTexts["idle in transaction"].waitForNonExistence(timeout: 20), "the session is still there")
        shot("kill-with-proof-done")
    }
}
