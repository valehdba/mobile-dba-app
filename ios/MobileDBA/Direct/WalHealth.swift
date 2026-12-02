import Foundation
import PostgresNIO

// F41: are checkpoints and WAL behaving? PostgreSQL only, read-only. Checkpoints that are forced by WAL volume instead of happening on schedule, WAL that
// is mostly full-page images, WAL buffers that run out: the classic reasons a database stalls in bursts, with the settings next to the numbers.
//
// The catalogs changed between versions, and this reads them accordingly: PostgreSQL 17 moved the checkpoint counters from pg_stat_bgwriter to
// pg_stat_checkpointer, and 18 dropped the WAL write and sync counters from pg_stat_wal. Only columns every supported version has are read.

struct CheckpointStats: Equatable, Sendable {
    let timed: Int64
    let requested: Int64
    let writeMs: Double?
    let syncMs: Double?
    let buffersWritten: Int64?
    let statsReset: Date?
    var total: Int64 { timed + requested }
    var requestedFraction: Double { total > 0 ? Double(requested) / Double(total) : 0 }
}

struct WalCounters: Equatable, Sendable {
    let records: Int64
    let fullPageImages: Int64
    let bytes: Int64
    let buffersFull: Int64
    let statsReset: Date?
    var fpiFraction: Double { records > 0 ? Double(fullPageImages) / Double(records) : 0 }
}

struct WalSettings: Equatable, Sendable {
    var maxWalSizeMB: Int64 = 1024
    var minWalSizeMB: Int64 = 80
    var checkpointTimeoutSeconds: Int64 = 300
    var completionTarget: Double = 0.9
    var walCompression = "off"
    var walLevel = "replica"
    var fullPageWrites = true
    var archiveMode = "off"
    var walBuffersBytes: Int64 = 16 << 20
}

struct WalReport: Equatable, Sendable {
    let version: Int                  // server_version_num
    let checkpoints: CheckpointStats?
    let wal: WalCounters?
    let settings: WalSettings
    let lsnBytes: Int64?              // the current WAL position, for the live rate
    let inRecovery: Bool
    let now: Date
}

struct WalFinding: Identifiable, Equatable {
    let severity: Severity
    let text: String
    var id: String { text }
}

enum WalHealth {
    static let minCheckpoints: Int64 = 20          // fewer than this says nothing about a ratio

    /// What deserves a sentence.
    static func findings(_ r: WalReport) -> [WalFinding] {
        var out: [WalFinding] = []
        let s = r.settings
        if let c = r.checkpoints, c.total >= minCheckpoints {
            let pct = Int((c.requestedFraction * 100).rounded())
            if c.requestedFraction >= 0.5 {
                out.append(WalFinding(severity: .warning, text: "\(pct) % of the last \(c.total.formatted()) checkpoints were forced because WAL filled max_wal_size (\(sizeText(s.maxWalSizeMB * (1 << 20)))), not started by the \(OracleHealth.duration(Double(s.checkpointTimeoutSeconds))) timer. Raise max_wal_size so checkpoints run on schedule: forced ones write in bursts and stall queries."))
            } else if c.requestedFraction >= 0.2 {
                out.append(WalFinding(severity: .warning, text: "\(pct) % of the last \(c.total.formatted()) checkpoints were forced by WAL volume (max_wal_size is \(sizeText(s.maxWalSizeMB * (1 << 20)))). A few are normal; this many suggests max_wal_size is a little small for the write load."))
            }
        }
        if let w = r.wal {
            if w.records >= 10_000, w.fpiFraction >= 0.3, s.fullPageWrites {
                let comp = s.walCompression == "off" ? " wal_compression is off: lz4 or zstd (PostgreSQL 15 and later) usually cuts this a lot for little CPU." : " wal_compression is \(s.walCompression)."
                out.append(WalFinding(severity: .ok, text: "\(Int((w.fpiFraction * 100).rounded())) % of WAL records are full-page images (the first change to a page after each checkpoint writes the whole page).\(comp) Longer checkpoint_timeout also means fewer."))
            }
            if w.buffersFull >= 10_000 {
                out.append(WalFinding(severity: .warning, text: "WAL buffers were full \(w.buffersFull.formatted()) times: backends had to write WAL themselves. wal_buffers is \(sizeText(s.walBuffersBytes)); try 16MB or more on a busy server."))
            }
        }
        if s.checkpointTimeoutSeconds < 120 {
            out.append(WalFinding(severity: .warning, text: "checkpoint_timeout is \(OracleHealth.duration(Double(s.checkpointTimeoutSeconds))): checkpoints this often mean more full-page images and more I/O. 5 to 15 minutes is typical."))
        }
        if s.fullPageWrites == false {
            out.append(WalFinding(severity: .critical, text: "full_page_writes is off: after a crash a torn page cannot be repaired. Only safe on a file system that guarantees atomic page writes."))
        }
        return out.sorted { $0.severity > $1.severity }
    }

