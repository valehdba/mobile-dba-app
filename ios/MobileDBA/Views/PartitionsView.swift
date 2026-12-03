import SwiftUI

/// F54: partitioned tables and whether they are about to run out of partitions. Read-only.
struct PartitionsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var tables: [PGPartitionedTable]?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let tables {
                let found = PartitionRules.findings(tables)
                Section {
                    if tables.isEmpty { Label("No partitioned table in this database", systemImage: "info.circle").foregroundStyle(.secondary).accessibilityIdentifier("partNone") }
                    else if found.isEmpty { Label("Every range-partitioned table has partitions ahead", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("partOK") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(i.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("partFinding")
                    }
                } header: { Text("Needs attention") } footer: {
                    Text((tables.count >= 200 ? "The first 200 partitioned tables are shown. " : "") + "Only date and timestamp range bounds can be compared with today; list, hash and numeric partitions are counted. Sizes are the heap pages of each partition (about), row counts the planner's estimates.")
                }
                ForEach(tables) { t in
                    Section {
                        ForEach(t.partitions.suffix(8).reversed()) { p in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(p.name).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer(); Text(formatBytes(p.approxBytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                                Text(p.bound).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                            }.accessibilityElement(children: .combine).accessibilityIdentifier("partition-\(p.name)")
                        }
                        if t.partitions.count > 8 { Text("\(t.partitions.count - 8) older partitions not shown").font(.caption).foregroundStyle(.secondary) }
                    } header: { Text("\(t.id) · \(t.key) · \(t.partitions.count) partitions") }
                }
            }
        }
        .overlay {
            if let error, tables == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if tables == nil { ProgressView() }
        }
        .navigationTitle("Partitions")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { tables = try await backend.partitionedTables(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
