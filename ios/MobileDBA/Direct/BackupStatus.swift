import Foundation

// F47: are the backups there and fresh? Reads `pgbackrest info --output=json` on the database server over SSH (the SSH settings of the database, host key
// already trusted from the terminal) and says: last backup too old, last backup failed, no full backup, no WAL archive, archive behind the backup, the
// stanza itself in error. Read-only: the command is fixed (only a stanza name and a `sudo -n -u <user>` prefix are variable, both checked), nothing typed
// is ever run as shell text. pgBackRest only for now.

struct BackrestBackup: Equatable, Identifiable, Sendable {
    let label: String
    let type: String                 // full, diff, incr
    let start: Date
    let stop: Date
    let size: Int64?                 // database size at the time
    let repoSize: Int64?             // what it takes in the repository
    let error: Bool
    let archiveStart: String?
    let archiveStop: String?
    var id: String { label }
}

struct BackrestStanza: Equatable, Identifiable, Sendable {
    let name: String
    let statusCode: Int
    let statusMessage: String
    let backupRunning: Bool
    let repoProblems: [String]
    let backups: [BackrestBackup]    // oldest first
    let archiveMin: String?
    let archiveMax: String?
    let archiveCount: Int
    var id: String { name }
    var last: BackrestBackup? { backups.max { $0.stop < $1.stop } }
    var lastFull: BackrestBackup? { backups.filter { $0.type == "full" }.max { $0.stop < $1.stop } }
}

enum BackupError: LocalizedError, Equatable {
    case badSetting(String)
    case notTrusted
    case failed(String)
    case unreadable(String)
    var errorDescription: String? {
        switch self {
        case let .badSetting(w): return w
        case .notTrusted: return "This server's SSH key is not trusted yet. Open the SSH tab of this database once and trust the key, then come back."
        case let .failed(w): return w
        case let .unreadable(w): return w
        }
    }
}

enum Pgbackrest {
    // MARK: the command

