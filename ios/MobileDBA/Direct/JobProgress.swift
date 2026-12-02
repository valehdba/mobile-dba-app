import Foundation
import PostgresNIO

// F20: how far long jobs have got. PostgreSQL 14+: pg_stat_progress_vacuum / analyze / cluster (CLUSTER and VACUUM FULL) / create_index
// (CREATE INDEX and REINDEX) / basebackup / copy. Oracle: v$session_longops (the same rows as "Long operations", in the same shape).
// Read-only. The queries run on a short connection; the screen asks again every few seconds while it is open.

struct JobProgress: Identifiable, Hashable, Sendable {
    let id: String
    let kind: String              // "VACUUM", "Autovacuum", "CREATE INDEX", "Base backup", an Oracle operation name ...
    let object: String?           // the table (and index) it works on
    let user: String?
    let database: String?
    let phase: String?
    let done: Int64?
    let total: Int64?
    let unit: String?             // "blocks", "bytes", "rows", or Oracle's own units
    let elapsedSeconds: Double?
    let remainingSeconds: Double?     // only when it can be said honestly (see `estimate`)
    /// True when the bar shows only the current step (a vacuum's heap scan, an index build's table scan), not the whole job.
    let stepOnly: Bool
    let session: String           // "pid 4711" or "session 12,345"

    /// 0...1, or nil when the database does not know the total (a COPY from a pipe, a backup with the size estimate off).
    var fraction: Double? {
        guard let total, total > 0, let done else { return nil }
        return min(1, max(0, Double(done) / Double(total)))
    }

    /// "12,345 of 98,765 blocks", "1.2 GiB of 4.0 GiB", or what is known.
    var quantity: String? {
        guard let done else { return nil }
        let u = unit ?? ""
        func n(_ v: Int64) -> String { u == "bytes" ? Tablespaces.format(v) : v.formatted() }
        let suffix = (u == "bytes" || u.isEmpty) ? "" : " \(u)"
        if let total, total > 0 { return "\(n(done)) of \(n(total))\(suffix)" }
        return "\(n(done))\(suffix)"
    }

    /// Time left for a job that moves through its work at a steady pace: elapsed time scaled by what is left. Not for jobs that go through
    /// several different steps (a vacuum scans the heap, then the indexes, then the heap again): their bar restarts and the estimate would lie.
    /// Needs a few seconds of history and a meaningful share done, otherwise it jumps around.
    static func estimate(elapsed: Double?, fraction: Double?) -> Double? {
        guard let elapsed, let fraction, elapsed >= 10, fraction >= 0.02, fraction < 1 else { return nil }
        return elapsed * (1 - fraction) / fraction
    }

    static func ranked(_ jobs: [JobProgress]) -> [JobProgress] {
        jobs.sorted { ($0.elapsedSeconds ?? 0) > ($1.elapsedSeconds ?? 0) }        // the oldest job first
    }

    /// Oracle's long operations in this shape. Oracle gives its own time estimate, so it is used as it is.
    static func from(_ op: LongOperation) -> JobProgress {
        JobProgress(id: "ora-\(op.id)", kind: op.operation, object: op.target, user: op.user, database: nil, phase: nil,
                    done: op.done, total: op.total, unit: op.units, elapsedSeconds: op.elapsedSeconds,
                    remainingSeconds: op.remainingSeconds > 0 ? op.remainingSeconds : nil, stepOnly: false, session: "session \(op.id)")
    }
}

