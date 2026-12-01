import XCTest
import SwiftUI
@testable import MobileDBA

@MainActor
final class ThemeTests: XCTestCase {
    private func store(_ stored: String? = nil) -> (ThemeStore, UserDefaults) {
        let d = UserDefaults(suiteName: "theme-test-\(UUID().uuidString)")!
        if let stored { d.set(stored, forKey: ThemeStore.key) }
        return (ThemeStore(defaults: d), d)
    }

    func testCalmIsTheDefault() {
        XCTAssertEqual(AppTheme.default, .calm)
        XCTAssertEqual(store().0.theme, .calm)
    }

    func testChoiceIsRememberedAndBadValuesFallBackToTheDefault() {
        let (s, d) = store()
        s.select(.console)
        XCTAssertEqual(ThemeStore(defaults: d).theme, .console, "survives a restart")
        for bad in ["", "Calm", "neon", "🙂"] { XCTAssertEqual(store(bad).0.theme, .calm, "stored value \(bad)") }
        XCTAssertEqual(store("classic").0.theme, .classic)
    }

    func testEveryThemeIsListedAndComplete() {
        XCTAssertEqual(AppTheme.allCases, [.classic, .calm, .console, .signal])
        for t in AppTheme.allCases {
            XCTAssertFalse(t.title.isEmpty); XCTAssertFalse(t.blurb.isEmpty)
            XCTAssertGreaterThan(t.palette.radius, 0)
        }
        XCTAssertNil(AppTheme.classic.palette.scheme, "Classic follows the phone")
        XCTAssertEqual(AppTheme.calm.palette.scheme, .light)
        XCTAssertEqual(AppTheme.console.palette.scheme, .dark)
        XCTAssertTrue(AppTheme.console.palette.mono)
    }

    func testStatusColoursDifferByLevelInEveryTheme() {
        for t in AppTheme.allCases {
            let p = t.palette
            XCTAssertNotEqual(p.color(for: .healthy), p.color(for: .warning), "\(t)")
            XCTAssertNotEqual(p.color(for: .warning), p.color(for: .critical), "\(t)")
            XCTAssertEqual(p.color(for: .unreachable), p.color(for: .critical), "down is shown as critical")
        }
    }

    func testWorstFirstIsStable() {
        let items: [(String, DatabaseStatus.Level)] = [("a", .healthy), ("b", .warning), ("c", .critical), ("d", .healthy), ("e", .critical), ("f", .unreachable), ("g", .checking)]
        XCTAssertEqual(HomeOrder.worstFirst(items, level: \.1).map(\.0), ["c", "e", "f", "b", "g", "a", "d"])
        XCTAssertEqual(HomeOrder.worstFirst([(String, DatabaseStatus.Level)](), level: \.1).count, 0)
    }

    func testSummaryCountsAndLeavesUnknownOut() {
        let s = HomeOrder.summarize([.healthy, .healthy, .warning, .critical, .unreachable, .limited, .checking])
        XCTAssertEqual(s, HomeOrder.Summary(healthy: 2, warning: 1, critical: 1, other: 2))
        XCTAssertEqual(s.needAttention, 4)
        XCTAssertEqual(HomeOrder.summarize([.checking]).needAttention, 0, "not known yet is not a problem")
    }
}
