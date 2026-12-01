import SwiftUI
import UIKit

/// The most expensive statements from pg_stat_statements (PostgreSQL).
struct TopSqlView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var order: SqlOrder = .totalTime
    @State private var result: TopSql?
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section {
                Picker("Order by", selection: $order) {
                    ForEach(SqlOrder.supported(for: target.kind)) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
            }

            if let r = result, r.available {
                if r.limitedVisibility {
                    Section {
                        Label("Your database role cannot see other users' queries. Grant pg_read_all_stats (or pg_monitor) to the database user you connect as.",
                              systemImage: "eye.slash")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                Section {
                    ForEach(Array(r.statements.enumerated()), id: \.offset) { _, s in
                        NavigationLink { StatementDetailView(stat: s, target: target) } label: { StatementRow(stat: s, order: order) }
                    }
                } footer: {
                    Text(footerText(r))
                }
            }
        }
        .overlay {
            if let error {
                ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if let r = result, !r.available {
                ContentUnavailableView("Top SQL unavailable", systemImage: "puzzlepiece.extension",
                                       description: Text(r.reason ?? "pg_stat_statements is not available."))
            } else if let r = result, r.statements.isEmpty, !loading {
                ContentUnavailableView("No statements recorded yet", systemImage: "tray")
            } else if loading && result == nil {
                ProgressView()
            }
        }
        .navigationTitle("Top SQL")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: order) { await load() }
    }

    private func footerText(_ r: TopSql) -> String {
        var parts = [r.source == "v$sqlstats"
            ? "From v$sqlstats · elapsed time is database time (idle waits such as sleeps are not included) · statistics are kept while cursors stay in the shared pool · text is the first 1000 characters"
            : "Normalized statements ($1, $2 …)"]
        if let s = r.statsSinceSeconds { parts.append("statistics since \(formatDuration(s)) ago") }
        if let e = r.evicted, e > 0 { parts.append("\(e) entries evicted: raise pg_stat_statements.max") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            result = try await backend.topSql(order: order, limit: 25)
            error = nil
        } catch {
            result = nil
            self.error = error.localizedDescription
        }
    }
}

private func oneLine(_ sql: String) -> String {
    sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

struct StatementRow: View {
    let stat: StatementStat
    let order: SqlOrder

    /// The number the list is currently ranked by, shown large on the right.
    private var primary: String {
        switch order {
        case .totalTime: return formatMs(stat.totalMs)
        case .meanTime: return formatMs(stat.meanMs)
        case .calls: return compactCount(stat.calls)
        case .rows: return compactCount(stat.rows)
        case .reads: return stat.sharedReadBytes.map(formatBytes) ?? "-"
        case .gets: return stat.logicalReads.map(compactCount) ?? "-"
        case .cpu: return stat.cpuMs.map(formatMs) ?? "-"
        case .temp: return stat.tempBytes.map(formatBytes) ?? "-"
        case .wal: return stat.walBytes.map(formatBytes) ?? "-"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(stat.user ?? "?").font(.headline)
                Spacer()
                Text(primary).font(.title3.monospacedDigit().bold())
            }
            Text(oneLine(stat.query)).font(.caption.monospaced()).lineLimit(3).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Badge(text: stat.calls == 1 ? "1 call" : "\(compactCount(stat.calls)) calls", color: .blue)
                Badge(text: "avg \(formatMs(stat.meanMs))", color: .teal)
                if stat.pctOfTotalTime >= 1 { Badge(text: String(format: "%.0f%% of time", stat.pctOfTotalTime), color: .red) }
                if (stat.tempBytes ?? 0) > 0 { Badge(text: "spills", color: .orange) }
            }
        }
        .padding(.vertical, 2)
    }
}

struct StatementDetailView: View {
    let stat: StatementStat
    let target: Target
    @State private var copied = false

    var body: some View {
        List {
            Section {
                NavigationLink { ExecutionPlanView(target: target, statement: stat.query, sqlId: stat.queryid) } label: { Label("Show execution plan", systemImage: "point.topleft.down.to.point.bottomright.curvepath") }
                    .accessibilityIdentifier("showPlanButton")
            } footer: { Text("Explains the statement without running it.") }
            Section("Cost") {
                LabeledContent("Calls", value: stat.calls.formatted())
                LabeledContent("Total time", value: formatMs(stat.totalMs))
                LabeledContent("Share of all time", value: String(format: "%.1f%%", stat.pctOfTotalTime))
                LabeledContent("Average", value: formatMs(stat.meanMs))
                if let cpu = stat.cpuMs { LabeledContent("CPU time", value: formatMs(cpu)) }
                if let max = stat.maxMs { LabeledContent("Slowest call", value: formatMs(max)) }
                if let sd = stat.stddevMs { LabeledContent("Std deviation", value: formatMs(sd)) }
            }
            Section("Rows and I/O") {
                LabeledContent("Rows returned", value: stat.rows.formatted())
                LabeledContent("Rows per call", value: stat.rowsPerCall.formatted(.number.precision(.fractionLength(0 ... 1))))
                if let hit = stat.cacheHitPct { LabeledContent("Cache hit", value: String(format: "%.1f%%", hit)) }
                if let b = stat.sharedReadBytes { LabeledContent("Read outside cache", value: formatBytes(b)) }
                if let g = stat.logicalReads { LabeledContent("Logical reads", value: g.formatted()) }
                if let b = stat.tempBytes { LabeledContent("Temp files", value: formatBytes(b)) }
                if let b = stat.walBytes { LabeledContent("WAL written", value: formatBytes(b)) }
            }
            Section("Where") {
                LabeledContent("User", value: stat.user ?? "-")
                LabeledContent("Database", value: stat.database ?? "-")
            }
            Section("Query") {
                Text(stat.query).font(.footnote.monospaced()).textSelection(.enabled)
                Button(copied ? "Copied" : "Copy query", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = stat.query
                    copied = true
                }
            }
        }
        .navigationTitle("Statement")
        .navigationBarTitleDisplayMode(.inline)
    }
}
