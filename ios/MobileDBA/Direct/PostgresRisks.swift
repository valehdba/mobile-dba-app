import Foundation
import PostgresNIO

// F27: the quiet failures. None of these hurts today and all of them stop a database later: an index that is marked invalid (the planner ignores
// it and writes still pay for it), a sequence that is about to run out (inserts start failing), a replication slot that keeps WAL until the disk is
// full, a standby that has fallen behind. Read-only catalog queries, each one on its own so a missing grant drops that check and nothing else.

struct PGInvalidIndex: Equatable, Identifiable, Sendable {
    let schema: String
    let table: String
    let index: String
    var id: String { "\(schema).\(index)" }
}

struct PGSequenceUse: Equatable, Identifiable, Sendable {
    let schema: String
    let name: String
    let dataType: String
    let fraction: Double          // 0...1 of the way from its start to its limit
    var id: String { "\(schema).\(name)" }
}

struct PGSlotUse: Equatable, Identifiable, Sendable {
    let name: String
    let active: Bool
    let retainedBytes: Int64?
    let walStatus: String?        // reserved / extended / unreserved / lost (PostgreSQL 13+)
    var id: String { name }
}

/// What was read. A `nil` list or number means "could not be checked" (no grant, old server): never "fine".
struct PGRisks: Equatable, Sendable {
    var invalidIndexes: [PGInvalidIndex]?
    var sequences: [PGSequenceUse]?           // the fullest ones
    var slots: [PGSlotUse]?
    var replicaLagSeconds: Double?            // the largest replay lag of any standby (or this standby's own lag)
    var isStandby = false
    var oldestPreparedSeconds: Double?        // F62: the oldest prepared transaction (nil: none, or not checked)
    var preparedCount = 0
    var autovacuumOff: [String]?              // F65: tables with autovacuum switched off for them (nil: not checked)
    var archiveBacklogSegments: Int64?        // F70: WAL segments written but not yet archived (nil: archiving is off, this is a standby, or not checked)
    var walSegmentBytes: Int64 = 16_777_216
    var replayPaused: Bool?                   // F69: a standby whose WAL replay is paused (nil: not a standby, or not checked)
    var notStreaming: Bool?                   // F69: a standby that has a primary configured but is not connected to it (nil: not known)
    var disabledTriggers: [String]?           // F72: triggers switched off, as "schema.table (what)" (nil: not checked)
    var notValid: [String]?                   // F72: constraints added NOT VALID and never validated, as "schema.table.constraint" (nil: not checked)
    var checksumFailures: [PGChecksumFailure]?  // F74: databases that have read a page whose checksum did not match (nil: not checked; empty: none, or checksums are off)
    var unlogged: [String]?                   // F75: tables that are UNLOGGED and hold a fair number of rows, as "schema.table" (nil: not checked)
    var connectionLimits: [PGConnectionLimit]?  // F76: roles and databases using 90 % or more of their own CONNECTION LIMIT (nil: not checked)
    var oldestMultixactAge: Int64?            // F77: max(mxid_age(datminmxid)) over the databases (nil: not checked)
    var oldestTransactionSeconds: Double?     // F78: the oldest open transaction of a client session, whatever it is doing (nil: none, or not checked)
    var deadRowsBehind: [AutovacuumBehind]?   // F79: tables with 100,000+ dead rows, at least 5 times the point where autovacuum starts (nil: not checked)
    var serverVersionNum: Int?                // F80: server_version_num, for the support end date of the major version (nil: not checked)
    var syncStandbyMissing: PGSyncStandby?    // F81: synchronous replication is configured but no standby is in sync (nil: not configured, a standby, or not checked)
    var subscriptionIssues: [HealthIssue]?    // F82: what is wrong with this database's logical replication subscriptions (nil: not checked; empty: none, or no subscriptions)
    var expiringRoles: [PGExpiringRole]?      // F67: login roles whose password expires soon or expired recently (nil: not checked)
}

/// F76: a role or database with its own `CONNECTION LIMIT` that is nearly (or fully) used. The server-wide `max_connections` is watched elsewhere; this limit refuses
/// connections of just that role or database while the server still has room, which looks like an application outage with a healthy server.
struct PGConnectionLimit: Equatable, Sendable {
    let isRole: Bool
    let name: String
    let limit: Int
    let used: Int
    var kind: String { isRole ? "role" : "database" }
}

