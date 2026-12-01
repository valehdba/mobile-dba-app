import XCTest
@testable import MobileDBA

@MainActor
final class AppLockTests: XCTestCase {
    struct Denied: LocalizedError { var errorDescription: String? { "Authentication cancelled." } }

    private var suite = ""
    private var defaults: UserDefaults!
    override func setUp() { suite = "applock-\(UUID().uuidString)"; defaults = UserDefaults(suiteName: suite) }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    private final class Counter { var asked: [String] = [] }

    private func lock(allow: Bool = true, counter: Counter = Counter()) -> AppLock {
        AppLock(defaults: defaults) { reason in counter.asked.append(reason); if !allow { throw Denied() } }
    }

    func testOffByDefaultAndNeverLocks() {
        let l = lock()
        XCTAssertFalse(l.enabled); XCTAssertFalse(l.isLocked)
        l.lockForBackground()
        XCTAssertFalse(l.isLocked, "no lock when it is off")
    }

    func testTurningOnAsksFirstAndIsRemembered() async {
        let c = Counter()
        let l = lock(counter: c)
        let ok = await l.setEnabled(true)
        XCTAssertTrue(ok); XCTAssertTrue(l.enabled); XCTAssertFalse(l.isLocked, "you just proved it is you")
        XCTAssertEqual(c.asked, ["Turn on the app lock"])
        let again = lock()
        XCTAssertTrue(again.enabled); XCTAssertTrue(again.isLocked, "a cold start with the lock on begins locked")
    }

    func testTurningOnIsRefusedWhenTheDeviceCannotAuthenticate() async {
        let l = lock(allow: false)
        let ok = await l.setEnabled(true)
        XCTAssertFalse(ok); XCTAssertFalse(l.enabled, "never lock someone out of their own app")
        XCTAssertEqual(l.message, "Authentication cancelled.")
        XCTAssertFalse(lock().enabled, "and nothing was saved")
    }

    func testBackgroundLocksAndOnlyASuccessfulAuthenticationUnlocks() async {
        let ok = lock(); await ok.setEnabled(true)
        ok.lockForBackground()
        XCTAssertTrue(ok.isLocked)
        await ok.unlock()
        XCTAssertFalse(ok.isLocked)

        let denied = AppLock(defaults: defaults) { _ in throw Denied() }       // the saved setting is on: starts locked
        XCTAssertTrue(denied.isLocked)
        await denied.unlock()
        XCTAssertTrue(denied.isLocked, "cancelling does not unlock")
        XCTAssertNotNil(denied.message)
    }

    func testTurningOffAsksAndCanBeRefused() async {
        let l = lock(); await l.setEnabled(true)
        let denied = AppLock(defaults: defaults) { _ in throw Denied() }
        let off = await denied.setEnabled(false)
        XCTAssertFalse(off); XCTAssertTrue(denied.enabled, "someone holding an unlocked phone cannot just remove the lock")
        let c = Counter()
        let owner = lock(counter: c)
        let done = await owner.setEnabled(false)
        XCTAssertTrue(done); XCTAssertFalse(owner.enabled); XCTAssertEqual(c.asked, ["Turn off the app lock"])
        XCTAssertFalse(lock().enabled)
    }

    func testSettingTheSameValueAsksNothing() async {
        let c = Counter()
        let l = lock(counter: c)
        let ok = await l.setEnabled(false)
        XCTAssertTrue(ok); XCTAssertTrue(c.asked.isEmpty)
    }
}
