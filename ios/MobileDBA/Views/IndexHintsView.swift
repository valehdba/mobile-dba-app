import SwiftUI

/// F40: Tools > Indexes. Indexes that cost something and give nothing, and tables that may be missing one. Read-only: every finding is a question to check.
struct IndexHintsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: IndexReport?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let r = report {
                let findings = IndexHints.all(r)
                if findings.isEmpty {
                    Section { Label("No index problems found", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("indexNone") }
                }
                group("Duplicates", .duplicate, findings)
                group("Covered by another index", .covered, findings)
                group("Never used", .unused, findings)
                group("Tables read by sequential scans", .sequentialScans, findings)
                group("Foreign keys without an index", .foreignKey, findings)
                group("Tables without a primary key", .noPrimaryKey, findings)
                Section {} footer: {
                    Text("\(r.indexes.count) indexes on \(Set(r.indexes.map(\.tableId)).count) tables were looked at." + (r.statsSince.map { " Usage counters since \($0.formatted(date: .abbreviated, time: .omitted))." } ?? "")
                         + " Every line is a question to check, not an order: nothing is created or dropped here. Sizes are from the catalog's page counts.")
                        .accessibilityIdentifier("indexFooter")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the indexes", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("Indexes")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @ViewBuilder private func group(_ title: LocalizedStringKey, _ kind: IndexFinding.Kind, _ all: [IndexFinding]) -> some View {
        let items = all.filter { $0.kind == kind }
        if !items.isEmpty {
            Section {
                ForEach(items) { f in
                    NavigationLink { IndexFindingView(finding: f) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.title).font(.subheadline)
                            Text(f.table ?? "").font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("indexFinding-\(kind.rawValue)")
                }
            } header: { Text("\(title) (\(items.count))") }
        }
    }

    @MainActor private func load() async {
        do { report = try await backend.indexReport(); error = nil }
        catch { if !(error is CancellationError) { report = nil; self.error = error.localizedDescription } }
    }
}

struct IndexFindingView: View {
    let finding: IndexFinding
    @State private var copied = false

    var body: some View {
        List {
            Section { Text(finding.detail).font(.subheadline).accessibilityIdentifier("indexDetail") }
            if let st = finding.statement {
                Section {
                    Text(st).font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("indexStatement")
                    Button { UIPasteboard.general.string = st; copied = true } label: { Label(copied ? "Copied" : "Copy the statement", systemImage: copied ? "checkmark" : "doc.on.doc") }
                        .accessibilityIdentifier("indexStatementCopy")
                } footer: { Text("Shown to copy: it is never run from the phone. CONCURRENTLY builds the index without blocking writes (it cannot run inside a transaction).") }
            }
            if !finding.indexes.isEmpty {
                Section("The indexes") {
                    ForEach(finding.indexes) { i in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(i.name).font(.callout.monospaced().bold()); Spacer(); Text(formatBytes(i.sizeBytes)).font(.caption).foregroundStyle(.secondary) }
                            Text(i.definition).font(.caption.monospaced()).textSelection(.enabled)
                            Text("\(i.scans.formatted()) scans" + (i.primary ? " · primary key" : (i.unique ? " · unique" : "")) + (i.backsConstraint && !i.primary ? " · behind a constraint" : ""))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                Section {
                    Button { UIPasteboard.general.string = finding.indexes.map { $0.definition + ";" }.joined(separator: "\n"); copied = true } label: {
                        Label(copied ? "Copied" : "Copy the definitions", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } footer: { Text("Keep the definitions before dropping anything, so an index can be built again.") }
            }
        }
        .navigationTitle(finding.kind == .sequentialScans ? "Sequential scans" : (finding.kind == .foreignKey ? "Foreign key" : (finding.kind == .noPrimaryKey ? "Primary key" : "Index")))
        .navigationBarTitleDisplayMode(.inline)
    }
}
