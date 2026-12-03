import SwiftUI

/// F64: disk, load and memory of the machine, over SSH. Read-only.
struct ServerResourcesView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var resources: ServerResources?
    @State private var error: String?
    @State private var busy = false
    @State private var checkedAt: Date?

    private var database: DirectDatabase? { settings.database(for: target) }

    var body: some View {
        List {
            Section {
                Button { Task { await check() } } label: { Label(resources == nil ? "Check the server" : "Check again", systemImage: "gauge.with.dots.needle.67percent") }.disabled(busy).accessibilityIdentifier("resourcesCheck")
            } footer: { Text("Reads disk space, load, memory and uptime through this database's SSH login (Face ID first) with one fixed command: nothing you type is run. Load and memory need a Linux server.") }
            if busy { Section { ProgressView() } }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("resourcesError") } }
            if let r = resources {
                let found = ServerResourceRules.findings(r)
                Section {
                    if found.isEmpty { Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("resourcesOK") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label { Text(i.text).font(.subheadline) } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(i.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("resourcesFinding")
                    }
                } header: { Text("Needs attention") }
                Section("Disks") {
                    ForEach(r.filesystems) { fs in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(fs.mount).font(.subheadline.weight(.semibold)).lineLimit(1); if r.dataFilesystem?.mount == fs.mount { Text("data").font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule()) }
                                Spacer(); Text("\(Int((fs.fraction * 100).rounded())) %").font(.subheadline.monospacedDigit()) }
                            ProgressView(value: fs.fraction).tint(fs.fraction >= 0.95 ? .red : (fs.fraction >= 0.85 ? .orange : .blue))
                            Text("\(formatBytes(fs.availableKB * 1024)) free of \(formatBytes((fs.usedKB + fs.availableKB) * 1024)) · \(fs.device)").font(.caption).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine).accessibilityIdentifier("disk-\(fs.mount)")
                    }
                    if r.filesystems.isEmpty { Text("No filesystem was reported.").foregroundStyle(.secondary) }
                }
                Section("Machine") {
                    if let l = r.load { line("Load (1 / 5 / 15 min)", String(format: "%.2f / %.2f / %.2f", l.one, l.five, l.fifteen) + (r.cores.map { " · \($0) cores" } ?? ""), id: "resLoad") }
                    if let t = r.memTotalKB, let a = r.memAvailableKB { line("Memory available", "\(formatBytes(a * 1024)) of \(formatBytes(t * 1024))", id: "resMemory") }
                    if let t = r.swapTotalKB, t > 0, let f = r.swapFreeKB { line("Swap used", "\(formatBytes((t - f) * 1024)) of \(formatBytes(t * 1024))", id: "resSwap") }
                    if let u = r.uptime { Text(u).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("resUptime") }
                    if r.load == nil && r.memTotalKB == nil { Text("Load and memory are only read on Linux.").font(.footnote).foregroundStyle(.secondary) }
                }
                if let checkedAt { Section { Text("Checked \(checkedAt.formatted(date: .omitted, time: .standard))").font(.footnote).foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle("Server resources")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func line(_ title: LocalizedStringKey, _ value: String, id: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }.font(.subheadline).accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }

    @MainActor private func check() async {
        guard let db = database else { error = "This database was removed."; return }
        busy = true; error = nil; defer { busy = false }
        let ssh = SSHTarget(host: db.ssh.effectiveHost(dbHost: db.host), port: db.ssh.port, username: db.ssh.username, password: settings.sshPassword(for: db),
                            privateKey: db.ssh.useKey ? settings.sshKey(for: db) : "")
        do {
            try await BiometricGate.authenticate(reason: "Check the resources of \(ssh.host)")
            let dataDir = (try? await settings.backend(for: target).settings())?.first { $0.name == "data_directory" }?.value
            let r = try await BackupRunner.run(ssh, command: ServerResourceRules.command, trusted: settings.trustedFingerprint(host: ssh.host, port: ssh.port))
            let parsed = ServerResourceRules.parse(r.output, dataDirectory: dataDir)
            if parsed.filesystems.isEmpty && parsed.load == nil { throw BackupError.failed("The server did not answer the way a Linux or Unix machine does (exit status \(r.exitStatus.map(String.init) ?? "?")).") }
            resources = parsed; checkedAt = Date()
        } catch {
            if !(error is CancellationError) { resources = nil; self.error = error.localizedDescription }
        }
    }
}
