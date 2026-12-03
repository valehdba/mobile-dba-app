import Foundation
import PostgresNIO

// F33: the server's configuration (`pg_settings`) as a person wants to read it: what was changed from the default, what is waiting for a restart,
// what a setting means and how it may be changed. And a comparison of two databases, to see drift (primary against standby, staging against production).
// Read-only: nothing here changes a setting.
//
// The value used is `reset_val`, the value a new session gets, so this app's own session settings (the timeouts it sets on every connection) never
// show as "changed". Settings that may hold a secret (connection strings, commands that run on the server) are hidden until the user reveals them with
// Face ID, and are left out of comparisons.

struct PGSetting: Identifiable, Equatable, Sendable {
    let name: String
    let value: String?               // reset_val; nil: this user may not see it
    let unit: String?
    let category: String
    let shortDescription: String
    let extraDescription: String?
    let context: String              // internal, postmaster, sighup, superuser-backend, backend, superuser, user
    let vartype: String              // bool, enum, integer, real, string
    let source: String               // default, configuration file, database, user, environment variable, command line ...
    let minValue: String?
    let maxValue: String?
    let enumValues: [String]
    let bootValue: String?
    let sourceFile: String?
    let sourceLine: Int?
    let pendingRestart: Bool

    var id: String { name }

    /// Set to something other than what the server would use with no configuration at all.
    var changedFromDefault: Bool {
        guard let value, let bootValue else { return false }
        if source == "default" || source == "override" { return false }
        return PGSettingFormat.canonical(value, unit: unit, type: vartype) != PGSettingFormat.canonical(bootValue, unit: unit, type: vartype)
    }

    /// May hold a secret: shown only after the user asks for it.
    var isSensitive: Bool { PGSettingFormat.isSensitive(name) }

    /// "128MB", "5min", "on": the value the way postgresql.conf would write it.
    var display: String { value.map { PGSettingFormat.display($0, unit: unit) } ?? "not visible to this user" }
    var defaultDisplay: String { bootValue.map { PGSettingFormat.display($0, unit: unit) } ?? "?" }

    /// What it takes to change it, in words.
    var contextExplanation: String {
        switch context {
        case "internal": return "Fixed when the server was built or started: it cannot be changed."
        case "postmaster": return "Needs a restart of the server."
        case "sighup": return "Takes effect on a reload (no restart)."
        case "superuser-backend", "backend": return "Applies to new connections only."
        case "superuser": return "A superuser can change it for a session; the setting itself takes effect on a reload."
        case "user": return "Any user can change it for their own session."
        default: return context
        }
    }
}

enum PGSettingFormat {
    // MARK: units

    /// The size of one unit as pg_settings states it ("8kB" is 8 x kB), in bytes or in milliseconds, or nil when the unit is neither.
    private static func scale(_ unit: String) -> (factor: Double, isMemory: Bool)? {
        var digits = "", rest = unit
        while let c = rest.first, c.isNumber { digits.append(c); rest.removeFirst() }
        let n = Double(digits) ?? 1
        let memory: [String: Double] = ["B": 1, "kB": 1024, "MB": 1_048_576, "GB": 1_073_741_824, "TB": 1_099_511_627_776]
        let time: [String: Double] = ["us": 0.001, "ms": 1, "s": 1000, "min": 60_000, "h": 3_600_000, "d": 86_400_000]
        if let m = memory[rest] { return (n * m, true) }
        if let t = time[rest] { return (n * t, false) }
        return nil
    }

    /// The value in bytes (memory settings) or milliseconds (time settings); the plain number for the rest. nil when it is not a number.
    static func numeric(_ value: String, unit: String?) -> Double? {
        guard let v = Double(value.trimmingCharacters(in: .whitespaces)) else { return nil }
        if let unit, !unit.isEmpty, let s = scale(unit) { return v * s.factor }
        return v
    }