    /// The fixed command, or why a setting cannot be used. Nothing but a checked user name and a checked stanza name is ever added.
    static func command(runAs: String, stanza: String, executable: String = "pgbackrest") -> Result<String, BackupError> {
        let user = runAs.trimmingCharacters(in: .whitespaces), st = stanza.trimmingCharacters(in: .whitespaces)
        if !user.isEmpty, user.range(of: "^[a-z_][a-z0-9_-]{0,31}$", options: .regularExpression) == nil {
            return .failure(.badSetting("The user to run as must be a plain lower-case user name (letters, digits, _ and -)."))
        }
        if !st.isEmpty, st.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", options: .regularExpression) == nil {
            return .failure(.badSetting("The stanza name may only have letters, digits, . _ and - (and must not start with a dash)."))
        }
        var c = user.isEmpty ? "" : "sudo -n -u \(user) "
        c += "\(executable) info --output=json"
        if !st.isEmpty { c += " --stanza=\(st)" }
        return .success(c)
    }

    // MARK: reading the answer

    /// The JSON array out of whatever the server printed (a banner or a sudo notice may come before it).
    static func parse(_ output: String) throws -> [BackrestStanza] {
        let text = output.replacingOccurrences(of: "\r", with: "")
        // The JSON array starts at a "[" that is followed by "{" or "]" (a banner or a sudo notice may hold other brackets) and ends at a "]": try the candidates in turn.
        let starts = text.indices.filter { text[$0] == "[" && text[text.index(after: $0)...].first(where: { !$0.isWhitespace }).map { $0 == "{" || $0 == "]" } == true }
        let ends = Array(text.indices.filter { text[$0] == "]" }.reversed().prefix(6))
        var arr: [[String: Any]]?
        for st in starts { for en in ends where st < en {
            if let data = String(text[st ... en]).data(using: .utf8), let a = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] { arr = a; break }
        }; if arr != nil { break } }
        guard let arr else {
            let first = text.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            throw BackupError.unreadable(first.isEmpty ? "The server printed nothing. Is pgbackrest installed for this user?" : "pgBackRest did not answer with its JSON: \(String(first.prefix(200)))")
        }
        return arr.compactMap { stanza($0) }
    }

    private static func int(_ v: Any?) -> Int64? { (v as? NSNumber).map { $0.int64Value } }

    private static func stanza(_ j: [String: Any]) -> BackrestStanza? {
        guard let name = j["name"] as? String else { return nil }
        let status = j["status"] as? [String: Any]
        let lock = ((status?["lock"] as? [String: Any])?["backup"] as? [String: Any])?["held"] as? Bool ?? false
        var problems: [String] = []
        for r in (j["repo"] as? [[String: Any]]) ?? [] {
            if let st = r["status"] as? [String: Any], let code = int(st["code"]), code != 0 {
                problems.append("repository \(int(r["key"]) ?? 1): \((st["message"] as? String) ?? "code \(code)")")
            }
        }
        let backups: [BackrestBackup] = ((j["backup"] as? [[String: Any]]) ?? []).compactMap { b in
            guard let label = b["label"] as? String, let ts = b["timestamp"] as? [String: Any], let start = int(ts["start"]), let stop = int(ts["stop"]) else { return nil }
            let info = b["info"] as? [String: Any]
            let arch = b["archive"] as? [String: Any]
            return BackrestBackup(label: label, type: (b["type"] as? String) ?? "?", start: Date(timeIntervalSince1970: TimeInterval(start)), stop: Date(timeIntervalSince1970: TimeInterval(stop)),
                                  size: int(info?["size"]), repoSize: int((info?["repository"] as? [String: Any])?["size"]), error: (b["error"] as? Bool) ?? false,
                                  archiveStart: arch?["start"] as? String, archiveStop: arch?["stop"] as? String)
        }.sorted { $0.stop < $1.stop }
        let archives = (j["archive"] as? [[String: Any]]) ?? []
        let mins = archives.compactMap { $0["min"] as? String }, maxs = archives.compactMap { $0["max"] as? String }
        return BackrestStanza(name: name, statusCode: Int(int(status?["code"]) ?? -1), statusMessage: (status?["message"] as? String) ?? "unknown", backupRunning: lock,
                              repoProblems: problems, backups: backups, archiveMin: mins.min(), archiveMax: maxs.max(), archiveCount: archives.count)
    }

    // MARK: the rules

    struct Limits: Equatable, Sendable {
        var warnHours = 48                     // the newest backup is older than this: warning; three times this: critical
        var criticalHours: Int { warnHours * 3 }
        var clamped: Limits { Limits(warnHours: min(max(warnHours, 1), 24 * 365)) }
    }

    /// What needs attention for one stanza, worst first. Pure.
    static func findings(_ s: BackrestStanza, limits: Limits = Limits(), now: Date = Date()) -> [HealthIssue] {
        let l = limits.clamped
        var out: [HealthIssue] = []
        func add(_ sev: Severity, _ text: String) { out.append(HealthIssue(severity: sev, text: "\(s.name): \(text)")) }

        if s.statusCode != 0 {
            add(s.statusCode == 4 ? .warning : .critical, "pgBackRest reports: \(s.statusMessage) (status \(s.statusCode)).")
        }
        for p in s.repoProblems { add(.critical, "the \(p).") }
        guard let last = s.last else {
            if s.statusCode == 0 { add(.critical, "there is no backup at all.") }
            return out.sorted { $0.severity > $1.severity }
        }
        let age = now.timeIntervalSince(last.stop)
        let hours = Int(age / 3600)
        if hours >= l.warnHours {
            let running = s.backupRunning ? " A backup is running now." : ""
            add(hours >= l.criticalHours ? .critical : .warning, "the newest backup (\(last.type), \(last.label)) finished \(OracleHealth.duration(age)) ago, older than the \(l.warnHours) h limit.\(running)")
        }
        if last.error { add(.critical, "the newest backup (\(last.label)) finished with errors: it may not be usable.") }
        if s.lastFull == nil { add(.warning, "there is no full backup: the differential and incremental ones have nothing to build on.") }
        if s.archiveCount == 0 || s.archiveMax == nil {
            add(.critical, "no archived WAL in the repository: the backups can restore to their own end, but not to a point in time.")
        } else if let stop = last.archiveStop, let max = s.archiveMax, walOrder(max) < walOrder(stop) {
            add(.warning, "the WAL archive ends at \(max), before the newest backup's last WAL \(stop): archiving is behind.")
        }
        return out.sorted { $0.severity > $1.severity }
    }

    /// A WAL file name as a number: the 24 hex digits are timeline, log, segment. Compared as text it sorts the same, but this makes the intent explicit.
    static func walOrder(_ name: String) -> String { name.uppercased() }
}

