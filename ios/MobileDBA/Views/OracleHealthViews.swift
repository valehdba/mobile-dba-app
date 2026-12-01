import SwiftUI

// Oracle health: an overview of what needs attention, and the screens it links to. All read-only.

private func stamp(_ date: Date?) -> String { date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "-" }

struct OracleHealthView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var health: InstanceHealth?
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let h = health {
                let issues = OracleHealth.assess(h)
                Section("Needs attention") {
                    if issues.isEmpty {
                        Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityIdentifier("healthAllClear")
                    }
                    ForEach(issues, id: \.self) { issue in
                        Label { Text(issue.text).font(.callout) } icon: { SeverityIcon(severity: issue.severity) }
                            .accessibilityIdentifier("healthIssue")
                    }
                }
                Section("Instance") {
                    LabeledContent("Database", value: h.databaseName)
                    LabeledContent("Instance", value: h.instanceName)
                    LabeledContent("Version", value: h.version)
                    LabeledContent("Host", value: h.host)
                    LabeledContent("Status", value: "\(h.status) · \(h.openMode)")
                    LabeledContent("Role", value: h.role.capitalized)
                    LabeledContent("Archive log mode", value: h.logMode == "ARCHIVELOG" ? "On" : "Off")
                    LabeledContent("Up for", value: OracleHealth.duration(h.uptimeSeconds))
                }
                Section {
                    if let s = h.sessions { limitRow(s) }
                    if let p = h.processes { limitRow(p) }
                    if let fra = h.recoveryArea {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                SeverityIcon(severity: fra.severity)
                                Text("Recovery area").font(.headline)
                                Spacer()
                                Text(String(format: "%.0f%%", fra.fraction * 100)).font(.headline.monospacedDigit()).foregroundStyle(fra.severity.color)
                            }
                            UsageBar(used: fra.effectiveUsedBytes, free: max(0, fra.limitBytes - fra.effectiveUsedBytes), growth: 0, severity: fra.severity)
                            Text("\(Tablespaces.format(fra.effectiveUsedBytes)) of \(Tablespaces.format(fra.limitBytes)) in use"
                                 + (fra.reclaimableBytes > 0 ? " · \(Tablespaces.format(fra.reclaimableBytes)) reclaimable" : "") + " · \(fra.files) files")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                } header: { Text("Limits") } footer: {
                    Text("New connections fail when sessions or processes reach their limit; archiving stops when the recovery area is full.")
                }
                Section("Checks") {
                    NavigationLink { AlertLogView(target: target) } label: { Label("Alert log errors", systemImage: "exclamationmark.bubble") }
                        .accessibilityIdentifier("link-alertLog")
                    NavigationLink { BackupsView(target: target) } label: {
                        row("RMAN backups", "externaldrive.badge.timemachine",
                            subtitle: h.lastBackupAgeSeconds.map { "last success \(Backups.age($0)) ago" } ?? (h.backupsReadable ? "none recorded" : nil))
                    }
                    .accessibilityIdentifier("link-backups")
                    NavigationLink { OracleStandbyView(target: target) } label: { Label("Data Guard and ASM", systemImage: "externaldrive.connected.to.line.below") }
                        .accessibilityIdentifier("link-standby")
                    NavigationLink { LongOpsView(target: target) } label: { Label("Long operations", systemImage: "hourglass") }
                        .accessibilityIdentifier("link-longOps")
                    NavigationLink { AccountsView(target: target) } label: {
                        row("Locked and expiring accounts", "person.crop.circle.badge.exclamationmark",
                            subtitle: h.problemAccounts.map { $0 == 0 ? "none" : "\($0) to look at" })
                    }
                    .accessibilityIdentifier("link-accounts")
                    if let invalid = h.invalidObjects {
                        LabeledContent("Invalid objects", value: "\(invalid)")
                    }
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the instance", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if health == nil && loading { ProgressView() }
        }
        .navigationTitle("Health")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ title: String, _ symbol: String, subtitle: String?) -> some View {
        Label {
            VStack(alignment: .leading) {
                Text(title)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
        } icon: { Image(systemName: symbol) }
    }

    private func limitRow(_ u: LimitUsage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SeverityIcon(severity: u.severity)
                Text(u.name.capitalized).font(.headline)
                Spacer()
                Text(u.limit.map { "\(u.current) / \($0)" } ?? "\(u.current) (no limit)").font(.headline.monospacedDigit()).foregroundStyle(u.severity.color)
            }
            if let limit = u.limit {
                UsageBar(used: Int64(u.current), free: Int64(max(0, limit - u.current)), growth: 0, severity: u.severity)
            }
            Text(u.counted ? "Counted from v$session / v$process in this pluggable database; the limit is the instance parameter."
                           : "Highest since startup: \(u.peak ?? u.current)").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            health = try await backend.health()
            error = nil
        } catch {
            health = nil
            self.error = error.localizedDescription
        }
    }
}

// MARK: - alert log

