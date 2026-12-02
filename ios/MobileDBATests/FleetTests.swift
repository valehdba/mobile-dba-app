import XCTest
@testable import MobileDBA

/// F42: ordering, the handover text, and the fleet read against real servers (TEST_RUNNER_HOLD_FLEET=1, FLEET_PORT_A, FLEET_PORT_B = a second server of any kind,
/// FLEET_STANDBY_PORT = a streaming standby when there is one).
final class FleetTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private func row(_ name: String, _ level: DatabaseStatus.Level, size: Int64? = nil, conns: Int? = nil, max: Int? = nil, role: String? = "primary", kind: DBKind = .postgres,
                     version: String? = "17.2", up: Double? = 90_000) -> FleetRow {
        FleetRow(id: UUID(), name: name, kind: kind, group: "", level: level, summary: "x", info: FleetInfo(version: version, uptimeSeconds: up, role: role, sizeBytes: size, connections: conns, maxConnections: max, xidAge: nil), checkedAt: nil)
    }

    func testWorstFirstThenByName() {
        let r = [row("zeta", .healthy), row("alpha", .healthy), row("beta", .warning), row("gamma", .critical), row("delta", .unreachable), row("eps", .limited)]
        XCTAssertEqual(Fleet.sorted(r, by: .worst).map(\.name), ["gamma", "delta", "beta", "eps", "alpha", "zeta"])
        XCTAssertEqual(Fleet.sorted(r, by: .name).map(\.name), ["alpha", "beta", "delta", "eps", "gamma", "zeta"])
    }

    func testBySizeAndByConnectionUsageWithUnknownsLast() {
        let r = [row("small", .healthy, size: 10 << 20, conns: 5, max: 100), row("big", .healthy, size: 5 << 30, conns: 90, max: 100), row("unknown", .healthy), row("mid", .healthy, size: 1 << 30, conns: 40, max: 50)]
        XCTAssertEqual(Fleet.sorted(r, by: .size).map(\.name), ["big", "mid", "small", "unknown"])
        XCTAssertEqual(Fleet.sorted(r, by: .connections).map(\.name), ["big", "mid", "small", "unknown"], "90 %, 80 %, 5 %, unknown")
        XCTAssertEqual(FleetInfo(connections: 45, maxConnections: 90).connectionFraction ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertNil(FleetInfo(connections: 5, maxConnections: 0).connectionFraction)
        XCTAssertNil(FleetInfo(connections: 5).connectionFraction)
    }

    func testTheHandoverTextHasNamesLevelsAndNumbersButNoHostsUsersOrErrors() {
        let t = Fleet.text([row("Orders", .critical, size: 50 << 30, conns: 95, max: 100, role: "primary", version: "16.4", up: 4 * 86_400),
                            row("Reports", .healthy, size: 2 << 30, conns: 3, max: 100, role: "standby", version: "16.4", up: 3_600),
                            row("Legacy", .unreachable, role: nil, kind: .oracle, version: nil, up: nil)], now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(t.contains("3 databases"), t)
        XCTAssertTrue(t.contains("1 critical, 1 unreachable, 1 healthy"), t)
        let lines = t.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines.contains { $0.hasPrefix("- Orders: critical · PostgreSQL 16.4 · primary · up 4d") && $0.contains("50.0 GiB") && $0.contains("95/100 connections") }, t)
        XCTAssertTrue(lines.contains { $0.hasPrefix("- Reports: healthy") && $0.contains("standby") }, t)
        XCTAssertTrue(lines.contains { $0 == "- Legacy: unreachable · Oracle" }, t)
        XCTAssertEqual(lines.filter { $0.hasPrefix("- ") }.map { $0.split(separator: ":")[0] }, ["- Orders", "- Legacy", "- Reports"], "worst first")
        XCTAssertFalse(t.contains("127.0.0.1") || t.lowercased().contains("password"))
        XCTAssertEqual(Fleet.text([]).split(separator: "\n").first?.contains("0 databases"), true)
    }

    // MARK: real servers

    private func db(_ name: String, _ port: Int) -> DirectDatabase {
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = "postgres"; d.name = name; return d
    }

    func testRealServersAreReadInParallelAndADeadOneDoesNotHoldThemBack() async throws {
        guard env["HOLD_FLEET"] != nil, let a = env["FLEET_PORT_A"].flatMap(Int.init), let b = env["FLEET_PORT_B"].flatMap(Int.init) else { throw XCTSkip("HOLD_FLEET / FLEET_PORT_A/B not set") }
        var list = [db("Primary", a), db("Second", b), db("Dead", 1)]
        if let sb = env["FLEET_STANDBY_PORT"].flatMap(Int.init) { list.append(db("Standby", sb)) }
        let started = Date()
        let rows = await Fleet.rows(for: list.map { ($0, DirectBackend(db: $0, password: "x") as Backend) })
        XCTAssertLessThan(Date().timeIntervalSince(started), 12, "the dead one took its own time, not everyone's")
        let byName = Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0) })
        XCTAssertEqual(rows.count, list.count)
        let p = try XCTUnwrap(byName["Primary"]?.info)
        let versionNum = try await scalarVersion(a)
        XCTAssertEqual(Int(p.version?.prefix { $0.isNumber } ?? "") ?? 0, versionNum / 10_000, "the major version of the server")
        XCTAssertEqual(p.role, "primary")
        XCTAssertGreaterThan(p.uptimeSeconds ?? 0, 1); XCTAssertGreaterThan(p.sizeBytes ?? 0, 5_000_000)
        XCTAssertGreaterThanOrEqual(p.connections ?? 0, 1); XCTAssertEqual(p.maxConnections, 100)
        XCTAssertNotNil(p.xidAge)
        XCTAssertEqual(byName["Dead"]?.level, .unreachable); XCTAssertNil(byName["Dead"]?.info, "nothing to say about a database that cannot be reached")
        XCTAssertNotEqual(byName["Second"]?.level, .unreachable)
        XCTAssertEqual(byName["Second"]?.info?.maxConnections, 50, "its own max_connections (it was started with 50)")
        if let sb = byName["Standby"] { XCTAssertEqual(sb.info?.role, "standby") }
        XCTAssertEqual(Fleet.sorted(rows, by: .worst).first?.level == .critical || Fleet.sorted(rows, by: .worst).first?.level == .unreachable, true)
    }

    private func scalarVersion(_ port: Int) async throws -> Int {
        try await PostgresDirect.withConnection(db("v", port), password: "x") { conn in try await PostgresDirect.rows(conn, "SELECT current_setting('server_version_num')::int AS v").first!["v"].decode(Int.self) }
    }
}
