import Foundation
import OracleNIO

// F7: ASM disk group space and Data Guard lag for Oracle. Read-only. A plain single instance has neither: the screen says so instead of showing empty tables.

struct ASMDiskGroup: Equatable, Identifiable, Sendable {
    let name: String
    let state: String            // MOUNTED, CONNECTED, DISMOUNTED ...
    let redundancy: String       // EXTERN, NORMAL, HIGH
    let totalMB: Int64
    let freeMB: Int64
    let usableFileMB: Int64?     // free space after mirroring and the space to rebuild a failed disk: the figure that matters
    let requiredMirrorFreeMB: Int64?
    let offlineDisks: Int
    var id: String { name }
    var usedMB: Int64 { max(0, totalMB - freeMB) }
    var usedFraction: Double { totalMB > 0 ? min(1, Double(usedMB) / Double(totalMB)) : 0 }
    /// Usable free space as a share of the total (negative usable space means a disk failure could not be rebuilt).
    var usableFraction: Double? { usableFileMB.map { totalMB > 0 ? Double($0) / Double(totalMB) : 0 } }
}

struct DataGuardStat: Equatable, Sendable {
    let name: String             // "transport lag", "apply lag", ...
    let value: String            // "+00 00:00:12" (an interval) or empty
    var seconds: Double? { StandbyRules.intervalSeconds(value) }
}

struct DataGuardInfo: Equatable, Sendable {
    let role: String                     // PRIMARY, PHYSICAL STANDBY, ...
    let protectionMode: String
    let switchoverStatus: String
    let stats: [DataGuardStat]           // empty when no standby is configured
    let recoveryProcess: String?         // the managed recovery process (MRP0) status on a standby
    let archiveGaps: Int
    let destinationErrors: [String]
    var isStandby: Bool { role.uppercased().contains("STANDBY") }
    var configured: Bool { isStandby || !stats.isEmpty || protectionMode.uppercased() != "MAXIMUM PERFORMANCE" || !destinationErrors.isEmpty }
}

enum StandbyRules {
    /// Oracle's "+DD HH:MM:SS" interval text to seconds; nil when empty or not an interval.
    static func intervalSeconds(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.count >= 11, let sign = t.first, sign == "+" || sign == "-" else { return nil }
        let parts = t.dropFirst().split(whereSeparator: { $0 == " " || $0 == ":" })
        guard parts.count >= 4, let d = Double(parts[0]), let h = Double(parts[1]), let m = Double(parts[2]), let s = Double(parts[3]) else { return nil }
        let v = d * 86400 + h * 3600 + m * 60 + s
        return sign == "-" ? -v : v
    }

    struct Thresholds: Sendable {
        var lagWarn = 300.0, lagCritical = 3600.0
        var asmWarnFree = 0.20, asmCriticalFree = 0.10
    }

    static func assess(asm: [ASMDiskGroup], guardInfo: DataGuardInfo?, _ t: Thresholds = Thresholds()) -> [HealthIssue] {
        var out: [HealthIssue] = []
        for g in asm {
            let name = g.name
            if g.state != "MOUNTED" && g.state != "CONNECTED" {
                out.append(HealthIssue(severity: .critical, text: "ASM disk group \(name) is \(g.state.lowercased())."))
                continue
            }
            if g.offlineDisks > 0 {
                out.append(HealthIssue(severity: .critical, text: "ASM disk group \(name) has \(g.offlineDisks) offline disk\(g.offlineDisks == 1 ? "" : "s"): the data is running without its full protection."))
            }
            let free = g.usableFraction ?? (g.totalMB > 0 ? Double(g.freeMB) / Double(g.totalMB) : 1)
            if (g.usableFileMB ?? 1) < 0 {
                out.append(HealthIssue(severity: .critical, text: "ASM disk group \(name) has no room to rebuild after a disk failure (usable space is negative)."))
            } else if free < t.asmCriticalFree {
                out.append(HealthIssue(severity: .critical, text: "ASM disk group \(name) has only \(Int((free * 100).rounded())) % usable space left."))
            } else if free < t.asmWarnFree {
                out.append(HealthIssue(severity: .warning, text: "ASM disk group \(name) is getting full: \(Int((free * 100).rounded())) % usable space left."))
            }
        }
        if let dg = guardInfo {
            if dg.archiveGaps > 0 {
                out.append(HealthIssue(severity: .critical, text: "The standby is missing \(dg.archiveGaps) archived log\(dg.archiveGaps == 1 ? "" : "s") (an archive gap): it cannot catch up until they are shipped."))
            }
            for e in dg.destinationErrors { out.append(HealthIssue(severity: .critical, text: "Log shipping error: \(e)")) }
            if dg.isStandby, dg.recoveryProcess == nil {
                out.append(HealthIssue(severity: .warning, text: "No managed recovery process is running on this standby: redo is not being applied."))
            }
            for s in dg.stats where s.name.lowercased().hasSuffix("lag") {
                guard let sec = s.seconds, sec >= t.lagWarn else { continue }
                out.append(HealthIssue(severity: sec >= t.lagCritical ? .critical : .warning,
                                       text: "The \(s.name) is \(OracleHealth.duration(sec))."))
            }
        }
        return out.sorted { $0.severity > $1.severity }
    }
}

