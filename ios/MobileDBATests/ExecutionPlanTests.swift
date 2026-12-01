import XCTest
@testable import MobileDBA

final class ExecutionPlanTests: XCTestCase {
    func testOnlyASingleExplainableStatementIsAccepted() {
        XCTAssertEqual(PlanRules.prepare("  SELECT 1;  "), .ok(sql: "SELECT 1", hasParameters: false))
        XCTAssertEqual(PlanRules.prepare("with a as (select 1) select * from a"), .ok(sql: "with a as (select 1) select * from a", hasParameters: false))
        XCTAssertEqual(PlanRules.prepare("UPDATE t SET a = $1 WHERE id = $2;;"), .ok(sql: "UPDATE t SET a = $1 WHERE id = $2", hasParameters: true))
        for bad in ["", "   ", ";", "SELECT 1; DROP TABLE t", "DROP TABLE t", "EXPLAIN ANALYZE SELECT 1", "explain select 1", "VACUUM t", "CREATE TABLE x(a int)",
                    "TRUNCATE t", "-- note\nSELECT 1", "COPY t TO '/tmp/x'"] {
            guard case .refused = PlanRules.prepare(bad) else { return XCTFail("must refuse: \(bad)") }
        }
    }

    func testParameterDetection() {
        XCTAssertTrue(PlanRules.hasParameter("select * from t where a = $1"))
        XCTAssertFalse(PlanRules.hasParameter("select '$' || 'x'"))
        XCTAssertFalse(PlanRules.hasParameter("select 1"))
    }

    func testSqlIdShape() {
        XCTAssertTrue(PlanRules.isSQLID("g3wrkmxkxzhf2"))
        XCTAssertFalse(PlanRules.isSQLID("g3wrkmxkxzhf2'"))
        XCTAssertFalse(PlanRules.isSQLID("short"))
        XCTAssertFalse(PlanRules.isSQLID("g3wrkmxkxzhf2 or 1=1"))
        XCTAssertFalse(PlanRules.isSQLID("ünicodéünicod"))
    }

    func testNotesFlagScansAndCartesianJoins() {
        let pg = ["Nested Loop  (cost=0.00..9.00 rows=1 width=4)", "  ->  Seq Scan on fx_big  (cost=0.00..1.00 rows=1 width=4)", "  ->  Seq Scan on fx_dirty  (cost=0.00..1.00 rows=1 width=4)"]
        let notes = PlanRules.notes(pg)
        XCTAssertTrue(notes.contains { $0.contains("fx_big") })
        XCTAssertTrue(notes.contains { $0.contains("nested loop") })
        XCTAssertTrue(PlanRules.notes(["Index Scan using x on t"]).isEmpty)
        XCTAssertEqual(PlanRules.notes(["|*  1 |  TABLE ACCESS FULL| EMP |    14 |"]).count, 1)
        XCTAssertTrue(PlanRules.notes(["|  2 |  MERGE JOIN CARTESIAN |"]).first?.contains("Cartesian") ?? false)
        XCTAssertEqual(PlanRules.notes((0 ..< 5).map { "Seq Scan on t\($0)" }).count, 4, "three named, one summary")
    }

    // MARK: real servers

    private let env = ProcessInfo.processInfo.environment

    private func pg() throws -> DirectDatabase {
        guard let host = env["DIRECT_PG_HOST"], env["STORAGE_FIXTURE"] != nil else { throw XCTSkip("DIRECT_PG_* / STORAGE_FIXTURE not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = host; db.port = Int(env["DIRECT_PG_PORT"]!)!; db.database = "postgres"; db.username = "postgres"
        return db
    }

    func testRealPostgresExplainsWithoutRunningAnything() async throws {
        let db = try pg()
        let plan = try await ExecutionPlan.postgres(db, password: "", statement: "SELECT * FROM fx_big WHERE a = 5")
        XCTAssertTrue(plan.lines.joined().contains("fx_big"), "\(plan.lines)")
        XCTAssertFalse(plan.lines.joined().contains("actual time"), "EXPLAIN must not ANALYZE")
        // a data-changing statement is explained, not run
        _ = try await ExecutionPlan.postgres(db, password: "", statement: "DELETE FROM fx_dirty")
        _ = try await ExecutionPlan.postgres(db, password: "", statement: "UPDATE fx_dirty SET v = 'zzz'")
        let n = try await PostgresDirect.withConnection(db, password: "") { try await PostgresDirect.rows($0, "SELECT count(*)::int AS n, count(*) FILTER (WHERE v = 'zzz')::int AS z FROM fx_dirty").first! }
        XCTAssertEqual(try n["n"].decode(Int.self), 20000, "rows must still be there")
        XCTAssertEqual(try n["z"].decode(Int.self), 0, "nothing was updated")
    }

    func testRealPostgresExplainsAStatementWithParametersAndRefusesTheRest() async throws {
        let db = try pg()
        let plan = try await ExecutionPlan.postgres(db, password: "", statement: "SELECT * FROM fx_big WHERE id = $1")
        XCTAssertTrue(plan.lines.joined().contains("fx_big"), "\(plan.lines)")
        for bad in ["SELECT 1; DROP TABLE fx_big", "DROP TABLE fx_big", "SELECT * FROM no_such_table"] {
            do { _ = try await ExecutionPlan.postgres(db, password: "", statement: bad); XCTFail("must fail: \(bad)") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        }
        let still = try await PostgresDirect.withConnection(db, password: "") { try await PostgresDirect.rows($0, "SELECT count(*)::int AS n FROM fx_big").first! }
        XCTAssertEqual(try still["n"].decode(Int.self), 60000)
    }

    func testRealOracleShowsThePlanOfACachedStatement() async throws {
        guard let host = env["DIRECT_ORA_HOST"] else { throw XCTSkip("DIRECT_ORA_* not set") }
        var db = DirectDatabase()
        db.kind = .oracle; db.host = host; db.port = Int(env["DIRECT_ORA_PORT"]!)!; db.database = env["DIRECT_ORA_SERVICE"]!; db.username = env["DIRECT_ORA_USER"]!
        let pw = env["DIRECT_ORA_PASSWORD"]!
        let id = try await OracleDirect.withConnection(db, password: pw) { conn -> String in
            _ = try await OracleDirect.rows(conn, "SELECT /* mdba_plan_probe */ COUNT(*) AS N FROM all_objects")
            let r = try await OracleDirect.rows(conn, "SELECT sql_id AS ID FROM v$sqlarea WHERE sql_text LIKE 'SELECT /* mdba_plan_probe */%' AND sql_text NOT LIKE '%v$sqlarea%' FETCH FIRST 1 ROWS ONLY")
            return try r.first!["ID"].decode(String.self)
        }
        let plan = try await ExecutionPlan.oracle(db, password: pw, sqlId: id)
        XCTAssertTrue(plan.lines.joined(separator: "\n").contains("Plan hash value"), plan.lines.joined(separator: "\n"))
        do { _ = try await ExecutionPlan.oracle(db, password: pw, sqlId: "0000000000000"); XCTFail("an unknown cursor has no plan") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer in Oracle"), "\(error)") }
        do { _ = try await ExecutionPlan.oracle(db, password: pw, sqlId: "x' OR '1'='1"); XCTFail("must refuse") }
        catch { XCTAssertTrue(error.localizedDescription.contains("not an Oracle SQL_ID")) }
    }
}