    /// The value as postgresql.conf would write it: 131072 in 8kB units is "1GB", 300000 ms is "5min".
    static func display(_ value: String, unit: String?) -> String {
        if let v = Double(value), v < 0 { return value }                    // -1 means "off" or "no limit": a unit would only mislead
        guard let unit, !unit.isEmpty, let s = scale(unit), let v = Double(value) else { return value + (unit.map { $0.isEmpty ? "" : " " + $0 } ?? "") }
        let base = v * s.factor
        if base == 0 { return "0" }
        let steps: [(String, Double)] = s.isMemory ? [("TB", 1_099_511_627_776), ("GB", 1_073_741_824), ("MB", 1_048_576), ("kB", 1024), ("B", 1)]
                                                   : [("d", 86_400_000), ("h", 3_600_000), ("min", 60_000), ("s", 1000), ("ms", 1), ("us", 0.001)]
        for (name, size) in steps where base >= size && base.truncatingRemainder(dividingBy: size) == 0 { return "\(Int(base / size))\(name)" }
        return value + " " + unit
    }

    /// One spelling per value, so "128MB" in one server and "131072" (8kB) in another compare equal.
    static func canonical(_ value: String, unit: String?, type: String) -> String {
        let v = value.trimmingCharacters(in: .whitespaces)
        if type == "bool" {
            switch v.lowercased() { case "on", "true", "yes", "1", "t": return "on"; case "off", "false", "no", "0", "f": return "off"; default: return v.lowercased() }
        }
        if let unit, !unit.isEmpty, let s = scale(unit), let n = Double(v) { return "\(s.isMemory ? "bytes" : "ms"):" + String(format: "%.3f", n * s.factor) }
        if type == "integer" || type == "real", let n = Double(v) { return String(format: "%.6f", n) }
        return v
    }

    // MARK: what is hidden and what differs on purpose

    static func isSensitive(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasSuffix("_command") || n.contains("conninfo") || n.contains("passphrase") || n.contains("password") || n.contains("secret")
    }

    /// Settings that are expected to differ between two servers that are meant to be alike: where things live and how to reach them.
    static let hostSpecific: Set<String> = [
        "data_directory", "config_file", "hba_file", "ident_file", "external_pid_file", "port", "listen_addresses", "unix_socket_directories",
        "unix_socket_group", "unix_socket_permissions", "cluster_name", "server_version", "server_version_num", "ssl_cert_file", "ssl_key_file",
        "ssl_ca_file", "ssl_crl_file", "ssl_crl_dir", "ssl_dh_params_file", "krb_server_keyfile", "log_directory", "stats_temp_directory",
        "application_name", "bonjour_name",
    ]
}

/// The comparison of two servers' configuration.
struct SettingsDiff: Equatable {
    struct Row: Equatable, Identifiable {
        enum Kind: Equatable { case different, onlyA, onlyB }
        let name: String
        let a: PGSetting?
        let b: PGSetting?
        let kind: Kind
        var id: String { name }
    }
    let rows: [Row]
    let same: Int                    // compared and equal (counted, not listed)
    let hiddenSensitive: Int         // left out: they may hold secrets
    let hostSpecific: Int            // left out: expected to differ
    let notChangedEither: Int        // left out by "only settings changed on at least one side"

    var different: [Row] { rows.filter { $0.kind == .different } }
    var onlyA: [Row] { rows.filter { $0.kind == .onlyA } }
    var onlyB: [Row] { rows.filter { $0.kind == .onlyB } }

