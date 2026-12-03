import SwiftUI

/// F59: advice on the configuration. The statements are shown to copy and never run.
struct ConfigAdviceView: View {
    let advice: [ConfigAdvice]
    @State private var copied: String?

    var body: some View {
        List {
            if advice.isEmpty { Section { Label("Nothing to suggest", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("adviceNone") } }
            ForEach(advice) { a in
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(a.setting).font(.subheadline.monospaced().weight(.semibold)); Spacer(); Text("now: \(a.current)").font(.caption.monospaced()).foregroundStyle(.secondary) }
                            Text(a.text).font(.footnote)
                        }
                    } icon: {
                        Image(systemName: a.level == .critical ? "xmark.octagon.fill" : (a.level == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"))
                            .foregroundStyle(a.level == .critical ? .red : (a.level == .warning ? .orange : .blue))
                    }
                    Button { UIPasteboard.general.string = a.statement; copied = a.id } label: {
                        Label(copied == a.id ? "Copied" : a.statement, systemImage: copied == a.id ? "checkmark" : "doc.on.doc").font(.caption.monospaced()).multilineTextAlignment(.leading)
                    }.buttonStyle(.borderless).accessibilityIdentifier("adviceCopy-\(a.setting)")
                }
            }
            Section {} footer: {
                Text("Advice from the settings alone: it cannot see the machine (memory, disks, load), so notes are only true for most servers. The statements are shown to copy, never run from the phone. ALTER SYSTEM writes postgresql.auto.conf; test a change on a copy first.")
            }
        }
        .navigationTitle("Configuration advice")
        .navigationBarTitleDisplayMode(.inline)
    }
}
