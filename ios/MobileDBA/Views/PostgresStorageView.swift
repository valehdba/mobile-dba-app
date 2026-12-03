import SwiftUI

/// F6: the biggest databases and tables, tables that need a vacuum, and indexes that were never used. Read-only.
struct PostgresStorageView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var storage: PostgresStorage?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        List {
            if let s = storage {
                let biggest = s.databases.first?.bytes ?? 0
                Section("Biggest databases") {
                    ForEach(s.databases) { d in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(d.name).font(.headline); Spacer(); Text(formatBytes(d.bytes)).font(.subheadline.monospacedDigit()) }
                            ProgressView(value: StorageRules.share(d.bytes, of: biggest)).tint(.blue)
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("storageDb-\(d.name)")
                    }
                }
                Section {
                    ForEach(s.tables) { t in
                        NavigationLink { TableDetailView(target: target, schema: t.schema, table: t.table) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(t.name).font(.headline).lineLimit(1); Spacer(); Text(formatBytes(t.totalBytes)).font(.subheadline.monospacedDigit()) }
                            Text("table \(formatBytes(t.tableBytes)) · indexes \(formatBytes(t.indexBytes))"
                                 + (t.live.map { " · \(compactCount($0)) rows" } ?? "")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("storageTable-\(t.name)")
                    }
                    if s.tables.isEmpty { Text("No user tables").foregroundStyle(.secondary) }
                } header: { Text("Biggest tables in \(s.databaseName)") } footer: {
                    Text("Total size includes indexes and TOAST. Tables of other databases can only be seen when you connect to them.")
                }
                let vacuum = StorageRules.needVacuum(s.tables)
                Section {
                    if vacuum.isEmpty { Label("No big table has many dead rows", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("storageVacuumOK") }
                    ForEach(vacuum) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name).font(.headline)
                            Text("\(Int(((t.deadFraction ?? 0) * 100).rounded())) % dead rows (\(compactCount(t.dead ?? 0))) · "
                                 + (t.lastVacuum.map { "vacuumed \(Self.ago($0))" } ?? "never vacuumed")).font(.caption).foregroundStyle(.orange)
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("storageVacuum-\(t.name)")
                    }
                } header: { Text("Needs a vacuum") } footer: {
                    Text("Dead rows are the bloat that a vacuum can reuse. This is the share of the table's rows, not a byte estimate.")
                }
                Section {
                    if s.unusedIndexes.isEmpty { Label("No large index is unused", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("storageUnusedNone") }
                    ForEach(s.unusedIndexes) { i in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(i.index).font(.headline).lineLimit(1); Spacer(); Text(formatBytes(i.bytes)).font(.subheadline.monospacedDigit()) }
                            Text("on \(i.schema).\(i.table) · never scanned").font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("storageUnused-\(i.index)")
                    }
                } header: {
                    Text("Unused indexes" + (s.unusedIndexes.isEmpty ? "" : " (\(formatBytes(StorageRules.unusedTotal(s.unusedIndexes))))"))
                } footer: {
                    Text(StorageRules.statsNote(since: s.statsSince) + " Never dropped from here: check, then drop it yourself.")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if loading && storage == nil { ProgressView() }
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private static func ago(_ d: Date) -> String { OracleHealth.duration(Date().timeIntervalSince(d)) + " ago" }

    private func load() async {
        loading = true
        defer { loading = false }
        guard let db = settings.database(for: target) else { error = "This database was removed."; return }
        do {
            storage = try await PostgresStorage.load(db, password: settings.password(for: db))
            error = nil
        } catch {
            storage = nil
            self.error = DirectErrors.describe(error)
        }
    }
}
