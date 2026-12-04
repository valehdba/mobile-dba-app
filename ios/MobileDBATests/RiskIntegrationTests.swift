import XCTest
import PostgresNIO
@testable import MobileDBA

/// F27 against a real PostgreSQL primary and a real standby (TEST_RUNNER_HOLD_RISK=1, RISK_PRIMARY_PORT, RISK_STANDBY_PORT; trust authentication).
/// Every test makes its own objects and removes them.
final class RiskIntegrationTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    private func server(_ portKey: String) throws -> DirectDatabase {
        guard env["HOLD_RISK"] != nil, let port = env[portKey].flatMap(Int.init) else { throw XCTSkip("HOLD_RISK / \(portKey) not set") }
        var db = DirectDatabase()
        db.kind = .postgres; db.host = "127.0.0.1"; db.port = port; db.database = "postgres"; db.username = "postgres"; db.name = "risk"
        return db
    }
    private func primary() throws -> DirectDatabase { try server("RISK_PRIMARY_PORT") }
    private func standby() throws -> DirectDatabase { try server("RISK_STANDBY_PORT") }

    private func exec(_ db: DirectDatabase, _ sql: String) async throws {
        try await PostgresDirect.withConnection(db, password: "x") { conn in _ = try await PostgresDirect.rows(conn, sql) }
    }
    private func read(_ db: DirectDatabase) async throws -> PGRisks {
        try await PostgresDirect.withConnection(db, password: "x") { conn in await PostgresRisks.read(on: conn) }
    }

    // MARK: checksum failures (F74): CK_DAMAGED_PORT is a server whose table page was damaged on disk and read (see FEATURES.md), CK_CLEAN_PORT one with checksums on and no damage

    func testADamagedPageIsSeenAndACleanServerIsQuiet() async throws {
        guard let bad = env["CK_DAMAGED_PORT"].flatMap(Int.init), let good = env["CK_CLEAN_PORT"].flatMap(Int.init) else { throw XCTSkip("CK_DAMAGED_PORT / CK_CLEAN_PORT not set") }
        var d = DirectDatabase(); d.kind = .postgres; d.host = "127.0.0.1"; d.port = bad; d.database = "postgres"; d.username = "postgres"; d.name = "ck"
        let r = try await read(d)
        XCTAssertEqual(r.checksumFailures?.first?.database, "postgres"); XCTAssertGreaterThan(r.checksumFailures?.first?.count ?? 0, 0)
        XCTAssertEqual(PostgresRisks.assess(r).first?.severity, .critical)
        let dot = try await PostgresHealth.statusIssues(d, password: "x", limits: .standard)
        XCTAssertTrue(dot.contains { $0.text.contains("failed the checksum check") })
        d.port = good
        let clean = try await read(d)
        XCTAssertEqual(clean.checksumFailures, [], "checksums on and nothing wrong: checked and empty")
    }

    // MARK: synchronous standby missing (F81): SYNC_PORT is a throwaway primary the test may reconfigure (it makes no writes while commits are held)

    func testASynchronousStandbyThatIsNotThereIsFoundAndGoneWhenRemoved() async throws {
        guard let port = env["SYNC_PORT"].flatMap(Int.init) else { throw XCTSkip("SYNC_PORT not set") }
        var db = DirectDatabase(); db.kind = .postgres; db.host = "127.0.0.1"; db.port = port; db.database = "postgres"; db.username = "postgres"; db.name = "sync"
        let before = try await read(db)
        XCTAssertNil(before.syncStandbyMissing, "nothing configured: nothing found")
        try await exec(db, "ALTER SYSTEM SET synchronous_standby_names = 'ghost'"); try await exec(db, "SELECT pg_reload_conf()")
        try await Task.sleep(nanoseconds: 700_000_000)
        let during = try await read(db)
        XCTAssertEqual(during.syncStandbyMissing, PGSyncStandby(names: "ghost", synchronousCommit: "on"))
        XCTAssertEqual(PostgresRisks.assess(during).first?.severity, .critical)
        try await exec(db, "ALTER SYSTEM SET synchronous_commit = 'local'"); try await exec(db, "SELECT pg_reload_conf()")
        try await Task.sleep(nanoseconds: 700_000_000)
        let local = try await read(db)
        XCTAssertNil(local.syncStandbyMissing, "commits do not wait for a standby at synchronous_commit = local")
        try await exec(db, "ALTER SYSTEM RESET synchronous_commit"); try await exec(db, "ALTER SYSTEM RESET synchronous_standby_names"); try await exec(db, "SELECT pg_reload_conf()")
        try await Task.sleep(nanoseconds: 700_000_000)
        let after = try await read(db)
        XCTAssertNil(after.syncStandbyMissing, "removed: gone")
    }

    // MARK: out-of-support versions (F80)

    func testTheServerVersionIsReadAndJudgedByItsOwnMajor() async throws {
        let db = try primary()
        let r = try await read(db)
        let v = try XCTUnwrap(r.serverVersionNum)
        XCTAssertGreaterThanOrEqual(v, 140_000)
        let now = Date(timeIntervalSince1970: 1_796_000_000)   // 2026-11-30: PostgreSQL 14 has just run out, 15 and later not yet
        let texts = PostgresRisks.assess(r, now: now).map(\.text)
        XCTAssertEqual(texts.contains { $0.contains("is out of support") }, v / 10_000 <= 14, "version \(v)")
        let future = PostgresRisks.assess(r, now: Date(timeIntervalSince1970: 2_000_000_000)).map(\.text)   // 2033
        XCTAssertTrue(future.contains { $0.hasPrefix("PostgreSQL \(v / 10_000) is out of support") } == (PostgresRisks.supportEnds[v / 10_000] != nil), "version \(v)")
    }

    // MARK: dead rows far behind (F79)

    func testATableWithHugeDeadRowsAndNoVacuumIsFoundAndGoneAfterVacuum() async throws {
        let db = try primary()
        try await exec(db, "DROP TABLE IF EXISTS r_dead")
        try await exec(db, "CREATE TABLE r_dead (a int) WITH (autovacuum_enabled = false, autovacuum_vacuum_scale_factor = 0.01)")
        try await exec(db, "INSERT INTO r_dead SELECT g FROM generate_series(1, 300000) g")
        try await exec(db, "ANALYZE r_dead")
        try await exec(db, "DELETE FROM r_dead")
        var found: [AutovacuumBehind] = []
        for _ in 0..<20 {   // the counters reach the statistics a moment after the transaction ends
            found = (try await read(db).deadRowsBehind ?? []).filter { $0.table == "r_dead" }
            if !found.isEmpty { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertEqual(found.count, 1, "found: \(found)"); XCTAssertGreaterThanOrEqual(found.first?.deadTuples ?? 0, 100_000)
        XCTAssertTrue(PostgresRisks.assess(PGRisks(deadRowsBehind: found)).first?.text.hasPrefix("public.r_dead has") ?? false)
        try await exec(db, "VACUUM r_dead")
        var after: [AutovacuumBehind] = found
        for _ in 0..<20 {
            after = (try await read(db).deadRowsBehind ?? []).filter { $0.table == "r_dead" }
            if after.isEmpty { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertEqual(after, [], "vacuumed: gone")
        try await exec(db, "DROP TABLE r_dead")
    }

    // MARK: open transactions (F78)

    func testAnOpenTransactionIsMeasuredAndTheCheckersOwnIsNotCounted() async throws {
        let db = try primary()
        let quiet = try await read(db)
        XCTAssertNil(quiet.oldestTransactionSeconds, "no other client has a transaction open: the checker's own connection does not count")
        let during = try await PostgresDirect.withConnection(db, password: "x") { conn -> PGRisks in
            _ = try await PostgresDirect.rows(conn, "BEGIN"); _ = try await PostgresDirect.rows(conn, "SELECT txid_current()")
            try await Task.sleep(nanoseconds: 1_200_000_000)
            let r = (try await PostgresDirect.withConnection(db, password: "x") { await PostgresRisks.read(on: $0) })
            _ = try await PostgresDirect.rows(conn, "ROLLBACK")
            return r
        }
        XCTAssertGreaterThanOrEqual(during.oldestTransactionSeconds ?? 0, 1); XCTAssertLessThan(during.oldestTransactionSeconds ?? 0, 3600)
        XCTAssertFalse(PostgresRisks.assess(during).contains { $0.text.hasPrefix("A client transaction") }, "a transaction of a second is nothing")
        let after = try await read(db)
        XCTAssertNil(after.oldestTransactionSeconds, "rolled back: gone")
    }

    // MARK: multixact age (F77)

    func testTheMultixactAgeIsReadAndAFreshServerIsQuiet() async throws {
        let db = try primary()
        let r = try await read(db)
        let age = try XCTUnwrap(r.oldestMultixactAge, "mxid_age(datminmxid) is readable")
        XCTAssertGreaterThanOrEqual(age, 0); XCTAssertLessThan(age, 1_000_000_000)
        XCTAssertFalse(PostgresRisks.assess(r).contains { $0.text.hasPrefix("Multixact") })
    }

    // MARK: connection limits (F76)

    func testARoleAtItsConnectionLimitIsFoundAndOneWithRoomIsNot() async throws {
        let db = try primary()
        try await exec(db, "DROP ROLE IF EXISTS r_lim_full"); try await exec(db, "DROP ROLE IF EXISTS r_lim_room")
        try await exec(db, "CREATE ROLE r_lim_full LOGIN CONNECTION LIMIT 2"); try await exec(db, "CREATE ROLE r_lim_room LOGIN CONNECTION LIMIT 50")
        var full = db; full.username = "r_lim_full"
        var room = db; room.username = "r_lim_room"
        // three live connections: two of the limited role, one of the roomy one
        let (r, found) = try await PostgresDirect.withConnection(full, password: "x") { _ in
            try await PostgresDirect.withConnection(full, password: "x") { _ in
                try await PostgresDirect.withConnection(room, password: "x") { _ in
                    let r = try await self.read(db)
                    return (r, (r.connectionLimits ?? []).filter { $0.name.hasPrefix("r_lim_") })
                }
            }
        }
        XCTAssertEqual(found, [PGConnectionLimit(isRole: true, name: "r_lim_full", limit: 2, used: 2)], "found: \(found)")
        XCTAssertEqual(PostgresRisks.assess(r).first?.severity, .critical)
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = (try await read(db).connectionLimits ?? []).filter { $0.name.hasPrefix("r_lim_") }
        XCTAssertEqual(after, [], "connections closed: gone")
        try await exec(db, "DROP ROLE r_lim_full"); try await exec(db, "DROP ROLE r_lim_room")
    }

    // MARK: unlogged tables (F75)

    func testOnlyUnloggedTablesWithDataAreFound() async throws {
        let db = try primary()
        for t in ["r_ul_big", "r_ul_small", "r_ul_logged"] { try await exec(db, "DROP TABLE IF EXISTS \(t)") }
        try await exec(db, "CREATE UNLOGGED TABLE r_ul_big AS SELECT g FROM generate_series(1, 5000) g")
        try await exec(db, "CREATE UNLOGGED TABLE r_ul_small AS SELECT g FROM generate_series(1, 20) g")
        try await exec(db, "CREATE TABLE r_ul_logged AS SELECT g FROM generate_series(1, 5000) g")
        for t in ["r_ul_big", "r_ul_small", "r_ul_logged"] { try await exec(db, "ANALYZE \(t)") }
        let found = (try await read(db).unlogged ?? []).filter { $0.hasPrefix("public.r_ul_") }
        XCTAssertEqual(found, ["public.r_ul_big"], "found: \(found)")
        try await exec(db, "ALTER TABLE r_ul_big SET LOGGED")
        let after = (try await read(db).unlogged ?? []).filter { $0.hasPrefix("public.r_ul_") }
        XCTAssertEqual(after, [], "set logged again: gone")
        for t in ["r_ul_big", "r_ul_small", "r_ul_logged"] { try await exec(db, "DROP TABLE \(t)") }
    }

    // MARK: integrity switched off (F72)

    func testDisabledTriggersAndNotValidConstraintsAreFoundAndGoneWhenFixed() async throws {
        let db = try primary()
        for t in ["r_child", "r_parent"] { try await exec(db, "DROP TABLE IF EXISTS \(t) CASCADE") }
        try await exec(db, "CREATE TABLE r_parent (id int PRIMARY KEY)")
        try await exec(db, "CREATE TABLE r_child (id int, pid int, CONSTRAINT r_child_fk FOREIGN KEY (pid) REFERENCES r_parent (id))")
        try await exec(db, "CREATE FUNCTION r_noop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$")
        try await exec(db, "CREATE TRIGGER r_audit BEFORE INSERT ON r_child FOR EACH ROW EXECUTE FUNCTION r_noop()")
        let clean = try await read(db)
        XCTAssertFalse((clean.disabledTriggers ?? []).contains { $0.hasPrefix("public.r_") }, "enabled triggers are not reported")
        XCTAssertFalse((clean.notValid ?? []).contains { $0.hasPrefix("public.r_") })
        try await exec(db, "ALTER TABLE r_child DISABLE TRIGGER r_audit")
        try await exec(db, "ALTER TABLE r_parent DISABLE TRIGGER ALL")   // the foreign key's own checks
        try await exec(db, "ALTER TABLE r_child ADD CONSTRAINT r_child_chk CHECK (id > 0) NOT VALID")
        let r = try await read(db)
        let off = (r.disabledTriggers ?? []).filter { $0.hasPrefix("public.r_") }
        XCTAssertEqual(off, ["public.r_child (trigger r_audit)", "public.r_parent (foreign key checks)"], "found: \(off)")
        XCTAssertEqual((r.notValid ?? []).filter { $0.hasPrefix("public.r_") }, ["public.r_child.r_child_chk"])
        let texts = PostgresRisks.assess(r).map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("switched off") && $0.contains("r_audit") }, texts.joined(separator: "\n"))
        XCTAssertTrue(texts.contains { $0.contains("NOT VALID") })
        try await exec(db, "ALTER TABLE r_child ENABLE TRIGGER r_audit"); try await exec(db, "ALTER TABLE r_parent ENABLE TRIGGER ALL")
        try await exec(db, "ALTER TABLE r_child VALIDATE CONSTRAINT r_child_chk")
        let after = try await read(db)
        XCTAssertFalse((after.disabledTriggers ?? []).contains { $0.hasPrefix("public.r_") }); XCTAssertFalse((after.notValid ?? []).contains { $0.hasPrefix("public.r_") })
        for t in ["r_child", "r_parent"] { try await exec(db, "DROP TABLE \(t) CASCADE") }
        try await exec(db, "DROP FUNCTION r_noop()")
    }

    // MARK: invalid indexes

    func testAnIndexLeftInvalidIsFoundAndAValidOneIsNot() async throws {
        let db = try primary()
        try await exec(db, "DROP TABLE IF EXISTS r_dup")
        try await exec(db, "CREATE TABLE r_dup (a int)")
        try await exec(db, "INSERT INTO r_dup VALUES (1), (1)")
        try await exec(db, "CREATE INDEX r_dup_ok ON r_dup (a)")
        do { try await exec(db, "CREATE UNIQUE INDEX CONCURRENTLY r_dup_uq ON r_dup (a)"); XCTFail("duplicate rows must make the build fail") } catch {}
        let found = try await read(db).invalidIndexes ?? []
        XCTAssertEqual(found.map(\.id), ["public.r_dup_uq"], "the failed concurrent build is the only invalid index")
        XCTAssertEqual(found.first?.table, "r_dup")
        let issues = PostgresRisks.assess(PGRisks(invalidIndexes: found))
        XCTAssertEqual(issues.first?.severity, .warning)
        try await exec(db, "DROP TABLE r_dup")
        let after = try await read(db).invalidIndexes ?? []
        XCTAssertEqual(after, [], "dropping the table drops the finding")
    }

    func testAnIndexBeingBuiltRightNowIsNotReportedAsBroken() async throws {
        let db = try primary()
        try await exec(db, "DROP TABLE IF EXISTS r_busy")
        try await exec(db, "CREATE TABLE r_busy AS SELECT g AS a FROM generate_series(1, 1000) g")
        let started = Gate(), release = Gate()
        // A transaction that stays open: CREATE INDEX CONCURRENTLY must wait for it, and while it waits the new index is marked invalid.
        let holder = Task {
            try await PostgresDirect.withConnection(db, password: "x") { conn in
                _ = try await PostgresDirect.rows(conn, "BEGIN")
                _ = try await PostgresDirect.rows(conn, "SELECT count(*) FROM r_busy")
                await started.open()
                await release.wait(seconds: 30)
                _ = try await PostgresDirect.rows(conn, "COMMIT")
            }
        }
        await started.wait(seconds: 10)
        let build = Task { try await self.exec(db, "CREATE INDEX CONCURRENTLY r_busy_idx ON r_busy (a)") }
        try await Task.sleep(nanoseconds: 1_500_000_000)

        // the setup really is "invalid and building"
        let catalog = try await PostgresDirect.withConnection(db, password: "x") { conn in
            try await PostgresDirect.rows(conn, "SELECT (SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'r_busy_idx' AND NOT i.indisvalid)::int AS invalid, (SELECT count(*) FROM pg_stat_progress_create_index)::int AS building").first!
        }
        let invalidNow = try catalog["invalid"].decode(Int.self), buildingNow = try catalog["building"].decode(Int.self)
        XCTAssertEqual(invalidNow, 1, "the index is marked invalid while it waits")
        XCTAssertEqual(buildingNow, 1, "and the server reports its progress")
        let during = try await read(db).invalidIndexes ?? []
        XCTAssertEqual(during, [], "a build in progress is not a broken index")

        await release.open()
        try await holder.value
        try await build.value
        let after = try await read(db).invalidIndexes ?? []
        XCTAssertEqual(after, [])
        try await exec(db, "DROP TABLE r_busy")
    }

    // MARK: sequences

    func testSequencesAreMeasuredFromTheirOwnLimits() async throws {
        let db = try primary()
        for s in ["r_small", "r_unused", "r_cycle", "r_down", "r_big"] { try await exec(db, "DROP SEQUENCE IF EXISTS \(s)") }
        try await exec(db, "CREATE SEQUENCE r_small AS smallint")
        try await exec(db, "SELECT setval('r_small', 32000)")                                  // 32000 of 32767
        try await exec(db, "CREATE SEQUENCE r_unused AS smallint")                              // never used: nothing to measure
        try await exec(db, "CREATE SEQUENCE r_cycle AS smallint CYCLE")
        try await exec(db, "SELECT setval('r_cycle', 32000)")                                   // it wraps by design: not a risk
        try await exec(db, "CREATE SEQUENCE r_down INCREMENT -1 MINVALUE 1 MAXVALUE 100 START 100")
        try await exec(db, "SELECT setval('r_down', 4)")                                        // counting down: 96 of 99 steps used
        try await exec(db, "CREATE SEQUENCE r_big")                                             // bigint, barely used
        try await exec(db, "SELECT nextval('r_big')")
        let seqs = try await read(db).sequences ?? []
        let byName = Dictionary(uniqueKeysWithValues: seqs.map { ($0.name, $0) })
        XCTAssertEqual(byName["r_small"]?.fraction ?? 0, 32000.0 / 32767.0, accuracy: 0.0001)
        XCTAssertEqual(byName["r_small"]?.dataType, "smallint")
        XCTAssertEqual(byName["r_down"]?.fraction ?? 0, 96.0 / 99.0, accuracy: 0.001, "a descending sequence counts from its top")
        XCTAssertNil(byName["r_cycle"], "a cycling sequence is not running out")
        XCTAssertNil(byName["r_unused"], "a sequence that was never used cannot be measured")
        XCTAssertEqual(seqs.first?.name, "r_small", "the fullest first")
        let issues = PostgresRisks.assess(PGRisks(sequences: seqs))
        XCTAssertEqual(issues.first?.severity, .critical)
        XCTAssertTrue(issues[0].text.contains("public.r_small (smallint) is 97 % used"), issues[0].text)
        for s in ["r_small", "r_unused", "r_cycle", "r_down", "r_big"] { try await exec(db, "DROP SEQUENCE \(s)") }
    }

    // MARK: slots

    func testAnUnusedSlotThatKeepsWALIsSeen() async throws {
        let db = try primary()
        try await exec(db, "DROP TABLE IF EXISTS r_wal")
        try await exec(db, "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = 'r_slot'")
        try await exec(db, "SELECT pg_create_physical_replication_slot('r_slot', true)")
        try await exec(db, "CREATE TABLE r_wal AS SELECT g, repeat('x', 1000) AS pad FROM generate_series(1, 40000) g")       // about 40 MB of WAL
        let slots = try await read(db).slots ?? []
        let slot = try XCTUnwrap(slots.first { $0.name == "r_slot" })
        XCTAssertFalse(slot.active)
        XCTAssertGreaterThan(slot.retainedBytes ?? 0, 20_000_000, "the WAL written since the slot was made is kept for it")
        XCTAssertNotNil(slot.walStatus)
        // at the standard 1 GiB this is not yet a finding; at a limit of 1 GiB it needs a real gigabyte, so judge by the rule with the bytes read
        XCTAssertTrue(PostgresRisks.assess(PGRisks(slots: [slot])).isEmpty)
        let big = PGSlotUse(name: slot.name, active: false, retainedBytes: 3 << 30, walStatus: slot.walStatus)
        XCTAssertEqual(PostgresRisks.assess(PGRisks(slots: [big])).first?.severity, .warning)
        try await exec(db, "SELECT pg_drop_replication_slot('r_slot')")
        try await exec(db, "DROP TABLE r_wal")
        let after = try await read(db).slots ?? []
        XCTAssertNil(after.first { $0.name == "r_slot" })
    }

    // MARK: lag, on a real standby with replay paused

    func testAStandbyThatStopsReplayingShowsItsLagFromBothSides() async throws {
        let p = try primary(), s = try standby()
        try await exec(p, "DROP TABLE IF EXISTS r_lag")
        try await exec(p, "CREATE TABLE r_lag (a int)")
        let healthy = try await read(p)
        XCTAssertFalse(healthy.isStandby)
        let healthyStandby = try await read(s)
        XCTAssertTrue(healthyStandby.isStandby)
        XCTAssertLessThan(healthyStandby.replicaLagSeconds ?? 0, 5, "a standby that keeps up is not behind")
        try await exec(s, "SELECT pg_wal_replay_pause()")
        defer { Task { try? await self.exec(s, "SELECT pg_wal_replay_resume()") } }
        try await exec(p, "INSERT INTO r_lag SELECT g FROM generate_series(1, 1000) g")
        var primarySide: Double = 0, standbySide: Double = 0
        for _ in 0 ..< 40 where primarySide < 6 || standbySide < 6 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            primarySide = try await read(p).replicaLagSeconds ?? 0
            standbySide = try await read(s).replicaLagSeconds ?? 0
        }
        XCTAssertGreaterThanOrEqual(primarySide, 6, "the primary sees a standby that has stopped applying")
        XCTAssertGreaterThanOrEqual(standbySide, 6, "and the standby knows it is behind")
        var limits = AlertLimits(); limits.lagWarnSeconds = 5; limits.lagCriticalSeconds = 3600
        let primaryRisks = try await read(p), standbyRisks = try await read(s)
        let onPrimary = PostgresRisks.assess(primaryRisks, limits)
        XCTAssertEqual(onPrimary.first?.severity, .warning)
        XCTAssertTrue(onPrimary[0].text.hasPrefix("A standby is "), onPrimary[0].text)
        let onStandby = PostgresRisks.assess(standbyRisks, limits)
        XCTAssertTrue(onStandby.contains { $0.text.hasPrefix("This standby is ") }, onStandby.map(\.text).joined(separator: "\n"))
        XCTAssertTrue(onStandby.contains { $0.text.contains("WAL replay is paused") }, "and it says why: the replay was paused")
        let again = try await read(p)
        if (again.replicaLagSeconds ?? 0) < 60 { XCTAssertTrue(PostgresRisks.assess(again).isEmpty, "at the standard 60 s limit a few seconds is not a finding") }

        // caught up again: the standby-side figure goes back to 0 (an idle primary is not a lag)
        try await exec(s, "SELECT pg_wal_replay_resume()")
        var back: Double = 99
        for _ in 0 ..< 30 where back > 1 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            back = try await read(s).replicaLagSeconds ?? 99
        }
        XCTAssertLessThan(back, 1, "after replay resumes the standby is not behind")
        try await exec(p, "DROP TABLE r_lag")
    }

    func testAPausedReplayIsFoundOnTheStandbyAndAStreamingStandbyIsNotFlagged() async throws {
        let p = try primary(), s = try standby()
        let normal = try await read(s)
        XCTAssertEqual(normal.replayPaused, false); XCTAssertEqual(normal.notStreaming, false, "a streaming standby: connected to its primary")
        let onPrimary = try await read(p); XCTAssertNil(onPrimary.replayPaused, "a primary is not a standby: nothing")
        try await exec(s, "SELECT pg_wal_replay_pause()")
        let paused = try await read(s)
        try await exec(s, "SELECT pg_wal_replay_resume()")
        XCTAssertEqual(paused.replayPaused, true)
        XCTAssertTrue(PostgresRisks.assess(paused).contains { $0.text.contains("WAL replay is paused") })
        let back = try await read(s)
        XCTAssertEqual(back.replayPaused, false); XCTAssertFalse(PostgresRisks.assess(back).contains { $0.text.contains("paused") })
    }

    // MARK: all of it, as the status dot sees it

    func testTheStatusDotUsesTheRisksAndTheDatabasesOwnLimits() async throws {
        var db = try primary()
        try await exec(db, "DROP TABLE IF EXISTS r_dot")
        try await exec(db, "CREATE TABLE r_dot (a int)")
        try await exec(db, "INSERT INTO r_dot VALUES (1), (1)")
        do { try await exec(db, "CREATE UNIQUE INDEX CONCURRENTLY r_dot_uq ON r_dot (a)") } catch {}
        let backend = { (d: DirectDatabase) in DirectBackend(db: d, password: "x") }
        let flagged = await backend(db).status()
        XCTAssertEqual(flagged.level, .warning)
        XCTAssertTrue(flagged.issues.contains { $0.text.hasPrefix("Invalid index public.r_dot_uq") }, flagged.summary)

        // the same server judged by a stricter limit: connections (a few are open) now matter, and the risk is still there
        db.limits.connectionsWarn = 1; db.limits.connectionsCritical = 1
        let strict = await backend(db).status()
        XCTAssertEqual(strict.level, .critical, strict.summary)
        XCTAssertTrue(strict.issues.contains { $0.text.hasPrefix("Connections:") })

        try await exec(db, "DROP TABLE r_dot")
        let clean = await backend(try primary()).status()
        XCTAssertEqual(clean.level, .healthy, clean.summary)

        // the screen's own report carries the issues judged by this database's limits
        let report = try await backend(try primary()).risks()
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.risks.invalidIndexes, [])
    }

    func testRisksWorkForAUserWhoCannotReadEverything() async throws {
        let db = try primary()
        try await exec(db, "DROP ROLE IF EXISTS r_plain")
        try await exec(db, "CREATE ROLE r_plain LOGIN")
        defer { Task { try? await self.exec(db, "DROP ROLE IF EXISTS r_plain") } }
        var plain = db; plain.username = "r_plain"
        let r = try await PostgresDirect.withConnection(plain, password: "x") { conn in await PostgresRisks.read(on: conn) }
        XCTAssertNotNil(r.invalidIndexes, "pg_index is readable by anyone")
        XCTAssertNotNil(r.slots, "pg_replication_slots is readable by anyone")
        XCTAssertNotNil(r.sequences)
    }
}

/// Lets one task wait for another without XCTest expectations (which belong to the main actor).
private actor Gate {
    private var isOpen = false
    func open() { isOpen = true }
    func wait(seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while !isOpen && Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
}
