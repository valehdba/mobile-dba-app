import SwiftUI
import XCTest
@testable import MobileDBA

/// F19: the data the home-screen widget shows, how it is chosen and cut, that it holds nothing sensitive, and the widget's picture.
final class WidgetTests: XCTestCase {
    private func item(_ name: String, _ level: WidgetLevel, group: String = "") -> WidgetSnapshot.Item {
        .init(id: name, name: name, group: group, level: level)
    }

    private var sample: WidgetSnapshot {
        WidgetSnapshot(generatedAt: Date(timeIntervalSince1970: 1_000_000), items: [
            item("Orders", .healthy, group: "Production"), item("Billing", .critical, group: "Production"),
            item("Reports", .warning, group: "Staging"), item("Archive", .unreachable, group: "Staging"),
            item("Scratch", .healthy), item("Audit", .limited, group: "production"),
        ])
    }

    func testTheWorstDatabasesComeFirstThenByName() {
        XCTAssertEqual(sample.items(inGroup: nil).map(\.name), ["Billing", "Archive", "Reports", "Audit", "Orders", "Scratch"])
    }

    func testOneGroupOrAll() {
        XCTAssertEqual(sample.items(inGroup: "Staging").map(\.name), ["Archive", "Reports"])
        XCTAssertEqual(sample.items(inGroup: "production").map(\.name), ["Billing", "Audit", "Orders"], "group names match without regard to case")
        XCTAssertEqual(sample.items(inGroup: "").count, 6)
        XCTAssertEqual(sample.items(inGroup: "  ").count, 6)
        XCTAssertTrue(sample.items(inGroup: "Nope").isEmpty)
    }

    func testTheGroupsOfferedAreEachNamedOnce() {
        XCTAssertEqual(sample.groups, ["Production", "Staging"], "Production and production are one group")
        XCTAssertEqual(WidgetSnapshot.empty.groups, [])
    }

    func testCountsPerLevel() {
        let c = WidgetSnapshot.counts(sample.items)
        XCTAssertEqual(c[.healthy], 2); XCTAssertEqual(c[.critical], 1); XCTAssertEqual(c[.unreachable], 1); XCTAssertNil(c[.checking])
    }

    func testARowLimitNeverHidesAProblemAndSaysHowManyMoreThereAre() {
        let all = sample.items(inGroup: nil)
        let r = WidgetSnapshot.rows(all, capacity: 4)
        XCTAssertEqual(r.shown.map(\.name), ["Billing", "Archive", "Reports"])
        XCTAssertEqual(r.hidden, 3, "the last row is given to \"+3 more\"")
        XCTAssertEqual(WidgetSnapshot.rows(all, capacity: 6).hidden, 0)
        XCTAssertEqual(WidgetSnapshot.rows(all, capacity: 6).shown.count, 6)
        XCTAssertEqual(WidgetSnapshot.rows(all, capacity: 0).hidden, 6)
        XCTAssertEqual(WidgetSnapshot.rows([], capacity: 3).shown.count, 0)
    }

    func testHiddenNamesShowNeutralOnes() {
        var s = sample
        XCTAssertEqual(s.displayName(s.items[0], index: 1), "Orders")
        s.showNames = false
        XCTAssertEqual(s.displayName(s.items[0], index: 2), "Database 2")
    }

