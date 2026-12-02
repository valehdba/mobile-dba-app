import XCTest
import PostgresNIO
@testable import MobileDBA

/// F38 against a real PostgreSQL (TEST_RUNNER_HOLD_FIX=1, FIX_PORT; trust authentication; FIX_ACTIVE_SLOT = a physical slot that pg_receivewal is streaming from).
final class RiskFixIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func database(user: String = "postgres", allow: Bool = true) throws -> DirectDatabase {
        guard env["HOLD_FIX"] != nil, let port = env["FIX_PORT"].flatMap(Int.init) else { throw XCTSkip("HOLD_FIX / FIX_PORT not set") }
        var d = DirectDatabase()
        d.kind = .postgres; d.host = "127.0.0.1"; d.port = port; d.database = "postgres"; d.username = user; d.name = "Fix PG"; d.allowMaintenance = allow
        return d
    }
    private func exec(_ sql: String) async throws {
        let d = try database()
        try await PostgresDirect.withConnection(d, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func backend(user: String = "postgres") throws -> DirectBackend { DirectBackend(db: try database(user: user), password: "x") }
    private let idx = RiskFix.dropInvalidIndex(schema: "public", index: "fx_uq")

    override func setUp() async throws {
        _ = try database()
        ChangeLogStore.shared.clear()
        try? await exec("DROP ROLE IF EXISTS fx_other")
        try await exec("DROP TABLE IF EXISTS fx_t")
        try? await exec("SELECT pg_drop_replication_slot('fx_slot') FROM pg_replication_slots WHERE slot_name = 'fx_slot'")
        try await exec("CREATE TABLE fx_t (a int)")
        try await exec("INSERT INTO fx_t VALUES (1), (1)")
        try? await exec("CREATE UNIQUE INDEX CONCURRENTLY fx_uq ON fx_t (a)")          // fails on the duplicates and leaves an invalid index behind
        try await exec("CREATE ROLE fx_other LOGIN")
    }
    override func tearDown() async throws {
        guard env["HOLD_FIX"] != nil else { return }
        try? await exec("SELECT pg_drop_replication_slot('fx_slot') FROM pg_replication_slots WHERE slot_name = 'fx_slot'")
        try? await exec("DROP TABLE IF EXISTS fx_t")
        try? await exec("DROP ROLE IF EXISTS fx_other")
        ChangeLogStore.shared.clear()
    }

    private func plan(_ f: RiskFix) async throws -> RiskFixPlan {
        let s = try await backend().riskFixState(f)
        guard case let .success(p) = RiskFixes.plan(f, state: s) else { throw XCTSkip("plan refused: \(String(describing: s))") }
        return p
    }

    // MARK: the index

    func testABrokenIndexIsFoundDroppedAndConfirmedGone() async throws {
        let d = try database()
        let before = try await PostgresDirect.withConnection(d, password: "x") { conn in await PostgresRisks.read(on: conn) }
        XCTAssertEqual(before.invalidIndexes?.map(\.id), ["public.fx_uq"], "the Risks screen finds it")
        guard case let .index(state)? = try await backend().riskFixState(idx) else { return XCTFail("no state") }
        XCTAssertFalse(state.valid); XCTAssertFalse(state.building); XCTAssertFalse(state.primary); XCTAssertFalse(state.backsConstraint); XCTAssertTrue(state.canDrop)
        XCTAssertTrue(state.definition.contains("CREATE UNIQUE INDEX fx_uq ON public.fx_t USING btree (a)"), state.definition)

        let p = try await plan(idx)
        let o = try await backend().runRiskFix(p)
        XCTAssertTrue(o.verified, o.message); XCTAssertEqual(o.message, "Done. It is gone.")
        let gone = try await backend().riskFixState(idx)
        XCTAssertNil(gone)
        let after = try await PostgresDirect.withConnection(d, password: "x") { conn in await PostgresRisks.read(on: conn) }
        XCTAssertEqual(after.invalidIndexes, [], "and the Risks screen no longer lists it")
        let e = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(e.kind, .maintenance); XCTAssertEqual(e.outcome, .done)
        XCTAssertEqual(e.title, "Drop invalid index public.fx_uq")
        XCTAssertEqual(e.sql, ["DROP INDEX CONCURRENTLY \"public\".\"fx_uq\";"])
    }

    func testAValidIndexAndAnIndexBeingBuiltAreRefused() async throws {
        try await exec("CREATE INDEX fx_valid ON fx_t (a)")
        let valid = RiskFix.dropInvalidIndex(schema: "public", index: "fx_valid")
        let s = try await backend().riskFixState(valid)
        guard case let .failure(.why(w)) = RiskFixes.plan(valid, state: s) else { return XCTFail("a valid index must be refused") }
        XCTAssertTrue(w.contains("is valid"), w)
        do { _ = try await backend().runRiskFix(RiskFixPlan(fix: valid, title: "t", statement: "DROP INDEX CONCURRENTLY \"public\".\"fx_valid\"", warnings: [], confirmWord: "fx_valid", needsAcknowledgement: false, acknowledgement: nil, definition: nil)); XCTFail("refused") }
        catch { XCTAssertTrue("\(error)".contains("Nothing was run"), "\(error)") }
        let still = try await backend().riskFixState(valid)
        XCTAssertNotNil(still, "the valid index is still there")
        XCTAssertEqual(ChangeLogStore.shared.count, 0, "a refusal is not an attempt on the database")

        // an index that is invalid only because it is being built: a transaction that stays open makes the build wait
        let d = try database()
        let release = Gate(); let started = Gate()
        try await exec("DROP TABLE fx_t"); try await exec("CREATE TABLE fx_t AS SELECT g AS a FROM generate_series(1, 1000) g")
        let holder = Task {
            try? await PostgresDirect.withConnection(d, password: "x") { conn in
                _ = try await PostgresDirect.rows(conn, "BEGIN"); _ = try await PostgresDirect.rows(conn, "SELECT count(*) FROM fx_t")
                await started.open(); await release.wait(seconds: 30); _ = try? await PostgresDirect.rows(conn, "COMMIT")
            }
        }
        defer { Task { await release.open() }; holder.cancel() }
        await started.wait(seconds: 10)
        let build = Task { try? await self.exec("CREATE INDEX CONCURRENTLY fx_building ON fx_t (a)") }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let b = RiskFix.dropInvalidIndex(schema: "public", index: "fx_building")
        let bs = try await backend().riskFixState(b)
        guard case let .failure(.why(why)) = RiskFixes.plan(b, state: bs) else { return XCTFail("being built: must be refused") }
        XCTAssertTrue(why.contains("being built right now"), why)
        await release.open(); _ = await build.value
    }

    func testAUserWhoDoesNotOwnTheTableIsRefused() async throws {
        let s = try await backend(user: "fx_other").riskFixState(idx)
        guard case let .failure(.why(w)) = RiskFixes.plan(idx, state: s) else { return XCTFail("must be refused") }
        XCTAssertTrue(w.contains("belongs to postgres"), w)
    }

    func testAnIndexThatIsGoneBeforeItRunsIsNotRunAndNotRecorded() async throws {
        let p = try await plan(idx)
        try await exec("DROP INDEX fx_uq")
        do { _ = try await backend().runRiskFix(p); XCTFail("gone") } catch { XCTAssertTrue("\(error)".contains("not found") && "\(error)".contains("Nothing was run"), "\(error)") }
        XCTAssertEqual(ChangeLogStore.shared.count, 0)
    }

    // MARK: the slot

    func testAnInactiveSlotKeepingWALIsDroppedAndConfirmedGone() async throws {
        try await exec("SELECT pg_create_physical_replication_slot('fx_slot', true)")
        try await exec("CREATE TABLE fx_wal AS SELECT g, repeat('x', 1000) AS pad FROM generate_series(1, 20000) g")
        defer { Task { try? await self.exec("DROP TABLE IF EXISTS fx_wal") } }
        let fix = RiskFix.dropSlot(name: "fx_slot")
        guard case let .slot(state)? = try await backend().riskFixState(fix) else { return XCTFail("no state") }
        XCTAssertFalse(state.active); XCTAssertEqual(state.type, "physical"); XCTAssertGreaterThan(state.retainedBytes ?? 0, 10_000_000)
        let p = try await plan(fix)
        XCTAssertTrue(p.needsAcknowledgement)
        let o = try await backend().runRiskFix(p)
        XCTAssertTrue(o.verified, o.message)
        let gone = try await backend().riskFixState(fix)
        XCTAssertNil(gone)
        let e = try XCTUnwrap(ChangeLogStore.shared.entries.last)
        XCTAssertEqual(e.sql, ["SELECT pg_drop_replication_slot('fx_slot');"]); XCTAssertEqual(e.title, "Drop replication slot fx_slot")
    }

    func testASlotThatIsInUseIsNeverDropped() async throws {
        guard let name = env["FIX_ACTIVE_SLOT"] else { throw XCTSkip("FIX_ACTIVE_SLOT not set") }
        let fix = RiskFix.dropSlot(name: name)
        guard case let .slot(state)? = try await backend().riskFixState(fix) else { return XCTFail("the slot is missing") }
        XCTAssertTrue(state.active, "pg_receivewal is streaming from it"); XCTAssertNotNil(state.activePid)
        guard case let .failure(.why(w)) = RiskFixes.plan(fix, state: .slot(state)) else { return XCTFail("must be refused") }
        XCTAssertTrue(w.contains("in use right now"), w)
        do { _ = try await backend().runRiskFix(RiskFixPlan(fix: fix, title: "t", statement: "SELECT pg_drop_replication_slot('\(name)')", warnings: [], confirmWord: name, needsAcknowledgement: true, acknowledgement: "x", definition: nil)); XCTFail("refused") }
        catch { XCTAssertTrue("\(error)".contains("Nothing was run"), "\(error)") }
        let still = try await backend().riskFixState(fix)
        XCTAssertNotNil(still, "the slot is still there")
        XCTAssertEqual(ChangeLogStore.shared.count, 0)
    }

    /// Found on this very server: pg_receivewal made the dot critical ("A standby is 1h 57m behind") because it never reports a replay position.
    func testARealPgReceivewalIsNotCalledAStandbyThatIsBehind() async throws {
        guard env["FIX_ACTIVE_SLOT"] != nil else { throw XCTSkip("FIX_ACTIVE_SLOT not set (pg_receivewal is not running)") }
        let d = try database()
        let risks = try await PostgresDirect.withConnection(d, password: "x") { conn in await PostgresRisks.read(on: conn) }
        XCTAssertLessThan(risks.replicaLagSeconds ?? 0, 5, "only a WAL client (and, on a server that also has a real standby, that standby's small lag): never the client's hours")
        let status = await DirectBackend(db: d, password: "x").status()
        XCTAssertFalse(status.issues.contains { $0.text.contains("behind the primary") }, status.summary)
        let rep = try await DirectBackend(db: d, password: "x").replication()
        let client = try XCTUnwrap(rep.replicas.first { $0.name == "pg_receivewal" })
        XCTAssertEqual(client.severity, .ok, client.issues.joined(separator: "; "))
    }

    func testTheGateRefusesWhenTheSwitchIsOffOrTheDatabaseIsOracle() async throws {
        var d = try database(allow: false)
        do { _ = try await DirectBackend(db: d, password: "x").riskFixState(idx); XCTFail("off") } catch { XCTAssertTrue("\(error)".contains("switched off"), "\(error)") }
        d.allowMaintenance = true; d.kind = .oracle
        do { _ = try await DirectBackend(db: d, password: "x").riskFixState(idx); XCTFail("oracle") } catch { XCTAssertTrue("\(error)".contains("only available for PostgreSQL"), "\(error)") }
    }
}

private actor Gate {
    private var isOpen = false
    func open() { isOpen = true }
    func wait(seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while !isOpen && Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
}
