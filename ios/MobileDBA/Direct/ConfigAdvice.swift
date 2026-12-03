import Foundation

// F59: advice on the configuration, from the settings alone (pg_settings, read in F33): the few settings that put data at risk, the ones that blind you to
// problems (slow queries, lock waits and checkpoints are not logged), the ones that let one forgotten session hold a database hostage, and installation
// defaults that were never tuned. Every line says what the setting is now, why it matters and what to set; the statement is shown to COPY, never run.
// It cannot know the machine (memory, disks, load), so it only says what is true for any server, and calls the rest a note.

enum AdviceLevel: Int, Comparable, Sendable {
    case note = 0, warning, critical
    static func < (a: AdviceLevel, b: AdviceLevel) -> Bool { a.rawValue < b.rawValue }
}

struct ConfigAdvice: Identifiable, Equatable, Sendable {
    let setting: String
    let level: AdviceLevel
    let current: String
    let text: String
    let statement: String           // to copy
    let needsRestart: Bool
    var id: String { setting }
}

enum ConfigAdvisor {
    static func advise(_ list: [PGSetting]) -> [ConfigAdvice] {
        let by = Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
        var out: [ConfigAdvice] = []
        func value(_ n: String) -> String? { by[n]?.value }
        func isOn(_ n: String) -> Bool? { value(n).map { ["on", "true", "yes", "1"].contains($0.lowercased()) } }
        func number(_ n: String) -> Double? { by[n].flatMap { s in s.value.flatMap { PGSettingFormat.numeric($0, unit: s.unit) } } }
        func add(_ n: String, _ level: AdviceLevel, _ text: String, set: String) {
            guard let s = by[n] else { return }
            let restart = s.context == "postmaster"
            let stmt = "ALTER SYSTEM SET \(n) = \(set);" + (restart ? "" : "\nSELECT pg_reload_conf();")
            out.append(ConfigAdvice(setting: n, level: level, current: s.display, text: text + (restart ? " (Needs a restart of the server.)" : ""), statement: stmt, needsRestart: restart))
        }

        if isOn("fsync") == false { add("fsync", .critical, "fsync is off: after a crash or a power loss the database can be corrupted beyond repair. Only for a throwaway database.", set: "on") }
        if isOn("full_page_writes") == false { add("full_page_writes", .critical, "full_page_writes is off: a crash during a write can leave torn pages that recovery cannot fix.", set: "on") }
        if isOn("autovacuum") == false { add("autovacuum", .critical, "autovacuum is off: dead rows pile up and the transaction IDs head for wraparound.", set: "on") }
        if isOn("track_counts") == false { add("track_counts", .critical, "track_counts is off: autovacuum has no statistics to work from.", set: "on") }
        if isOn("synchronous_commit") == false { add("synchronous_commit", .warning, "synchronous_commit is off: a crash loses the last moments of committed transactions (no corruption, but the application was told they were safe). Fine for data that can be redone.", set: "on") }
        if let t = number("idle_in_transaction_session_timeout"), t == 0 {
            add("idle_in_transaction_session_timeout", .warning, "No limit on a session idle in a transaction: one forgotten transaction holds back vacuum and holds locks until someone notices.", set: "'15min'")
        }
        if let t = number("log_min_duration_statement"), t < 0 {
            add("log_min_duration_statement", .warning, "Slow statements are not logged at all, so there is nothing to look at after the fact. Logging statements over one second is a common start.", set: "'1s'")
        }
        if isOn("log_lock_waits") == false { add("log_lock_waits", .note, "Lock waits are not logged: a statement that waited longer than deadlock_timeout for a lock leaves no trace.", set: "on") }
        if isOn("log_checkpoints") == false { add("log_checkpoints", .note, "Checkpoints are not logged: you cannot see how often they happen, how long they take or whether they are forced.", set: "on") }
        if let c = number("checkpoint_completion_target"), c < 0.9 {
            add("checkpoint_completion_target", .warning, "checkpoint_completion_target is \(String(format: "%.1f", c)): the checkpoint's writes are crowded into part of the interval. 0.9 spreads them out (it is the default from PostgreSQL 14).", set: "0.9")
        }
        if let sb = number("shared_buffers"), sb <= 134_217_728 {
            add("shared_buffers", .note, "shared_buffers is still the installation default (128MB). On a server with real memory a quarter of it is a usual starting point; this advice cannot see the machine, so check its memory first.", set: "'<about 25 % of the memory>'")
        }
        if isOn("track_io_timing") == false { add("track_io_timing", .note, "track_io_timing is off: read and write times are not collected (EXPLAIN (BUFFERS) and the I/O screen show nothing for them). It costs little on current hardware.", set: "on") }
        if let r = number("random_page_cost"), r >= 4 {
            add("random_page_cost", .note, "random_page_cost is \(String(format: "%g", r)), the value for spinning disks. On SSD or NVMe storage 1.1 is typical and makes the planner use indexes more.", set: "1.1")
        }
        if let m = number("max_connections"), m > 500 {
            add("max_connections", .note, "max_connections is \(Int(m)): every connection costs memory and a process. Past a few hundred a connection pooler (PgBouncer) usually serves better.", set: "200")
        }
        if value("archive_mode") == "off" {
            add("archive_mode", .note, "WAL archiving is off: backups can restore only to the moment they were taken, never to a point in time.", set: "on")
        }
        return out.sorted { ($0.level, $1.setting) > ($1.level, $0.setting) }
    }
}
