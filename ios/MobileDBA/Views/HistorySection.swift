import SwiftUI

/// Settings > History (F21): the switch, how much is stored, and clearing it.
struct HistorySection: View {
    @ObservedObject private var store = HistoryStore.shared
    @State private var enabled = HistoryStore.enabled()
    @State private var confirm = false

    var body: some View {
        Section {
            Toggle("Keep a day of history on this iPhone", isOn: Binding(get: { enabled }, set: { on in
                enabled = on
                UserDefaults.standard.set(on, forKey: HistoryStore.enabledKey)
                if !on { store.clear() }            // switching it off also forgets what was kept
            }))
            .accessibilityIdentifier("historyToggle")
            if enabled {
                Text(store.sampleCount == 0 ? "Nothing stored yet." : "\(store.sampleCount) samples, \(ByteCountFormatter.string(fromByteCount: Int64(max(store.fileBytes, store.sampleCount * 60)), countStyle: .file))")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("historySize")
                Button("Clear history", role: .destructive) { confirm = true }
                    .disabled(store.sampleCount == 0).accessibilityIdentifier("historyClearAll")
            }
        } header: { Text("History") } footer: {
            Text("Small charts of connections, cache hit ratio and waiting sessions for the last 24 hours (Tools > History). Only numbers are stored, in a file inside this app, not in backups and never sent anywhere. It fills while the app is open and when iOS lets the alert check run.")
        }
        .confirmationDialog("Clear the history of every database?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { store.clear() }
        }
    }
}