/// F81: `synchronous_standby_names` is set, commits wait for it, and no standby is currently synchronous or quorum: every commit on this server waits for a standby that is not there.
struct PGSyncStandby: Equatable, Sendable {
    let names: String
    let synchronousCommit: String
}

/// F74: a database whose reads have hit pages that fail their checksum: the disk (or memory, or a copy) damaged data.
struct PGChecksumFailure: Equatable, Sendable {
    let database: String
    let count: Int64
}

/// A login role whose `VALID UNTIL` is near: when it passes, everything that logs in with it (an application, a job, a person) is refused.
struct PGExpiringRole: Equatable, Sendable {
    let name: String
    let secondsLeft: Double            // negative: expired that long ago
}

struct RiskReport: Equatable, Sendable {
    let risks: PGRisks
    let issues: [HealthIssue]
}

enum PostgresRisks {
    /// The last day each PostgreSQL major version gets fixes (the project's published policy: five years, the final release on the second Thursday of November).
    /// Versions newer than the newest listed are not flagged: only a known date is ever reported.
    static let supportEnds: [Int: (year: Int, month: Int, day: Int)] = [
        10: (2022, 11, 10), 11: (2023, 11, 9), 12: (2024, 11, 14), 13: (2025, 11, 13), 14: (2026, 11, 12),
        15: (2027, 11, 11), 16: (2028, 11, 9), 17: (2029, 11, 8), 18: (2030, 11, 14),
    ]
    static func supportEndDate(major: Int) -> Date? {
        guard let d = supportEnds[major] else { return major < 10 ? DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(identifier: "UTC"), year: 2022, month: 11, day: 10).date : nil }
        return DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(identifier: "UTC"), year: d.year, month: d.month, day: d.day).date
    }

    /// What needs attention, worst first. Pure, so every rule is unit-tested.
    static func assess(_ r: PGRisks, _ limits: AlertLimits = .standard, now: Date = Date()) -> [HealthIssue] {
        let l = limits.clamped
        var out: [HealthIssue] = []

        if let bad = r.invalidIndexes, !bad.isEmpty {
            let first = bad[0]
            let more = bad.count > 1 ? " and \(bad.count - 1) more" : ""
            out.append(HealthIssue(severity: .warning,
                                   text: "Invalid index \(first.schema).\(first.index) on \(first.table)\(more): the planner ignores it and writes still pay for it. Drop it and build it again (CREATE INDEX CONCURRENTLY)."))
        }

        if let seqs = r.sequences, let worst = seqs.max(by: { $0.fraction < $1.fraction }) {
            let pct = Int((worst.fraction * 100).rounded(.down))
            if pct >= l.sequenceWarn {
                let more = seqs.filter { $0.id != worst.id && Int(($0.fraction * 100).rounded(.down)) >= l.sequenceWarn }.count
                out.append(HealthIssue(severity: pct >= l.sequenceCritical ? .critical : .warning,
                                       text: "Sequence \(worst.schema).\(worst.name) (\(worst.dataType)) is \(pct) % used" + (more > 0 ? ", and \(more) more are close." : ": when it runs out, inserts fail.")))
            }
        }

        if let slots = r.slots {
            if let lost = slots.first(where: { $0.walStatus == "lost" }) {
                out.append(HealthIssue(severity: .critical, text: "Replication slot \(lost.name) has lost WAL: whatever reads it must be rebuilt."))
            }
            let kept = slots.filter { $0.walStatus != "lost" }.compactMap { s in s.retainedBytes.map { (s, $0) } }
            if let (slot, bytes) = kept.max(by: { $0.1 < $1.1 }) {
                let gib = Double(bytes) / 1_073_741_824
                if gib >= Double(l.slotWarnGiB) {
                    let state = slot.active ? "a slow reader" : "nobody is reading it"
                    out.append(HealthIssue(severity: gib >= Double(l.slotCriticalGiB) ? .critical : .warning,
                                           text: "Replication slot \(slot.name) keeps \(formatBytes(bytes)) of WAL back (\(state)): pg_wal grows until the disk is full."))
                }
            }
        }

        if let n = r.archiveBacklogSegments, n >= 20 {
            let size = formatBytes(n * r.walSegmentBytes)
            out.append(HealthIssue(severity: n >= 200 ? .critical : .warning,
                                   text: "\(n.formatted()) WAL segments (\(size)) are waiting to be archived: archiving is slower than the server writes (or has stopped), and until it catches up pg_wal keeps all of them and a restore can only reach back to the last archived one."))
        }
        if r.replayPaused == true {
            out.append(HealthIssue(severity: .warning, text: "WAL replay is paused on this standby: it applies no changes and falls further behind every second, and its primary has to keep the WAL for it. Resume with SELECT pg_wal_replay_resume(); unless the pause is on purpose."))
        }
        if r.notStreaming == true {
            out.append(HealthIssue(severity: .warning, text: "This standby has a primary configured but is not streaming from it: it only replays what it can restore from the archive and is falling behind. Check the connection to the primary (network, primary_conninfo, the replication user and pg_hba.conf there)."))
        }
        if let roles = r.expiringRoles, !roles.isEmpty {
            let gone = roles.filter { $0.secondsLeft < 0 }.sorted { $0.secondsLeft > $1.secondsLeft }
            let soon = roles.filter { $0.secondsLeft >= 0 }.sorted { $0.secondsLeft < $1.secondsLeft }
            func list(_ l: [PGExpiringRole]) -> String { l.prefix(3).map(\.name).joined(separator: ", ") + (l.count > 3 ? " and \(l.count - 3) more" : "") }
            if let first = gone.first {
                out.append(HealthIssue(severity: .warning, text: "The password of \(gone.count == 1 ? "user" : "\(gone.count) users") \(list(gone)) expired \(OracleHealth.duration(-first.secondsLeft)) ago (the most recent): anything that logs in as \(gone.count == 1 ? "it" : "them") is refused. Extend it (ALTER ROLE ... VALID UNTIL) or remove the user if it is no longer needed."))
            }
            if let first = soon.first {
                out.append(HealthIssue(severity: first.secondsLeft < 3 * 86_400 ? .critical : .warning,
                                       text: "The password of \(soon.count == 1 ? "user" : "\(soon.count) users") \(list(soon)) expires in \(OracleHealth.duration(first.secondsLeft)) (the soonest): after that anything that logs in as \(soon.count == 1 ? "it" : "them") is refused. Set a new date or password in time."))
            }
        }
        if let bad = r.checksumFailures, !bad.isEmpty {
            let total = bad.reduce(Int64(0)) { $0 + $1.count }
            let where_ = bad.sorted { $0.count > $1.count }.prefix(3).map { "\($0.database) (\($0.count.formatted()))" }.joined(separator: ", ") + (bad.count > 3 ? " and \(bad.count - 3) more" : "")
            out.append(HealthIssue(severity: .critical, text: "\(total.formatted()) data page\(total == 1 ? "" : "s") failed the checksum check since the statistics were reset, in \(where_): the data on disk was damaged (storage, controller, memory or a bad copy). Find the damaged relation in the server log, restore it from a backup or a standby, and check the hardware."))
        }
        if let v = r.serverVersionNum, v >= 90_000, let end = supportEndDate(major: v >= 100_000 ? v / 10_000 : 9), end.addingTimeInterval(86_400) <= now {   // supported through the whole last day
            let major = v >= 100_000 ? "\(v / 10_000)" : "9.x"
            let months = max(1, Int((now.timeIntervalSince(end) / (30.44 * 86_400)).rounded()))
            out.append(HealthIssue(severity: months >= 12 ? .critical : .warning,
                                   text: "PostgreSQL \(major) is out of support (the last fixes came \(months) month\(months == 1 ? "" : "s") ago): security and data-loss bugs found since are not fixed in it. Plan the upgrade to a supported major version (pg_upgrade or logical replication)."))
        }
        if let subs = r.subscriptionIssues { out += subs }
        if let sync = r.syncStandbyMissing {
            out.append(HealthIssue(severity: .critical, text: "Synchronous replication is set (synchronous_standby_names = '\(sync.names)', synchronous_commit = \(sync.synchronousCommit)) but no standby is in sync: every commit on this server waits for a standby that is not there, so writes hang. Bring the standby back, or remove it from synchronous_standby_names (ALTER SYSTEM, then pg_reload_conf()) to let commits through."))
        }
        if let dead = r.deadRowsBehind, let worst = dead.max(by: { $0.deadTuples < $1.deadTuples }) {
            let more = dead.count > 1 ? " and \(dead.count - 1) more table\(dead.count == 2 ? "" : "s")" : ""
            let last = worst.lastAutovacuum.map { "last autovacuumed \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "never autovacuumed"
            out.append(HealthIssue(severity: .warning, text: "\(worst.id) has \(worst.deadTuples.formatted()) dead rows, \(Int(worst.ratio.rounded())) times the point where autovacuum starts (\(last))\(more): autovacuum is not keeping up (a blocked vacuum, a long transaction holding the rows, too few workers or a throttle that is too slow). See Autovacuum."))
        }
        if let age = r.oldestTransactionSeconds, age >= 3600 {
            out.append(HealthIssue(severity: age >= 6 * 3600 ? .critical : .warning,
                                   text: "A client transaction has been open for \(OracleHealth.duration(age)): it holds back vacuum (dead rows pile up and old transaction IDs cannot be frozen) and keeps its locks. Find it in Connections or What holds vacuum back."))
        }
        if let age = r.oldestMultixactAge, age >= Int64(l.xidWarnMillions) * 1_000_000 {
            out.append(HealthIssue(severity: age >= Int64(l.xidCriticalMillions) * 1_000_000 ? .critical : .warning,
                                   text: "Multixact IDs are \(age / 1_000_000) million old: they are what row locks shared by several transactions (foreign keys, SELECT ... FOR SHARE) use, and vacuum must freeze them before about 2,100 million or the database stops accepting writes. Look for long transactions and for tables autovacuum cannot finish (What holds vacuum back, Autovacuum)."))
        }
        if let lim = r.connectionLimits, !lim.isEmpty {
            let full = lim.filter { $0.used >= $0.limit }
            func list(_ l: [PGConnectionLimit]) -> String { l.prefix(3).map { "\($0.kind) \($0.name) (\($0.used) of \($0.limit))" }.joined(separator: ", ") + (l.count > 3 ? " and \(l.count - 3) more" : "") }
            if !full.isEmpty {
                out.append(HealthIssue(severity: .critical, text: "Connection limit reached for \(list(full)): new connections of \(full.count == 1 ? "it are" : "them are") refused with \"too many connections\" while the server itself has room. Find what holds them (Connections), or raise it with ALTER ROLE / ALTER DATABASE ... CONNECTION LIMIT."))
            }
            let near = lim.filter { $0.used < $0.limit }
            if !near.isEmpty {
                out.append(HealthIssue(severity: .warning, text: "Close to its own connection limit: \(list(near)). At the limit new connections are refused even though the server has room."))
            }
        }
        if let un = r.unlogged, !un.isEmpty {
            let shown = un.prefix(3).joined(separator: ", "), more = un.count > 3 ? " and \(un.count - 3) more" : ""
            out.append(HealthIssue(severity: .warning, text: "\(un.count == 1 ? "Table" : "\(un.count) tables") \(shown)\(more) \(un.count == 1 ? "is" : "are") UNLOGGED: after a crash or an immediate shutdown \(un.count == 1 ? "it comes back" : "they come back") empty, and \(un.count == 1 ? "it is" : "they are") not on any standby or in any backup of the WAL. Fine for a cache or a staging table; if the data matters, ALTER TABLE ... SET LOGGED (it rewrites the table)."))
        }
        if let off = r.disabledTriggers, !off.isEmpty {
            let shown = off.prefix(3).joined(separator: "; "), more = off.count > 3 ? " and \(off.count - 3) more" : ""
            let fk = off.contains { $0.hasSuffix("(foreign key checks)") }
            out.append(HealthIssue(severity: .warning, text: "\(off.count == 1 ? "A trigger is" : "\(off.count) triggers are") switched off: \(shown)\(more). " + (fk ? "With the foreign key checks off, rows that break the key can get in unnoticed. " : "Whatever it maintains (audit rows, derived values, replication of changes) silently stops. ") + "Switch it on again (ALTER TABLE ... ENABLE TRIGGER ...) unless it is on purpose, for example during a bulk load."))
        }
        if let nv = r.notValid, !nv.isEmpty {
            let shown = nv.prefix(3).joined(separator: ", "), more = nv.count > 3 ? " and \(nv.count - 3) more" : ""
            out.append(HealthIssue(severity: .warning, text: "\(nv.count == 1 ? "Constraint" : "\(nv.count) constraints") \(shown)\(more) \(nv.count == 1 ? "was" : "were") added NOT VALID and never validated: new rows are checked, the old ones are not, and the planner cannot rely on it. Validate with ALTER TABLE ... VALIDATE CONSTRAINT ... (it does not block writes)."))
        }
        if let off = r.autovacuumOff, !off.isEmpty {
            let shown = off.prefix(3).joined(separator: ", "), more = off.count > 3 ? " and \(off.count - 3) more" : ""
            out.append(HealthIssue(severity: .warning, text: "Autovacuum is switched off for \(off.count == 1 ? "table" : "\(off.count) tables") \(shown)\(more): dead rows and old transaction IDs there are only cleaned if someone vacuums by hand. Switch it on again (ALTER TABLE ... SET (autovacuum_enabled = true)) unless it is on purpose and scheduled."))
        }
        if let age = r.oldestPreparedSeconds, age >= 3600 {
            let more = r.preparedCount > 1 ? " (\(r.preparedCount) prepared transactions in all)" : ""
            out.append(HealthIssue(severity: age >= 86_400 ? .critical : .warning,
                                   text: "A prepared transaction has been waiting \(OracleHealth.duration(age))\(more): nothing finishes it by itself, and until it is committed or rolled back it keeps dead rows alive, holds its locks and blocks freezing. See What holds vacuum back."))
        }
        if let lag = r.replicaLagSeconds, lag >= Double(l.lagWarnSeconds) {
            out.append(HealthIssue(severity: lag >= Double(l.lagCriticalSeconds) ? .critical : .warning,
                                   text: (r.isStandby ? "This standby is " : "A standby is ") + "\(OracleHealth.duration(lag)) behind the primary."))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    static let invalidIndexSQL = """
    SELECT n.nspname::text AS schema, t.relname::text AS tbl, c.relname::text AS idx
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_class t ON t.oid = i.indrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
     WHERE NOT i.indisvalid
       AND n.nspname NOT LIKE 'pg\\_toast%'
       AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index p WHERE p.relid = i.indrelid)
     ORDER BY 1, 2, 3
     LIMIT 20
    """

    /// The fullest sequences. `last_value` is NULL when the sequence was never used or the role may not read it: those are left out (not checked).
    static let sequenceSQL = """
    SELECT schemaname::text AS schema, sequencename::text AS name, data_type::text AS dtype,
           CASE WHEN increment_by > 0 THEN (last_value - min_value)::numeric / NULLIF(max_value - min_value, 0)::numeric
                ELSE (max_value - last_value)::numeric / NULLIF(max_value - min_value, 0)::numeric END::float8 AS used
      FROM pg_sequences
     WHERE last_value IS NOT NULL AND NOT cycle
     ORDER BY used DESC NULLS LAST
     LIMIT 5
    """

    /// Segments between the last archived WAL file and the one being written. A WAL file name is 8 hex digits of timeline, 8 of "log" and 8 of segment: a log holds
    /// 4 GiB / wal_segment_size segments. NULL when archiving is off, nothing was archived yet, or this is a standby.
    static let archiveBacklogSQL = """
    WITH s AS (SELECT setting::bigint AS seg FROM pg_settings WHERE name = 'wal_segment_size')
    SELECT s.seg AS seg,
           CASE WHEN current_setting('archive_mode') IN ('on', 'always') AND NOT pg_is_in_recovery() AND a.last_archived_wal IS NOT NULL AND a.last_archived_wal ~ '^[0-9A-F]{24}$' THEN
                (('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 9, 8))::bit(32)::bigint * (4294967296 / s.seg) + ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 17, 8))::bit(32)::bigint)
              - (('x' || substr(a.last_archived_wal, 9, 8))::bit(32)::bigint * (4294967296 / s.seg) + ('x' || substr(a.last_archived_wal, 17, 8))::bit(32)::bigint) END AS backlog
      FROM s, pg_stat_archiver a
    """

    /// Login roles whose password expires within 14 days or expired within the last 30 (older ones were left to expire on purpose).
    static let expiringRolesSQL = """
    SELECT rolname::text AS n, EXTRACT(EPOCH FROM rolvaliduntil - now())::float8 AS secs
      FROM pg_roles
     WHERE rolcanlogin AND rolvaliduntil IS NOT NULL AND rolvaliduntil <> 'infinity' AND rolname !~ '^pg_'
       AND rolvaliduntil BETWEEN now() - interval '30 days' AND now() + interval '14 days'
     ORDER BY 2 LIMIT 20
    """

    /// Tables that have autovacuum switched off in their own storage options, or in their TOAST table's (`toast.autovacuum_enabled` is stored on the TOAST relation).
    static let autovacuumOffSQL = """
    SELECT (n.nspname || '.' || c.relname)::text AS t
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
       AND (EXISTS (SELECT 1 FROM unnest(c.reloptions) o WHERE o ~* '^autovacuum_enabled=(false|off|0|f|no|n)$')
            OR EXISTS (SELECT 1 FROM pg_class tt, unnest(tt.reloptions) o WHERE tt.oid = c.reltoastrelid AND tt.oid <> 0 AND o ~* '^autovacuum_enabled=(false|off|0|f|no|n)$'))
     ORDER BY 1 LIMIT 50
    """

    /// Triggers whose state is 'D' (disabled). An internal one is the check behind a foreign key (`ALTER TABLE ... DISABLE TRIGGER ALL` switches those off too).
    static let disabledTriggersSQL = """
    SELECT DISTINCT (n.nspname || '.' || c.relname)::text AS t,
           CASE WHEN g.tgisinternal THEN 'foreign key checks' ELSE 'trigger ' || g.tgname END::text AS what
      FROM pg_trigger g JOIN pg_class c ON c.oid = g.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE g.tgenabled = 'D' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
     ORDER BY 1, 2 LIMIT 50
    """

    /// Foreign key and check constraints with `convalidated = false`.
    static let notValidSQL = """
    SELECT (n.nspname || '.' || c.relname || '.' || k.conname)::text AS t
      FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE NOT k.convalidated AND k.contype IN ('f', 'c') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
     ORDER BY 1 LIMIT 50
    """

    /// `checksum_failures` is NULL while data checksums are off, so those databases are left out. A server older than 12 has no such column: the check is then "not checked".
    static let checksumSQL = """
    SELECT datname::text AS d, checksum_failures::int8 AS n FROM pg_stat_database WHERE datname IS NOT NULL AND checksum_failures > 0 ORDER BY 2 DESC LIMIT 20
    """

    /// UNLOGGED tables (relpersistence 'u') with at least 1,000 rows by the planner's estimate; sequences and indexes follow their table and are not listed.
    static let unloggedSQL = """
    SELECT (n.nspname || '.' || c.relname)::text AS t
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relpersistence = 'u' AND c.relkind IN ('r', 'p') AND c.reltuples >= 1000 AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_toast'
     ORDER BY c.reltuples DESC LIMIT 50
    """

    /// Client connections against each role's and database's own limit (a negative or zero limit means none). Only what the user may see is counted, so this can undercount, never overcount.
    static let connectionLimitsSQL = """
    SELECT 'role'::text AS kind, r.rolname::text AS name, r.rolconnlimit::int AS lim,
           (SELECT count(*) FROM pg_stat_activity a WHERE a.usename = r.rolname AND a.backend_type = 'client backend')::int AS used
      FROM pg_roles r WHERE r.rolconnlimit > 0
    UNION ALL
    SELECT 'database', d.datname::text, d.datconnlimit::int,
           (SELECT count(*) FROM pg_stat_activity a WHERE a.datname = d.datname AND a.backend_type = 'client backend')::int
      FROM pg_database d WHERE d.datconnlimit > 0
    """

    /// What commits wait for (`synchronous_commit` below `remote_write` does not wait for a standby) and how many standbys are synchronous or quorum right now.
    static let syncStandbySQL = """
    SELECT current_setting('synchronous_standby_names') AS names, current_setting('synchronous_commit') AS sc,
           (SELECT count(*) FROM pg_stat_replication WHERE sync_state IN ('sync', 'quorum'))::int AS n
    """

    static let slotSQL = """
    SELECT slot_name::text AS name, active, wal_status::text AS wal_status,
           pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END, restart_lsn)::int8 AS retained
      FROM pg_replication_slots
    """

    /// The largest replay lag a primary sees in its standbys (a client that reports no replay position, such as pg_receivewal, is a WAL stream and not a standby), or how far this standby is behind (not counted while it has replayed everything it received: an idle primary is not a lag).
    static let lagSQL = """
    SELECT CASE WHEN pg_is_in_recovery()
                THEN CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn() THEN 0
                          ELSE EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp()) END
                ELSE (SELECT max(EXTRACT(EPOCH FROM replay_lag)) FROM pg_stat_replication WHERE replay_lsn IS NOT NULL) END::float8 AS lag,
           pg_is_in_recovery() AS standby
    """

    /// All four checks on an open connection. Each one stands alone: a failure leaves that part `nil`.
    static func read(on conn: PostgresConnection, limits: AlertLimits = .standard) async -> PGRisks {
        var r = PGRisks()
        if let rows = try? await PostgresDirect.rows(conn, invalidIndexSQL) {
            r.invalidIndexes = rows.compactMap { row in
                guard let s = try? row["schema"].decode(String.self), let t = try? row["tbl"].decode(String.self), let i = try? row["idx"].decode(String.self) else { return nil }
                return PGInvalidIndex(schema: s, table: t, index: i)
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, sequenceSQL) {
            r.sequences = rows.compactMap { row in
                guard let s = try? row["schema"].decode(String.self), let n = try? row["name"].decode(String.self),
                      let t = try? row["dtype"].decode(String.self), let u = (try? row["used"].decode(Double?.self)) ?? nil else { return nil }
                return PGSequenceUse(schema: s, name: n, dataType: t, fraction: min(1, max(0, u)))
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, slotSQL) {
            r.slots = rows.compactMap { row in
                guard let n = try? row["name"].decode(String.self), let a = try? row["active"].decode(Bool.self) else { return nil }
                return PGSlotUse(name: n, active: a, retainedBytes: (try? row["retained"].decode(Int64?.self)) ?? nil,
                                 walStatus: (try? row["wal_status"].decode(String?.self)) ?? nil)
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, expiringRolesSQL) {
            r.expiringRoles = rows.compactMap { row in
                guard let n = try? row["n"].decode(String.self), let s = try? row["secs"].decode(Double.self) else { return nil }
                return PGExpiringRole(name: n, secondsLeft: s)
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, autovacuumOffSQL) {
            r.autovacuumOff = rows.compactMap { try? $0["t"].decode(String.self) }
        }
        if let rows = try? await PostgresDirect.rows(conn, disabledTriggersSQL) {
            r.disabledTriggers = rows.compactMap { row in
                guard let t = try? row["t"].decode(String.self), let w = try? row["what"].decode(String.self) else { return nil }
                return "\(t) (\(w))"
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, checksumSQL) {
            r.checksumFailures = rows.compactMap { row in
                guard let d = try? row["d"].decode(String.self), let n = try? row["n"].decode(Int64.self) else { return nil }
                return PGChecksumFailure(database: d, count: n)
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, PostgresDirect.behindSQL) {
            r.deadRowsBehind = rows.compactMap { row in
                guard let s = try? row["schema"].decode(String.self), let t = try? row["tbl"].decode(String.self), let dead = (try? row["dead"].decode(Int64?.self)) ?? nil,
                      let threshold = (try? row["threshold"].decode(Double?.self)) ?? nil, dead >= 100_000, Double(dead) >= 5 * threshold else { return nil }
                return AutovacuumBehind(schema: s, table: t, deadTuples: dead, liveEstimate: (try? row["live"].decode(Double.self)) ?? 0, threshold: threshold,
                                        lastAutovacuum: (try? row["last_av"].decode(Date?.self)) ?? nil, lastVacuum: (try? row["last_v"].decode(Date?.self)) ?? nil,
                                        autovacuumDisabled: ((try? row["disabled"].decode(Bool?.self)) ?? nil) ?? false)
            }
        }
        r.serverVersionNum = (try? await PostgresDirect.rows(conn, "SELECT current_setting('server_version_num')::int AS v").first?["v"].decode(Int.self)) ?? nil
        if let row = (try? await PostgresDirect.rows(conn, "SELECT max(EXTRACT(EPOCH FROM now() - xact_start))::float8 AS age FROM pg_stat_activity WHERE backend_type = 'client backend' AND xact_start IS NOT NULL AND pid <> pg_backend_pid()"))?.first {
            r.oldestTransactionSeconds = (try? row["age"].decode(Double?.self)) ?? nil
        }
        // F82: the subscriptions of this database, judged by the logical replication screen's own rules (its slots are in the Risks slot check already). One cheap
        // count first: most databases have no subscription, and then nothing else is read.
        if let n = (try? await PostgresDirect.rows(conn, "SELECT count(*)::int AS n FROM pg_subscription WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())").first?["n"].decode(Int.self)) ?? nil {
            if n > 0 {
                var report = await PostgresDirect.logicalReport(on: conn)
                report = LogicalReport(publications: [], subscriptions: report.subscriptions, slots: [], isStandby: report.isStandby)
                r.subscriptionIssues = LogicalRules.findings(report, limits: limits)
            } else { r.subscriptionIssues = [] }
        }
        if !r.isStandby, let row = (try? await PostgresDirect.rows(conn, syncStandbySQL))?.first,
           let names = try? row["names"].decode(String.self), let sc = try? row["sc"].decode(String.self),
           let n = try? row["n"].decode(Int.self), !names.trimmingCharacters(in: .whitespaces).isEmpty, ["on", "remote_write", "remote_apply"].contains(sc), n == 0 {
            r.syncStandbyMissing = PGSyncStandby(names: names, synchronousCommit: sc)
        }
        if let row = (try? await PostgresDirect.rows(conn, "SELECT max(mxid_age(datminmxid))::int8 AS age FROM pg_database"))?.first {
            r.oldestMultixactAge = (try? row["age"].decode(Int64?.self)) ?? nil
        }
        if let rows = try? await PostgresDirect.rows(conn, connectionLimitsSQL) {
            r.connectionLimits = rows.compactMap { row in
                guard let k = try? row["kind"].decode(String.self), let n = try? row["name"].decode(String.self),
                      let l = try? row["lim"].decode(Int.self), let u = try? row["used"].decode(Int.self), l > 0, u * 10 >= l * 9 else { return nil }
                return PGConnectionLimit(isRole: k == "role", name: n, limit: l, used: u)
            }
        }
        if let rows = try? await PostgresDirect.rows(conn, unloggedSQL) {
            r.unlogged = rows.compactMap { try? $0["t"].decode(String.self) }
        }
        if let rows = try? await PostgresDirect.rows(conn, notValidSQL) {
            r.notValid = rows.compactMap { try? $0["t"].decode(String.self) }
        }
        if let row = (try? await PostgresDirect.rows(conn, "SELECT count(*)::int AS n, max(EXTRACT(EPOCH FROM now() - prepared))::float8 AS oldest FROM pg_prepared_xacts"))?.first {
            r.preparedCount = (try? row["n"].decode(Int.self)) ?? 0
            r.oldestPreparedSeconds = (try? row["oldest"].decode(Double?.self)) ?? nil
        }
        if let row = (try? await PostgresDirect.rows(conn, lagSQL))?.first {
            r.replicaLagSeconds = (try? row["lag"].decode(Double?.self)) ?? nil
            r.isStandby = (try? row["standby"].decode(Bool.self)) ?? false
        }
        // F70: how far archiving is behind (the archiver may be "working" and still lose the race against a busy server)
        if !r.isStandby, let row = (try? await PostgresDirect.rows(conn, archiveBacklogSQL))?.first {
            r.archiveBacklogSegments = (try? row["backlog"].decode(Int64?.self)) ?? nil
            if let size = (try? row["seg"].decode(Int64?.self)) ?? nil, size > 0 { r.walSegmentBytes = size }
        }
        if r.isStandby {
            r.replayPaused = (try? await PostgresDirect.rows(conn, "SELECT pg_is_wal_replay_paused() AS p WHERE pg_is_in_recovery()").first?["p"].decode(Bool.self)) ?? nil
            // a standby is expected to stream when it has a primary_conninfo (a user without the right to read that setting just does not get this check)
            if let conninfo = (try? await PostgresDirect.rows(conn, "SELECT current_setting('primary_conninfo') AS c").first?["c"].decode(String.self)) ?? nil, !conninfo.isEmpty,
               let streaming = (try? await PostgresDirect.rows(conn, "SELECT EXISTS (SELECT 1 FROM pg_stat_wal_receiver WHERE status = 'streaming') AS s").first?["s"].decode(Bool.self)) ?? nil {
                r.notStreaming = !streaming
            }
        }
        return r
    }

    static func report(_ db: DirectDatabase, password: String) async throws -> RiskReport {
        let risks = try await PostgresDirect.withConnection(db, password: password) { conn in await read(on: conn, limits: db.limits) }
        return RiskReport(risks: risks, issues: assess(risks, db.limits))
    }
}