    static func compare(_ a: [PGSetting], _ b: [PGSetting], onlyChanged: Bool = true, includeHostSpecific: Bool = false) -> SettingsDiff {
        let bByName = Dictionary(uniqueKeysWithValues: b.map { ($0.name, $0) })
        let aNames = Set(a.map(\.name))
        var rows: [Row] = [], same = 0, hidden = 0, host = 0, quiet = 0
        func considered(_ name: String) -> Bool {
            if PGSettingFormat.isSensitive(name) { hidden += 1; return false }
            if !includeHostSpecific, PGSettingFormat.hostSpecific.contains(name) { host += 1; return false }
            return true
        }
        for x in a.sorted(by: { $0.name < $1.name }) {
            guard considered(x.name) else { continue }
            guard let y = bByName[x.name] else {
                if onlyChanged, !x.changedFromDefault { quiet += 1 } else { rows.append(Row(name: x.name, a: x, b: nil, kind: .onlyA)) }
                continue
            }
            let va = x.value.map { PGSettingFormat.canonical($0, unit: x.unit, type: x.vartype) }
            let vb = y.value.map { PGSettingFormat.canonical($0, unit: y.unit, type: y.vartype) }
            if va == nil || vb == nil { continue }                       // not visible to this user on one side: nothing honest to say
            if va == vb { same += 1; continue }
            if onlyChanged, !x.changedFromDefault, !y.changedFromDefault { quiet += 1; continue }
            rows.append(Row(name: x.name, a: x, b: y, kind: .different))
        }
        for y in b.sorted(by: { $0.name < $1.name }) where !aNames.contains(y.name) {
            guard considered(y.name) else { continue }
            if onlyChanged, !y.changedFromDefault { quiet += 1 } else { rows.append(Row(name: y.name, a: nil, b: y, kind: .onlyB)) }
        }
        return SettingsDiff(rows: rows, same: same, hiddenSensitive: hidden, hostSpecific: host, notChangedEither: quiet)
    }
}

enum SettingsFilter: String, CaseIterable, Identifiable {
    case changed = "Changed", pending = "Restart pending", all = "All"
    var id: String { rawValue }

    static func apply(_ list: [PGSetting], _ filter: SettingsFilter, query: String) -> [PGSetting] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return list.filter { s in
            switch filter {
            case .changed: if !s.changedFromDefault { return false }
            case .pending: if !s.pendingRestart { return false }
            case .all: break
            }
            return q.isEmpty || s.name.localizedCaseInsensitiveContains(q) || s.shortDescription.localizedCaseInsensitiveContains(q)
        }.sorted { $0.name < $1.name }
    }
}

// MARK: - The query

extension PostgresDirect {
    static let settingsSQL = """
    SELECT name::text AS name, reset_val::text AS value, unit::text AS unit, category::text AS category, short_desc::text AS short_desc,
           extra_desc::text AS extra_desc, context::text AS context, vartype::text AS vartype, source::text AS source, min_val::text AS min_val,
           max_val::text AS max_val, enumvals::text[] AS enumvals, boot_val::text AS boot_val, sourcefile::text AS sourcefile, sourceline::int AS sourceline,
           pending_restart AS pending_restart
      FROM pg_settings ORDER BY name
    """

    static func settings(_ db: DirectDatabase, password: String) async throws -> [PGSetting] {
        try await withConnection(db, password: password) { conn in
            try await rows(conn, settingsSQL).compactMap { r in
                guard let name = try? r["name"].decode(String.self) else { return nil }
                func s(_ k: String) -> String? { ((try? r[k].decode(String?.self)) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
                return PGSetting(name: name, value: (try? r["value"].decode(String?.self)) ?? nil, unit: s("unit"), category: s("category") ?? "Other",
                                 shortDescription: s("short_desc") ?? "", extraDescription: s("extra_desc"), context: s("context") ?? "", vartype: s("vartype") ?? "string",
                                 source: s("source") ?? "", minValue: s("min_val"), maxValue: s("max_val"),
                                 enumValues: (try? r["enumvals"].decode([String]?.self)) ?? nil ?? [], bootValue: (try? r["boot_val"].decode(String?.self)) ?? nil,
                                 sourceFile: s("sourcefile"), sourceLine: (try? r["sourceline"].decode(Int?.self)) ?? nil,
                                 pendingRestart: (try? r["pending_restart"].decode(Bool.self)) ?? false)
            }
        }
    }
}