struct AlertLogView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    enum Window: Int, CaseIterable, Identifiable {
        case hour = 1, day = 24, week = 168
        var id: Int { rawValue }
        var label: String { self == .hour ? "1 h" : (self == .day ? "24 h" : "7 days") }
    }

    @State private var window: Window = .day
    @State private var entries: [AlertEntry] = []
    @State private var pluggable: String?     // set when connected to a pluggable database
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let pluggable {
                Section {
                    Label("Connected to the pluggable database \(pluggable). It logs only its own messages; errors of the instance (storage, archiving, crashes) are logged for the container database. Connect to its root service to see them.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("alertPdbNote")
                }
            }
            Section {
                Picker("Period", selection: $window) { ForEach(Window.allCases) { Text($0.label).tag($0) } }.pickerStyle(.segmented)
            } footer: { Text("ORA- and TNS- messages from the database alert log, newest first (up to 100). Internal errors (ORA-00600, ORA-07445) and a full recovery area are marked critical. Needs SELECT on sys.v_$diag_alert_ext.") }
            ForEach(entries) { e in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        SeverityIcon(severity: e.severity)
                        Text(stamp(e.time)).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(e.text).font(.footnote.monospaced()).textSelection(.enabled).foregroundStyle(e.severity == .critical ? e.severity.color : .primary)
                }
                .accessibilityIdentifier("alertEntry")
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the alert log", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if entries.isEmpty && !loading {
                ContentUnavailableView("No errors", systemImage: "checkmark.circle", description: Text("No ORA- or TNS- messages in this period."))
                    .accessibilityIdentifier("alertEmpty")
            }
        }
        .navigationTitle("Alert log")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: window) { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let log = try await backend.alertLog(hours: window.rawValue)
            entries = log.entries
            pluggable = log.isPluggable ? log.container : nil
            error = nil
        } catch {
            entries = []
            pluggable = nil
            self.error = error.localizedDescription
        }
    }
}

// MARK: - RMAN

struct BackupsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var jobs: [BackupJob] = []
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            ForEach(jobs) { j in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        SeverityIcon(severity: j.severity)
                        Text(j.inputType.replacingOccurrences(of: "_", with: " ")).font(.headline)
                        Spacer()
                        Text(j.status.capitalized).font(.caption).foregroundStyle(j.severity == .ok ? Color.secondary : j.severity.color)
                    }
                    Text("\(stamp(j.start)) · took \(OracleHealth.duration(j.elapsedSeconds)) · \(Tablespaces.format(j.outputBytes)) written")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("backupJob")
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read backups", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if jobs.isEmpty && !loading {
                ContentUnavailableView("No RMAN jobs recorded", systemImage: "externaldrive.badge.xmark",
                                       description: Text("Backups made with other tools do not show here."))
                    .accessibilityIdentifier("backupsEmpty")
            }
        }
        .navigationTitle("RMAN backups")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            jobs = try await backend.backupJobs()
            error = nil
        } catch {
            jobs = []
            self.error = error.localizedDescription
        }
    }
}

// MARK: - long operations

struct LongOpsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var ops: [LongOperation] = []
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section {
                ForEach(ops) { op in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(op.operation).font(.headline).lineLimit(1)
                            Spacer()
                            Text(String(format: "%.0f%%", op.fraction * 100)).font(.headline.monospacedDigit())
                        }
                        ProgressView(value: op.fraction)
                        Text([op.user, op.target].compactMap { $0 }.joined(separator: " · ")
                             + " · elapsed \(OracleHealth.duration(op.elapsedSeconds)) · about \(OracleHealth.duration(op.remainingSeconds)) left")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("session \(op.id)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("longOp")
                }
            } footer: {
                Text("Operations Oracle tracks in v$session_longops (full scans, index builds, backups, parallel work) that made progress in the last 5 minutes.")
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read long operations", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if ops.isEmpty && !loading {
                ContentUnavailableView("Nothing long is running", systemImage: "checkmark.circle").accessibilityIdentifier("longOpsEmpty")
            }
        }
        .navigationTitle("Long operations")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            ops = try await backend.longOperations()
            error = nil
        } catch {
            ops = []
            self.error = error.localizedDescription
        }
    }
}

// MARK: - accounts

struct AccountsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var accounts: [AccountIssue] = []
    @State private var error: String?
    @State private var loading = false
    @State private var copied: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section {
                ForEach(accounts) { a in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            SeverityIcon(severity: a.severity)
                            Text(a.username).font(.headline)
                            Spacer()
                            Text(a.status.capitalized).font(.caption).foregroundStyle(a.severity == .ok ? Color.secondary : a.severity.color)
                        }
                        Text(a.explanation).font(.caption).foregroundStyle(.secondary)
                        Text("profile \(a.profile)" + (a.expiryDate.map { " · password expires \(stamp($0))" } ?? "")
                             + (a.lockDate.map { " · locked \(stamp($0))" } ?? ""))
                            .font(.caption2).foregroundStyle(.tertiary)
                        if let script = a.unlockScript {
                            Text(script).font(.footnote.monospaced()).textSelection(.enabled)
                            Button {
                                UIPasteboard.general.string = script
                                copied = a.username
                            } label: { Label(copied == a.username ? "Copied" : "Copy unlock script", systemImage: copied == a.username ? "checkmark" : "doc.on.doc") }
                                .buttonStyle(.borderless).font(.footnote)
                                .accessibilityIdentifier("copyUnlock-\(a.username)")
                        }
                    }
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("account-\(a.username)")
                }
            } footer: {
                Text("Locked and expired accounts, and passwords that expire within 7 days (accounts Oracle ships are left out). This screen never changes an account: copy the script and run it where you administer the database.")
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read accounts", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if accounts.isEmpty && !loading {
                ContentUnavailableView("No account problems", systemImage: "checkmark.circle").accessibilityIdentifier("accountsEmpty")
            }
        }
        .navigationTitle("Accounts")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            accounts = try await backend.accountIssues()
            error = nil
        } catch {
            accounts = []
            self.error = error.localizedDescription
        }
    }
}