    static func sizeText(_ bytes: Int64) -> String { formatBytes(bytes).replacingOccurrences(of: ".0 ", with: " ") }

    /// WAL written per second between two readings of the position, or nil when it cannot be said (no time passed, a position that went back).
    static func rate(from a: (Date, Int64), to b: (Date, Int64)) -> Double? {
        let dt = b.0.timeIntervalSince(a.0)
        guard dt >= 1, b.1 >= a.1 else { return nil }
        return Double(b.1 - a.1) / dt
    }
}

extension PostgresDirect {
    static func walReport(_ db: DirectDatabase, password: String) async throws -> WalReport {
        try await withConnection(db, password: password) { conn in
            let head = try await rows(conn, "SELECT current_setting('server_version_num')::int AS v, pg_is_in_recovery() AS rec").first!
            let version = try head["v"].decode(Int.self), inRecovery = try head["rec"].decode(Bool.self)

            // checkpoints: PostgreSQL 17 moved them to pg_stat_checkpointer
            let cpSQL = version >= 170_000
                ? "SELECT num_timed::int8 AS timed, num_requested::int8 AS req, write_time AS w, sync_time AS s, buffers_written::int8 AS bufs, stats_reset AS reset FROM pg_stat_checkpointer"
                : "SELECT checkpoints_timed::int8 AS timed, checkpoints_req::int8 AS req, checkpoint_write_time AS w, checkpoint_sync_time AS s, buffers_checkpoint::int8 AS bufs, stats_reset AS reset FROM pg_stat_bgwriter"
            var checkpoints: CheckpointStats?
            if let r = (try? await rows(conn, cpSQL))?.first {
                checkpoints = CheckpointStats(timed: (try? r["timed"].decode(Int64.self)) ?? 0, requested: (try? r["req"].decode(Int64.self)) ?? 0,
                                              writeMs: (try? r["w"].decode(Double?.self)) ?? nil, syncMs: (try? r["s"].decode(Double?.self)) ?? nil,
                                              buffersWritten: (try? r["bufs"].decode(Int64?.self)) ?? nil, statsReset: (try? r["reset"].decode(Date?.self)) ?? nil)
            }
            // WAL counters (PostgreSQL 14 and later); only the columns every version has
            var wal: WalCounters?
            if let r = (try? await rows(conn, "SELECT wal_records::int8 AS rec, wal_fpi::int8 AS fpi, wal_bytes::int8 AS bytes, wal_buffers_full::int8 AS full, stats_reset AS reset FROM pg_stat_wal"))?.first {
                wal = WalCounters(records: (try? r["rec"].decode(Int64.self)) ?? 0, fullPageImages: (try? r["fpi"].decode(Int64.self)) ?? 0, bytes: (try? r["bytes"].decode(Int64.self)) ?? 0,
                                  buffersFull: (try? r["full"].decode(Int64.self)) ?? 0, statsReset: (try? r["reset"].decode(Date?.self)) ?? nil)
            }
            var st = WalSettings()
            for r in (try? await rows(conn, "SELECT name::text AS name, setting::text AS setting FROM pg_settings WHERE name IN ('max_wal_size', 'min_wal_size', 'checkpoint_timeout', 'checkpoint_completion_target', 'wal_compression', 'wal_level', 'full_page_writes', 'archive_mode', 'wal_buffers')")) ?? [] {
                guard let n = try? r["name"].decode(String.self), let v = try? r["setting"].decode(String.self) else { continue }
                switch n {
                case "max_wal_size": st.maxWalSizeMB = Int64(v) ?? st.maxWalSizeMB          // in MB on every supported version
                case "min_wal_size": st.minWalSizeMB = Int64(v) ?? st.minWalSizeMB
                case "checkpoint_timeout": st.checkpointTimeoutSeconds = Int64(v) ?? st.checkpointTimeoutSeconds
                case "checkpoint_completion_target": st.completionTarget = Double(v) ?? st.completionTarget
                case "wal_compression": st.walCompression = v
                case "wal_level": st.walLevel = v
                case "full_page_writes": st.fullPageWrites = v == "on"
                case "archive_mode": st.archiveMode = v
                case "wal_buffers": st.walBuffersBytes = (Int64(v) ?? 0) * 8192
                default: break
                }
            }
            let lsn = (try? await rows(conn, "SELECT pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END, '0/0')::int8 AS pos").first?["pos"].decode(Int64?.self)) ?? nil
            return WalReport(version: version, checkpoints: checkpoints, wal: wal, settings: st, lsnBytes: lsn, inRecovery: inRecovery, now: Date())
        }
    }
}
