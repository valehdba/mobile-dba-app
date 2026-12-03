import SwiftUI

/// F63: what changed in the configuration between the looks this phone has had at it.
struct ConfigHistoryView: View {
    @ObservedObject private var store = ConfigHistoryStore.shared
    let databaseID: UUID?
    @State private var confirm = false

    private var states: [ConfigState] { databaseID.map { store.states($0) } ?? [] }

    var body: some View {
        List {
            let steps = ConfigHistoryRules.timeline(states)
            if steps.isEmpty {
                Section { Text(states.isEmpty ? "Nothing recorded yet. Every time this screen is opened the changed settings are remembered; open it again later to see what changed in between." : "No change seen yet: the settings were the same every time they were looked at.")
                    .font(.footnote).accessibilityIdentifier("configHistoryEmpty") }
            }
            ForEach(steps) { step in
                Section {
                    if step.changes.isEmpty { Text("No setting changed").foregroundStyle(.secondary) }
                    ForEach(step.changes) { c in Text(c.text).font(.callout.monospaced()).accessibilityIdentifier("configChange-\(c.name)") }
                } header: { Text("Between \(step.after.formatted(date: .abbreviated, time: .shortened)) and \(step.before.formatted(date: .abbreviated, time: .shortened))") }
            }
            if let first = states.first {
                Section {
                    Text("Looked at \(states.count) time\(states.count == 1 ? "" : "s") with a different result since \(first.since.formatted(date: .abbreviated, time: .omitted)). Last seen \(states.last?.lastSeen.formatted(date: .abbreviated, time: .shortened) ?? "").")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Forget this history", role: .destructive) { confirm = true }.accessibilityIdentifier("configHistoryForget")
                } footer: {
                    Text("Only settings that differ from the default are kept, on this iPhone only, outside backups. The server does not say who changed a setting: this shows between which two looks it happened.")
                }
            }
        }
        .navigationTitle("Configuration history")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Forget the configuration history of this database?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { if let id = databaseID { store.remove(id) } }
        }
    }
}
