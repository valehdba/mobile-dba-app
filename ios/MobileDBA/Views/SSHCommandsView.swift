import SwiftUI

/// F48: saved commands for the terminal. Tap puts the command in the terminal (no Enter); "Run" asks first and shows the exact line.
struct SSHCommandsView: View {
    @ObservedObject private var store = SSHCommands.shared
    let send: (String) -> Void
    let close: () -> Void

    @State private var name = ""
    @State private var text = ""
    @State private var problem: String?
    @State private var toRun: SSHCommand?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.items.isEmpty { Text("No saved commands yet.").foregroundStyle(.secondary).accessibilityIdentifier("sshCmdEmpty") }
                    ForEach(store.items) { c in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(c.name).font(.headline)
                            Text(c.text).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                            HStack(spacing: 16) {
                                Button("Put in terminal") { send(SSHCommandRules.keystrokes(c, run: false)); close() }.accessibilityIdentifier("sshCmdInsert-\(c.name)")
                                Button("Run…", role: .destructive) { toRun = c }.accessibilityIdentifier("sshCmdRun-\(c.name)")
                            }.buttonStyle(.borderless).font(.subheadline)
                        }
                        .accessibilityElement(children: .contain)
                    }
                    .onDelete { offsets in for i in offsets { store.delete(store.items[i].id) } }
                } header: { Text("Saved commands") } footer: {
                    Text("\"Put in terminal\" types the command without pressing Enter, so you can read it and press Enter yourself. \"Run\" shows the exact line and asks first.")
                }
                Section {
                    TextField("Name", text: $name).accessibilityIdentifier("sshCmdName")
                    TextField("Command (one line)", text: $text, axis: .vertical).lineLimit(1 ... 4).font(.callout.monospaced())
                        .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("sshCmdText")
                    if let problem { Text(problem).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("sshCmdProblem") }
                    Button("Save command") { problem = store.save(name: name, text: text); if problem == nil { name = ""; text = "" } }
                        .accessibilityIdentifier("sshCmdSave")
                } header: { Text("New command") } footer: {
                    Text("Kept on this iPhone, outside backups, for every server. Do not put passwords in a command.")
                }
                let missing = SSHCommandRules.starters.filter { s in !store.items.contains { $0.name == s.name } }
                if !missing.isEmpty {
                    Section {
                        ForEach(missing, id: \.name) { s in
                            Button { _ = store.save(name: s.name, text: s.text) } label: {
                                VStack(alignment: .leading, spacing: 2) { Text(LocalizedStringKey(s.name)); Text(s.text).font(.caption.monospaced()).foregroundStyle(.secondary) }
                            }.accessibilityIdentifier("sshCmdStarter-\(s.name)")
                        }
                    } header: { Text("Starter commands (read-only)") }
                }
            }
            .navigationTitle("Commands")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close).accessibilityIdentifier("sshCmdDone") } }
            .confirmationDialog("Run on the server now?", isPresented: Binding(get: { toRun != nil }, set: { if !$0 { toRun = nil } }), titleVisibility: .visible, presenting: toRun) { c in
                Button("Run: \(c.text)", role: .destructive) { send(SSHCommandRules.keystrokes(c, run: true)); close() }.accessibilityIdentifier("sshCmdRunConfirm")
                Button("Cancel", role: .cancel) {}
            } message: { c in Text(c.text) }
        }
    }
}
