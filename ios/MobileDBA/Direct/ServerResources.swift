import Foundation

// F64: how the machine under the database is doing, over SSH: disk space per filesystem (a full disk is how most PostgreSQL servers die), load against the number
// of cores, memory and swap, uptime. One FIXED command (no part of it is typed) read through the database's SSH login after Face ID; it needs a Linux server for
// load and memory (disk works anywhere with `df -P`). The filesystem that holds the data directory is marked when the server tells the app where that is.
// Read-only.

struct FilesystemUse: Identifiable, Equatable, Sendable {
    let device: String
    let mount: String
    let totalKB: Int64
    let usedKB: Int64
    let availableKB: Int64
    var id: String { mount }
    var fraction: Double { totalKB > 0 ? min(1, max(0, Double(usedKB) / Double(usedKB + availableKB))) : 0 }     // as df's Use% counts it: used / (used + available)
}

struct ServerResources: Equatable, Sendable {
    var filesystems: [FilesystemUse] = []
    var load: (one: Double, five: Double, fifteen: Double)?
    var cores: Int?
    var memTotalKB: Int64?
    var memAvailableKB: Int64?
    var swapTotalKB: Int64?
    var swapFreeKB: Int64?
    var uptime: String?
    var dataDirectory: String?

    static func == (a: ServerResources, b: ServerResources) -> Bool {
        a.filesystems == b.filesystems && a.load?.one == b.load?.one && a.load?.five == b.load?.five && a.load?.fifteen == b.load?.fifteen && a.cores == b.cores
            && a.memTotalKB == b.memTotalKB && a.memAvailableKB == b.memAvailableKB && a.swapTotalKB == b.swapTotalKB && a.swapFreeKB == b.swapFreeKB && a.uptime == b.uptime && a.dataDirectory == b.dataDirectory
    }

    /// The filesystem the data directory lives on: the longest mount point that is a prefix of the path.
    var dataFilesystem: FilesystemUse? {
        guard let dir = dataDirectory else { return nil }
        return filesystems.filter { fs in fs.mount == "/" || dir == fs.mount || dir.hasPrefix(fs.mount + "/") }.max { $0.mount.count < $1.mount.count }
    }
}

enum ServerResourceRules {
    /// The one command. Every part is a constant; `@@name` lines separate its outputs.
    static let command = "export LC_ALL=C; df -P -k 2>/dev/null; echo '@@loadavg'; cat /proc/loadavg 2>/dev/null; echo '@@nproc'; nproc 2>/dev/null; echo '@@meminfo'; "
        + "grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree):' /proc/meminfo 2>/dev/null; echo '@@uptime'; uptime 2>/dev/null"

    private static let skipDevices = ["tmpfs", "devtmpfs", "udev", "overlay", "shm", "none", "squashfs", "efivarfs", "cgroup", "map ", "devfs", "/dev/loop", "/dev/ram", "/dev/sr"]          // images and loop devices are read-only and always full
    private static let skipMounts = ["/dev", "/sys", "/proc", "/run", "/snap", "/System/Volumes/VM", "/System/Volumes/Preboot", "/System/Volumes/Update", "/System/Volumes/xarts", "/System/Volumes/iSCPreboot", "/System/Volumes/Hardware", "/private/var/run", "/Library/Developer/CoreSimulator", "/Volumes/Simulator"]

