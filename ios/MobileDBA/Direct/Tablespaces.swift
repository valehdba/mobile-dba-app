import Foundation

// Oracle tablespace usage and the storage changes (grow a datafile, add a datafile). Pure logic, no database access:
// the queries are in OracleStorage.swift, the screens in Views/TablespacesView.swift.

struct DataFileInfo: Identifiable, Hashable, Sendable {
    let id: Int                 // FILE_ID
    let name: String            // full path (or +DISKGROUP/... for ASM / OMF)
    let isTemp: Bool
    let bytes: Int64
    let maxBytes: Int64         // what it can grow to; equals `bytes` when autoextend is off
    let autoextend: Bool
    let nextBytes: Int64        // autoextend increment
    let freeBytes: Int64
    let status: String

    var usedBytes: Int64 { max(0, bytes - freeBytes) }
    var growableTo: Int64 { autoextend ? max(maxBytes, bytes) : bytes }
}

struct TablespaceInfo: Identifiable, Hashable, Sendable {
    let name: String
    let contents: String        // PERMANENT, UNDO or TEMPORARY
    let status: String
    let blockSize: Int
    let bigfile: Bool
    let allocatedBytes: Int64   // what the datafiles occupy now
    let maxBytes: Int64         // what they could grow to with autoextend
    let freeBytes: Int64        // free inside the allocated space

    var id: String { name }
    var isTemp: Bool { contents == "TEMPORARY" }
    var usedBytes: Int64 { max(0, allocatedBytes - freeBytes) }
    var growthBytes: Int64 { max(0, maxBytes - allocatedBytes) }     // autoextend headroom that is not allocated yet
    var capacityBytes: Int64 { max(maxBytes, allocatedBytes) }

    /// Used share of everything the tablespace may ever hold (autoextend headroom counts as available).
    var usedFractionOfCapacity: Double { capacityBytes > 0 ? Double(usedBytes) / Double(capacityBytes) : 0 }
    var usedFractionOfAllocated: Double { allocatedBytes > 0 ? Double(usedBytes) / Double(allocatedBytes) : 0 }

    /// Fixed thresholds on the used share of capacity, like the replication ones: >= 85 % warning, >= 95 % critical.
    var severity: Severity {
        let p = usedFractionOfCapacity
        return p >= 0.95 ? .critical : (p >= 0.85 ? .warning : .ok)
    }

    /// Read-only tablespaces and offline ones cannot take new extents; they are not a "full" problem.
    var isWritable: Bool { status == "ONLINE" }
}

enum Tablespaces {
    /// Fullest first, so the one that needs attention is on top.
    static func ranked(_ list: [TablespaceInfo]) -> [TablespaceInfo] {
        list.sorted { a, b in
            if a.severity != b.severity { return a.severity > b.severity }
            if a.usedFractionOfCapacity != b.usedFractionOfCapacity { return a.usedFractionOfCapacity > b.usedFractionOfCapacity }
            return a.name < b.name
        }
    }

    /// Binary units up to TiB, spelled "1.5 GiB".
    static func format(_ n: Int64) -> String {
        var v = Double(n)
        for unit in ["B", "KiB", "MiB", "GiB"] {
            if abs(v) < 1024 { return unit == "B" ? "\(Int(v)) B" : String(format: "%.1f %@", v, unit) }
            v /= 1024
        }
        return String(format: "%.2f TiB", v)
    }
}

// MARK: - the SQL for a storage change

/// A validated DDL statement, built only by `StorageScript`, so it can be read and copied before it runs.
struct StorageChange: Equatable, Sendable {
    let sql: String            // without the trailing semicolon: this is exactly what is executed
    let summary: String
    var script: String { sql + ";" }   // for display and copying
    fileprivate init(sql: String, summary: String) { self.sql = sql; self.summary = summary }

    /// Defence in depth for the executor: only the two statement shapes this feature builds.
    var isWellFormed: Bool {
        guard !sql.contains(";"), !sql.contains("\n") else { return false }
        return sql.hasPrefix("ALTER DATABASE DATAFILE '") || sql.hasPrefix("ALTER DATABASE TEMPFILE '")
            || sql.hasPrefix("ALTER TABLESPACE \"")
    }
}

