import Foundation

/// The exact SQL a cancel / terminate runs, so it can be read and copied before (and after) it is executed.
/// Mirrors what the gateway and the direct drivers execute: keep them in step (`KillScriptTests` checks the shapes).
enum KillScript {
    struct Script: Equatable {
        let sql: String
        let note: String?
    }

    /// nil when the session id is not in the shape the engine uses (nothing would be run either).
    static func make(kind: DBKind, mode: KillMode, sessionID: String) -> Script? {
        switch kind {
        case .postgres:
            guard let pid = Int(sessionID), pid > 0 else { return nil }
            let fn = mode == .cancel ? "pg_cancel_backend" : "pg_terminate_backend"
            let note = mode == .cancel ? "Cancels the running query; the connection stays open."
                                       : "Closes the connection; any open transaction is rolled back."
            return Script(sql: "SELECT \(fn)(\(pid));", note: note)
        case .oracle:
            let parts = sessionID.split(separator: ",")
            guard parts.count == 2, let sid = Int(parts[0]), let serial = Int(parts[1]) else { return nil }
            // Oracle has no per-statement cancel through SQL here: both modes end the session.
            return Script(sql: "ALTER SYSTEM KILL SESSION '\(sid),\(serial)' IMMEDIATE;",
                          note: "Oracle has no per-statement cancel through SQL: both modes end the session.")
        }
    }
}
