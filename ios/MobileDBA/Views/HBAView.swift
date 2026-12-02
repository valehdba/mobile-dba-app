import SwiftUI

/// F35: Tools > Access rules. The server's pg_hba.conf in order, what is wrong with it, and "which rule would decide this connection?". Read-only.
struct HBAView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var rules: [HBARule] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var probe = ConnectionProbe()
    @State private var asked = false

    private var backend: Backend { settings.backend(for: target) }
    private var findings: [HBAFinding] { HBA.findings(rules) }
    private var result: HBAResult { HBA.match(rules, probe) }
    private var decided: Int? {
        guard asked else { return nil }
        switch result { case let .matched(r), let .cannotTell(r, _): return r.line; case .noRule: return nil }
    }
    private var probeReady: Bool { !probe.user.isEmpty && (probe.replication || !probe.database.isEmpty) && (probe.kind == .local || !probe.address.isEmpty) }

    var body: some View {
        List {
            if loaded, error == nil {
                if !findings.isEmpty {
                    Section("Needs attention") {
                        ForEach(findings) { f in
                            Label {
                                Text(f.text).font(.footnote)
                            } icon: {
                                Image(systemName: f.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(f.severity == .critical ? .red : .orange)
                            }.accessibilityIdentifier("hbaFinding")
                        }
                    }
                }
                Section {
                    Picker("Connection", selection: $probe.kind) { ForEach(ConnectionProbe.Kind.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                        .accessibilityIdentifier("probeKind")
                    TextField("User", text: $probe.user).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("probeUser")
                    if !probe.replication { TextField("Database", text: $probe.database).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("probeDatabase") }
                    if probe.kind != .local {
                        TextField("Client address (IP)", text: $probe.address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.numbersAndPunctuation)
                            .accessibilityIdentifier("probeAddress")
                    }
                    Toggle("Replication connection", isOn: $probe.replication).accessibilityIdentifier("probeReplication")
                    Button("Which rule decides?") { asked = true }.disabled(!probeReady).accessibilityIdentifier("probeAsk")
                    if asked, probeReady {
                        Text(HBA.sentence(result)).font(.subheadline).accessibilityIdentifier("probeResult")
                    }
                } header: { Text("Try a connection") } footer: {
                    Text("Checks the rules in order, the way PostgreSQL does, and stops at the first that decides. A group (+role), a file (@file), samerole, a host name and samehost / samenet depend on things not known here: it says so instead of guessing.")
                }
                Section {
                    ForEach(rules) { r in row(r) }
                } header: { Text("\(rules.count) rules, first match wins") } footer: {
                    Text("From the pg_hba_file_rules view. This shows the file as the server last read it; a change to the file counts after a reload.")
                }
            }
        }
        .onChange(of: probe) { asked = false }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the access rules", systemImage: "lock.slash", description: Text(error)).accessibilityIdentifier("hbaError") }
            else if !loaded { ProgressView() }
        }
        .navigationTitle("Access rules")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ r: HBARule) -> some View {
        let isDecider = decided == r.line
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("\(r.line)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                Text(r.type ?? "?").font(.callout.monospaced())
                Spacer()
                Text(r.method ?? (r.error != nil ? "invalid" : "?")).font(.callout.monospaced().weight(.semibold)).foregroundStyle(color(r))
            }
            Text("\(r.databases.joined(separator: ",")) · \(r.users.joined(separator: ","))" + (r.addressText.map { " · \($0)" } ?? "")).font(.caption.monospaced()).foregroundStyle(.secondary)
            if let e = r.error { Text(e).font(.caption).foregroundStyle(.red) }
        }
        .padding(.vertical, 2)
        .listRowBackground(isDecider ? Color.accentColor.opacity(0.15) : nil)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("hbaRule-\(r.line)")
    }

    private func color(_ r: HBARule) -> Color {
        if r.error != nil { return .red }
        switch r.method ?? "" { case "trust": return .red; case "reject": return .secondary; case "password", "md5": return .orange; default: return .green }
    }

    @MainActor private func load() async {
        do { rules = try await backend.hbaRules(); error = nil }
        catch { if !(error is CancellationError) { rules = []; self.error = error.localizedDescription } }
        loaded = true
    }
}