    static func parse(_ output: String, dataDirectory: String? = nil) -> ServerResources {
        var r = ServerResources(); r.dataDirectory = dataDirectory
        var section = "df"
        var rest: [String: [String]] = [:]
        for raw in output.replacingOccurrences(of: "\r", with: "").split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            if line.hasPrefix("@@") { section = String(line.dropFirst(2)); continue }
            if section == "df" { if let fs = filesystem(line) { r.filesystems.append(fs) } } else { rest[section, default: []].append(line) }
        }
        if let l = rest["loadavg"]?.first { let p = l.split(separator: " "); if p.count >= 3, let a = Double(p[0]), let b = Double(p[1]), let c = Double(p[2]) { r.load = (a, b, c) } }
        if let n = rest["nproc"]?.first.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), n > 0 { r.cores = n }
        for l in rest["meminfo"] ?? [] {
            let p = l.split(whereSeparator: { $0 == " " || $0 == ":" }).map(String.init)
            guard p.count >= 2, let kb = Int64(p[1]) else { continue }
            switch p[0] { case "MemTotal": r.memTotalKB = kb; case "MemAvailable": r.memAvailableKB = kb; case "SwapTotal": r.swapTotalKB = kb; case "SwapFree": r.swapFreeKB = kb; default: break }
        }
        r.uptime = rest["uptime"]?.first?.trimmingCharacters(in: .whitespaces)
        // a dedupe: the same device mounted twice (bind mounts) is listed once, by its shortest mount point
        var seen: [String: FilesystemUse] = [:]
        for fs in r.filesystems where seen[fs.device + "|\(fs.totalKB)|\(fs.usedKB)"] == nil || fs.mount.count < seen[fs.device + "|\(fs.totalKB)|\(fs.usedKB)"]!.mount.count { seen[fs.device + "|\(fs.totalKB)|\(fs.usedKB)"] = fs }
        r.filesystems = seen.values.sorted { $0.fraction != $1.fraction ? $0.fraction > $1.fraction : $0.mount < $1.mount }
        return r
    }

    /// "/dev/sda1 61255492 22340000 35774000 39% /" (df -P -k). A mount point may have spaces: everything after the fifth column.
    static func filesystem(_ line: String) -> FilesystemUse? {
        let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 6, parts[4].hasSuffix("%"), let total = Int64(parts[1]), let used = Int64(parts[2]), let avail = Int64(parts[3]) else { return nil }
        let dev = parts[0], mount = parts[5].trimmingCharacters(in: .whitespaces)
        if total <= 0 || skipDevices.contains(where: { dev.hasPrefix($0) }) || skipMounts.contains(where: { mount == $0 || mount.hasPrefix($0 + "/") }) { return nil }
        return FilesystemUse(device: dev, mount: mount, totalKB: total, usedKB: used, availableKB: avail)
    }

    /// What needs attention, worst first. Pure.
    static func findings(_ r: ServerResources) -> [HealthIssue] {
        var out: [HealthIssue] = []
        for fs in r.filesystems {
            let pct = Int((fs.fraction * 100).rounded())
            guard pct >= 85 else { continue }
            let isData = r.dataFilesystem?.mount == fs.mount
            let left = formatBytes(fs.availableKB * 1024)
            out.append(HealthIssue(severity: pct >= 95 ? .critical : .warning,
                                   text: "\(fs.mount) is \(pct) % full (\(left) free)" + (isData ? ": it holds the data directory, and PostgreSQL stops when it fills up." : ".")))
        }
        if let load = r.load, let cores = r.cores, cores > 0 {
            let per = load.five / Double(cores)
            if per >= 3 { out.append(HealthIssue(severity: .critical, text: "Load is \(String(format: "%.1f", load.five)) on \(cores) core\(cores == 1 ? "" : "s") (5 minutes): about \(String(format: "%.1f", per)) runnable processes per core.")) }
            else if per >= 1.5 { out.append(HealthIssue(severity: .warning, text: "Load is \(String(format: "%.1f", load.five)) on \(cores) core\(cores == 1 ? "" : "s") (5 minutes): more work than cores to do it.")) }
        }
        if let total = r.memTotalKB, let avail = r.memAvailableKB, total > 0 {
            let freePct = Double(avail) / Double(total) * 100
            if freePct < 5 { out.append(HealthIssue(severity: .critical, text: "Only \(String(format: "%.0f", freePct)) % of the memory is available (\(formatBytes(avail * 1024)) of \(formatBytes(total * 1024))): the kernel may start killing processes, PostgreSQL's first.")) }
            else if freePct < 10 { out.append(HealthIssue(severity: .warning, text: "Only \(String(format: "%.0f", freePct)) % of the memory is available (\(formatBytes(avail * 1024)) of \(formatBytes(total * 1024))).")) }
        }
        if let st = r.swapTotalKB, let sf = r.swapFreeKB, st > 0, Double(st - sf) / Double(st) >= 0.5 {
            out.append(HealthIssue(severity: .warning, text: "Swap is \(Int((Double(st - sf) / Double(st) * 100).rounded())) % used: the server is short of memory and slows down when it pages."))
        }
        return out.sorted { $0.severity > $1.severity }
    }
}
