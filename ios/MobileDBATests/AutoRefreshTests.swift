import XCTest
@testable import MobileDBA

final class AutoRefreshTests: XCTestCase {
    func testIntervalsAndLabels() {
        XCTAssertNil(AutoRefresh.off.seconds)
        XCTAssertEqual(AutoRefresh.allCases.compactMap(\.seconds), [5, 10, 30])
        XCTAssertEqual(AutoRefresh.off.label, "Off")
        XCTAssertEqual(AutoRefresh.every10.label, "Every 10 s")
        XCTAssertEqual(AutoRefresh.allCases.first, .off, "off is the default choice")
    }

    func testReloadsOnlyWhileTheAppIsInFrontOnAListTab() {
        XCTAssertTrue(AutoRefresh.shouldReload(active: true, listTab: true))
        XCTAssertFalse(AutoRefresh.shouldReload(active: false, listTab: true), "in the background")
        XCTAssertFalse(AutoRefresh.shouldReload(active: true, listTab: false), "the terminal tab has nothing to reload")
    }

    func testStamp() {
        XCTAssertEqual(AutoRefresh.stamp(nil), "Not updated yet")
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let d = Date(timeIntervalSince1970: 14 * 3600 + 3 * 60 + 7)
        XCTAssertEqual(AutoRefresh.stamp(d, calendar: cal), "Updated 14:03:07")
    }
}
