import XCTest
import PostgresNIO
@testable import MobileDBA

/// F63: the rules and the store (pure) and the real settings of a server (TEST_RUNNER_HOLD_CFGHIST=1, CFGHIST_PORT; trust authentication).
@MainActor
final class ConfigHistoryTests: XCTestCase {
    private let t0 = ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z")!
    private func at(_ days: Double) -> Date { t0.addingTimeInterval(days * 86_400) }
    private func s(_ name: String, _ value: String, boot: String = "0", unit: String? = nil, source: String = "configuration file") -> PGSetting {
        PGSetting(name: name, value: value, unit: unit, category: "", shortDescription: "", extraDescription: nil, context: "sighup", vartype: "integer", source: source,
                  minValue: nil, maxValue: nil, enumValues: [], bootValue: boot, sourceFile: nil, sourceLine: nil, pendingRestart: false)
    }
    private func filler(_ n: Int = 150) -> [PGSetting] { (0 ..< n).map { s("filler_\($0)", "1", boot: "1", source: "default") } }

    func testOnlyChangedNonSecretNonHostSettingsAreKept() {
        let list = filler() + [s("max_connections", "200", boot: "100"), s("work_mem", "4096", boot: "4096", unit: "kB"), s("primary_conninfo", "host=x password=y", boot: ""), s("port", "5433", boot: "5432"), s("shared_buffers", "131072", boot: "16384", unit: "8kB")]
        XCTAssertEqual(ConfigHistoryRules.values(list), ["max_connections": "200", "shared_buffers": "1GB"], "units as postgresql.conf writes them; default, secret and host-specific ones left out")
    }
    func testWhatAClientOrASessionSetIsNotAChangeOfTheServer() {
        let list = filler() + [s("extra_float_digits", "3", boot: "1", source: "client"), s("DateStyle", "ISO, DMY", boot: "ISO, MDY", source: "session"), s("TimeZone", "Asia/Baku", boot: "GMT", source: "client"),
                               s("work_mem", "9216", boot: "4096", unit: "kB", source: "database"), s("max_connections", "200", boot: "100", source: "configuration file")]
        XCTAssertEqual(ConfigHistoryRules.values(list), ["work_mem": "9MB", "max_connections": "200"], "a database-level setting is a DBA's choice; a driver's startup value is not")
    }
    func testAShortOrEmptyListIsNeverBelieved() {
        XCTAssertNil(ConfigHistoryRules.values([s("max_connections", "200", boot: "100")]), "a failed or partial read")
        XCTAssertNil(ConfigHistoryRules.values([]))
    }
    func testComparingTellsAddedChangedAndRemoved() {
        let c = ConfigHistoryRules.compare(old: ["a": "1", "b": "2", "c": "3"], new: ["a": "1", "b": "20", "d": "4"])
        XCTAssertEqual(c.map(\.text), ["b: 2 → 20", "c back to the default (was 3)", "d set to 4 (was the default)"])
        XCTAssertTrue(ConfigHistoryRules.compare(old: ["a": "1"], new: ["a": "1"]).isEmpty)
    }
    func testAnUnchangedLookOnlyTouchesTheLastStateAndAChangedOneAddsAState() {
        var st = ConfigHistoryRules.recording(["a": "1"], into: [], now: at(0))
        st = ConfigHistoryRules.recording(["a": "1"], into: st, now: at(3))
        XCTAssertEqual(st.count, 1); XCTAssertEqual(st[0].since, at(0)); XCTAssertEqual(st[0].lastSeen, at(3))
        st = ConfigHistoryRules.recording(["a": "2"], into: st, now: at(5))
        XCTAssertEqual(st.count, 2)
        let steps = ConfigHistoryRules.timeline(st)
        XCTAssertEqual(steps.count, 1); XCTAssertEqual(steps[0].after, at(3), "it happened after the last look that saw the old value"); XCTAssertEqual(steps[0].before, at(5))
        XCTAssertEqual(steps[0].changes.map(\.text), ["a: 1 → 2"])
    }
    func testTheTimelineIsNewestFirstAndNeedsTwoStates() {
        XCTAssertTrue(ConfigHistoryRules.timeline([]).isEmpty)
        XCTAssertTrue(ConfigHistoryRules.timeline([ConfigState(since: at(0), lastSeen: at(1), values: [:])]).isEmpty)
        var st: [ConfigState] = []
        for (i, v) in ["1", "2", "3"].enumerated() { st = ConfigHistoryRules.recording(["a": v], into: st, now: at(Double(i))) }
        XCTAssertEqual(ConfigHistoryRules.timeline(st).map { $0.changes.first?.text }, ["a: 2 → 3", "a: 1 → 2"])
    }
    func testOldStatesAreDroppedAndTheLatestIsNeverLost() {
        var st: [ConfigState] = []
        for i in 0 ..< 30 { st = ConfigHistoryRules.recording(["a": "\(i)"], into: st, now: at(Double(i))) }
        XCTAssertEqual(st.count, ConfigHistoryRules.maxStates); XCTAssertEqual(st.last?.values["a"], "29")
        let old = [ConfigState(since: at(-400), lastSeen: at(-399), values: ["a": "x"])]
        XCTAssertEqual(ConfigHistoryRules.recording(["a": "y"], into: old, now: at(0)).map(\.values), [["a": "y"]], "a state not seen for 180 days is dropped")
        XCTAssertEqual(ConfigHistoryRules.recording(["a": "x"], into: [ConfigState(since: at(-400), lastSeen: at(-399), values: ["a": "x"])], now: at(0)).count, 1, "the newest state stays however old")
    }
    func testTheStoreKeepsItsFileAndForgets() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cfgh-\(UUID().uuidString).json"); defer { try? FileManager.default.removeItem(at: url) }
        let id = UUID(), store = ConfigHistoryStore(url: url)
        XCTAssertFalse(store.record([s("max_connections", "200", boot: "100")], for: id), "too short to record")
        XCTAssertTrue(store.record(filler() + [s("max_connections", "200", boot: "100")], for: id, now: at(0)))
        XCTAssertTrue(store.record(filler() + [s("max_connections", "300", boot: "100")], for: id, now: at(2)))
        store.flush()
        let again = ConfigHistoryStore(url: url)
        XCTAssertEqual(again.states(id).count, 2); XCTAssertEqual(ConfigHistoryRules.timeline(again.states(id)).first?.changes.map(\.text), ["max_connections: 200 → 300"])
        again.remove(id); again.flush(); XCTAssertTrue(ConfigHistoryStore(url: url).states(id).isEmpty)
        try Data("garbage".utf8).write(to: url); XCTAssertTrue(ConfigHistoryStore(url: url).states(id).isEmpty, "a damaged file gives an empty history")
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    private func database() throws -> DirectDatabase {
        guard env["HOLD_CFGHIST"] != nil, let port = env["CFGHIST_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_CFGHIST / CFGHIST_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "cfg"
        return d
    }
    private func exec(_ sql: String) async throws { try await PostgresDirect.withConnection(try database(), password: "x") { c in _ = try await PostgresDirect.rows(c, sql) } }
    override func tearDown() async throws { if env["HOLD_CFGHIST"] != nil { try? await exec("ALTER DATABASE postgres RESET work_mem") } }

    func testARealSettingChangeIsSeenBetweenTwoLooksAndItsReturnToTheDefault() async throws {
        let d = try database()
        try await exec("ALTER DATABASE postgres RESET work_mem")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cfgh-\(UUID().uuidString).json"); defer { try? FileManager.default.removeItem(at: url) }
        let store = ConfigHistoryStore(url: url), id = UUID(), backend = DirectBackend(db: d, password: "x")
        let s0 = try await backend.settings(); XCTAssertTrue(store.record(s0, for: id, now: at(0)))
        try await exec("ALTER DATABASE postgres SET work_mem = '9MB'")
        let s1 = try await backend.settings(); XCTAssertTrue(store.record(s1, for: id, now: at(1)))
        try await exec("ALTER DATABASE postgres RESET work_mem")
        let s2 = try await backend.settings(); XCTAssertTrue(store.record(s2, for: id, now: at(2)))
        let steps = ConfigHistoryRules.timeline(store.states(id))
        XCTAssertEqual(steps.count, 2)
        XCTAssertTrue(steps[1].changes.contains { $0.name == "work_mem" && $0.old == nil && $0.new == "9MB" }, steps[1].changes.map(\.text).joined(separator: "; "))
        XCTAssertTrue(steps[0].changes.contains { $0.name == "work_mem" && $0.old == "9MB" && $0.new == nil }, steps[0].changes.map(\.text).joined(separator: "; "))
        XCTAssertFalse(steps.flatMap(\.changes).contains { $0.name.contains("timeout") }, "this app's own session settings never show as a change")
    }
}
