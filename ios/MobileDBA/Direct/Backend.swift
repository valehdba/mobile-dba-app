import Foundation
import NIOCore
import NIOSSL
import OracleNIO
import PostgresNIO

/// What the screens need from a database. The phone talks straight to the database (the Direct* drivers); the views only know this protocol.
protocol Backend: Sendable {
    func sessions(minSeconds: Int) async throws -> [DBSession]
    func longRunning(minSeconds: Int) async throws -> [DBSession]
    func blocking() async throws -> [DBSession]
    func lockTree() async throws -> [LockNode]
    func waitEvents(samples: Int, intervalMs: Int) async throws -> WaitSummary
    func replication() async throws -> ReplicationStatus
    func topSql(order: SqlOrder, limit: Int) async throws -> TopSql
    func kill(sessionID: String, mode: KillMode, dryRun: Bool) async throws -> KillResult
    func tablespaces() async throws -> [TablespaceInfo]
    func datafiles(tablespace: String) async throws -> [DataFileInfo]
    func changeStorage(_ change: StorageChange) async throws -> String
    func health() async throws -> InstanceHealth
    func alertLog(hours: Int) async throws -> AlertLog
    func backupJobs() async throws -> [BackupJob]
    func longOperations() async throws -> [LongOperation]
    func jobProgress() async throws -> [JobProgress]
    /// F84: undo (rollback segment) held by each session with an open transaction (Oracle only, read-only).
    func undoUsage() async throws -> [UndoSession]
    /// F86: wait events counted per session over a short sampling window (both engines, read-only).
    func sessionWaits(samples: Int, intervalMs: Int) async throws -> [SessionWaitProfile]
    /// F87: statements ranked by CPU time (Oracle: v$sqlstats; PostgreSQL: execution time minus I/O time, an estimate). Read-only.
    func topCpu(limit: Int) async throws -> TopCpu
    /// F88: statements ranked by the data they read and wrote (Oracle: v$sqlstats; PostgreSQL: block counters). Read-only.
    func topIo(limit: Int) async throws -> TopIo
    /// F85: one reading of the server's load (CPU, I/O, sessions, work). A rate needs two readings: the screen keeps the previous one.
    func serverLoad() async throws -> LoadReading
    /// F34: whether this user can see every session. PostgreSQL shows a plain user only its own (other users' rows are blanked and not listed).
    func seesAllSessions() async -> Bool
    /// F35: the access rules (pg_hba.conf) in order. PostgreSQL only; needs a superuser.
    func hbaRules() async throws -> [HBARule]
    /// F37: autovacuum workers, the oldest transaction IDs, tables autovacuum is behind on (PostgreSQL only).
    func autovacuum() async throws -> AutovacuumReport
    /// F40: duplicate, covered and unused indexes, and tables read by sequential scans (PostgreSQL only, read-only).
    func indexReport() async throws -> IndexReport
    /// F41: checkpoints and WAL (PostgreSQL only, read-only).
    func walReport() async throws -> WalReport
    /// F43: installed and available extensions (PostgreSQL only, read-only).
    func extensionReport() async throws -> ExtensionReport
    func tableDetail(schema: String, table: String) async throws -> PGTableDetail
    func xminReport() async throws -> XminReport
    func bloatEstimate() async throws -> [BloatRow]
    func logicalReport() async throws -> LogicalReport
    func databaseStats() async throws -> [PGDatabaseStat]
    func securityFacts() async throws -> SecurityFacts
    func partitionedTables() async throws -> [PGPartitionedTable]
    func sequenceDetails() async throws -> [PGSequenceDetail]
    func ioReport() async throws -> IOReport
    func staleStatistics() async throws -> [PGStaleTable]
    /// F44: a snapshot of pg_stat_statements for comparing the workload over time (PostgreSQL only). Throws the reason when it cannot be read.
    func querySnapshot() async throws -> QuerySnapshot
    /// F42: a light read for the fleet overview. Never throws: what could not be read is left empty.
    func fleetInfo() async -> FleetInfo?
    /// F38: fixing findings of the Risks screen (PostgreSQL only, under the maintenance switch).
    func riskFixState(_ fix: RiskFix) async throws -> RiskFixState?
    func runRiskFix(_ plan: RiskFixPlan) async throws -> RiskFixOutcome
    /// F36: maintenance on one table (PostgreSQL only, and only when the database allows it).
    func maintenanceTables() async throws -> [PGTableInfo]
    func maintenanceCheck(schema: String, name: String) async throws -> PGTableInfo?
    func runMaintenance(_ plan: MaintenancePlan) async throws -> MaintenanceOutcome
    /// F30: users and permissions (PostgreSQL only, and only when the database allows it).
    func roleCatalog() async throws -> PGRoleCatalog
    func roleAccess(_ role: String) async throws -> PGRoleAccess
    func roleDependencies(_ role: String) async throws -> PGRoleDependencies
    func applyRoleChange(_ plan: RolePlan, dryRun: Bool) async throws -> RoleOutcome
    /// F83: users and permissions for Oracle.
    func oracleUserCatalog() async throws -> OraUserCatalog
    func oracleUserAccess(_ user: String) async throws -> OraUserAccess
    func oracleSchemaObjects(owner: String) async throws -> [OraObject]
    /// F27: the quiet failures (PostgreSQL only).
    func risks() async throws -> RiskReport
    /// F33: the server's configuration (PostgreSQL only, read-only).
    func settings() async throws -> [PGSetting]
    /// F21: one point of the history charts.
    func metricSample() async throws -> MetricSample
    /// F22: one read-only statement, already checked by `QueryCheck`. PostgreSQL only.
    func runQuery(_ accepted: QueryCheck.Accepted, limits: QueryLimits) async throws -> QueryResult
    func accountIssues() async throws -> [AccountIssue]
    func logFiles() async throws -> [LogFile]
    func logTail(file: String, lines: Int) async throws -> LogChunk
    func logFollow(file: String, after: LogCursor, tailLines: Int) async throws -> LogChunk
    func logSearch(file: String, query: String, limit: Int) async throws -> LogSearchResult
    /// The quick check behind the dot on the home list. Never throws: a failure is the answer.
    func status() async -> DatabaseStatus
    func postgresHealth() async throws -> PostgresFullHealth
}

