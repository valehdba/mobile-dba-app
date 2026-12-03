import SwiftUI

/// F50: estimated empty space in the biggest-waste tables. Read-only.
struct BloatView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var rows: [BloatRow]?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let rows {
                let found = BloatRules.findings(rows)
                Section {
                    if found.isEmpty { Label("No table has a lot of empty space", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("bloatNone") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(i.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("bloatFinding")
                    }
                } header: { Text("Needs attention") } footer: { if let w = BloatRules.notable(rows).first { Text(BloatRules.advice(w)) } }
                Section {
                    ForEach(rows) { r in
                        NavigationLink { TableDetailView(target: target, schema: r.schema, table: r.table) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack { Text(r.id).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer()
                                    Text(r.unreliable ? "?" : "\(Int((r.fraction * 100).rounded())) %").font(.subheadline.monospacedDigit()).foregroundStyle(r.unreliable ? Color.secondary : (r.fraction >= 0.2 ? .orange : .secondary)) }
                                ProgressView(value: r.unreliable ? 0 : r.fraction).tint(.orange)
                                Text("\(formatBytes(r.wastedBytes)) of \(formatBytes(r.heapBytes))" + (r.unreliable ? " · cannot be estimated reliably" : "")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("bloatRow-\(r.id)")
                    }
                    if rows.isEmpty { Text("No analyzed table of 1 MiB or more.").foregroundStyle(.secondary) }
                } header: { Text("Largest estimated waste") } footer: {
                    Text("An estimate from the table statistics (ANALYZE), for the table's own pages only: not its indexes or TOAST. It is wrong for tables whose rows differ a lot in size, and \"?\" marks tables that cannot be estimated. Nothing is scanned.")
                }
            }
        }
        .overlay {
            if let error, rows == nil { ContentUnavailableView("Cannot estimate", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if rows == nil { ProgressView() }
        }
        .navigationTitle("Bloat estimate")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { rows = try await backend.bloatEstimate(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
