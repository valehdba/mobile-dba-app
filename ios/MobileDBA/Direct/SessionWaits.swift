import Foundation
import OracleNIO

// F86: wait events by session. The Wait events screen adds all active sessions up; this one keeps them apart, so "which session is waiting on what" has an answer.
// The database is sampled a few times (every 200 ms); for each session the samples are counted by wait event. A session that is active and not waiting counts as CPU.
// Read-only, both engines.

struct SessionWaitSample: Equatable, Sendable {
    let sessionID: String           // PostgreSQL pid, Oracle "sid,serial#" (the id the session screens use)
    let user: String?
    let database: String?           // PostgreSQL only
    let program: String?            // application_name / program
    let sql: String?                // query text (PostgreSQL) or sql_id (Oracle)
    let waitType: String            // wait event type / wait class, "CPU" when not waiting
    let waitEvent: String
    let blockedBy: String?          // blocking pid(s) / sid
}

struct SessionWaitCount: Equatable, Identifiable, Sendable {
    let waitType: String
    let waitEvent: String
    let samples: Int
    var id: String { waitType + "\u{0}" + waitEvent }
}

struct SessionWaitProfile: Equatable, Identifiable, Sendable {
    let id: String
    let user: String?
    let database: String?
    let program: String?
    let sql: String?
    let activeSamples: Int          // snapshots in which the session was active
    let totalSamples: Int           // snapshots taken
    let events: [SessionWaitCount]  // most frequent first
    let blockedBy: [String]

    var dominant: SessionWaitCount? { events.first }
    /// Share of the window the session was active.
    var activeShare: Double { totalSamples > 0 ? Double(activeSamples) / Double(totalSamples) : 0 }
    /// Share of its active snapshots the session spent in a given wait type.
    func share(ofType t: String) -> Double {
        activeSamples > 0 ? Double(events.filter { $0.waitType == t }.reduce(0) { $0 + $1.samples }) / Double(activeSamples) : 0
    }
}

enum SessionWaits {
    struct Thresholds: Sendable {
        var lockShare = 0.5             // a session spends at least half its active time waiting on a lock
        var ioShare = 0.8
        var minActiveSamples = 3        // fewer snapshots than this is noise
    }

    static func isLock(_ type: String) -> Bool { type == "Lock" || type == "Application" }
    static func isIO(_ type: String) -> Bool { type == "IO" || type == "User I/O" }

    /// Count the samples of every session. Busiest session first (most active snapshots; the id breaks ties so the order is stable between refreshes).
    static func profiles(_ samples: [[SessionWaitSample]]) -> [SessionWaitProfile] {
        let n = samples.count
        var order: [String: SessionWaitSample] = [:]     // the latest sample of a session carries its current user / sql
        var counts: [String: [String: (type: String, event: String, n: Int)]] = [:]
        var active: [String: Int] = [:]
        var blockers: [String: Set<String>] = [:]
        for snapshot in samples {
            for s in snapshot {
                order[s.sessionID] = s
                active[s.sessionID, default: 0] += 1
                let key = s.waitType + "\u{0}" + s.waitEvent
                var perSession = counts[s.sessionID] ?? [:]
                let cur = perSession[key] ?? (s.waitType, s.waitEvent, 0)
                perSession[key] = (cur.type, cur.event, cur.n + 1)
                counts[s.sessionID] = perSession
                if let b = s.blockedBy, !b.isEmpty { blockers[s.sessionID, default: []].formUnion(b.split(separator: ",").map(String.init)) }
            }
        }
        return order.map { id, s in
            let events = (counts[id] ?? [:]).values
                .map { SessionWaitCount(waitType: $0.type, waitEvent: $0.event, samples: $0.n) }
                .sorted { ($0.samples, $1.waitEvent) > ($1.samples, $0.waitEvent) }
            return SessionWaitProfile(id: id, user: s.user, database: s.database, program: s.program, sql: s.sql, activeSamples: active[id] ?? 0,
                                      totalSamples: n, events: events, blockedBy: (blockers[id] ?? []).sorted())
        }
        .sorted { ($0.activeSamples, $1.id) > ($1.activeSamples, $0.id) }
    }

    static func who(_ p: SessionWaitProfile) -> String { "Session \(p.id)" + (p.user.map { " (\($0))" } ?? "") }

