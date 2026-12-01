import Foundation
import NIOCore
import NIOSSL
import OracleNIO
import PostgresNIO

/// What the screens need from a database, wherever the data comes from: the gateway (APIClient) or straight from the database
/// over the network (the Direct* drivers). The views only know this protocol.
protocol Backend: Sendable {
    func sessions(minSeconds: Int) async throws -> [DBSession]
    func longRunning(minSeconds: Int) async throws -> [DBSession]
    func blocking() async throws -> [DBSession]
    func lockTree() async throws -> [LockNode]
    func waitEvents(samples: Int, intervalMs: Int) async throws -> WaitSummary
    func replication() async throws -> ReplicationStatus
    func topSql(order: SqlOrder, limit: Int) async throws -> TopSql
    func killChallenge(sessionID: String, mode: KillMode) async throws -> KillChallenge
    func kill(sessionID: String, mode: KillMode, dryRun: Bool, proof: KillProof?) async throws -> KillResult
}

/// Through the gateway: the existing REST client, bound to one target.
struct GatewayBackend: Backend {
    let client: APIClient
    let targetId: String

    func sessions(minSeconds: Int) async throws -> [DBSession] { try await client.sessions(target: targetId, minSeconds: minSeconds) }
    func longRunning(minSeconds: Int) async throws -> [DBSession] { try await client.longRunning(target: targetId, minSeconds: minSeconds) }
    func blocking() async throws -> [DBSession] { try await client.blocking(target: targetId) }
    func lockTree() async throws -> [LockNode] { try await client.lockTree(target: targetId) }
    func waitEvents(samples: Int, intervalMs: Int) async throws -> WaitSummary {
        try await client.waitEvents(target: targetId, samples: samples, intervalMs: intervalMs)
    }
    func replication() async throws -> ReplicationStatus { try await client.replication(target: targetId) }
    func topSql(order: SqlOrder, limit: Int) async throws -> TopSql { try await client.topSql(target: targetId, orderBy: order, limit: limit) }
    func killChallenge(sessionID: String, mode: KillMode) async throws -> KillChallenge {
        try await client.killChallenge(target: targetId, sessionID: sessionID, mode: mode)
    }
    func kill(sessionID: String, mode: KillMode, dryRun: Bool, proof: KillProof?) async throws -> KillResult {
        try await client.kill(target: targetId, sessionID: sessionID, mode: mode, dryRun: dryRun, proof: proof)
    }
}

/// Straight from the phone to the database. Each call opens a short-lived connection (sessions are cheap to list and this keeps
/// nothing open in the background). There is no server here, so no push alerts, audit log or server-enforced kill approval:
/// the Face ID gate before a kill is client-side only.
struct DirectBackend: Backend {
    let db: DirectDatabase
    let password: String

