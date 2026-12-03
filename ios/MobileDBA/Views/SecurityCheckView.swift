import SwiftUI

/// F53: a read-only security check. Every line says what was found, or that it could not be checked.
struct SecurityCheckView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var items: [SecurityItem]?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let items {
                let found = SecurityRules.findings(items)
                Section {
                    if found.isEmpty { Label("Nothing needs attention", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("securityOK") }
                    else { Label("\(found.count) thing\(found.count == 1 ? "" : "s") to look at", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityIdentifier("securityCount") }
                } footer: { Text("Read-only: the catalogs and settings. \"Not checked\" means this user may not read what the check needs. The access rules (pg_hba.conf) have their own screen under Access rules.") }
                Section {
                    ForEach(items) { i in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .top) {
                                Image(systemName: symbol(i.level)).foregroundStyle(color(i.level))
                                Text(LocalizedStringKey(i.title)).font(.subheadline.weight(.semibold))
                            }
                            Text(i.detail).font(.caption).foregroundStyle(.secondary)
                            if !i.names.isEmpty { Text(i.names.prefix(8).joined(separator: ", ") + (i.names.count > 8 ? ", …" : "")).font(.caption.monospaced()) }
                        }
                        .accessibilityElement(children: .combine).accessibilityIdentifier("security-\(i.id)")
                    }
                }
            }
        }
        .overlay {
            if let error, items == nil { ContentUnavailableView("Cannot check", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if items == nil { ProgressView() }
        }
        .navigationTitle("Security check")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func symbol(_ l: SecurityLevel) -> String {
        switch l { case .ok: return "checkmark.circle.fill"; case .info: return "info.circle.fill"; case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"; case .notChecked: return "questionmark.circle" }
    }
    private func color(_ l: SecurityLevel) -> Color {
        switch l { case .ok: return .green; case .info: return .blue; case .warning: return .orange; case .critical: return .red; case .notChecked: return .secondary }
    }

    @MainActor private func load() async {
        do { items = SecurityRules.items(try await backend.securityFacts()); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
