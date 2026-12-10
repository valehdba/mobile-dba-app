import Foundation

/// The databases the user added in Settings, and how they are grouped. Their passwords are in the Keychain, never here or in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    @Published private(set) var databases: [DirectDatabase] = []
    @Published private(set) var groupOrder: [String] = []     // the order the user gave the groups; new groups follow alphabetically
    @Published private(set) var collapsedGroups: [String] = []   // groups folded on the home list ("" is Ungrouped)

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        #if DEBUG
        if defaults.bool(forKey: "resetDirectDatabases") {  // UI tests: start from no saved databases
            for db in Self.loadDatabases(defaults) { Keychain.delete(db.keychainAccount); Keychain.delete(db.sshKeychainAccount); Keychain.delete(db.sshKeyKeychainAccount) }
            defaults.removeObject(forKey: Self.knownHostsKey)
            defaults.removeObject(forKey: Self.databasesKey)
            defaults.removeObject(forKey: Self.groupOrderKey)
            defaults.removeObject(forKey: Self.collapsedKey)
        }
        #endif
        databases = Self.loadDatabases(defaults)
        groupOrder = defaults.stringArray(forKey: Self.groupOrderKey) ?? []
        collapsedGroups = defaults.stringArray(forKey: Self.collapsedKey) ?? []
    }

    private static let databasesKey = "directDatabases"
    private static let groupOrderKey = "databaseGroupOrder"
    private static let knownHostsKey = "sshKnownHosts"
    private static let collapsedKey = "collapsedDatabaseGroups"

    private static func loadDatabases(_ defaults: UserDefaults) -> [DirectDatabase] {
        guard let data = defaults.data(forKey: databasesKey),
              let list = try? JSONDecoder().decode([DirectDatabase].self, from: data) else { return [] }
        return list
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(databases) { defaults.set(data, forKey: Self.databasesKey) }
        groupOrder = DatabaseGrouping.pruned(groupOrder, databases)
        defaults.set(groupOrder, forKey: Self.groupOrderKey)
        let live = Set(databases.map { $0.group })       // a folded group nobody is in any more is forgotten
        collapsedGroups = collapsedGroups.filter { name in live.contains { DatabaseGrouping.same($0, name) } }
        defaults.set(collapsedGroups, forKey: Self.collapsedKey)
    }

    func password(for db: DirectDatabase) -> String { Keychain.get(db.keychainAccount) ?? "" }
    func sshPassword(for db: DirectDatabase) -> String { Keychain.get(db.sshKeychainAccount) ?? "" }
    func sshKey(for db: DirectDatabase) -> String { Keychain.get(db.sshKeyKeychainAccount) ?? "" }

    // MARK: databases

    /// Adds or updates a database. The password goes to the Keychain; everything else to UserDefaults.
    func save(_ db: DirectDatabase, password: String, sshPassword: String = "", sshKey: String = "") {
        var db = db
        db.group = DatabaseGrouping.canonical(db.group, existing: databases.filter { $0.id != db.id }.map(\.group).filter { !$0.isEmpty })
        Keychain.set(password, for: db.keychainAccount, afterFirstUnlock: AlertPrefs.enabled(defaults))
        if db.ssh.enabled && !db.ssh.useKey { Keychain.set(sshPassword, for: db.sshKeychainAccount) } else { Keychain.delete(db.sshKeychainAccount) }
        if db.ssh.enabled && db.ssh.useKey { Keychain.set(sshKey, for: db.sshKeyKeychainAccount) } else { Keychain.delete(db.sshKeyKeychainAccount) }
        if let i = databases.firstIndex(where: { $0.id == db.id }) { databases[i] = db } else { databases.append(db) }
        persist()
    }

    /// Alerts (F18) check the databases in the background, when the phone may be locked, so the database passwords must be readable then.
    /// That is a weaker Keychain setting, so it applies only while alerts are on and is put back when they are switched off.
    func applyAlertKeychainClass(enabled: Bool) {
        for db in databases {
            if let pw = Keychain.get(db.keychainAccount) { Keychain.set(pw, for: db.keychainAccount, afterFirstUnlock: enabled) }
        }
    }

    func delete(_ db: DirectDatabase) {
        Keychain.delete(db.keychainAccount)
        Keychain.delete(db.sshKeychainAccount)
        Keychain.delete(db.sshKeyKeychainAccount)
        HistoryStore.shared.remove(db.id)          // F21: its history goes with it
        QuerySnapshotStore.shared.remove(db.id)    // F44: so do its query snapshots
        ConfigHistoryStore.shared.remove(db.id)    // F63: and its configuration history
        databases.removeAll { $0.id == db.id }
        persist()
    }

    // MARK: SSH host keys (trust on first use)

    private var knownHosts: [String: String] {
        get { (defaults.dictionary(forKey: Self.knownHostsKey) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Self.knownHostsKey) }
    }
    func trustedFingerprint(host: String, port: Int) -> String? { knownHosts[SSHHostKeys.key(host: host, port: port)] }
    func trustHostKey(host: String, port: Int, fingerprint: String) { knownHosts[SSHHostKeys.key(host: host, port: port)] = fingerprint }
    func forgetHostKey(host: String, port: Int) { knownHosts[SSHHostKeys.key(host: host, port: port)] = nil }

    // MARK: groups

    /// Groups in display order, databases inside sorted by name; the ones without a group last.
    var groups: [DatabaseGroup] { DatabaseGrouping.groups(databases, order: groupOrder) }
    /// The names of the groups in use, in display order (for menus and the management screen).
    var groupNames: [String] { DatabaseGrouping.names(databases, order: groupOrder) }

    /// Renames a group; if the new name is already a group, the two are merged.
    func renameGroup(from old: String, to new: String) {
        let target = DatabaseGrouping.normalize(new)
        guard !target.isEmpty, target != old else { return }       // nothing typed, or the same name
        let before = groupNames
        let wasCollapsed = isCollapsed(old)
        databases = DatabaseGrouping.renamed(databases, from: old, to: target)
        let renamed = databases.first(where: { DatabaseGrouping.same($0.group, target) })?.group ?? target
        groupOrder = before.map { DatabaseGrouping.same($0, old) ? renamed : $0 }      // the renamed group keeps its place
        collapsedGroups.removeAll { DatabaseGrouping.same($0, old) }
        if wasCollapsed { collapsedGroups.append(renamed) }                              // and stays folded
        persist()
    }

    /// The databases of a deleted group are kept, without a group.
    func deleteGroup(_ name: String) {
        databases = DatabaseGrouping.deleted(databases, group: name)
        persist()
    }

    /// Drag-and-drop in the management screen: `groupNames` as moved.
    /// F23: groups that came with an import join the order after the ones already there.
    func mergeGroupOrder(_ imported: [String]) {
        var order = groupOrder
        for g in imported where !order.contains(where: { DatabaseGrouping.same($0, g) }) { order.append(g) }
        groupOrder = order
        persist()
    }

    func moveGroups(from source: IndexSet, to destination: Int) {
        var names = groupNames
        names.move(fromOffsets: source, toOffset: destination)
        groupOrder = names
        persist()
    }

    func isCollapsed(_ group: String) -> Bool { collapsedGroups.contains { DatabaseGrouping.same($0, group) } }

    func toggleCollapsed(_ group: String) {
        if isCollapsed(group) { collapsedGroups.removeAll { DatabaseGrouping.same($0, group) } } else { collapsedGroups.append(group) }
        defaults.set(collapsedGroups, forKey: Self.collapsedKey)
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
    func jobProgress() async throws -> [JobProgress] { throw gone }
    func undoUsage() async throws -> [UndoSession] { throw gone }
    func sessionWaits(samples: Int, intervalMs: Int) async throws -> [SessionWaitProfile] { throw gone }
    func topCpu(limit: Int) async throws -> TopCpu { throw gone }
    func topIo(limit: Int) async throws -> TopIo { throw gone }
    func serverLoad() async throws -> LoadReading { throw gone }
    func risks() async throws -> RiskReport { throw gone }
    func settings() async throws -> [PGSetting] { throw gone }
    func seesAllSessions() async -> Bool { true }
    func hbaRules() async throws -> [HBARule] { throw gone }
    func autovacuum() async throws -> AutovacuumReport { throw gone }
    func indexReport() async throws -> IndexReport { throw gone }
    func walReport() async throws -> WalReport { throw gone }
    func extensionReport() async throws -> ExtensionReport { throw gone }
    func tableDetail(schema: String, table: String) async throws -> PGTableDetail { throw gone }
    func xminReport() async throws -> XminReport { throw gone }
    func bloatEstimate() async throws -> [BloatRow] { throw gone }
    func logicalReport() async throws -> LogicalReport { throw gone }
    func databaseStats() async throws -> [PGDatabaseStat] { throw gone }
    func securityFacts() async throws -> SecurityFacts { throw gone }
    func partitionedTables() async throws -> [PGPartitionedTable] { throw gone }
    func sequenceDetails() async throws -> [PGSequenceDetail] { throw gone }
    func ioReport() async throws -> IOReport { throw gone }
    func staleStatistics() async throws -> [PGStaleTable] { throw gone }
    func querySnapshot() async throws -> QuerySnapshot { throw gone }
    func fleetInfo() async -> FleetInfo? { nil }
    func riskFixState(_ fix: RiskFix) async throws -> RiskFixState? { throw gone }
    func runRiskFix(_ plan: RiskFixPlan) async throws -> RiskFixOutcome { throw gone }
    func maintenanceTables() async throws -> [PGTableInfo] { throw gone }
    func maintenanceCheck(schema: String, name: String) async throws -> PGTableInfo? { throw gone }
    func runMaintenance(_ plan: MaintenancePlan) async throws -> MaintenanceOutcome { throw gone }
    func roleCatalog() async throws -> PGRoleCatalog { throw gone }
    func roleAccess(_ role: String) async throws -> PGRoleAccess { throw gone }
    func roleDependencies(_ role: String) async throws -> PGRoleDependencies { throw gone }
    func applyRoleChange(_ plan: RolePlan, dryRun: Bool) async throws -> RoleOutcome { throw gone }
    func oracleUserCatalog() async throws -> OraUserCatalog { throw gone }
    func oracleUserAccess(_ user: String) async throws -> OraUserAccess { throw gone }
    func oracleSchemaObjects(owner: String) async throws -> [OraObject] { throw gone }
    func metricSample() async throws -> MetricSample { throw gone }
    func runQuery(_ accepted: QueryCheck.Accepted, limits: QueryLimits) async throws -> QueryResult { throw gone }
    func accountIssues() async throws -> [AccountIssue] { throw gone }
    func logFiles() async throws -> [LogFile] { throw gone }
    func logTail(file: String, lines: Int) async throws -> LogChunk { throw gone }
    func logFollow(file: String, after: LogCursor, tailLines: Int) async throws -> LogChunk { throw gone }
    func logSearch(file: String, query: String, limit: Int) async throws -> LogSearchResult { throw gone }
    func status() async -> DatabaseStatus { DatabaseStatus(kind: .unreachable("This database was removed."), checkedAt: Date()) }
    func postgresHealth() async throws -> PostgresFullHealth { throw gone }
}