    static func assess(_ profiles: [SessionWaitProfile], _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        var out: [HealthIssue] = []
        for p in profiles where p.activeSamples >= t.minActiveSamples {
            if p.share(ofType: "Lock") + p.share(ofType: "Application") >= t.lockShare {
                let by = p.blockedBy.isEmpty ? "" : ", blocked by \(p.blockedBy.joined(separator: ", "))"
                out.append(HealthIssue(severity: .warning, text: "\(who(p)) waits on a lock for most of the window\(by)."))
            } else if p.share(ofType: "IO") + p.share(ofType: "User I/O") >= t.ioShare, let d = p.dominant {
                out.append(HealthIssue(severity: .warning, text: "\(who(p)) spends nearly all its time on disk reads (\(d.waitEvent))."))
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// The same totals the Wait events screen shows, but split by session: how many sessions are in each wait type right now.
    static func sessionsByType(_ profiles: [SessionWaitProfile]) -> [(type: String, sessions: Int)] {
        var m: [String: Int] = [:]
        for p in profiles { if let d = p.dominant { m[d.waitType, default: 0] += 1 } }
        return m.map { (type: $0.key, sessions: $0.value) }.sorted { ($0.sessions, $1.type) > ($1.sessions, $0.type) }
    }
}

extension PostgresDirect {
    static let sessionWaitsSQL = """
    SELECT pid::text AS sid, usename, datname, application_name, coalesce(wait_event_type, 'CPU') AS wait_type,
           coalesce(wait_event, 'on CPU / running') AS wait_event, left(query, 300) AS query,
           coalesce(array_to_string(pg_blocking_pids(pid), ','), '') AS blockers
      FROM pg_stat_activity
     WHERE backend_type = 'client backend' AND state = 'active' AND pid <> pg_backend_pid()
    """

    static func sessionWaits(_ db: DirectDatabase, password: String, samples: Int, intervalMs: Int) async throws -> [SessionWaitProfile] {
        guard (1 ... 50).contains(samples), (50 ... 1000).contains(intervalMs), samples * intervalMs <= 5000 else {
            throw BackendError.invalid("samples * interval must be at most 5 seconds")
        }
        return try await withConnection(db, password: password) { conn in
            var taken: [[SessionWaitSample]] = []
            for i in 0 ..< samples {
                if i > 0 { try await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000) }
                taken.append(try await rows(conn, sessionWaitsSQL).map {
                    SessionWaitSample(sessionID: try $0["sid"].decode(String.self), user: try $0["usename"].decode(String?.self),
                                      database: try $0["datname"].decode(String?.self), program: nonEmpty(try $0["application_name"].decode(String?.self)),
                                      sql: try $0["query"].decode(String?.self), waitType: try $0["wait_type"].decode(String.self),
                                      waitEvent: try $0["wait_event"].decode(String.self), blockedBy: try $0["blockers"].decode(String?.self))
                })
            }
            return SessionWaits.profiles(taken)
        }
    }

    private static func nonEmpty(_ s: String?) -> String? { (s?.isEmpty ?? true) ? nil : s }
}

extension OracleDirect {
    static let sessionWaitsSQL = """
    SELECT s.sid || ',' || s.serial# AS ID, s.username AS USERNAME, s.program AS PROGRAM, s.sql_id AS SQL_ID,
           CASE WHEN s.state = 'WAITING' THEN s.wait_class ELSE 'CPU' END AS WAIT_TYPE,
           CASE WHEN s.state = 'WAITING' THEN s.event ELSE 'CPU' END AS WAIT_EVENT,
           TO_CHAR(s.blocking_session) AS BLOCKER
      FROM v$session s
     WHERE s.type = 'USER' AND s.status = 'ACTIVE' AND s.sid <> SYS_CONTEXT('USERENV', 'SID') AND NOT (s.state = 'WAITING' AND s.wait_class = 'Idle')
    """

    static func sessionWaits(_ db: DirectDatabase, password: String, samples: Int, intervalMs: Int) async throws -> [SessionWaitProfile] {
        guard (1 ... 50).contains(samples), (50 ... 1000).contains(intervalMs), samples * intervalMs <= 5000 else {
            throw BackendError.invalid("samples * interval must be at most 5 seconds")
        }
        do {
            return try await withConnection(db, password: password) { conn in
                var taken: [[SessionWaitSample]] = []
                for i in 0 ..< samples {
                    if i > 0 { try await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000) }
                    taken.append(try await rows(conn, sessionWaitsSQL).map {
                        SessionWaitSample(sessionID: try $0["ID"].decode(String.self), user: try $0["USERNAME"].decode(String?.self), database: nil,
                                          program: try $0["PROGRAM"].decode(String?.self), sql: try $0["SQL_ID"].decode(String?.self).map { "SQL_ID \($0)" },
                                          waitType: try $0["WAIT_TYPE"].decode(String.self), waitEvent: try $0["WAIT_EVENT"].decode(String.self),
                                          blockedBy: try $0["BLOCKER"].decode(String?.self))
                    })
                }
                return SessionWaits.profiles(taken)
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid("This Oracle user cannot read v$session. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;")
        }
    }
}