/// Straight from the phone to the database. Each call opens a short-lived connection (sessions are cheap to list and this keeps
/// nothing open in the background). There is no server in between: the Face ID gate before a kill is checked on the phone only.
struct DirectBackend: Backend {
    let db: DirectDatabase
    let password: String

    private func fetchSessions() async throws -> [DBSession] {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.sessions(self.db, password: self.password)
                                      : try await OracleDirect.sessions(self.db, password: self.password)
        }
    }

    func sessions(minSeconds: Int) async throws -> [DBSession] {
        let rows = try await fetchSessions().filter { ($0.durationSeconds ?? 0) >= Double(minSeconds) }
        return stableSorted(rows) { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
    }
    func longRunning(minSeconds: Int) async throws -> [DBSession] { Analysis.filterLongRunning(try await fetchSessions(), minSeconds: Double(minSeconds)) }
    func blocking() async throws -> [DBSession] { Analysis.filterBlocking(try await fetchSessions()) }
    func lockTree() async throws -> [LockNode] { Analysis.buildLockTree(try await fetchSessions()) }

    func waitEvents(samples: Int, intervalMs: Int) async throws -> WaitSummary {
        try await guarded(seconds: 40) {
            self.db.kind == .postgres ? try await PostgresDirect.waitSummary(self.db, password: self.password, samples: samples, intervalMs: intervalMs)
                                      : try await OracleDirect.waitSummary(self.db, password: self.password, samples: samples, intervalMs: intervalMs)
        }
    }

    func replication() async throws -> ReplicationStatus {
        guard db.kind == .postgres else { throw BackendError.unsupported("Replication status is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.replication(self.db, password: self.password) }
    }

    func topSql(order: SqlOrder, limit: Int) async throws -> TopSql {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.topSql(self.db, password: self.password, order: order, limit: limit)
                                      : try await OracleDirect.topSql(self.db, password: self.password, order: order, limit: limit)
        }
    }

    func kill(sessionID: String, mode: KillMode, dryRun: Bool) async throws -> KillResult {
        guard db.allowKill else {
            throw BackendError.unsupported("Cancel / terminate is turned off for this database. Turn on \"Allow cancel / terminate sessions\" in its settings.")
        }
        guard let session = try await fetchSessions().first(where: { $0.id == sessionID }) else {
            throw BackendError.invalid("That session is gone (it may already have ended).")
        }
        if dryRun { return KillResult(dryRun: true, executed: false, mode: mode.rawValue, session: session, message: "dry run: nothing was changed") }
        let what = mode == .cancel && db.kind == .postgres ? "Cancel the query of" : "End"
        let title = "\(what) session \(sessionID) (user \(session.user ?? "?"))"
        let statement: String = {
            if db.kind == .postgres { return "SELECT \(mode == .cancel ? "pg_cancel_backend" : "pg_terminate_backend")(\(sessionID))" }
            let parts = sessionID.split(separator: ",")
            return "ALTER SYSTEM KILL SESSION '\(parts.first ?? "?"),\(parts.last ?? "?")' IMMEDIATE"
        }()
        let message: String = try await recorded(.session, title: title, sql: [statement + ";"], detail: { (m: String) -> String? in m }) {
            try await guarded {
                self.db.kind == .postgres ? try await PostgresDirect.kill(self.db, password: self.password, sessionID: sessionID, mode: mode)
                                          : try await OracleDirect.kill(self.db, password: self.password, sessionID: sessionID)
            }
        }
        return KillResult(dryRun: false, executed: true, mode: mode.rawValue, session: session, message: message)
    }

    func tablespaces() async throws -> [TablespaceInfo] {
        guard db.kind == .oracle else { throw BackendError.unsupported("Tablespaces are only available for Oracle.") }
        return try await guarded { try await OracleDirect.tablespaces(self.db, password: self.password) }
    }

    func datafiles(tablespace: String) async throws -> [DataFileInfo] {
        guard db.kind == .oracle else { throw BackendError.unsupported("Tablespaces are only available for Oracle.") }
        return try await guarded { try await OracleDirect.datafiles(self.db, password: self.password, tablespace: tablespace) }
    }

    func changeStorage(_ change: StorageChange) async throws -> String {
        guard db.kind == .oracle else { throw BackendError.unsupported("Tablespaces are only available for Oracle.") }
        guard db.allowStorageChanges else {
            throw BackendError.unsupported("Storage changes are turned off for this database. Turn on \"Allow storage changes\" in its settings.")
        }
        return try await recorded(.storage, title: change.summary, sql: [change.script], detail: { (m: String) -> String? in m }) {
            try await guarded { try await OracleDirect.apply(self.db, password: self.password, change: change) }
        }
    }

    private func oracleOnly(_ what: String) throws {
        guard db.kind == .oracle else { throw BackendError.unsupported("\(what) is only available for Oracle.") }
    }

    func health() async throws -> InstanceHealth {
        try oracleOnly("The health overview")
        return try await guarded { try await OracleDirect.health(self.db, password: self.password) }
    }

    func alertLog(hours: Int) async throws -> AlertLog {
        try oracleOnly("The alert log")
        return try await guarded { try await OracleDirect.alertLog(self.db, password: self.password, hours: hours) }
    }

    func backupJobs() async throws -> [BackupJob] {
        try oracleOnly("RMAN backups")
        return try await guarded { try await OracleDirect.backupJobs(self.db, password: self.password) }
    }

    func longOperations() async throws -> [LongOperation] {
        try oracleOnly("Long operations")
        return try await guarded { try await OracleDirect.longOperations(self.db, password: self.password) }
    }

    func undoUsage() async throws -> [UndoSession] {
        try oracleOnly("Undo usage")
        return try await guarded { try await OracleDirect.undoUsage(self.db, password: self.password) }
    }

    func sessionWaits(samples: Int, intervalMs: Int) async throws -> [SessionWaitProfile] {
        try await guarded(seconds: 40) {
            self.db.kind == .postgres ? try await PostgresDirect.sessionWaits(self.db, password: self.password, samples: samples, intervalMs: intervalMs)
                                      : try await OracleDirect.sessionWaits(self.db, password: self.password, samples: samples, intervalMs: intervalMs)
        }
    }

    func topCpu(limit: Int) async throws -> TopCpu {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.topCpu(self.db, password: self.password, limit: limit)
                                      : try await OracleDirect.topCpu(self.db, password: self.password, limit: limit)
        }
    }

    func topIo(limit: Int) async throws -> TopIo {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.topIo(self.db, password: self.password, limit: limit)
                                      : try await OracleDirect.topIo(self.db, password: self.password, limit: limit)
        }
    }

    func serverLoad() async throws -> LoadReading {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.loadReading(self.db, password: self.password) : try await OracleDirect.loadReading(self.db, password: self.password)
        }
    }

    /// F20: PostgreSQL's pg_stat_progress_* views, or Oracle's v$session_longops, in one shape.
    func jobProgress() async throws -> [JobProgress] {
        try await guarded {
            if self.db.kind == .postgres { return JobProgress.ranked(try await PostgresDirect.jobProgress(self.db, password: self.password)) }
            return JobProgress.ranked(try await OracleDirect.longOperations(self.db, password: self.password).map(JobProgress.from))
        }
    }



    private func adminGate() throws {
        guard db.allowAdmin else { throw BackendError.invalid("Managing users is switched off for this database (edit it in Settings).") }
    }

    private func postgresAdminGate() throws {
        try adminGate()
        guard db.kind == .postgres else { throw BackendError.unsupported("This is the PostgreSQL user screen.") }
    }

    private func oracleAdminGate() throws {
        try adminGate()
        guard db.kind == .oracle else { throw BackendError.unsupported("This is the Oracle user screen.") }
    }

    func oracleUserCatalog() async throws -> OraUserCatalog {
        try oracleAdminGate()
        return try await guarded(seconds: 40) { try await OracleDirect.userCatalog(self.db, password: self.password) }
    }

    func oracleUserAccess(_ user: String) async throws -> OraUserAccess {
        try oracleAdminGate()
        return try await guarded(seconds: 40) { try await OracleDirect.userAccess(self.db, password: self.password, user: user) }
    }

    func oracleSchemaObjects(owner: String) async throws -> [OraObject] {
        try oracleAdminGate()
        return try await guarded(seconds: 40) { try await OracleDirect.schemaObjects(self.db, password: self.password, owner: owner) }
    }

    func roleCatalog() async throws -> PGRoleCatalog {
        try postgresAdminGate()
        return try await guarded { try await PostgresDirect.roleCatalog(self.db, password: self.password) }
    }

    func roleAccess(_ role: String) async throws -> PGRoleAccess {
        try postgresAdminGate()
        return try await guarded(seconds: 40) { try await PostgresDirect.roleAccess(self.db, password: self.password, role: role) }
    }

    func roleDependencies(_ role: String) async throws -> PGRoleDependencies {
        try postgresAdminGate()
        return try await guarded(seconds: 40) { try await PostgresDirect.roleDependencies(self.db, password: self.password, role: role) }
    }

    func applyRoleChange(_ plan: RolePlan, dryRun: Bool) async throws -> RoleOutcome {
        try adminGate()
        if db.kind == .oracle {
            // Oracle DDL commits by itself: there is no dry run that could be rolled back, and no single transaction (see OracleUserAdmin)
            guard !dryRun else { throw BackendError.invalid("Oracle cannot roll a change back, so there is no dry run: the statements are exactly the ones shown.") }
            return try await recorded(.users, title: plan.title, sql: plan.statements.map { $0.display + ";" }, detail: { (o: RoleOutcome) -> String? in
                let unmet = o.checks.filter { !$0.met }
                return unmet.isEmpty ? "Done. Everything asked for is true afterwards." : "Done, but not as asked: " + unmet.map { RoleAdmin.describe($0) }.joined(separator: "; ")
            }, { try await self.guarded(seconds: 60) { try await OracleDirect.applyUserChange(self.db, password: self.password, statements: plan.statements, checks: plan.checks) } })
        }
        let run = { try await self.guarded(seconds: 40) {
            try await PostgresDirect.applyRoleChange(self.db, password: self.password, statements: plan.statements, checks: plan.checks, dryRun: dryRun)
        } }
        if dryRun { return try await run() }                          // a dry run changes nothing: nothing to record
        // what is recorded is what the user was shown: a password is ********, never the verifier
        return try await recorded(.users, title: plan.title, sql: plan.statements.map { $0.display + ";" }, detail: { (o: RoleOutcome) -> String? in
            let unmet = o.checks.filter { !$0.met }
            return unmet.isEmpty ? "Done. Everything asked for is true afterwards." : "Done, but not as asked: " + unmet.map { RoleAdmin.describe($0) }.joined(separator: "; ")
        }, run)
    }

    private func maintenanceGate() throws {
        guard db.kind == .postgres else { throw BackendError.unsupported("Maintenance is only available for PostgreSQL.") }
        guard db.allowMaintenance else { throw BackendError.invalid("Maintenance is switched off for this database (edit it in Settings).") }
    }

    func maintenanceTables() async throws -> [PGTableInfo] {
        try maintenanceGate()
        return try await guarded { try await PostgresDirect.maintenanceTables(self.db, password: self.password) }
    }

    func maintenanceCheck(schema: String, name: String) async throws -> PGTableInfo? {
        try maintenanceGate()
        return try await guarded { try await PostgresDirect.maintenanceCheck(self.db, password: self.password, schema: schema, name: name) }
    }

    func runMaintenance(_ plan: MaintenancePlan) async throws -> MaintenanceOutcome {
        try maintenanceGate()
        // looked at again, NOW: a table that is gone, or one this user may not maintain, is refused here and is not an attempt on the database (not recorded)
        let current = try await guarded { try await PostgresDirect.maintenanceCheck(self.db, password: self.password, schema: plan.table.schema, name: plan.table.name) }
        if let why = Maintenance.checkProblem(current, action: plan.action) { throw BackendError.invalid(why + " Nothing was run.") }
        return try await recorded(.maintenance, title: plan.title, sql: [plan.statement + ";"], detail: { (o: MaintenanceOutcome) -> String? in o.message }) {
            try await guarded(seconds: 900) { try await PostgresDirect.runMaintenance(self.db, password: self.password, plan: plan) }
        }
    }

    func riskFixState(_ fix: RiskFix) async throws -> RiskFixState? {
        try maintenanceGate()
        return try await guarded { try await PostgresDirect.riskFixState(self.db, password: self.password, fix: fix) }
    }

    func runRiskFix(_ plan: RiskFixPlan) async throws -> RiskFixOutcome {
        try maintenanceGate()
        // looked at again, NOW: something in use, valid, or already gone is refused here and is not recorded (it never reached the statement)
        let current = try await riskFixState(plan.fix)
        if case let .failure(.why(w)) = RiskFixes.plan(plan.fix, state: current) { throw BackendError.invalid(w + " Nothing was run.") }
        return try await recorded(.maintenance, title: plan.title, sql: [plan.statement + ";"], detail: { (o: RiskFixOutcome) -> String? in o.message }) {
            try await guarded(seconds: 300) { try await PostgresDirect.runRiskFix(self.db, password: self.password, plan: plan) }
        }
    }

    func fleetInfo() async -> FleetInfo? {
        if db.kind == .postgres { return try? await guarded(seconds: 15) { try await PostgresDirect.fleetInfo(self.db, password: self.password) } }
        // Oracle: the instance view the Health screen uses (not verified against a live Oracle for this feature)
        guard let h = try? await guarded(seconds: 15, { try await OracleDirect.health(self.db, password: self.password, full: false) }) else { return nil }
        var i = FleetInfo()
        i.version = h.version; i.uptimeSeconds = h.uptimeSeconds; i.role = h.role
        i.connections = h.sessions?.current; i.maxConnections = h.sessions?.limit
        return i
    }

    func querySnapshot() async throws -> QuerySnapshot {
        guard db.kind == .postgres else { throw BackendError.unsupported("Query changes are only available for PostgreSQL.") }
        return try await guarded(seconds: 30) { try await PostgresDirect.querySnapshot(self.db, password: self.password) }
    }

    func extensionReport() async throws -> ExtensionReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("Extensions are only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.extensionReport(self.db, password: self.password) }
    }

    func tableDetail(schema: String, table: String) async throws -> PGTableDetail {
        guard db.kind == .postgres else { throw BackendError.unsupported("Table details are only available for PostgreSQL.") }
        return try await guarded(seconds: 30) { try await PostgresDirect.tableDetail(self.db, password: self.password, schema: schema, table: table) }
    }

    func xminReport() async throws -> XminReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.xminReport(self.db, password: self.password) }
    }

    func bloatEstimate() async throws -> [BloatRow] {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.bloatEstimate(self.db, password: self.password) }
    }

    func logicalReport() async throws -> LogicalReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.logicalReport(self.db, password: self.password) }
    }

    func databaseStats() async throws -> [PGDatabaseStat] {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.databaseStats(self.db, password: self.password) }
    }

    func securityFacts() async throws -> SecurityFacts {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.securityFacts(self.db, password: self.password) }
    }

    func partitionedTables() async throws -> [PGPartitionedTable] {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.partitionedTables(self.db, password: self.password) }
    }

    func sequenceDetails() async throws -> [PGSequenceDetail] {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.sequenceDetails(self.db, password: self.password) }
    }

    func ioReport() async throws -> IOReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.ioReport(self.db, password: self.password) }
    }

    func staleStatistics() async throws -> [PGStaleTable] {
        guard db.kind == .postgres else { throw BackendError.unsupported("This is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.staleStatistics(self.db, password: self.password) }
    }

    func walReport() async throws -> WalReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("WAL and checkpoint details are only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.walReport(self.db, password: self.password) }
    }

    func indexReport() async throws -> IndexReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("Index hints are only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.indexReport(self.db, password: self.password) }
    }

    func autovacuum() async throws -> AutovacuumReport {
        guard db.kind == .postgres else { throw BackendError.unsupported("The autovacuum view is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.autovacuumReport(self.db, password: self.password) }
    }

    func hbaRules() async throws -> [HBARule] {
        guard db.kind == .postgres else { throw BackendError.unsupported("Access rules are only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.hbaRules(self.db, password: self.password) }
    }

    func seesAllSessions() async -> Bool {
        guard db.kind == .postgres else { return true }
        let ok = try? await guarded {
            try await PostgresDirect.withConnection(self.db, password: self.password) { conn in
                try await PostgresDirect.rows(conn, "SELECT (rolsuper OR pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER')) AS sees_all FROM pg_roles WHERE rolname = current_user").first?["sees_all"].decode(Bool.self)
            }
        }
        return (ok ?? nil) ?? true
    }

    func settings() async throws -> [PGSetting] {
        guard db.kind == .postgres else { throw BackendError.unsupported("The configuration view is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.settings(self.db, password: self.password) }
    }

    func risks() async throws -> RiskReport {
        guard db.kind
 == .postgres else { throw BackendError.unsupported("Risk checks are only available for PostgreSQL.") }
        return try await guarded(seconds: 20) { try await PostgresRisks.report(self.db, password: self.password) }
    }

    func metricSample() async throws -> MetricSample {
        try await guarded(seconds: 20)
 {
            self.db.kind == .postgres ? try await PostgresDirect.metricSample(self.db, password: self.password)
                                      : try await OracleDirect.metricSample(self.db, password: self.password)
        }
    }

    func runQuery(_ accepted: QueryCheck.Accepted, limits: QueryLimits) async throws -> QueryResult {
        guard db.kind == .postgres else { throw BackendError.unsupported("The query runner is only available for PostgreSQL.") }
        guard db.allowQuery else { throw BackendError.invalid("Read-only queries are switched off for this database (edit it in Settings).") }
        return try await guarded(seconds: Double(limits.clamped.seconds) + 10) {
            try await PostgresDirect.runReadOnly(self.db, password: self.password, accepted, limits: limits)
        }
    }

    func accountIssues() async throws -> [AccountIssue] {
        try oracleOnly("Account checks")
        return try await guarded { try await OracleDirect.accountIssues(self.db, password: self.password) }
    }

    func logFiles() async throws -> [LogFile] {
        db.kind == .oracle ? [OracleDirect.alertLogFile] : try await guarded { try await PostgresDirect.logFiles(self.db, password: self.password) }
    }

    func logTail(file: String, lines: Int) async throws -> LogChunk {
        try await guarded {
            self.db.kind == .oracle ? try await OracleDirect.logTail(self.db, password: self.password, lines: lines)
                                    : try await PostgresDirect.logTail(self.db, password: self.password, file: file, lines: lines)
        }
    }

    func logFollow(file: String, after: LogCursor, tailLines: Int) async throws -> LogChunk {
        try await guarded {
            switch (self.db.kind, after) {
            case (.oracle, .record(let id)): return try await OracleDirect.logFollow(self.db, password: self.password, after: id)
            case (.postgres, .offset(let offset)): return try await PostgresDirect.logFollow(self.db, password: self.password, file: file, offset: offset, tailLines: tailLines)
            default: throw BackendError.invalid("The log position does not belong to this database.")
            }
        }
    }

    func logSearch(file: String, query: String, limit: Int) async throws -> LogSearchResult {
        try await guarded(seconds: 60) {
            self.db.kind == .oracle ? try await OracleDirect.logSearch(self.db, password: self.password, query: query, limit: limit)
                                    : try await PostgresDirect.logSearch(self.db, password: self.password, file: file, query: query, limit: limit)
        }
    }

    func postgresHealth() async throws -> PostgresFullHealth {
        guard db.kind == .postgres else { throw BackendError.unsupported("This health overview is only available for PostgreSQL.") }
        return try await guarded(seconds: 40) { try await PostgresHealth.full(self.db, password: self.password) }
    }

    func status() async -> DatabaseStatus {
        do {
            let issues: [HealthIssue]
            if db.kind == .oracle {
                issues = OracleHealth.assess(try await guarded(seconds: 20) { try await OracleDirect.health(self.db, password: self.password, full: false) })
            } else {
                let limits = self.db.limits
                issues = try await guarded(seconds: 20) { try await PostgresHealth.statusIssues(self.db, password: self.password, limits: limits) }
            }
            return DatabaseStatus(kind: .checked, issues: issues, checkedAt: Date())
        } catch {
            return DatabaseStatus.from(error: error)
        }
    }

    /// For the "Test connection" button: what the role can and cannot do.
    func test() async throws -> String {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.test(self.db, password: self.password)
                                      : try await OracleDirect.test(self.db, password: self.password)
        }
    }

    /// Runs `op` with a time limit, and turns driver errors into messages a person can act on.
    private func guarded<T: Sendable>(seconds: Double = 30, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        do { return try await withTimeout(seconds, op) } catch { throw DirectErrors.wrap(error) }
    }
}

func withTimeout<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw BackendError.timeout(seconds)
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}

/// Driver errors say things like "PSQLError error 1"; this says what is wrong.
enum DirectErrors {
    static func wrap(_ error: Error) -> Error {
        if error is BackendError || error is CancellationError { return error }
        return BackendError.invalid(describe(error))
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? BackendError { return e.localizedDescription }
        if let e = error as? PSQLError {
            if let message = e.serverInfo?[.message] {
                var text = "PostgreSQL says: \(message)"
                if let hint = e.serverInfo?[.hint] { text += " (\(hint))" }
                return text
            }
            return "PostgreSQL connection problem (\(e.code))" + underlyingText(e.underlying) + hint(for: e.underlying, tlsCode: e.code.description)
        }
        if let e = error as? OracleSQLError {
            if let message = e.serverInfo?.message {
                var text = "Oracle says: \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
                if e.serverInfo?.number == 28009 { text += "\nSYS must connect as SYSDBA or SYSOPER: set \"Connect as\" in the database settings." }
                if e.serverInfo?.number == 1017 { text += "\nIf this is SYS (or another administrative account), also check \"Connect as\"." }
                return text
            }
            return "Oracle connection problem (\(e.code))" + underlyingText(e.underlying) + hint(for: e.underlying, tlsCode: e.code.description)
        }
        return String(describing: error)
    }

    private static func underlyingText(_ error: Error?) -> String {
        guard let error else { return "" }
        let text = (error as? NIOConnectionError).map { "\($0)" } ?? String(describing: error)
        return ": \(text.prefix(200))"
    }

    private static func hint(for underlying: Error?, tlsCode: String) -> String {
        let text = [String(describing: underlying as Any), tlsCode].joined(separator: " ").lowercased()
        if text.contains("refused") { return "\nNothing is listening on that host and port (or a firewall refuses it)." }
        if text.contains("timeout") || text.contains("timedout") || text.contains("unreachable") {
            return "\nThe host did not answer. Is this phone on the same network or VPN as the database?"
        }
        if text.contains("ssl") || text.contains("tls") || text.contains("certificate") {
            return "\nTLS problem: check the TLS setting (try \"On (don't verify)\" for a self-signed certificate, or turn TLS off if the server has none)."
        }
        return ""
    }
}
