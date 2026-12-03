import SwiftUI

/// F52: every database of the server side by side. Read-only.
struct DatabaseStatsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var dbs: [PGDatabaseStat]?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }
    private var database: DirectDatabase? { settings.database(for: target) }

    var body: some View {
        List {
            if let dbs {
                let found = DatabaseStatRules.findings(dbs, limits: database?.limits ?? .standard)
                Section {
                    if found.isEmpty { Label("Nothing stands out", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("dbStatsOK") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(i.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("dbStatsFinding")
                    }
                } header: { Text("Needs attention") }
                Section {
                    ForEach(dbs) { d in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(d.name).font(.headline); Spacer(); Text(d.sizeBytes.map(formatBytes) ?? "no access").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                            Text("\(d.backends) connection\(d.backends == 1 ? "" : "s")" + (d.connectionLimit > 0 ? " of \(d.connectionLimit)" : "")
                                 + (d.cacheHitRatio.map { " · cache \(Int(($0 * 100).rounded())) %" } ?? "")
                                 + (d.rollbackRatio.map { " · rollbacks \(Int(($0 * 100).rounded())) %" } ?? "")).font(.caption).foregroundStyle(.secondary)
                            Text("temp \(formatBytes(d.tempBytes)) · deadlocks \(d.deadlocks)" + (d.xidAge.map { " · xid age \(XIDForecast.ageShort($0))" } ?? "")
                                 + (d.checksumFailures.map { $0 > 0 ? " · checksum failures \($0)" : "" } ?? "")).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("dbStats-\(d.name)")
                    }
                } header: { Text("Databases") } footer: {
                    if let since = dbs.compactMap(\.statsReset).min() { Text("Counters count since \(since.formatted(date: .abbreviated, time: .shortened)) (the last statistics reset). Size and connections are as of now.") }
                    else { Text("Counters count since the statistics were last reset. Size and connections are as of now.") }
                }
            }
        }
        .overlay {
            if let error, dbs == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if dbs == nil { ProgressView() }
        }
        .navigationTitle("Databases")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { dbs = try await backend.databaseStats(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
