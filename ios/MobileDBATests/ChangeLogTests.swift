import XCTest
@testable import MobileDBA

/// F32: the rules and the store of the change log. The real changes that fill it are in ChangeLogIntegrationTests.
final class ChangeLogTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let db = UUID()

    private func entry(_ title: String = "End session 1 (user app)", at t: Date? = nil, db: UUID? = nil, kind: ChangeEntry.Kind = .session,
                       outcome: ChangeEntry.Outcome = .done, sql: [String] = ["SELECT pg_terminate_backend(1);"], detail: String? = "ok") -> ChangeEntry {
        ChangeEntry(time: t ?? now, databaseID: db ?? self.db, databaseName: "Orders", kind: kind, title: title, sql: sql, outcome: outcome, detail: detail)
    }

    // MARK: rules

    func testEntriesStayInTimeOrderAndAreCappedAndAgedOut() {
        var list: [ChangeEntry] = []
        list = ChangeLogRules.appending(entry("b", at: now.addingTimeInterval(-10)), to: list, now: now)
        list = ChangeLogRules.appending(entry("a", at: now.addingTimeInterval(-60)), to: list, now: now)
        XCTAssertEqual(list.map(\.title), ["a", "b"], "oldest first, whatever order they arrived in")
        list = ChangeLogRules.appending(entry("ancient", at: now.addingTimeInterval(-400 * 86_400)), to: list, now: now)
        XCTAssertFalse(list.contains { $0.title == "ancient" }, "older than a year is forgotten")
        var many: [ChangeEntry] = []
        for i in 0 ..< 1_100 { many = ChangeLogRules.appending(entry("e\(i)", at: now.addingTimeInterval(Double(i - 2_000))), to: many, now: now) }
        XCTAssertEqual(many.count, ChangeLogRules.maxEntries)
        XCTAssertEqual(many.last?.title, "e1099", "the newest are kept")
        XCTAssertEqual(many.first?.title, "e100")
    }

    func testAnEntryIsKeptSmall() {
        let big = entry(String(repeating: "t", count: 500), sql: (0 ..< 50).map { _ in String(repeating: "x", count: 2_000) }, detail: String(repeating: "d", count: 5_000))
        let t = ChangeLogRules.tidy(big)
        XCTAssertEqual(t.title.count, 200)
        XCTAssertEqual(t.sql.count, ChangeLogRules.maxSQL)
        XCTAssertTrue(t.sql.allSatisfy { $0.count == ChangeLogRules.maxSQLLength })
        XCTAssertEqual(t.detail?.count, ChangeLogRules.maxDetail)
    }

    func testFilteringAndTheTextForSharing() {
        let other = UUID()
        let list = [entry("one", at: now.addingTimeInterval(-300)), entry("two", at: now.addingTimeInterval(-200), db: other, kind: .users),
                    entry("three", at: now.addingTimeInterval(-100), outcome: .failed, detail: "boom")]
        XCTAssertEqual(ChangeLogFilter.apply(list, database: nil, kind: nil).map(\.title), ["three", "two", "one"], "newest first")
        XCTAssertEqual(ChangeLogFilter.apply(list, database: db, kind: nil).map(\.title), ["three", "one"])
        XCTAssertEqual(ChangeLogFilter.apply(list, database: nil, kind: .users).map(\.title), ["two"])
        XCTAssertTrue(ChangeLogFilter.apply(list, database: other, kind: .session).isEmpty)
        let text = ChangeLogFilter.text(ChangeLogFilter.apply(list, database: db, kind: nil))
        XCTAssertTrue(text.contains("FAILED  three"), text)
        XCTAssertTrue(text.contains("    SELECT pg_terminate_backend(1);"), text)
        XCTAssertTrue(text.contains("    -> boom"), text)
        XCTAssertTrue(text.contains("DONE  one"), text)
    }

    // MARK: the store

    private func tempURL() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("changelog-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("changelog.json")
    }

    func testTheStoreSurvivesARestartAndIsNotInBackups() async throws {
        let url = tempURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ChangeLogStore(url: url)
        store.record(entry("one", at: Date().addingTimeInterval(-60))); store.record(entry("two", at: Date().addingTimeInterval(-30)))
        try await Task.sleep(nanoseconds: 400_000_000)
        let again = ChangeLogStore(url: url)
        XCTAssertEqual(again.entries.map(\.title), ["one", "two"])
        XCTAssertEqual(again.entries.first?.sql, ["SELECT pg_terminate_backend(1);"])
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertGreaterThan(again.fileBytes, 0)
        store.clear()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(ChangeLogStore(url: url).count, 0)
    }

    func testADamagedFileIsAFreshStart() throws {
        let url = tempURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("{ not json".utf8).write(to: url)
        XCTAssertEqual(ChangeLogStore(url: url).count, 0)
    }

    func testManyThreadsWritingAtOnceLoseNothing() async throws {
        let url = tempURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ChangeLogStore(url: url)
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< 200 { group.addTask { store.record(ChangeEntry(time: Date().addingTimeInterval(Double(i) / 1000), databaseID: UUID(), databaseName: "d", kind: .session, title: "e\(i)", sql: [], outcome: .done, detail: nil)) } }
        }
        XCTAssertEqual(store.count, 200)
        XCTAssertEqual(Set(store.entries.map(\.title)).count, 200)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(ChangeLogStore(url: url).count, 200, "and the file has all of them")
    }

    func testAnEntryRoundTripsAsJSON() throws {
        let e = entry(detail: nil)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(try dec.decode(ChangeEntry.self, from: enc.encode(e)), e)
    }
}