// MARK: - Running it over SSH

enum BackupRunner {
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: [UInt8] = [], done = false, why: String?
        func add(_ b: [UInt8]) { lock.lock(); if bytes.count < 4_000_000 { bytes += b }; lock.unlock() }
        func finish(_ w: String?) { lock.lock(); done = true; why = w; lock.unlock() }
        var state: (text: String, done: Bool, why: String?) { lock.lock(); defer { lock.unlock() }; return (String(decoding: bytes, as: UTF8.self), done, why) }
    }

    /// Runs `command` on the server and returns what it printed. `trusted` is the fingerprint remembered for the host: an unknown or changed key is refused
    /// (the terminal is where a key is first trusted).
    static func run(_ target: SSHTarget, command: String, trusted: String?, timeout: TimeInterval = 40) async throws -> (output: String, exitStatus: Int?) {
        let sink = Sink()
        let unknown = SinkFlag()
        let conn: SSHConnection
        do {
            conn = try await SSHConnection.open(target, command: command, pty: false, timeout: 15, trust: { fp in
                switch SSHHostKeys.verdict(stored: trusted, presented: fp) {
                case .trusted: return .accept
                case .firstUse: unknown.set(); return .reject
                case let .changed(old): return .changed(old: old)
                }
            }, onOutput: { sink.add($0) }, onClose: { sink.finish($0) })
        } catch {
            if unknown.isSet { throw BackupError.notTrusted }
            throw BackupError.failed(error.localizedDescription)
        }
        defer { conn.close() }
        let end = Date().addingTimeInterval(timeout)
        while !sink.state.done, Date() < end { try await Task.sleep(nanoseconds: 100_000_000) }
        try await Task.sleep(nanoseconds: 150_000_000)          // output that is still on its way when the exit status arrives
        let st = sink.state
        guard st.done else { throw BackupError.failed("The command did not finish within \(Int(timeout)) seconds.") }
        return (st.text, exitStatus(from: st.why))
    }

    private final class SinkFlag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        func set() { lock.lock(); v = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
    }

    static func exitStatus(from why: String?) -> Int? {
        guard let why, let r = why.range(of: "exit status ") else { return nil }
        return Int(why[r.upperBound...].prefix { $0.isNumber })
    }

    /// The whole check: run, then read.
    static func check(_ target: SSHTarget, runAs: String, stanza: String, trusted: String?, executable: String = "pgbackrest") async throws -> [BackrestStanza] {
        let cmd: String
        switch Pgbackrest.command(runAs: runAs, stanza: stanza, executable: executable) {
        case let .success(c): cmd = c
        case let .failure(e): throw e
        }
        let r = try await run(target, command: cmd, trusted: trusted)
        do { return try Pgbackrest.parse(r.output) }
        catch let e as BackupError {
            if let code = r.exitStatus, code != 0, case .unreadable = e {
                let line = r.output.replacingOccurrences(of: "\r", with: "").split(separator: "\n").first.map(String.init) ?? ""
                throw BackupError.failed("The command failed (exit status \(code))" + (line.isEmpty ? "." : ": \(String(line.prefix(200)))"))
            }
            throw e
        }
    }
}