extension OracleDirect {
    struct StandbyReport: Sendable {
        let asm: [ASMDiskGroup]
        let guardInfo: DataGuardInfo?
        let notes: [String]          // what could not be read, with the grant to ask for
    }

    static func standbyReport(_ db: DirectDatabase, password: String) async throws -> StandbyReport {
        try await withConnection(db, password: password) { conn in
            var notes: [String] = []
            var asm: [ASMDiskGroup] = []
            do {
                asm = try await rows(conn, """
                SELECT name AS N, state AS ST, type AS TY, total_mb AS TOTAL, free_mb AS FREE, usable_file_mb AS USABLE,
                       required_mirror_free_mb AS REQ, offline_disks AS OFFLINE FROM v$asm_diskgroup ORDER BY name
                """).compactMap { r in
                    guard let n = try? r["N"].decode(String.self) else { return nil }
                    return ASMDiskGroup(name: n, state: ((try? r["ST"].decode(String.self)) ?? "UNKNOWN").trimmingCharacters(in: .whitespaces),
                                        redundancy: (try? r["TY"].decode(String.self)) ?? "",
                                        totalMB: (try? r["TOTAL"].decode(Int64.self)) ?? 0, freeMB: (try? r["FREE"].decode(Int64.self)) ?? 0,
                                        usableFileMB: (try? r["USABLE"].decode(Int64?.self)) ?? nil, requiredMirrorFreeMB: (try? r["REQ"].decode(Int64?.self)) ?? nil,
                                        offlineDisks: (try? r["OFFLINE"].decode(Int.self)) ?? 0)
                }
            } catch { if isMissingPrivilege(error) { notes.append("Cannot read v$asm_diskgroup. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;") } }

            var info: DataGuardInfo?
            do {
                let d = try await rows(conn, "SELECT database_role AS R, protection_mode AS PM, switchover_status AS SW FROM v$database").first
                if let d, let role = try? d["R"].decode(String.self) {
                    let stats: [DataGuardStat] = ((try? await rows(conn, "SELECT name AS N, value AS V FROM v$dataguard_stats WHERE name IN ('transport lag', 'apply lag', 'apply finish time')")) ?? [])
                        .compactMap { r in
                            guard let n = try? r["N"].decode(String.self) else { return nil }
                            return DataGuardStat(name: n, value: ((try? r["V"].decode(String?.self)) ?? nil) ?? "")
                        }
                    let mrp = (try? await rows(conn, "SELECT status AS S FROM v$managed_standby WHERE process LIKE 'MRP%'"))?.first.flatMap { try? $0["S"].decode(String.self) }
                    let gaps = (try? await rows(conn, "SELECT COUNT(*) AS N FROM v$archive_gap").first?["N"].decode(Int.self)) ?? 0
                    let errors = ((try? await rows(conn, "SELECT dest_name AS D, error AS E FROM v$archive_dest WHERE status = 'ERROR' AND error IS NOT NULL")) ?? []).compactMap { r -> String? in
                        guard let d = try? r["D"].decode(String.self), let e = try? r["E"].decode(String.self) else { return nil }
                        return "\(d): \(e.trimmingCharacters(in: .whitespacesAndNewlines))"
                    }
                    info = DataGuardInfo(role: role, protectionMode: (try? d["PM"].decode(String.self)) ?? "", switchoverStatus: (try? d["SW"].decode(String.self)) ?? "",
                                         stats: stats, recoveryProcess: mrp, archiveGaps: gaps, destinationErrors: errors)
                }
            } catch { if isMissingPrivilege(error) { notes.append("Cannot read v$database. Grant it: GRANT SELECT_CATALOG_ROLE TO <user>;") } }
            return StandbyReport(asm: asm, guardInfo: info, notes: notes)
        }
    }
}
