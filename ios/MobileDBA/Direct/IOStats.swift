import Foundation
import PostgresNIO

// F58: who does the server's I/O, from pg_stat_io (PostgreSQL 16 and later). The question it answers: are dirty buffers written by the background writer and
// the checkpointer, as intended, or do client backends have to write them (and even fsync) themselves, which stalls queries? Counters are cumulative since the
// statistics were reset. Read-only.

struct PGIORow: Identifiable, Equatable, Sendable {
    let backendType: String
    let reads: Int64
    let writes: Int64
    let hits: Int64
    let evictions: Int64
    let extends: Int64
    let fsyncs: Int64
    let readMs: Double
    let writeMs: Double
    var id: String { backendType }
}

struct IOReport: Equatable, Sendable {
    let rows: [PGIORow]                 // by backend type, busiest first
    let clientRelationWrites: Int64     // writes of relation data in the normal context by client backends
    let allRelationWrites: Int64        // the same by every backend type
    let trackIOTiming: Bool
    let statsReset: Date?
    let serverVersion: String
}

enum IORules {
    /// What needs attention, worst first. Pure.
    static func findings(_ r: IOReport) -> [HealthIssue] {
        var out: [HealthIssue] = []
        if r.allRelationWrites >= 10_000 {
            let share = Double(r.clientRelationWrites) / Double(r.allRelationWrites)
            if share >= 0.30 {
                out.append(HealthIssue(severity: share >= 0.60 ? .critical : .warning,
                                       text: "Client backends write \(Int((share * 100).rounded())) % of the dirty buffers themselves (\(compactCount(r.clientRelationWrites)) of \(compactCount(r.allRelationWrites))). The background writer and the checkpointer should do this: queries stall while a backend writes. Look at checkpoint settings, bgwriter_lru_maxpages / bgwriter_delay, and whether shared_buffers is too small for the write load."))
            }
        }
        if let c = r.rows.first(where: { $0.backendType == "client backend" }), c.fsyncs > 0 {
            out.append(HealthIssue(severity: .warning, text: "Client backends have had to fsync \(compactCount(c.fsyncs)) time\(c.fsyncs == 1 ? "" : "s") themselves because the checkpointer's queue was full: a sign of a heavy write burst or slow storage."))
        }
        if !r.trackIOTiming, r.rows.contains(where: { $0.reads + $0.writes > 0 }) {
            out.append(HealthIssue(severity: .ok, text: "track_io_timing is off, so read and write times are not collected. Switching it on costs little on modern hardware and shows how long the storage takes."))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension PostgresDirect {
    static let ioSQL = """
    SELECT backend_type::text AS bt,
           coalesce(sum(reads), 0)::int8 AS reads, coalesce(sum(writes), 0)::int8 AS writes, coalesce(sum(hits), 0)::int8 AS hits,
           coalesce(sum(evictions), 0)::int8 AS evictions, coalesce(sum(extends), 0)::int8 AS extends, coalesce(sum(fsyncs), 0)::int8 AS fsyncs,
           coalesce(sum(read_time), 0)::float8 AS read_ms, coalesce(sum(write_time), 0)::float8 AS write_ms,
           coalesce(sum(writes) FILTER (WHERE object = 'relation' AND context = 'normal'), 0)::int8 AS rel_writes
      FROM pg_stat_io GROUP BY backend_type
     HAVING coalesce(sum(reads), 0) + coalesce(sum(writes), 0) + coalesce(sum(hits), 0) + coalesce(sum(extends), 0) > 0
     ORDER BY 2 + 3 DESC, 1
    """

    static func ioReport(_ db: DirectDatabase, password: String) async throws -> IOReport {
        try await withConnection(db, password: password) { conn in
            let version = (try? await rows(conn, "SELECT current_setting('server_version') AS v").first?["v"].decode(String.self)) ?? "?"
            guard (try? await rows(conn, "SELECT to_regclass('pg_catalog.pg_stat_io') IS NOT NULL AS ok").first?["ok"].decode(Bool.self)) == true else {
                throw BackendError.unsupported("I/O statistics (pg_stat_io) need PostgreSQL 16 or later; this server is \(version).")
            }
            var parsed: [PGIORow] = []
            var client: Int64 = 0, all: Int64 = 0
            for r in try await rows(conn, ioSQL) {
                guard let bt = try? r["bt"].decode(String.self) else { continue }
                func i(_ k: String) -> Int64 { ((try? r[k].decode(Int64?.self)) ?? nil) ?? 0 }
                func d(_ k: String) -> Double { ((try? r[k].decode(Double?.self)) ?? nil) ?? 0 }
                parsed.append(PGIORow(backendType: bt, reads: i("reads"), writes: i("writes"), hits: i("hits"), evictions: i("evictions"), extends: i("extends"), fsyncs: i("fsyncs"),
                                      readMs: d("read_ms"), writeMs: d("write_ms")))
                all += i("rel_writes"); if bt == "client backend" { client += i("rel_writes") }
            }
            let timing = ((try? await rows(conn, "SELECT current_setting('track_io_timing') = 'on' AS t").first?["t"].decode(Bool.self)) ?? false)
            let reset = (try? await rows(conn, "SELECT min(stats_reset) AS r FROM pg_stat_io").first?["r"].decode(Date?.self)) ?? nil
            return IOReport(rows: parsed, clientRelationWrites: client, allRelationWrites: all, trackIOTiming: timing, statsReset: reset, serverVersion: version)
        }
    }
}
