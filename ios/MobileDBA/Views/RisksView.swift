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
                    line("WAL archive backlog", report.risks.archiveBacklogSegments.map { $0 == 0 ? "none" : "\($0) segments" } ?? "not archiving here", id: "riskArchiveBacklog")
                    line("Passwords expiring or just expired", report.risks.expiringRoles.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskExpiring")
                    line("Autovacuum switched off for tables", report.risks.autovacuumOff.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskAutovacuumOff")
                    line("Pages that failed their checksum", report.risks.checksumFailures.map { $0.isEmpty ? "none" : "\($0.reduce(Int64(0)) { $0 + $1.count })" }, id: "riskChecksum")
                    line("Server version", report.risks.serverVersionNum.map { v in v >= 100_000 ? "\(v / 10_000).\(v % 100)" : "\(v / 10_000).\(v / 100 % 100).\(v % 100)" }, id: "riskVersion")
                    line("Synchronous standby", report.risks.isStandby ? "not a primary" : (report.risks.syncStandbyMissing == nil ? "fine, or not used" : "missing"), id: "riskSyncStandby")
                    line("Logical replication subscriptions", report.risks.subscriptionIssues.map { $0.isEmpty ? "fine, or none" : "\($0.count) problem\($0.count == 1 ? "" : "s")" }, id: "riskSubscriptions")
                    line("Tables far behind on vacuum", report.risks.deadRowsBehind.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskDeadBehind")
                    line("Oldest open transaction", report.risks.oldestTransactionSeconds.map { OracleHealth.duration($0) } ?? "none", id: "riskOldestTx")
                    line("Oldest multixact ID", report.risks.oldestMultixactAge.map { "\($0 / 1_000_000) million" }, id: "riskMultixact")
                    line("Roles and databases at their connection limit", report.risks.connectionLimits.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskConnLimits")
                    line("Unlogged tables with data", report.risks.unlogged.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskUnlogged")
                    line("Triggers switched off", report.risks.disabledTriggers.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskDisabledTriggers")
                    line("Constraints never validated", report.risks.notValid.map { $0.isEmpty ? "none" : "\($0.count)" }, id: "riskNotValid")
                    line("Prepared transactions", report.risks.preparedCount == 0 ? "none" : "\(report.risks.preparedCount) · oldest \(OracleHealth.duration(report.risks.oldestPreparedSeconds ?? 0))", id: "riskPrepared")
                    line(report.risks.isStandby ? "Lag behind the primary" : "Standby lag", report.risks.replicaLagSeconds.map { OracleHealth.duration($0) }
                         ?? (report.risks.isStandby ? nil : "no standby streaming"), id: "riskLag")
                } header: { Text("What was checked") } footer: {
                    Text("Read-only catalog queries, run when this screen opens or you pull down. \"not checked\" means this user may not read it. The limits are per database (edit the database, Alert limits). These checks also feed the status dot and the alerts.")
                }
                fixSection(report.risks)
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

    /// F38: the two findings that can be fixed from here. Offered only where the database allows maintenance.
    @ViewBuilder private func fixSection(_ r: PGRisks) -> some View {
        let bad = r.invalidIndexes ?? []
        let slots = (r.slots ?? []).filter { !$0.active }
        if !bad.isEmpty || !slots.isEmpty {
            Section {
                ForEach(bad) { i in
                    if target.allowMaintenance {
                        NavigationLink { RiskFixView(target: target, fix: .dropInvalidIndex(schema: i.schema, index: i.index), done: { Task { await load() } }) } label: {
                            Label("Drop invalid index \(i.schema).\(i.index)…", systemImage: "trash")
                        }.accessibilityIdentifier("fixIndex-\(i.id)")
                    } else { Label("Invalid index \(i.schema).\(i.index)", systemImage: "exclamationmark.triangle").font(.subheadline) }
                }
                ForEach(slots) { sl in
                    if target.allowMaintenance {
                        NavigationLink { RiskFixView(target: target, fix: .dropSlot(name: sl.name), done: { Task { await load() } }) } label: {
                            Label("Drop inactive slot \(sl.name)…" + (sl.retainedBytes.map { " (keeps \(formatBytes($0)))" } ?? ""), systemImage: "trash")
                        }.accessibilityIdentifier("fixSlot-\(sl.name)")
                    } else { Label("Inactive slot \(sl.name)", systemImage: "exclamationmark.triangle").font(.subheadline) }
                }
            } header: { Text("Fix") } footer: {
                if !target.allowMaintenance { Text("Switch on \"Allow maintenance\" in the database's settings to fix these from the phone.") }
                else { Text("Each fix shows the exact SQL, needs the typed name and Face ID, and goes in the change log. They cannot be undone.") }
            }
        }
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
