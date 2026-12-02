import SwiftUI

/// F43: Tools > Extensions. Installed against available; the statement to update one is shown for copying, never run.
struct ExtensionsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: ExtensionReport?
    @State private var error: String?
    @State private var copied: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let r = report {
                let findings = Extensions.findings(r)
                if !findings.isEmpty {
                    Section("Worth a look") {
                        ForEach(findings) { f in
                            Label {
                                Text(f.text).font(.footnote).textSelection(.enabled)
                            } icon: {
                                Image(systemName: f.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill").foregroundStyle(f.severity == .warning ? .orange : .blue)
                            }.accessibilityIdentifier("extFinding")
                        }
                    }
                }
                Section {
                    ForEach(r.installed) { e in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(e.name).font(.callout.monospaced().bold())
                                Spacer()
                                Text(e.installedVersion).font(.callout.monospacedDigit())
                                if e.updateAvailable { Image(systemName: "arrow.up.circle.fill").foregroundStyle(.orange) }
                            }
                            if let c = e.comment { Text(c).font(.caption).foregroundStyle(.secondary) }
                            Text("schema \(e.schema)" + (e.updateAvailable ? " · \(e.defaultVersion ?? "") available" : ""))
                                .font(.caption2).foregroundStyle(e.updateAvailable ? .orange : .secondary)
                            if e.updateAvailable {
                                Button { UIPasteboard.general.string = e.updateStatement; copied = e.name } label: {
                                    Label(copied == e.name ? "Copied" : "Copy \(e.updateStatement)", systemImage: copied == e.name ? "checkmark" : "doc.on.doc").font(.caption)
                                }.buttonStyle(.borderless).accessibilityIdentifier("extCopy-\(e.name)")
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("ext-\(e.name)")
                    }
                } header: { Text("Installed (\(r.installed.count))") } footer: {
                    Text("PostgreSQL \(r.serverVersion). Read-only: an update runs the extension's own script as a superuser, so the statement is for you to run.")
                }
                Section {
                    ForEach(r.available) { a in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(a.name).font(.callout.monospaced()); Spacer(); Text(a.defaultVersion).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                            if let c = a.comment { Text(c).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                } header: { Text("Available, not installed (\(r.available.count))") }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read the extensions", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("Extensions")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { report = try await backend.extensionReport(); error = nil }
        catch { if !(error is CancellationError) { report = nil; self.error = error.localizedDescription } }
    }
}
