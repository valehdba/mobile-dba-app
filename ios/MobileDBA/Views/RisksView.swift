import SwiftUI

/// F27: the quiet failures of a PostgreSQL database (invalid indexes, sequences running out, replication slots keeping WAL, standby lag).
/// Every check is listed with what it found, also when all is well, so "nothing wrong" and "could not check" are never the same picture.
struct RisksView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: RiskReport?
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let report {
                Section {
                    if report.issues.isEmpty {
                        Label("No risks found", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("risksNone")
                    } else {
                        ForEach(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                            Label {
                                Text(issue.text).font(.subheadline)
                            } icon: {
                                Image(systemName: issue.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(issue.severity == .critical ? .red : .orange)
                            }
                            .accessibilityIdentifier("riskIssue")
                        }
                    }
                } header: { Text("Needs attention") }

                Section {
                    line("Invalid indexes", report.risks.invalidIndexes.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskInvalid")
                    line("Fullest sequence", report.risks.sequences.map { s in
                        guard let w = s.max(by: { $0.fraction < $1.fraction }) else { return "none used yet" }
                        return "\(w.schema).\(w.name) · \(Int((w.fraction * 100).rounded(.down))) %"
                    }, id: "riskSequence")
                    line("Replication slots", report.risks.slots.map { s in
                        guard !s.isEmpty else { return "none" }
                        let kept = s.compactMap(\.retainedBytes).max()
                        return "\(s.count)" + (kept.map { " · most WAL kept back: \(formatBytes($0))" } ?? "")
                    }, id: "riskSlots")
                    line(report.risks.isStandby ? "Lag behind the primary" : "Standby lag", report.risks.replicaLagSeconds.map { OracleHealth.duration($0) }
                         ?? (report.risks.isStandby ? nil : "no standby streaming"), id: "riskLag")
                } header: { Text("What was checked") } footer: {
                    Text("Read-only catalog queries, run when this screen opens or you pull down. \"not checked\" means this user may not read it. The limits are per database (edit the database, Alert limits). These checks also feed the status dot and the alerts.")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot check risks", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil && loading { ProgressView() }
        }
        .navigationTitle("Risks")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func line(_ title: LocalizedStringKey, _ value: String?, id: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value ?? String(localized: "not checked")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    @MainActor private func load() async {
        loading = true
        defer { loading = false }
        do {
            report = try await backend.risks()
            error = nil
        } catch {
            if !(error is CancellationError) { report = nil; self.error = error.localizedDescription }
        }
    }
}
