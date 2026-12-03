import SwiftUI

/// F66: tables whose planner statistics are missing or old. Read-only; the ANALYZE statement is shown to copy.
struct PlannerStatsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var tables: [PGStaleTable]?
    @State private var error: String?
    @State private var copied: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let tables {
                let found = PlannerStatsRules.findings(tables)
                Section {
                    if tables.isEmpty { Label("Statistics look fresh", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("statsOK") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }.accessibilityIdentifier("statsFinding")
                    }
                } header: { Text("Needs attention") } footer: {
                    Text("Looks at tables of 10,000 rows or more: never analyzed, or changed by 20 % or more since the last analyze with no analyze for a day (autovacuum normally catches up within minutes). ANALYZE is safe and online; it is shown to copy, and Maintenance can run it where it is switched on.")
                }
                if !tables.isEmpty {
                    Section("Tables") {
                        ForEach(tables) { t in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack { Text(t.id).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer(); Text(t.neverAnalyzed ? "never analyzed" : "changed \(compactCount(t.modsSinceAnalyze))").font(.caption).foregroundStyle(.orange) }
                                Text("about \(compactCount(t.liveRows)) rows" + (t.lastAnalyze.map { " · last analyzed \(OracleHealth.duration(Date().timeIntervalSince($0))) ago" } ?? "")).font(.caption).foregroundStyle(.secondary)
                                Button { UIPasteboard.general.string = t.statement; copied = t.id } label: {
                                    Label(copied == t.id ? "Copied" : t.statement, systemImage: copied == t.id ? "checkmark" : "doc.on.doc").font(.caption.monospaced())
                                }.buttonStyle(.borderless).accessibilityIdentifier("statsCopy-\(t.id)")
                            }.accessibilityElement(children: .contain)
                        }
                    }
                }
            }
        }
        .overlay {
            if let error, tables == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if tables == nil { ProgressView() }
        }
        .navigationTitle("Planner statistics")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { tables = try await backend.staleStatistics(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
