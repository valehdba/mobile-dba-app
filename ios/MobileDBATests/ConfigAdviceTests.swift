import XCTest
import PostgresNIO
@testable import MobileDBA

/// F59: the advice rules (pure) and the real settings of a stock server (TEST_RUNNER_HOLD_ADVICE=1, ADVICE_PORT; trust authentication).
final class ConfigAdviceTests: XCTestCase {
    private func s(_ name: String, _ value: String, unit: String? = nil, type: String = "string", context: String = "sighup") -> PGSetting {
        PGSetting(name: name, value: value, unit: unit, category: "", shortDescription: "", extraDescription: nil, context: context, vartype: type, source: "configuration file",
                  minValue: nil, maxValue: nil, enumValues: [], bootValue: nil, sourceFile: nil, sourceLine: nil, pendingRestart: false)
    }
    private func advice(_ list: [PGSetting]) -> [String: ConfigAdvice] { Dictionary(uniqueKeysWithValues: ConfigAdvisor.advise(list).map { ($0.setting, $0) }) }
    private let good: [PGSetting] = [
        PGSetting(name: "fsync", value: "on", unit: nil, category: "", shortDescription: "", extraDescription: nil, context: "sighup", vartype: "bool", source: "default", minValue: nil, maxValue: nil, enumValues: [], bootValue: "on", sourceFile: nil, sourceLine: nil, pendingRestart: false),
    ]

