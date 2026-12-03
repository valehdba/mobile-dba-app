import Foundation
import OracleNIO
import PostgresNIO

// F21: the numbers behind the history charts. One short query set per sample; every part is optional, so a user without the grant for one
// view still gets the others. Read-only.

extension PostgresDirect {
    static let metricSQL = """
    SELECT count(*) FILTER (WHERE backend_type = 'client backend')::int AS conns,
           current_setting('max_connections')::int AS max_conns,
           count(*) FILTER (WHERE backend_type = 'client backend' AND state = 'active' AND wait_event_type IS NOT NULL
                              AND wait_event_type NOT IN ('Activity', 'Client'))::int AS waiting
      FROM pg_stat_activity
     WHERE pid <> pg_backend_pid()
    """
    static let cacheSQL = "SELECT COALESCE(sum(blks_hit), 0)::int8 AS hits, COALESCE(sum(blks_read), 0)::int8 AS reads FROM pg_stat_database"

    static func metricSample(_ db: DirectDatabase, password: String) async throws -> MetricSample {
        try await withConnection(db, password: password) { conn in
            let a = try await rows(conn, metricSQL).first
            var s = MetricSample(time: Date(), connections: try a?["conns"].decode(Int.self), maxConnections: try a?["max_conns"].decode(Int.self),
                                 waiting: try a?["waiting"].decode(Int.self))
            if let c = try? await rows(conn, cacheSQL).first {
                s.cacheHits = try? c["hits"].decode(Int64.self)
                s.cacheReads = try? c["reads"].decode(Int64.self)
            }
            if let w = (try? await rows(conn, "SELECT pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END, '0/0')::int8 AS pos"))?.first, let p = (try? w["pos"].decode(Int64?.self)) ?? nil { s.walBytes = p }      // F41
            if let d = try? await rows(conn, "SELECT COALESCE(sum(deadlocks), 0)::int8 AS d FROM pg_stat_database").first, let n = try? d["d"].decode(Int64.self) { s.deadlocks = n }      // F68
            if let x = try? await rows(conn, "SELECT max(age(datfrozenxid))::int8 AS age FROM pg_database WHERE datallowconn").first, let a = try? x["age"].decode(Int64.self) { s.xidAge = a }      // F37
            // F31: the size of the databases. All of them when the user may size them all; otherwise the one the phone connects to, and the sample says so.
            if let z = try? await rows(conn, "SELECT COALESCE(sum(pg_database_size(oid)), 0)::int8 AS bytes FROM pg_database WHERE datallowconn").first,
               let b = try? z["bytes"].decode(Int64.self) {
                s.sizeBytes = b; s.sizeWholeServer = true
            } else if let z = try? await rows(conn, "SELECT pg_database_size(current_database())::int8 AS bytes").first, let b = try? z["bytes"].decode(Int64.self) {
                s.sizeBytes = b; s.sizeWholeServer = false
            }
            return s
        }
    }
}

extension OracleDirect {
    static func metricSample(_ db: DirectDatabase, password: String) async throws -> MetricSample {
        try await withConnection(db, password: password) { conn in
            var s = MetricSample(time: Date())
            s.connections = (try? await rows(conn, "SELECT COUNT(*) AS N FROM v$session WHERE type = 'USER'").first?["N"].decode(Int.self)) ?? nil
            s.maxConnections = (try? await rows(conn, "SELECT TO_NUMBER(value) AS N FROM v$parameter WHERE name = 'sessions'").first?["N"].decode(Int.self)) ?? nil
            s.waiting = (try? await rows(conn, """
            SELECT COUNT(*) AS N FROM v$session WHERE type = 'USER' AND state = 'WAITING' AND wait_class <> 'Idle' AND sid <> SYS_CONTEXT('USERENV', 'SID')
            """).first?["N"].decode(Int.self)) ?? nil
            if let r = try? await rows(conn, """
            SELECT MAX(CASE WHEN name = 'session logical reads' THEN value END) AS LREADS, MAX(CASE WHEN name = 'physical reads' THEN value END) AS PREADS
              FROM v$sysstat WHERE name IN ('session logical reads', 'physical reads')
            """).first, let logical = try? r["LREADS"].decode(Int64.self), let physical = try? r["PREADS"].decode(Int64.self) {
                s.cacheHits = max(0, logical - physical)       // a logical read that was not a physical read was a hit
                s.cacheReads = physical
            }
            if s.connections == nil, s.waiting == nil, s.cacheHits == nil { throw BackendError.invalid("This Oracle user cannot read v$session or v$sysstat. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;") }
            return s
        }
    }
}
