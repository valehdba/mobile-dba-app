import Foundation

// Oracle checks a DBA reaches for first on an incident: instance health and limits, the recovery area, the alert log, RMAN
// backups, long-running operations and account problems. Everything here is read-only. Pure logic only: the queries are in
// OracleHealthQueries.swift, the screens in Views/OracleHealthViews.swift.

/// A resource with a limit (sessions, processes).
struct LimitUsage: Hashable, Sendable {
    let name: String
    let current: Int
    let peak: Int?             // highest since startup; nil when counted by hand
    let limit: Int?            // nil = UNLIMITED
    var counted = false        // a pluggable database has no v$resource_limit: counted from v$session / v$process, limit from the parameter

    var fraction: Double? { limit.flatMap { $0 > 0 ? Double(current) / Double($0) : nil } }
    /// Fixed thresholds: >= 80 % warning, >= 90 % critical (running out of sessions or processes is an outage, not a slowdown).
    var severity: Severity {
        guard let f = fraction else { return .ok }
        return f >= 0.9 ? .critical : (f >= 0.8 ? .warning : .ok)
    }
}

/// The fast recovery area: archived logs, backups and flashback logs share it, and when it is full the database stops archiving (ORA-19809).
struct RecoveryArea: Hashable, Sendable {
    let name: String
    let limitBytes: Int64
    let usedBytes: Int64
    let reclaimableBytes: Int64
    let files: Int

    /// What Oracle can still not free: reclaimable space is released on demand, so it does not count as used.
    var effectiveUsedBytes: Int64 { max(0, usedBytes - reclaimableBytes) }
    var fraction: Double { limitBytes > 0 ? Double(effectiveUsedBytes) / Double(limitBytes) : 0 }
    var severity: Severity { fraction >= 0.95 ? .critical : (fraction >= 0.85 ? .warning : .ok) }
}

struct InstanceHealth: Hashable, Sendable {
    let instanceName: String
    let version: String
    let host: String
    let status: String               // STARTED, MOUNTED, OPEN, OPEN MIGRATE
    let uptimeSeconds: Double
    let databaseName: String
    let openMode: String             // READ WRITE, READ ONLY, MOUNTED
    let role: String                 // PRIMARY, PHYSICAL STANDBY, ...
    let logMode: String              // ARCHIVELOG, NOARCHIVELOG
    let sessions: LimitUsage?
    let processes: LimitUsage?
    let recoveryArea: RecoveryArea?
    let invalidObjects: Int?
    let problemAccounts: Int?        // locked or expired accounts (not Oracle-maintained)
    let lastBackupAgeSeconds: Double?   // nil: no successful RMAN job recorded (or it cannot be read)
    let backupsReadable: Bool
    var archiveErrors: [String] = []    // archive destinations in ERROR, e.g. "LOG_ARCHIVE_DEST_1: ORA-19809: limit exceeded for recovery files"
}

struct HealthIssue: Hashable, Sendable {
    let severity: Severity
    let text: String
}