    func testAWellSetServerGetsNoAdvice() {
        let list = [s("fsync", "on", type: "bool"), s("full_page_writes", "on", type: "bool"), s("autovacuum", "on", type: "bool"), s("track_counts", "on", type: "bool"),
                    s("synchronous_commit", "on"), s("idle_in_transaction_session_timeout", "900000", unit: "ms", type: "integer"), s("log_min_duration_statement", "1000", unit: "ms", type: "integer"),
                    s("log_lock_waits", "on", type: "bool"), s("log_checkpoints", "on", type: "bool"), s("checkpoint_completion_target", "0.9", type: "real"), s("shared_buffers", "262144", unit: "8kB", type: "integer"),
                    s("track_io_timing", "on", type: "bool"), s("random_page_cost", "1.1", type: "real"), s("max_connections", "200", type: "integer", context: "postmaster"), s("archive_mode", "on", context: "postmaster")]
        XCTAssertTrue(ConfigAdvisor.advise(list).isEmpty, ConfigAdvisor.advise(list).map(\.setting).joined(separator: ", "))
        XCTAssertTrue(ConfigAdvisor.advise(good).isEmpty)
    }
    func testTheDataAtRiskSettingsAreCritical() {
        let a = advice([s("fsync", "off", type: "bool"), s("full_page_writes", "off", type: "bool"), s("autovacuum", "off", type: "bool"), s("track_counts", "off", type: "bool")])
        XCTAssertEqual(Set(a.keys), ["fsync", "full_page_writes", "autovacuum", "track_counts"]); XCTAssertTrue(a.values.allSatisfy { $0.level == .critical })
        XCTAssertEqual(a["fsync"]?.statement, "ALTER SYSTEM SET fsync = on;\nSELECT pg_reload_conf();")
    }
    func testTimeoutsAndLoggingAreComparedAsNumbers() {
        XCTAssertNotNil(advice([s("idle_in_transaction_session_timeout", "0", unit: "ms", type: "integer")])["idle_in_transaction_session_timeout"])
        XCTAssertNil(advice([s("idle_in_transaction_session_timeout", "60000", unit: "ms", type: "integer")])["idle_in_transaction_session_timeout"])
        XCTAssertEqual(advice([s("log_min_duration_statement", "-1", unit: "ms", type: "integer")])["log_min_duration_statement"]?.level, .warning)
        XCTAssertNil(advice([s("log_min_duration_statement", "0", unit: "ms", type: "integer")])["log_min_duration_statement"], "0 logs every statement: not for this advice to judge")
        XCTAssertEqual(advice([s("log_lock_waits", "off", type: "bool")])["log_lock_waits"]?.level, .note)
    }
    func testMemoryUnitsAreUnderstood() {
        XCTAssertNotNil(advice([s("shared_buffers", "16384", unit: "8kB", type: "integer")])["shared_buffers"], "8kB units: 128MB")
        XCTAssertNil(advice([s("shared_buffers", "262144", unit: "8kB", type: "integer")])["shared_buffers"], "2GB")
        XCTAssertNil(advice([s("shared_buffers", "4096", unit: "MB", type: "integer")])["shared_buffers"])
    }
    func testRestartIsSaidWhereItIsNeeded() {
        let a = advice([s("max_connections", "1000", type: "integer", context: "postmaster"), s("archive_mode", "off", context: "postmaster"), s("log_lock_waits", "off", type: "bool")])
        XCTAssertTrue(a["max_connections"]!.needsRestart); XCTAssertTrue(a["max_connections"]!.text.contains("Needs a restart")); XCTAssertEqual(a["max_connections"]!.statement, "ALTER SYSTEM SET max_connections = 200;")
        XCTAssertFalse(a["log_lock_waits"]!.needsRestart); XCTAssertTrue(a["log_lock_waits"]!.statement.contains("pg_reload_conf"))
    }
    func testCheckpointTargetAndRandomPageCost() {
        XCTAssertNotNil(advice([s("checkpoint_completion_target", "0.5", type: "real")])["checkpoint_completion_target"]); XCTAssertNil(advice([s("checkpoint_completion_target", "0.9", type: "real")])["checkpoint_completion_target"])
        XCTAssertNotNil(advice([s("random_page_cost", "4", type: "real")])["random_page_cost"]); XCTAssertNil(advice([s("random_page_cost", "1.1", type: "real")])["random_page_cost"])
    }
    func testWorstFirstThenByName() {
        let list = ConfigAdvisor.advise([s("log_lock_waits", "off", type: "bool"), s("fsync", "off", type: "bool"), s("synchronous_commit", "off"), s("track_io_timing", "off", type: "bool")])
        XCTAssertEqual(list.map(\.level), [.critical, .warning, .note, .note]); XCTAssertEqual(list.map(\.setting), ["fsync", "synchronous_commit", "log_lock_waits", "track_io_timing"])
    }
    func testAMissingOrHiddenSettingIsNeverAdvisedOn() {
        XCTAssertTrue(ConfigAdvisor.advise([]).isEmpty)
        let hidden = PGSetting(name: "fsync", value: nil, unit: nil, category: "", shortDescription: "", extraDescription: nil, context: "sighup", vartype: "bool", source: "default", minValue: nil, maxValue: nil, enumValues: [], bootValue: nil, sourceFile: nil, sourceLine: nil, pendingRestart: false)
        XCTAssertTrue(ConfigAdvisor.advise([hidden]).isEmpty)
    }

    // MARK: real server

    private let env = ProcessInfo.processInfo.environment
    func testAStockServerGetsTheUsualNotesAndNothingCritical() async throws {
        guard env["HOLD_ADVICE"] != nil, let port = env["ADVICE_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_ADVICE / ADVICE_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = "advice"
        let list = try await DirectBackend(db: d, password: "x").settings()
        let a = ConfigAdvisor.advise(list)
        let names = Set(a.map(\.setting))
        XCTAssertTrue(names.contains("idle_in_transaction_session_timeout") && names.contains("log_min_duration_statement"), "stock servers have no limit and log no slow statements: \(names.sorted())")
        XCTAssertFalse(a.contains { $0.level == .critical }, "a stock server is not at risk: \(a.filter { $0.level == .critical }.map(\.setting))")
        XCTAssertFalse(names.contains("checkpoint_completion_target"), "0.9 is the default from PostgreSQL 14")
        for x in a { XCTAssertTrue(x.statement.contains(x.setting)); XCTAssertTrue(list.contains { $0.name == x.setting }) }
    }
}
