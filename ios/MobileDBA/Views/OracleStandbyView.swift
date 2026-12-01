import SwiftUI

/// F7: ASM disk groups and Data Guard. Read-only.
struct OracleStandbyView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: OracleDirect.StandbyReport?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        List {
            if let r = report {
                let issues = StandbyRules.assess(asm: r.asm, guardInfo: r.guardInfo)
                Section("Needs attention") {
                    if issues.isEmpty { Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("standbyAllClear") }
                    ForEach(issues, id: \.self) { i in Label { Text(i.text).font(.callout) } icon: { SeverityIcon(severity: i.severity) }.accessibilityIdentifier("standbyIssue") }
                }
                Section {
                    if r.asm.isEmpty { Text("No ASM disk groups: this instance does not use ASM.").foregroundStyle(.secondary).accessibilityIdentifier("asmNone") }
                    ForEach(r.asm) { g in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(g.name).font(.headline); Badge(text: g.redundancy.lowercased(), color: .blue); Spacer()
                                Text("\(formatBytes(g.usedMB * 1_048_576)) of \(formatBytes(g.totalMB * 1_048_576))").font(.caption.monospacedDigit()) }
                            ProgressView(value: g.usedFraction).tint(g.usedFraction > 0.9 ? .red : (g.usedFraction > 0.8 ? .orange : .blue))
                            if let u = g.usableFileMB { Text("usable \(formatBytes(u * 1_048_576)) after mirroring").font(.caption).foregroundStyle(.secondary) }
                            if g.state != "MOUNTED" && g.state != "CONNECTED" { Text(g.state.lowercased()).font(.caption).foregroundStyle(.red) }
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("asm-\(g.name)")
                    }
                } header: { Text("ASM disk groups") } footer: { Text("Usable space is what is left after mirroring and the reserve to rebuild a failed disk: the number that matters.") }
                Section("Data Guard") {
                    if let dg = r.guardInfo {
                        LabeledContent("Role", value: dg.role.capitalized).accessibilityIdentifier("dgRole")
                        LabeledContent("Protection mode", value: dg.protectionMode.capitalized)
                        LabeledContent("Switchover", value: dg.switchoverStatus.capitalized)
                        if !dg.configured { Text("No standby is configured: this is a stand-alone database.").foregroundStyle(.secondary).accessibilityIdentifier("dgNone") }
                        ForEach(dg.stats, id: \.name) { s in
                            LabeledContent(s.name.capitalized, value: s.seconds.map { OracleHealth.duration($0) } ?? (s.value.isEmpty ? "n/a" : s.value))
                        }
                        if dg.isStandby { LabeledContent("Redo apply", value: dg.recoveryProcess?.capitalized ?? "not running") }
                    }
                }
                if !r.notes.isEmpty { Section("Not readable") { ForEach(r.notes, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) } } }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if loading && report == nil { ProgressView() }
        }
        .navigationTitle("Data Guard and ASM")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        guard let db = settings.database(for: target) else { error = "This database was removed."; return }
        do { report = try await OracleDirect.standbyReport(db, password: settings.password(for: db)); error = nil }
        catch { report = nil; self.error = DirectErrors.describe(error) }
    }
}
