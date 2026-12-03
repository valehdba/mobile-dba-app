import SwiftUI

/// F57: sequences and how close each is to running out, measured against the column it feeds. Read-only; the fix statements are shown to copy.
struct SequencesView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var seqs: [PGSequenceDetail]?
    @State private var error: String?
    @State private var copied: String?

    private var backend: Backend { settings.backend(for: target) }
    private var database: DirectDatabase? { settings.database(for: target) }

    var body: some View {
        List {
            if let seqs {
                let found = SequenceRules.findings(seqs, limits: database?.limits ?? .standard)
                Section {
                    if seqs.isEmpty { Label("No sequence in this database", systemImage: "info.circle").foregroundStyle(.secondary).accessibilityIdentifier("seqNone") }
                    else if found.isEmpty { Label("No sequence is close to running out", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("seqOK") }
                    ForEach(found) { f in
                        VStack(alignment: .leading, spacing: 6) {
                            Label { Text(f.text).font(.subheadline) } icon: {
                                Image(systemName: f.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(f.severity == .critical ? .red : .orange)
                            }
                            if !f.statements.isEmpty {
                                Button { UIPasteboard.general.string = f.statements.joined(separator: "\n"); copied = f.id } label: {
                                    Label(copied == f.id ? "Copied" : f.statements.joined(separator: "\n"), systemImage: copied == f.id ? "checkmark" : "doc.on.doc").font(.caption.monospaced())
                                }.buttonStyle(.borderless).accessibilityIdentifier("seqCopy")
                            }
                        }.accessibilityElement(children: .contain).accessibilityIdentifier("seqFinding")
                    }
                } header: { Text("Needs attention") } footer: {
                    Text("The distance is measured against the smaller of the sequence's maximum and the maximum of the column it feeds: an integer column fails at 2,147,483,647 even when its sequence is bigint. The statements are shown to copy and never run: widening a column rewrites the table and locks it.")
                }
                Section("Sequences by how used they are") {
                    let ranked = seqs.sorted { ($0.fraction ?? -1) > ($1.fraction ?? -1) }.prefix(40)
                    ForEach(Array(ranked)) { s in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(s.id).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer()
                                Text(s.cycle ? "cycles" : (s.fraction.map { "\(Int(($0 * 100).rounded(.down))) %" } ?? "unused")).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                            ProgressView(value: s.fraction ?? 0).tint((s.fraction ?? 0) >= 0.85 ? .orange : .blue)
                            Text(s.dataType + (s.ownerColumn.map { " · feeds \(s.ownerTable ?? "").\($0) (\(s.columnType ?? "?"))" } ?? "") + (s.identity ? " · identity" : "")).font(.caption).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine).accessibilityIdentifier("sequence-\(s.id)")
                    }
                }
            }
        }
        .overlay {
            if let error, seqs == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if seqs == nil { ProgressView() }
        }
        .navigationTitle("Sequences")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { seqs = try await backend.sequenceDetails(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