    private func fetchSessions() async throws -> [DBSession] {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.sessions(self.db, password: self.password)
                                      : try await OracleDirect.sessions(self.db, password: self.password)
        }
    }

    func sessions(minSeconds: Int) async throws -> [DBSession] {
        let rows = try await fetchSessions().filter { ($0.durationSeconds ?? 0) >= Double(minSeconds) }
        return stableSorted(rows) { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
    }
    func longRunning(minSeconds: Int) async throws -> [DBSession] { Analysis.filterLongRunning(try await fetchSessions(), minSeconds: Double(minSeconds)) }
    func blocking() async throws -> [DBSession] { Analysis.filterBlocking(try await fetchSessions()) }
    func lockTree() async throws -> [LockNode] { Analysis.buildLockTree(try await fetchSessions()) }

    func waitEvents(samples: Int, intervalMs: Int) async throws -> WaitSummary {
        guard db.kind == .postgres else { throw BackendError.unsupported("Wait events are only available for PostgreSQL.") }
        return try await guarded(seconds: 40) { try await PostgresDirect.waitSummary(self.db, password: self.password, samples: samples, intervalMs: intervalMs) }
    }

    func replication() async throws -> ReplicationStatus {
        guard db.kind == .postgres else { throw BackendError.unsupported("Replication status is only available for PostgreSQL.") }
        return try await guarded { try await PostgresDirect.replication(self.db, password: self.password) }
    }

    func topSql(order: SqlOrder, limit: Int) async throws -> TopSql {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.topSql(self.db, password: self.password, order: order, limit: limit)
                                      : try await OracleDirect.topSql(self.db, password: self.password, order: order, limit: limit)
        }
    }

    func killChallenge(sessionID: String, mode: KillMode) async throws -> KillChallenge {
        throw BackendError.unsupported("Signed kill approval needs the gateway.")
    }

    func kill(sessionID: String, mode: KillMode, dryRun: Bool, proof: KillProof?) async throws -> KillResult {
        guard db.allowKill else {
            throw BackendError.unsupported("Cancel / terminate is turned off for this database. Turn on \"Allow cancel / terminate sessions\" in its settings.")
        }
        guard let session = try await fetchSessions().first(where: { $0.id == sessionID }) else {
            throw BackendError.invalid("That session is gone (it may already have ended).")
        }
        if dryRun { return KillResult(dryRun: true, executed: false, mode: mode.rawValue, session: session, message: "dry run: nothing was changed") }
        let message = try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.kill(self.db, password: self.password, sessionID: sessionID, mode: mode)
                                      : try await OracleDirect.kill(self.db, password: self.password, sessionID: sessionID)
        }
        return KillResult(dryRun: false, executed: true, mode: mode.rawValue, session: session, message: message)
    }

    /// For the "Test connection" button: what the role can and cannot do.
    func test() async throws -> String {
        try await guarded {
            self.db.kind == .postgres ? try await PostgresDirect.test(self.db, password: self.password)
                                      : try await OracleDirect.test(self.db, password: self.password)
        }
    }

    /// Runs `op` with a time limit, and turns driver errors into messages a person can act on.
    private func guarded<T: Sendable>(seconds: Double = 30, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        do { return try await withTimeout(seconds, op) } catch { throw DirectErrors.wrap(error) }
    }
}

func withTimeout<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw BackendError.timeout(seconds)
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}

/// Driver errors say things like "PSQLError error 1"; this says what is wrong.
enum DirectErrors {
    static func wrap(_ error: Error) -> Error {
        if error is BackendError || error is CancellationError { return error }
        return BackendError.invalid(describe(error))
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? PSQLError {
            if let message = e.serverInfo?[.message] {
                var text = "PostgreSQL says: \(message)"
                if let hint = e.serverInfo?[.hint] { text += " (\(hint))" }
                return text
            }
            return "PostgreSQL connection problem (\(e.code))" + underlyingText(e.underlying) + hint(for: e.underlying, tlsCode: e.code.description)
        }
        if let e = error as? OracleSQLError {
            if let message = e.serverInfo?.message {
                var text = "Oracle says: \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
                if e.serverInfo?.number == 28009 { text += "\nSYS must connect as SYSDBA or SYSOPER: set \"Connect as\" in the database settings." }
                if e.serverInfo?.number == 1017 { text += "\nIf this is SYS (or another administrative account), also check \"Connect as\"." }
                return text
            }
            return "Oracle connection problem (\(e.code))" + underlyingText(e.underlying) + hint(for: e.underlying, tlsCode: e.code.description)
        }
        return String(describing: error)
    }

    private static func underlyingText(_ error: Error?) -> String {
        guard let error else { return "" }
        let text = (error as? NIOConnectionError).map { "\($0)" } ?? String(describing: error)
        return ": \(text.prefix(200))"
    }

    private static func hint(for underlying: Error?, tlsCode: String) -> String {
        let text = [String(describing: underlying as Any), tlsCode].joined(separator: " ").lowercased()
        if text.contains("refused") { return "\nNothing is listening on that host and port (or a firewall refuses it)." }
        if text.contains("timeout") || text.contains("timedout") || text.contains("unreachable") {
            return "\nThe host did not answer. Is this phone on the same network or VPN as the database?"
        }
        if text.contains("ssl") || text.contains("tls") || text.contains("certificate") {
            return "\nTLS problem: check the TLS setting (try \"On (don't verify)\" for a self-signed certificate, or turn TLS off if the server has none)."
        }
        return ""
    }
}