enum OracleHealth {
    /// What needs attention, worst first. Pure, so every rule is unit-tested.
    static func assess(_ h: InstanceHealth) -> [HealthIssue] {
        var out: [HealthIssue] = []
        if h.status != "OPEN" { out.append(HealthIssue(severity: .critical, text: "The instance is \(h.status), not OPEN.")) }
        if h.openMode == "MOUNTED" { out.append(HealthIssue(severity: .critical, text: "The database is only mounted: nobody can use it.")) }
        for usage in [h.sessions, h.processes].compactMap({ $0 }) where usage.severity != .ok {
            let pct = Int((usage.fraction ?? 0) * 100)
            out.append(HealthIssue(severity: usage.severity, text: "\(usage.name.capitalized): \(usage.current) of \(usage.limit ?? 0) in use (\(pct) %). New connections fail at the limit."))
        }
        if let fra = h.recoveryArea, fra.severity != .ok {
            out.append(HealthIssue(severity: fra.severity, text: "The recovery area is \(Int(fra.fraction * 100)) % full. At 100 % archiving stops and the database hangs (ORA-19809)."))
        }
        for e in h.archiveErrors {
            out.append(HealthIssue(severity: .critical, text: "Archiving is failing (\(e)). When every redo log is waiting to be archived, the database stops accepting work (ORA-00257)."))
        }
        if h.logMode == "NOARCHIVELOG" && h.role == "PRIMARY" {
            out.append(HealthIssue(severity: .warning, text: "Archive log mode is off: no point-in-time recovery, and no online backup."))
        }
        if h.backupsReadable {
            if let age = h.lastBackupAgeSeconds {
                if age > 7 * 86400 { out.append(HealthIssue(severity: .critical, text: "The last successful RMAN backup was \(Backups.age(age)) ago.")) }
                else if age > 2 * 86400 { out.append(HealthIssue(severity: .warning, text: "The last successful RMAN backup was \(Backups.age(age)) ago.")) }
            } else {
                out.append(HealthIssue(severity: .warning, text: "No successful RMAN backup is recorded. (Backups made with other tools do not show here.)"))
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }

    static func overall(_ h: InstanceHealth) -> Severity { assess(h).map(\.severity).max() ?? .ok }

    /// "3d 4h", "5h 12m", "42m", "30s".
    static func duration(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(s)s"
    }
}

// MARK: - alert log

/// What the alert log view returns: the entries, and which container they come from. A pluggable database only sees its own
/// messages; storage, archiving and crash errors of the instance are logged for the container database (the root).
struct AlertLog: Sendable {
    let entries: [AlertEntry]
    let container: String      // CDB$ROOT, a PDB name, or the database name
    let isPluggable: Bool
}

struct AlertEntry: Identifiable, Hashable, Sendable {
    let id: Int
    let time: Date?
    let text: String

    /// "2026-12-01T14:54:30.072Z". Sent as text because the Oracle driver reads the fraction ".072" as ".72" when decoding a timestamp.
    static func parseTime(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    /// ORA-00600 / ORA-07445 are internal errors (Oracle Support), the rest of the ORA- and TNS- errors are warnings.
    var severity: Severity {
        let t = text.uppercased()
        if t.contains("ORA-00600") || t.contains("ORA-07445") || t.contains("ORA-04031") || t.contains("ORA-19809") || t.contains("ORA-01578") { return .critical }
        return .warning
    }
}

// MARK: - RMAN

struct BackupJob: Identifiable, Hashable, Sendable {
    let id: Int
    let status: String            // COMPLETED, COMPLETED WITH WARNINGS, COMPLETED WITH ERRORS, FAILED, RUNNING ...
    let inputType: String         // DB FULL, DB INCR, ARCHIVELOG, RECVR AREA ...
    let start: Date?
    let elapsedSeconds: Double
    let outputBytes: Int64

    var severity: Severity {
        if status.hasPrefix("FAILED") || status.contains("ERRORS") { return .critical }
        if status.contains("WARNINGS") { return .warning }
        return .ok
    }
    var isRunning: Bool { status == "RUNNING" || status.hasPrefix("RUNNING") }
}

enum Backups {
    /// "3h", "2d 4h" for how long ago something was.
    static func age(_ seconds: Double) -> String { OracleHealth.duration(seconds) }
}

// MARK: - long operations

struct LongOperation: Identifiable, Hashable, Sendable {
    let id: String                 // "sid,serial#"
    let user: String?
    let operation: String
    let target: String?
    let done: Int64
    let total: Int64
    let units: String?
    let remainingSeconds: Double
    let elapsedSeconds: Double
    let message: String?

    var fraction: Double { total > 0 ? min(1, max(0, Double(done) / Double(total))) : 0 }
}

// MARK: - accounts

struct AccountIssue: Identifiable, Hashable, Sendable {
    let username: String
    let status: String             // LOCKED, EXPIRED, EXPIRED(GRACE), LOCKED(TIMED), EXPIRED & LOCKED, or OPEN with an expiry date
    let lockDate: Date?
    let expiryDate: Date?
    let profile: String

    var id: String { username }
    var isLocked: Bool { status.contains("LOCKED") }
    var isExpired: Bool { status.hasPrefix("EXPIRED") }
    var severity: Severity { isLocked || status == "EXPIRED" ? .warning : .ok }

    /// A statement to copy and run elsewhere: this screen never changes an account. nil when the name is not a plain identifier.
    var unlockScript: String? {
        guard isLocked, let q = try? StorageScript.identifier(username) else { return nil }
        return "ALTER USER \(q) ACCOUNT UNLOCK;"
    }

    var explanation: String {
        switch status {
        case "OPEN": return "Password expires soon."
        case "EXPIRED": return "The password has expired: the user cannot log in until it is changed."
        case "EXPIRED(GRACE)": return "The password has expired and is in its grace period: the user can still log in, and must change it."
        case "LOCKED": return "Locked by an administrator."
        case "LOCKED(TIMED)": return "Locked after failed logins (FAILED_LOGIN_ATTEMPTS); it unlocks by itself if the profile has a lock time."
        case "EXPIRED & LOCKED", "EXPIRED(GRACE) & LOCKED": return "Expired and locked."
        default: return status
        }
    }
}
