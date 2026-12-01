import Foundation

/// The databases the user added in Settings. Their passwords are in the Keychain, never here or in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    @Published private(set) var databases: [DirectDatabase] = []

    init() {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "resetDirectDatabases") {  // UI tests: start from no saved databases
            for db in Self.loadDatabases() { Keychain.delete(db.keychainAccount) }
            UserDefaults.standard.removeObject(forKey: Self.databasesKey)
        }
        #endif
        databases = Self.loadDatabases()
    }

    private static let databasesKey = "directDatabases"

    private static func loadDatabases() -> [DirectDatabase] {
        guard let data = UserDefaults.standard.data(forKey: databasesKey),
              let list = try? JSONDecoder().decode([DirectDatabase].self, from: data) else { return [] }
        return list
    }

    private func persistDatabases() {
        if let data = try? JSONEncoder().encode(databases) { UserDefaults.standard.set(data, forKey: Self.databasesKey) }
    }

    func password(for db: DirectDatabase) -> String { Keychain.get(db.keychainAccount) ?? "" }

    /// Adds or updates a database. The password goes to the Keychain; everything else to UserDefaults.
    func save(_ db: DirectDatabase, password: String) {
        Keychain.set(password, for: db.keychainAccount)
        if let i = databases.firstIndex(where: { $0.id == db.id }) { databases[i] = db } else { databases.append(db) }
        persistDatabases()
    }

    func delete(_ db: DirectDatabase) {
        Keychain.delete(db.keychainAccount)
        databases.removeAll { $0.id == db.id }
        persistDatabases()
    }

    func database(for target: Target) -> DirectDatabase? { databases.first(where: { $0.targetId == target.id }) }

    /// Where the data for this database comes from: straight from it, over the network.
    func backend(for target: Target) -> Backend {
        guard let db = databases.first(where: { $0.targetId == target.id }) else { return MissingBackend() }
        return DirectBackend(db: db, password: password(for: db))
    }
}

/// A database that was deleted while its screen was still open.
struct MissingBackend: Backend {
    private var gone: Error { BackendError.invalid("This database was removed. Go back and pick another.") }
    func sessions(minSeconds: Int) async throws -> [DBSession] { throw gone }
    func longRunning(minSeconds: Int) async throws -> [DBSession] { throw gone }
    func blocking() async throws -> [DBSession] { throw gone }
    func lockTree() async throws -> [LockNode] { throw gone }
    func waitEvents(samples: Int, intervalMs: Int) async throws -> WaitSummary { throw gone }
    func replication() async throws -> ReplicationStatus { throw gone }
    func topSql(order: SqlOrder, limit: Int) async throws -> TopSql { throw gone }
    func kill(sessionID: String, mode: KillMode, dryRun: Bool) async throws -> KillResult { throw gone }
    func tablespaces() async throws -> [TablespaceInfo] { throw gone }
    func datafiles(tablespace: String) async throws -> [DataFileInfo] { throw gone }
    func changeStorage(_ change: StorageChange) async throws -> String { throw gone }
    func health() async throws -> InstanceHealth { throw gone }
    func alertLog(hours: Int) async throws -> AlertLog { throw gone }
    func backupJobs() async throws -> [BackupJob] { throw gone }
    func longOperations() async throws -> [LongOperation] { throw gone }
    func accountIssues() async throws -> [AccountIssue] { throw gone }
    func logFiles() async throws -> [LogFile] { throw gone }
    func logTail(file: String, lines: Int) async throws -> LogChunk { throw gone }
    func logFollow(file: String, after: LogCursor, tailLines: Int) async throws -> LogChunk { throw gone }
    func logSearch(file: String, query: String, limit: Int) async throws -> LogSearchResult { throw gone }
    func status() async -> DatabaseStatus { DatabaseStatus(kind: .unreachable("This database was removed."), checkedAt: Date()) }
    func postgresHealth() async throws -> PostgresFullHealth { throw gone }
}
