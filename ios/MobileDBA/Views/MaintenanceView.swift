import SwiftUI

/// F36: Tools > Maintenance. The tables that most need it first; one table opens to the four actions; each action goes through a check, the exact
/// statement, a typed confirmation and Face ID, then runs (with the job's progress shown while it does) and reads the result back.
struct MaintenanceView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    enum Filter: String, CaseIterable, Identifiable { case needs = "Needs attention", all = "All"
        var id: String { rawValue } }

    @State private var tables: [PGTableInfo] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var filter: Filter = .needs
    @State private var query = ""

    private var backend: Backend { settings.backend(for: target) }
    private var shown: [PGTableInfo] {
        tables.filter { t in
            (filter == .all || t.needsVacuum || t.needsAnalyze) && (query.isEmpty || t.id.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        List {
            Section {
                Picker("Show", selection: $filter) { ForEach(Filter.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("maintFilter")
            } footer: {
                Text("VACUUM, ANALYZE and REINDEX CONCURRENTLY on one table. Never VACUUM FULL or anything that blocks reads and writes. \"Needs attention\" means at least 1,000 dead rows and a tenth of the table, or a tenth of the rows changed since the statistics were taken.")
            }
            Section {
                ForEach(shown) { t in
                    NavigationLink { TableMaintenanceView(target: target, table: t, reload: { Task { await load() } }) } label: { row(t) }
                        .accessibilityIdentifier("maintTable-\(t.id)")
                }
            } header: { Text("\(shown.count) of \(tables.count) tables") } footer: {
                if tables.contains(where: \.sizesApproximate) {
                    Text("A table is locked right now, so the sizes are estimates from the last vacuum or analyze.").foregroundStyle(.orange).accessibilityIdentifier("maintApprox")
                }
            }
        }
        .searchable(text: $query, prompt: "Find a table")
        .overlay {
            if let error { ContentUnavailableView("Cannot read the tables", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if !loaded { ProgressView() }
            else if shown.isEmpty { ContentUnavailableView(filter == .needs ? "No table needs attention" : "No tables", systemImage: "checkmark.circle").accessibilityIdentifier("maintEmpty") }
        }
        .navigationTitle("Maintenance")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ t: PGTableInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(t.id).font(.callout.monospaced()).lineLimit(1); Spacer(); Text(formatBytes(t.totalBytes)).font(.caption).foregroundStyle(.secondary) }
            Text(summary(t)).font(.caption).foregroundStyle(t.needsVacuum ? .orange : .secondary)
            if !t.canMaintain { Text("owned by \(t.owner): not offered").font(.caption2).foregroundStyle(.red) }
        }
        .accessibilityElement(children: .combine)
    }

    private func summary(_ t: PGTableInfo) -> String {
        var parts: [String] = []
        if let d = t.deadTuples { parts.append("\(d.formatted()) dead rows (\(Int((t.deadFraction * 100).rounded())) %)") }
        parts.append("vacuumed \(ago(t.lastVacuumed))")
        parts.append("analyzed \(ago(t.lastAnalyzed))")
        return parts.joined(separator: " · ")
    }

    private func ago(_ d: Date?) -> String {
        guard let d else { return "never" }
        let s = Date().timeIntervalSince(d)
        return s < 90 ? "just now" : OracleHealth.duration(s) + " ago"
    }

    @MainActor private func load() async {
        do { tables = try await backend.maintenanceTables(); error = nil }
        catch { if !(error is CancellationError) { tables = []; self.error = error.localizedDescription } }
        loaded = true
    }
}

/// One table: what is known about it, and the four actions.
struct TableMaintenanceView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let table: PGTableInfo
    let reload: () -> Void
    @State private var latest: PGTableInfo?

    private var backend: Backend { settings.backend(for: target) }
    private var t: PGTableInfo { latest ?? table }

    var body: some View {
        List {
            Section("The table") {
                kv("Size", "\(formatBytes(t.totalBytes)) (table \(formatBytes(t.heapBytes)), indexes \(formatBytes(t.indexBytes)) in \(t.indexCount))")
                kv("Rows", t.liveTuples.map { "\($0.formatted()) live, \((t.deadTuples ?? 0).formatted()) dead (\(Int((t.deadFraction * 100).rounded())) %)" } ?? "unknown")
                kv("Last vacuum", stamp(t.lastVacuum) + (t.lastAutovacuum != nil ? " · auto \(stamp(t.lastAutovacuum))" : ""))
                kv("Last analyze", stamp(t.lastAnalyze) + (t.lastAutoanalyze != nil ? " · auto \(stamp(t.lastAutoanalyze))" : ""))
                kv("Changed since analyze", t.modsSinceAnalyze.map { $0.formatted() } ?? "unknown")
                kv("Owner", t.owner)
            }
            Section {
                ForEach(MaintenanceAction.allCases) { a in
                    NavigationLink { RunMaintenanceView(target: target, table: t, action: a, done: { Task { await refresh() }; reload() }) } label: {
                        VStack(alignment: .leading, spacing: 2) { Label(LocalizedStringKey(a.rawValue), systemImage: a.symbol); Text(LocalizedStringKey(a.explanation)).font(.caption).foregroundStyle(.secondary) }
                    }.accessibilityIdentifier("maintAction-\(a.rawValue)")
                }
            } header: { Text("Run") } footer: {
                if !t.canMaintain { Text("This user does not own the table, so none of these is offered.").foregroundStyle(.red) }
            }
        }
        .navigationTitle(t.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refresh() }
    }

    private func kv(_ k: LocalizedStringKey, _ v: String) -> some View { HStack(alignment: .top) { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }.font(.subheadline) }
    private func stamp(_ d: Date?) -> String { d.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "never" }
    @MainActor private func refresh() async { if let n = try? await backend.maintenanceCheck(schema: table.schema, name: table.name) { latest = n } }
}

/// The last step: the check, the exact statement, the typed name, Face ID, the run with its progress, and the result read back.
struct RunMaintenanceView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let table: PGTableInfo
    let action: MaintenanceAction
    let done: () -> Void

    @State private var typed = ""
    @State private var busy = false
    @State private var message: String?
    @State private var outcome: MaintenanceOutcome?
    @State private var checked: PGTableInfo?
    @State private var progress: [JobProgress] = []
    @State private var finished = false

    private var backend: Backend { settings.backend(for: target) }
    private var result: Result<MaintenancePlan, Maintenance.Refusal> { Maintenance.plan(action, table: checked ?? table) }
    private var armed: Bool { if case .success(let p) = result { return typed == p.confirmWord && !busy && !finished } else { return false } }

    var body: some View {
        List {
            switch result {
            case let .failure(.why(why)):
                Section { Text(why).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("maintRefusal") }
            case let .success(plan):
                if !plan.warnings.isEmpty { Section("Please note") { ForEach(plan.warnings, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) } } }
                Section("SQL that will run") {
                    Text(plan.statement + ";").font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("maintScript")
                    Text("It runs on its own connection, not in a transaction (PostgreSQL does not allow that for these statements), with a 5 second lock timeout: if the table is locked it stops at once and changes nothing.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !finished {
                    Section("Confirm") {
                        Button { Task { await check() } } label: { Label("Check first (changes nothing)", systemImage: "checkmark.shield") }
                            .disabled(busy).accessibilityIdentifier("maintCheck")
                        Text("Type \(plan.confirmWord) to confirm.").font(.footnote)
                        TextField(plan.confirmWord, text: $typed).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("maintConfirmField")
                        Button("Run \(action.rawValue)…", role: .destructive) { Task { await run(plan) } }.disabled(!armed).accessibilityIdentifier("maintRun")
                    }
                }
            }
            if busy {
                Section("Running") {
                    HStack { ProgressView(); Text("Waiting for the server…").foregroundStyle(.secondary) }
                    ForEach(progress) { j in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(j.kind) · \(j.phase ?? "")").font(.caption)
                            if let f = j.fraction { ProgressView(value: f) }
                            if let q = j.quantity { Text(q).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            if let message { Section("Result") { Text(message).font(.footnote).textSelection(.enabled).accessibilityIdentifier("maintMessage") } }
            if let outcome {
                Section("What is true now") {
                    Label(outcome.verified ? "Confirmed in the table's own statistics" : "Not visible in the statistics yet", systemImage: outcome.verified ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(outcome.verified ? .green : .orange).font(.footnote).accessibilityIdentifier(outcome.verified ? "maintVerified" : "maintNotVerified")
                }
            }
        }
        .navigationTitle(action.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .task { await check(quiet: true) }
    }

    /// Reads the table again: the plan is judged on what it is NOW, not on what the list showed a while ago.
    @MainActor private func check(quiet: Bool = false) async {
        if !quiet { busy = true }
        defer { if !quiet { busy = false } }
        do {
            let t = try await backend.maintenanceCheck(schema: table.schema, name: table.name)
            checked = t
            if !quiet {
                if let why = Maintenance.checkProblem(t, action: action) { message = why }
                else if let t { message = "Can run. \(formatBytes(t.totalBytes)) in total, \((t.deadTuples ?? 0).formatted()) dead rows (\(Int((t.deadFraction * 100).rounded())) %). Nothing was changed." }
            }
        } catch { if !quiet { message = error.localizedDescription } }
    }

    @MainActor private func run(_ plan: MaintenancePlan) async {
        busy = true; message = nil; outcome = nil; progress = []
        defer { busy = false }
        do {
            try await BiometricGate.authenticate(reason: "\(plan.title) on \(target.name)")
            let watcher = Task { @MainActor in
                while !Task.isCancelled {
                    if let jobs = try? await backend.jobProgress() { progress = jobs.filter { ($0.object ?? "").contains(plan.table.name) } }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
            defer { watcher.cancel() }
            let o = try await backend.runMaintenance(plan)
            outcome = o; message = o.message; finished = true; typed = ""
            done()
        } catch { message = error.localizedDescription }
    }
}
