import SwiftUI

/// F49: what holds back vacuum (old transactions, prepared transactions, slots, standby feedback). Read-only.
struct XminHoldersView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var report: XminReport?
    @State private var error: String?
    @State private var copied: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if let r = report {
                let found = XminRules.findings(r)
                Section {
                    if found.isEmpty { Label("Nothing is holding vacuum back", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("xminNone") }
                    ForEach(Array(found.enumerated()), id: \.offset) { _, i in
                        Label {
                            Text(i.text).font(.subheadline)
                        } icon: {
                            Image(systemName: i.severity == .critical ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(i.severity == .critical ? .red : .orange)
                        }.accessibilityIdentifier("xminFinding")
                    }
                } header: { Text("Needs attention") } footer: {
                    if r.limited { Text("This user cannot see other users' sessions, so old transactions of other users may be missing. Connect as a user with pg_read_all_stats to see them all.").accessibilityIdentifier("xminLimited") }
                }
                Section {
                    if r.holders.isEmpty { Text("No open transaction, prepared transaction, slot or standby holds a horizon.").foregroundStyle(.secondary) }
                    ForEach(r.holders) { h in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(h.title).font(.subheadline.weight(.semibold)).lineLimit(2); Spacer()
                                if let a = h.xminAge { Text(XIDForecast.ageShort(a)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) } }
                            if let d = h.detail { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                            if let s = h.seconds { Text("open for \(OracleHealth.duration(s))").font(.caption).foregroundStyle(.secondary) }
                            if let st = h.statement {
                                Button { UIPasteboard.general.string = st; copied = h.id } label: {
                                    Label(copied == h.id ? "Copied" : st, systemImage: copied == h.id ? "checkmark" : "doc.on.doc").font(.caption.monospaced())
                                }.buttonStyle(.borderless).accessibilityIdentifier("xminCopy")
                            }
                        }
                        .accessibilityElement(children: .contain).accessibilityIdentifier("xminHolder-\(h.kind.rawValue)")
                    }
                } header: { Text("What holds a horizon") } footer: {
                    Text("Sorted by how many transactions old the horizon is. Vacuum cannot remove a dead row, or freeze a table, past the oldest of these. A prepared transaction can only be ended with COMMIT PREPARED or ROLLBACK PREPARED: the statement is shown to copy, never run from here. End a session from Sessions, and drop an unused slot from Risks.")
                }
            }
        }
        .overlay {
            if let error, report == nil { ContentUnavailableView("Cannot read this", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if report == nil { ProgressView() }
        }
        .navigationTitle("What holds vacuum back")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do { report = try await backend.xminReport(); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