    func testAgeIsInPlainWords() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(AgeText.make(t, now: t.addingTimeInterval(30)).english, "just now")
        XCTAssertEqual(AgeText.make(t, now: t.addingTimeInterval(600)).english, "10 min ago")
        XCTAssertEqual(AgeText.make(t, now: t.addingTimeInterval(7300)).english, "2 h ago")
        XCTAssertEqual(AgeText.make(t, now: t.addingTimeInterval(3 * 86400)).english, "3 d ago")
        XCTAssertEqual(AgeText.make(.distantPast, now: t).english, "not checked yet")
        XCTAssertEqual(AgeText.make(t, now: t.addingTimeInterval(-50)).english, "just now", "a clock set back is not a negative age")
    }

    func testTheFileRoundTripsAndABrokenOrMissingFileReadsAsEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("widget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = WidgetStore.url(container: dir)!
        XCTAssertEqual(WidgetStore.read(from: url), .empty, "nothing written yet")
        XCTAssertTrue(WidgetStore.write(sample, to: url))
        XCTAssertEqual(WidgetStore.read(from: url), sample)
        try Data("not json".utf8).write(to: url)
        XCTAssertEqual(WidgetStore.read(from: url), .empty, "never a crash in the widget")
        XCTAssertNil(WidgetStore.url(container: nil))
        XCTAssertFalse(WidgetStore.write(sample, to: nil), "no container: nothing is written")
        XCTAssertEqual(WidgetStore.read(from: nil), .empty)
    }

    func testTheSharedFileHoldsOnlyNamesGroupsAndLevels() throws {
        var db = DirectDatabase(); db.name = "Orders"; db.host = "secret-host.internal"; db.username = "secret_user"; db.database = "secret_db"; db.group = "Prod"
        let snap = WidgetPublisher.snapshot(databases: [db], statuses: [db.id: DatabaseStatus(kind: .unreachable("password authentication failed for user secret_user"), checkedAt: Date())],
                                            showNames: true)
        let e = JSONEncoder(); let text = String(decoding: try e.encode(snap), as: UTF8.self)
        for secret in ["secret-host", "secret_user", "secret_db", "password authentication", "SELECT"] {
            XCTAssertFalse(text.contains(secret), "the widget file must not contain \(secret)")
        }
        XCTAssertTrue(text.contains("Orders")); XCTAssertTrue(text.contains("unreachable"))
    }

    func testThePublisherMapsEveryLevelAndKeepsWhatWasNotCheckedYetAsChecking() {
        var a = DirectDatabase(); a.name = "A"; var b = DirectDatabase(); b.name = "B"
        let st: [UUID: DatabaseStatus] = [a.id: DatabaseStatus(kind: .checked, issues: [HealthIssue(severity: .critical, text: "x")], checkedAt: Date())]
        let snap = WidgetPublisher.snapshot(databases: [a, b], statuses: st, showNames: false)
        XCTAssertEqual(snap.items.map(\.level), [.critical, .checking])
        XCTAssertFalse(snap.showNames)
        let levels: [DatabaseStatus.Level] = [.checking, .healthy, .warning, .critical, .unreachable, .limited]
        XCTAssertEqual(Set(levels.map(WidgetPublisher.level)).count, 6)
    }

    func testTheAppGroupFolderIsReallyAvailableToTheApp() throws {
        let url = try XCTUnwrap(WidgetStore.url(), "the App Group container is missing: the entitlement is not applied")
        let snap = WidgetSnapshot(generatedAt: Date(timeIntervalSince1970: 42), items: [item("Probe", .healthy)])
        let before = WidgetStore.read(from: url)
        defer { WidgetStore.write(before, to: url) }
        XCTAssertTrue(WidgetStore.write(snap, to: url))
        XCTAssertEqual(WidgetStore.read().items.map(\.name), ["Probe"])
    }

    // MARK: the widget's picture

    @MainActor private func render(_ view: some View, width: CGFloat, height: CGFloat, scheme: ColorScheme, name: String) throws {
        let framed = view.padding(16).frame(width: width, height: height)
            .background(scheme == .dark ? Color(white: 0.14) : Color(white: 0.94))
            .environment(\.colorScheme, scheme)
        let r = ImageRenderer(content: framed)
        r.scale = 3
        let img = try XCTUnwrap(r.uiImage, "\(name) did not render")
        XCTAssertGreaterThan(img.size.width, 100)
        if let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"] {
            try img.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    @MainActor func testTheWidgetDrawsInEverySizeAndState() throws {
        let now = Date(timeIntervalSince1970: 1_000_000 + 600)
        let healthy = WidgetSnapshot(generatedAt: Date(timeIntervalSince1970: 1_000_000), items: (1 ... 3).map { item("Database \($0)", .healthy) })
        let cases: [(String, WidgetSnapshot, String?, StatusWidgetView.Size, CGFloat, CGFloat)] = [
            ("small-problems", sample, nil, .small, 158, 158), ("medium-problems", sample, nil, .medium, 338, 158),
            ("small-group", sample, "Staging", .small, 158, 158), ("small-healthy", healthy, nil, .small, 158, 158),
            ("medium-empty", .empty, nil, .medium, 338, 158), ("medium-hidden", { var s = sample; s.showNames = false; return s }(), nil, .medium, 338, 158),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for c in cases {
                try render(StatusWidgetView(snapshot: c.1, group: c.2, size: c.3, now: now), width: c.4, height: c.5, scheme: scheme,
                           name: "widget-\(c.0)-\(scheme == .dark ? "dark" : "light")")
            }
        }
    }
}
