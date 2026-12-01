import SwiftUI

/// PostgreSQL health: what needs attention first, then the figures behind it. All read-only.
struct PostgresHealthView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var health: PostgresFullHealth?
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let h = health {
                let issues = PostgresHealth.assess(h)
                Section("Needs attention") {
                    if issues.isEmpty {
                        Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("healthAllClear")
                    }
                    ForEach(issues, id: \.self) { issue in
                        Label { Text(issue.text).font(.callout) } icon: { SeverityIcon(severity: issue.severity) }.accessibilityIdentifier("healthIssue")
                    }
                }
                server(h)
                connections(h)
                wraparound(h)
                transactions(h)
                vacuum(h)
                activity(h)
                Section("Space") {
                    NavigationLink { PostgresStorageView(target: target) } label: { Label("Storage: biggest tables, vacuum, unused indexes", systemImage: "internaldrive") }
                        .accessibilityIdentifier("link-storage")
                }
                if let r = h.replication {
                    Section("Replication") {
                        NavigationLink { ReplicationView(target: target) } label: {
                            Label { Text(replicationLine(r)) } icon: { SeverityIcon(severity: r.severity) }
                        }
                        .accessibilityIdentifier("link-replication")
                    }
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the server", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if health == nil && loading { ProgressView() }
        }
        .navigationTitle("Health")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    // MARK: sections

    private func server(_ h: PostgresFullHealth) -> some View {
        Section("Server") {
            LabeledContent("Version", value: h.version)
            LabeledContent("Role", value: h.quick.inRecovery ? "Standby (in recovery)" : "Primary")
            LabeledContent("Up for", value: OracleHealth.duration(h.uptimeSeconds))
            LabeledContent("Autovacuum", value: h.autovacuumOn ? "On" : "Off")
            if let wal = h.walBytes { LabeledContent("WAL on disk", value: Tablespaces.format(wal)) }
        }
    }

    private func connections(_ h: PostgresFullHealth) -> some View {
        let q = h.quick
        let fraction = q.maxConnections > 0 ? Double(q.connections) / Double(q.maxConnections) : 0
        let severity: Severity = fraction >= 0.9 ? .critical : (fraction >= 0.8 ? .warning : .ok)
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SeverityIcon(severity: severity)
                    Text("Connections").font(.headline)
                    Spacer()
                    Text("\(q.connections) / \(q.maxConnections)").font(.headline.monospacedDigit()).foregroundStyle(severity.color)
                }
                UsageBar(used: Int64(q.connections), free: Int64(max(0, q.maxConnections - q.connections)), growth: 0, severity: severity)
                HStack(spacing: 6) {
                    Badge(text: "\(h.connections.active) active", color: .green)
                    Badge(text: "\(h.connections.idle) idle", color: .blue)
                    if h.connections.idleInTransaction > 0 { Badge(text: "\(h.connections.idleInTransaction) idle in transaction", color: .orange) }
                    if h.connections.other > 0 { Badge(text: "\(h.connections.other) other", color: .gray) }
                }
            }
            .padding(.vertical, 2)
        } footer: {
            if !h.seesAllSessions {
                Text("This user only sees its own sessions' details, so the session figures may be low. GRANT pg_monitor TO <user>; shows everyone's.")
                    .accessibilityIdentifier("limitedVisibility")
            }
        }
    }

    private func wraparound(_ h: PostgresFullHealth) -> some View {
        Section {
            ForEach(h.databases) { d in
                let sev: Severity = d.xidAge >= 1_500_000_000 ? .critical : (d.xidAge >= 1_000_000_000 ? .warning : .ok)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        SeverityIcon(severity: sev)
                        Text(d.name).font(.headline)
                        Spacer()
                        Text("\(d.xidAge / 1_000_000) M").font(.headline.monospacedDigit()).foregroundStyle(sev.color)
                    }
                    UsageBar(used: d.xidAge, free: max(0, 2_100_000_000 - d.xidAge), growth: 0, severity: sev)
                    if let size = d.sizeBytes { Text("\(Tablespaces.format(size))").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 2)
                .accessibilityIdentifier("xidAge-\(d.name)")
            }
        } header: { Text("Transaction ID age") } footer: {
            Text("Each database may only get about 2,100 million transactions old before vacuum must freeze it, or it stops accepting writes. Autovacuum normally keeps this far below 200 million.")
        }
    }

    private func transactions(_ h: PostgresFullHealth) -> some View {
        Section("Transactions") {
            LabeledContent("Oldest open transaction", value: h.oldestTransactionSeconds.map(OracleHealth.duration) ?? "none")
            LabeledContent("Longest idle in transaction", value: h.quick.idleInTransactionSeconds.map(OracleHealth.duration) ?? "none")
            LabeledContent("Blocked sessions", value: h.quick.blockedCount == 0 ? "none" : "\(h.quick.blockedCount), longest \(OracleHealth.duration(h.quick.longestBlockedSeconds ?? 0))")
            LabeledContent("Prepared transactions", value: h.preparedTransactions == 0 ? "none" : "\(h.preparedTransactions), oldest \(OracleHealth.duration(h.oldestPreparedSeconds ?? 0))")
        }
    }

    private func vacuum(_ h: PostgresFullHealth) -> some View {
        Section {
            if h.deadTables.isEmpty {
                Text("No table has dead rows waiting.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(h.deadTables) { t in
                let sev: Severity = t.dead >= 100_000 && t.deadFraction >= 0.5 ? .critical : (t.dead >= 10_000 && t.deadFraction >= 0.2 ? .warning : .ok)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(t.id).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(String(format: "%.0f%%", t.deadFraction * 100)).font(.headline.monospacedDigit()).foregroundStyle(sev == .ok ? Color.primary : sev.color)
                    }
                    UsageBar(used: t.dead, free: t.live, growth: 0, severity: sev == .ok ? .warning : sev)
                    Text("\(t.dead) dead, \(t.live) live rows · last autovacuum " + (t.lastAutovacuum.map { $0.formatted(.relative(presentation: .named)) } ?? "never"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .accessibilityIdentifier("deadTable-\(t.id)")
            }
        } header: { Text("Dead rows (this database)") } footer: {
            Text("Warning from 20 % dead rows (at least 10,000), critical from 50 % (at least 100,000). A VACUUM reclaims them; the screen never runs one.")
        }
    }

    private func activity(_ h: PostgresFullHealth) -> some View {
        Section {
            LabeledContent("Cache hit", value: h.cacheHitFraction.map { String(format: "%.1f %%", $0 * 100) } ?? "no data yet")
            LabeledContent("Deadlocks", value: "\(h.deadlocks)")
        } header: { Text("Since statistics were last reset") } footer: {
            Text("Cache hit is the share of block requests served from memory; below 90 % (with enough traffic) is flagged.")
        }
    }

    private func replicationLine(_ r: ReplicationStatus) -> String {
        if r.severity != .ok { return PostgresHealth.replicationDetail(r) }
        return r.role == "primary" ? "\(r.replicas.count) standby\(r.replicas.count == 1 ? "" : "s"), \(r.slots.count) slot\(r.slots.count == 1 ? "" : "s"): all fine" : "This standby is replaying normally"
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            health = try await backend.postgresHealth()
            error = nil
        } catch {
            health = nil
            self.error = error.localizedDescription
        }
    }
}