enum StorageScript {
    /// Largest size accepted (in MiB): 128 TiB, above any Oracle limit, so a typo cannot overflow.
    static let maxMiB = 134_217_728

    private static let identifierChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_$#")
    private static let pathChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_$#.-/\\+:@")

    /// Tablespace names come from the database; anything outside plain identifier characters is refused rather than quoted around.
    static func identifier(_ name: String) throws -> String {
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(identifierChars.contains) else {
            throw BackendError.invalid("The tablespace name \"\(name)\" has characters this screen does not handle. Run the statement in a SQL client.")
        }
        return "\"\(name)\""
    }

    private static func quotedPath(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "''") + "'" }

    private static func checkMiB(_ value: Int, _ what: String) throws {
        guard (1 ... maxMiB).contains(value) else { throw BackendError.invalid("\(what) must be between 1 and \(maxMiB) MiB.") }
    }

    /// Grow an existing datafile (or tempfile). Only growing is offered: shrinking can fail on data past the new end.
    static func resize(file: DataFileInfo, toMiB newMiB: Int) throws -> StorageChange {
        try checkMiB(newMiB, "The new size")
        let current = file.bytes / 1_048_576
        guard Int64(newMiB) > current else {
            throw BackendError.invalid("The new size must be larger than the current \(current) MiB.")
        }
        let kind = file.isTemp ? "TEMPFILE" : "DATAFILE"
        return StorageChange(sql: "ALTER DATABASE \(kind) \(quotedPath(file.name)) RESIZE \(newMiB)M",
                             summary: "Resize \(file.name) from \(current) MiB to \(newMiB) MiB")
    }

    /// Add a datafile (or tempfile). A blank `path` leaves the name to Oracle (Oracle Managed Files / ASM).
    static func addFile(to ts: TablespaceInfo, path: String?, sizeMiB: Int, autoextend: Bool, nextMiB: Int, maxMiB limit: Int?) throws -> StorageChange {
        if ts.bigfile { throw BackendError.invalid("A bigfile tablespace has exactly one datafile: grow it instead.") }
        try checkMiB(sizeMiB, "The size")
        var sql = "ALTER TABLESPACE \(try identifier(ts.name)) ADD \(ts.isTemp ? "TEMPFILE" : "DATAFILE")"
        let trimmed = path?.trimmingCharacters(in: .whitespaces) ?? ""
        if !trimmed.isEmpty {
            guard trimmed.unicodeScalars.allSatisfy(pathChars.contains) else {
                throw BackendError.invalid("The file name may only contain letters, digits and _ $ # . - / \\ + : @")
            }
            sql += " \(quotedPath(trimmed))"
        }
        sql += " SIZE \(sizeMiB)M"
        if autoextend {
            try checkMiB(nextMiB, "The autoextend step")
            sql += " AUTOEXTEND ON NEXT \(nextMiB)M"
            if let limit {
                try checkMiB(limit, "The maximum size")
                guard limit >= sizeMiB else { throw BackendError.invalid("The maximum size cannot be below the initial size.") }
                sql += " MAXSIZE \(limit)M"
            } else {
                sql += " MAXSIZE UNLIMITED"
            }
        }
        return StorageChange(sql: sql, summary: "Add a \(sizeMiB) MiB file to \(ts.name)")
    }

    /// A starting point for the file name: the directory of an existing file and the next free number, e.g. `/u01/users01.dbf` -> `/u01/users02.dbf`.
    static func suggestedPath(for ts: TablespaceInfo, existing files: [DataFileInfo]) -> String {
        guard let sample = files.map(\.name).sorted().last else { return "" }
        if sample.hasPrefix("+") { return "" }  // ASM / OMF: leave it to Oracle
        let sep: Character = sample.contains("\\") ? "\\" : "/"
        let dir = sample.split(separator: sep, omittingEmptySubsequences: false).dropLast().joined(separator: String(sep))
        let ext = (sample as NSString).pathExtension.isEmpty ? "dbf" : (sample as NSString).pathExtension
        let existing = Set(files.map { $0.name.lowercased() })
        for n in 1 ... 99 {
            let candidate = "\(dir)\(sep)\(ts.name.lowercased())\(String(format: "%02d", n)).\(ext)"
            if !existing.contains(candidate.lowercased()) { return candidate }
        }
        return ""
    }
}
