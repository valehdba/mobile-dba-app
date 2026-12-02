import XCTest
import PostgresNIO
@testable import MobileDBA

/// F33 against two real PostgreSQL servers that differ on purpose (TEST_RUNNER_HOLD_SETTINGS=1, SETTINGS_PORT_A = defaults, SETTINGS_PORT_B = work_mem 64MB,
/// shared_buffers 256MB, max_connections 50, log_min_duration_statement 500, an archive_command; trust authentication).
final class SettingsIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func server(_ key: String, user: String = "postgres") throws -> DirectDatabase {
        guard env["HOLD_SETTINGS"] != nil, let port = env[key].flatMap(Int.init) else { throw XCTSkip("HOLD_SETTINGS / \(key) not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = key
        return d
    }
    private func load(_ key: String, user: String = "postgres") async throws -> [PGSetting] {
        try await DirectBackend(db: try server(key, user: user), password: "x").settings()
    }
    private func exec(_ key: String, _ sql: String) async throws {
        let d = try server(key)
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }

    func testTheWholeConfigurationIsReadAndTheServerIsIdentified() async throws {
        let a = try await load("SETTINGS_PORT_A")
        XCTAssertGreaterThan(a.count, 300)
        let version = try XCTUnwrap(a.first { $0.name == "server_version" }?.value)
        XCTAssertGreaterThanOrEqual(Int(version.prefix { $0.isNumber }) ?? 0, 14, "a supported PostgreSQL: \(version)")
        let sb = try XCTUnwrap(a.first { $0.name == "shared_buffers" })
        XCTAssertEqual(sb.display, "128MB"); XCTAssertEqual(sb.unit, "8kB"); XCTAssertEqual(sb.context, "postmaster")
        XCTAssertFalse(sb.changedFromDefault)
        XCTAssertFalse(sb.shortDescription.isEmpty)
    }

    func testThisAppsOwnSessionSettingsNeverShowAsChanged() async throws {
        let a = try await load("SETTINGS_PORT_A")
        // the app runs SET statement_timeout on every connection: reset_val is the server's, so it is not "changed"
        XCTAssertFalse(try XCTUnwrap(a.first { $0.name == "statement_timeout" }).changedFromDefault)
        XCTAssertEqual(a.first { $0.name == "statement_timeout" }?.display, "0")
        XCTAssertFalse(a.filter(\.changedFromDefault).contains { ["statement_timeout", "lock_timeout", "application_name"].contains($0.name) })
    }

    func testTheChangedSettingsAreTheOnesTheServerWasStartedWith() async throws {
        let b = try await load("SETTINGS_PORT_B")
        let byName = Dictionary(uniqueKeysWithValues: b.map { ($0.name, $0) })
        XCTAssertEqual(byName["work_mem"]?.display, "64MB"); XCTAssertEqual(byName["work_mem"]?.changedFromDefault, true)
        XCTAssertEqual(byName["shared_buffers"]?.display, "256MB")
        XCTAssertEqual(byName["max_connections"]?.display, "50")
        XCTAssertEqual(byName["log_min_duration_statement"]?.display, "500ms")
        XCTAssertEqual(byName["work_mem"]?.source, "configuration file")
        XCTAssertTrue(byName["work_mem"]?.sourceFile?.hasSuffix("postgresql.conf") == true, byName["work_mem"]?.sourceFile ?? "nil")
        XCTAssertNotNil(byName["work_mem"]?.sourceLine)
        XCTAssertEqual(byName["archive_command"]?.isSensitive, true)
        XCTAssertTrue(byName["archive_command"]?.value?.hasPrefix("cp ") == true)
        XCTAssertEqual(byName["work_mem"]?.contextExplanation.contains("Any user"), true)
        XCTAssertEqual(byName["max_connections"]?.contextExplanation, "Needs a restart of the server.")
    }

    func testAPlainUserSeesTheValuesButNotTheFiles() async throws {
        try await exec("SETTINGS_PORT_B", "DROP ROLE IF EXISTS cfg_plain")
        try await exec("SETTINGS_PORT_B", "CREATE ROLE cfg_plain LOGIN")
        defer { Task { try? await self.exec("SETTINGS_PORT_B", "DROP ROLE IF EXISTS cfg_plain") } }
        let plain = try await load("SETTINGS_PORT_B", user: "cfg_plain")
        let wm = try XCTUnwrap(plain.first { $0.name == "work_mem" })
        XCTAssertEqual(wm.display, "64MB")
        XCTAssertNil(wm.sourceFile, "the file is for superusers and pg_read_all_settings")
    }

    func testARestartThatIsPendingShowsUpAndGoesAway() async throws {
        try await exec("SETTINGS_PORT_B", "ALTER SYSTEM SET max_connections = 77")
        try await exec("SETTINGS_PORT_B", "SELECT pg_reload_conf()")
        defer { Task { try? await self.exec("SETTINGS_PORT_B", "ALTER SYSTEM RESET max_connections"); try? await self.exec("SETTINGS_PORT_B", "SELECT pg_reload_conf()") } }
        try await Task.sleep(nanoseconds: 800_000_000)
        var b = try await load("SETTINGS_PORT_B")
        let mc = try XCTUnwrap(b.first { $0.name == "max_connections" })
        XCTAssertTrue(mc.pendingRestart); XCTAssertEqual(mc.display, "50", "the running value is still 50")
        XCTAssertEqual(SettingsFilter.apply(b, .pending, query: "").map(\.name), ["max_connections"])
        try await exec("SETTINGS_PORT_B", "ALTER SYSTEM RESET max_connections")
        try await exec("SETTINGS_PORT_B", "SELECT pg_reload_conf()")
        try await Task.sleep(nanoseconds: 800_000_000)
        b = try await load("SETTINGS_PORT_B")
        XCTAssertTrue(SettingsFilter.apply(b, .pending, query: "").isEmpty, "nothing pending once it is reset")
    }

    func testComparingTheTwoServersFindsExactlyWhatWasDifferent() async throws {
        let a = try await load("SETTINGS_PORT_A"), b = try await load("SETTINGS_PORT_B")
        let d = SettingsDiff.compare(a, b)
        let different = Set(d.different.map(\.name))
        for n in ["work_mem", "shared_buffers", "max_connections", "log_min_duration_statement"] { XCTAssertTrue(different.contains(n), "\(n) was set differently") }
        XCTAssertFalse(different.contains("port"), "the ports differ by design")
        XCTAssertFalse(d.rows.contains { $0.name == "archive_command" }, "a secret is never listed")
        XCTAssertGreaterThanOrEqual(d.hiddenSensitive, 1)
        XCTAssertGreaterThanOrEqual(d.hostSpecific, 2)
        XCTAssertGreaterThan(d.same, 100)
        XCTAssertEqual(d.onlyA.count + d.onlyB.count, 0, "the same version has the same settings")
        let row = try XCTUnwrap(d.different.first { $0.name == "work_mem" })
        XCTAssertEqual(row.a?.display, "4MB"); XCTAssertEqual(row.b?.display, "64MB")
        let withHost = SettingsDiff.compare(a, b, includeHostSpecific: true)
        XCTAssertTrue(withHost.different.contains { $0.name == "port" })
        let none = SettingsDiff.compare(a, a)
        XCTAssertTrue(none.rows.isEmpty, "a server compared with itself has no drift")
    }
}