extension PostgresDirect {
    /// One query over the six progress views. `done` and `total` already mean the current step where a job has steps (see comments).
    static let progressSQL = """
    WITH me AS (SELECT oid AS datid FROM pg_database WHERE datname = current_database()),
    j AS (
      SELECT 'vacuum'::text AS kind, p.pid, p.datid, p.relid, NULL::oid AS index_relid, p.phase,
             CASE p.phase WHEN 'vacuuming heap' THEN p.heap_blks_vacuumed ELSE p.heap_blks_scanned END AS done,
             p.heap_blks_total AS total, 'blocks'::text AS unit, true AS step_only
        FROM pg_stat_progress_vacuum p
      UNION ALL
      SELECT 'analyze', p.pid, p.datid, p.relid, NULL, p.phase,
             CASE WHEN p.phase = 'acquiring sample rows' THEN p.sample_blks_scanned END,
             CASE WHEN p.phase = 'acquiring sample rows' THEN p.sample_blks_total END, 'blocks', true
        FROM pg_stat_progress_analyze p
      UNION ALL
      SELECT p.command, p.pid, p.datid, p.relid, p.cluster_index_relid, p.phase,
             CASE WHEN p.phase LIKE '%scanning heap' THEN p.heap_blks_scanned END,
             CASE WHEN p.phase LIKE '%scanning heap' THEN p.heap_blks_total END, 'blocks', true
        FROM pg_stat_progress_cluster p
      UNION ALL
      SELECT p.command, p.pid, p.datid, p.relid, p.index_relid, p.phase,
             CASE WHEN p.phase LIKE '%scanning table' OR p.phase LIKE '%scanning index' THEN p.blocks_done
                  WHEN p.tuples_total > 0 THEN p.tuples_done END,
             CASE WHEN p.phase LIKE '%scanning table' OR p.phase LIKE '%scanning index' THEN p.blocks_total
                  WHEN p.tuples_total > 0 THEN p.tuples_total END,
             CASE WHEN p.phase LIKE '%scanning table' OR p.phase LIKE '%scanning index' THEN 'blocks' ELSE 'rows' END, true
        FROM pg_stat_progress_create_index p
      UNION ALL
      SELECT 'base backup', p.pid, NULL, NULL, NULL, p.phase, p.backup_streamed, NULLIF(p.backup_total, 0), 'bytes', false
        FROM pg_stat_progress_basebackup p
      UNION ALL
      SELECT p.command, p.pid, p.datid, p.relid, NULL, 'copying ' || lower(p.type), p.bytes_processed, NULLIF(p.bytes_total, 0), 'bytes', false
        FROM pg_stat_progress_copy p
    )
    SELECT j.kind, j.pid::text AS pid, a.usename::text AS usename, a.datname::text AS datname,
           CASE WHEN j.relid IS NOT NULL AND j.relid <> 0 AND j.datid = me.datid THEN j.relid::regclass::text END AS object,
           CASE WHEN j.index_relid IS NOT NULL AND j.index_relid <> 0 AND j.datid = me.datid THEN j.index_relid::regclass::text END AS index_name,
           j.phase, j.done, j.total, j.unit, j.step_only,
           EXTRACT(EPOCH FROM now() - a.query_start)::float8 AS elapsed, a.backend_type::text AS backend_type
      FROM j CROSS JOIN me LEFT JOIN pg_stat_activity a ON a.pid = j.pid
     ORDER BY a.query_start NULLS LAST, j.pid
    """

    static func jobProgress(_ db: DirectDatabase, password: String) async throws -> [JobProgress] {
        try await withConnection(db, password: password) { conn in
            try await rows(conn, progressSQL).map { r in
                var kind = try r["kind"].decode(String.self).uppercased()
                let backend = try r["backend_type"].decode(String?.self) ?? ""
                if backend.contains("autovacuum") { kind = kind == "VACUUM" ? "Autovacuum" : (kind == "ANALYZE" ? "Autoanalyze" : kind) }
                if kind == "BASE BACKUP" { kind = "Base backup" }
                let table = try r["object"].decode(String?.self)
                let index = try r["index_name"].decode(String?.self)
                let object = [table, index.map { "index \($0)" }].compactMap { $0 }.joined(separator: " · ")
                let done = try r["done"].decode(Int64?.self), total = try r["total"].decode(Int64?.self)
                let elapsed = try r["elapsed"].decode(Double?.self)
                let stepOnly = try r["step_only"].decode(Bool.self)
                let fraction: Double? = (total ?? 0) > 0 ? done.map { min(1, max(0, Double($0) / Double(total!))) } : nil
                return JobProgress(
                    id: "pg-\(try r["pid"].decode(String.self))-\(kind)", kind: kind, object: object.isEmpty ? nil : object,
                    user: try r["usename"].decode(String?.self), database: try r["datname"].decode(String?.self),
                    phase: try r["phase"].decode(String?.self), done: done, total: total, unit: try r["unit"].decode(String?.self),
                    elapsedSeconds: elapsed, remainingSeconds: stepOnly ? nil : JobProgress.estimate(elapsed: elapsed, fraction: fraction),
                    stepOnly: stepOnly, session: "pid \(try r["pid"].decode(String.self))")
            }
        }
    }
}
