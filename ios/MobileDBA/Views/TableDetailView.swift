import SwiftUI

/// F45: one PostgreSQL table on one page. Read-only.
struct TableDetailView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let schema: String
    let table: String

    @State private var detail: PGTableDetail?
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let t = detail {
                let found = TableDetailRules.findings(t)
                Section {
                    if found.isEmpty {
                        Label("Nothing to look at", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("tdNone")
                    } else {
                        ForEach(Array(found.enumerated()), id: \.offset) { _, issue in
                            Label {
                                Text(issue.text).font(.subheadline)
                            } icon: {
                                Image(systemName: issue.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(issue.severity == .critical ? .red : .orange)
                            }.accessibilityIdentifier("tdFinding")
                        }
                    }
                } header: { Text("To look at") }

                Section("Size") {
                    row("Kind", t.kind + (t.partitionOf.map { " of \($0)" } ?? ""), id: "tdKind")
                    if let o = t.owner { row("Owner", o, id: "tdOwner") }
                    row("Total", t.totalBytes.map(formatBytes), id: "tdTotal")
                    row("Table", t.heapBytes.map(formatBytes), id: "tdHeap")
                    row("Indexes", t.indexBytes.map(formatBytes), id: "tdIndexBytes")
                    row("TOAST", t.toastBytes.map(formatBytes), id: "tdToast")
                    row("Rows (estimate)", t.estimatedRows.map(compactCount) ?? "never analyzed", id: "tdRows")
                    if !t.options.isEmpty { row("Options", t.options.joined(separator: ", "), id: "tdOptions") }
                }

                if let u = t.use {
                    Section {
                        row("Live / dead rows", "\(u.live.map(compactCount) ?? "?") / \(u.dead.map(compactCount) ?? "?")", id: "tdDead")
                        row("Sequential / index scans", "\(u.seqScans.map(compactCount) ?? "?") / \(u.idxScans.map(compactCount) ?? "?")", id: "tdScans")
                        row("Inserts / updates / deletes", "\(u.inserts.map(compactCount) ?? "?") / \(u.updates.map(compactCount) ?? "?") / \(u.deletes.map(compactCount) ?? "?")", id: "tdWrites")
                        if let h = u.hotShare { row("HOT updates", "\(Int((h * 100).rounded())) %", id: "tdHot") }
                        row("Last vacuum", u.lastVacuumAny.map(Self.ago) ?? "never", id: "tdVacuum")
                        row("Last analyze", u.lastAnalyzeAny.map(Self.ago) ?? "never", id: "tdAnalyze")
                        if let age = t.xidAge { row("Transaction ID age", compactCount(age), id: "tdXid") }
                    } header: { Text("Use") } footer: {
                        Text("Counted since the statistics of this database were last reset. A HOT update stays on its page and writes no index entry.")
                    }
                }

                if let cols = t.columns {
                    Section("Columns (\(cols.count))") {
                        ForEach(cols) { c in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(c.name).font(.subheadline.weight(.semibold)); Spacer(); Text(c.type).font(.caption.monospaced()).foregroundStyle(.secondary) }
                                if c.notNull || c.defaultExpr != nil {
                                    Text((c.notNull ? "not null" : "") + (c.notNull && c.defaultExpr != nil ? " · " : "") + (c.defaultExpr.map { "default \($0)" } ?? ""))
                                        .font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("tdColumn-\(c.name)")
                        }
                    }
                }
                if let idx = t.indexes, !idx.isEmpty {
                    Section("Indexes (\(idx.count))") {
                        ForEach(idx) { i in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(i.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    if i.primary { Text("primary").font(.caption2).foregroundStyle(.blue) } else if i.unique { Text("unique").font(.caption2).foregroundStyle(.blue) }
                                    if !i.valid { Text("invalid").font(.caption2).foregroundStyle(.red) }
                                    Spacer(); Text(formatBytes(i.bytes)).font(.caption.monospacedDigit())
                                }
                                Text(i.definition).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                                Text(i.scans.map { $0 == 0 ? "never scanned" : "\(compactCount($0)) scans" } ?? "scans unknown").font(.caption2).foregroundStyle(i.scans == 0 ? .orange : .secondary)
                            }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("tdIndex-\(i.name)")
                        }
                    }
                }
                if let cons = t.constraints, !cons.isEmpty {
                    Section("Constraints (\(cons.count))") {
                        ForEach(cons) { c in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Text(c.name).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer(); Text(LocalizedStringKey(c.kind)).font(.caption).foregroundStyle(.secondary) }
                                Text(c.definition).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                            }
                            .accessibilityElement(children: .combine).accessibilityIdentifier("tdConstraint-\(c.name)")
                        }
                    }
                }
            }
        }
        .overlay {
            if let error, detail == nil { ContentUnavailableView("Cannot read the table", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if detail == nil && loading { ProgressView() }
        }
        .navigationTitle(table)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let t = detail { ToolbarItem(placement: .topBarTrailing) { ShareLink(item: TableDetailRules.text(t)) { Image(systemName: "square.and.arrow.up") }.accessibilityIdentifier("tdShare") } }
        }
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ title: LocalizedStringKey, _ value: String?, id: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value ?? String(localized: "not checked")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .font(.subheadline).accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }

    private static func ago(_ d: Date) -> String { OracleHealth.duration(Date().timeIntervalSince(d)) + " ago" }

    @MainActor private func load() async {
        loading = true; defer { loading = false }
        do { detail = try await backend.tableDetail(schema: schema, table: table); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
