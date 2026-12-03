import SwiftUI

/// F47: pgBackRest backups of this database server, read over SSH. Read-only.
struct PgBackrestView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var runAs = ""
    @State private var stanza = ""
    @State private var warnHours = 48
    @State private var stanzas: [BackrestStanza]?
    @State private var error: String?
    @State private var busy = false
    @State private var checkedAt: Date?

    private var database: DirectDatabase? { settings.database(for: target) }
    private var limits: Pgbackrest.Limits { Pgbackrest.Limits(warnHours: warnHours).clamped }
    private var key: String { "backups.\(target.id)" }

    var body: some View {
        List {
            Section {
                TextField("Run as (empty: the SSH user)", text: $runAs).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("backupRunAs")
                TextField("Stanza (empty: all)", text: $stanza).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("backupStanza")
                Stepper("Warn when older than \(warnHours) h", value: $warnHours, in: 1 ... 8760, step: 12).accessibilityIdentifier("backupWarnHours")
                Button { Task { await check() } } label: { Label("Check backups", systemImage: "externaldrive.badge.checkmark") }
                    .disabled(busy).accessibilityIdentifier("backupCheck")
            } header: { Text("pgBackRest over SSH") } footer: {
                Text("Runs `pgbackrest info --output=json` on the server through this database's SSH login (Face ID first) and only reads the answer. With a user in \"Run as\" it runs `sudo -n -u <user> …`, which needs sudo without a password for that command. Nothing you type is run as shell text.")
            }
            if busy { Section { ProgressView() } }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("backupError") } }
            if let stanzas {
                if stanzas.isEmpty { Section { Text("pgBackRest has no stanza configured on this server.").accessibilityIdentifier("backupNoStanza") } }
                ForEach(stanzas) { s in stanzaSection(s) }
                if let checkedAt { Section { Text("Checked \(checkedAt.formatted(date: .omitted, time: .standard))").font(.footnote).foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle("Backups")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: restore)
        .onChange(of: runAs) { save() }
        .onChange(of: stanza) { save() }
        .onChange(of: warnHours) { save() }
    }

    @ViewBuilder private func stanzaSection(_ s: BackrestStanza) -> some View {
        let found = Pgbackrest.findings(s, limits: limits)
        Section {
            if found.isEmpty {
                Label("Backups look fine", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("backupOK-\(s.name)")
            } else {
                ForEach(Array(found.enumerated()), id: \.offset) { _, issue in
                    Label {
                        Text(issue.text).font(.subheadline)
                    } icon: {
                        Image(systemName: issue.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(issue.severity == .critical ? .red : .orange)
                    }.accessibilityIdentifier("backupIssue-\(s.name)")
                }
            }
            if let last = s.last {
                line("Newest", "\(last.type) · \(OracleHealth.duration(Date().timeIntervalSince(last.stop))) ago", id: "backupLast-\(s.name)")
                if let size = last.repoSize { line("Size in the repository", formatBytes(size), id: "backupRepoSize-\(s.name)") }
            }
            if let f = s.lastFull { line("Newest full", "\(OracleHealth.duration(Date().timeIntervalSince(f.stop))) ago", id: "backupFull-\(s.name)") }
            if let min = s.archiveMin, let max = s.archiveMax { line("WAL archive", "\(String(min.suffix(8)))…\(String(max.suffix(8)))", id: "backupArchive-\(s.name)") }
            if s.backupRunning { Label("A backup is running now", systemImage: "arrow.triangle.2.circlepath").font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Stanza \(s.name) · \(s.backups.count) backups") }
        if !s.backups.isEmpty {
            Section("Recent backups") {
                ForEach(s.backups.suffix(6).reversed()) { b in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack { Text(b.label).font(.subheadline.monospaced()); Spacer(); Text(b.type).font(.caption).foregroundStyle(.secondary) }
                        Text(b.stop.formatted(date: .abbreviated, time: .shortened) + (b.repoSize.map { " · \(formatBytes($0))" } ?? "") + (b.error ? " · errors" : ""))
                            .font(.caption).foregroundStyle(b.error ? .red : .secondary)
                    }.accessibilityElement(children: .combine).accessibilityIdentifier("backupRow-\(b.label)")
                }
            }
        }
    }

    private func line(_ title: LocalizedStringKey, _ value: String, id: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary) }.font(.subheadline).accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }

    private struct Saved: Codable { var runAs = "", stanza = "", warnHours = 48 }
    private func restore() {
        guard let data = UserDefaults.standard.data(forKey: key), let v = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        runAs = v.runAs; stanza = v.stanza; warnHours = v.warnHours
    }
    private func save() {
        if let data = try? JSONEncoder().encode(Saved(runAs: runAs, stanza: stanza, warnHours: warnHours)) { UserDefaults.standard.set(data, forKey: key) }
    }

    @MainActor private func check() async {
        guard let db = database else { error = "This database was removed."; return }
        busy = true; error = nil; defer { busy = false }
        let ssh = SSHTarget(host: db.ssh.effectiveHost(dbHost: db.host), port: db.ssh.port, username: db.ssh.username, password: settings.sshPassword(for: db),
                            privateKey: db.ssh.useKey ? settings.sshKey(for: db) : "")
        do {
            try await BiometricGate.authenticate(reason: "Check the backups on \(ssh.host)")
            var executable = "pgbackrest"
            #if DEBUG
            executable = UserDefaults.standard.string(forKey: "pgbackrestExecutable") ?? executable          // UI tests: a stand-in that prints pgBackRest JSON
            #endif
            stanzas = try await BackupRunner.check(ssh, runAs: runAs, stanza: stanza, trusted: settings.trustedFingerprint(host: ssh.host, port: ssh.port), executable: executable)
            checkedAt = Date()
        } catch {
            if !(error is CancellationError) { stanzas = nil; self.error = error.localizedDescription }
        }
    }
}
