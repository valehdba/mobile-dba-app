import SwiftUI

struct SessionDetailView: View {
    @EnvironmentObject var settings: Settings
    @Environment(\.dismiss) private var dismiss

    let target: Target
    let session: DBSession
    let onChanged: () async -> Void

    @State private var killMode: KillMode = .cancel
    @State private var confirming = false
    @State private var message: String?
    @State private var busy = false
    @State private var copied = false

    private var script: KillScript.Script? { KillScript.make(kind: target.kind, mode: killMode, sessionID: session.id) }

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section("Session") {
                row("ID", session.id)
                row("User", session.user)
                row("Database", session.database)
                row("Application", session.application)
                row("Client", session.client)
                row("State", session.state)
                row("Wait", session.waitEvent)
                row("Duration", session.durationText)
            }
            if !session.blockedBy.isEmpty { Section("Blocked by") { ForEach(session.blockedBy, id: \.self) { Text("#\($0)") } } }
            if !session.blocking.isEmpty { Section("Blocking") { ForEach(session.blocking, id: \.self) { Text("#\($0)") } } }
            if let q = session.query {
                Section("Query") {
                    Text(q).font(.footnote.monospaced()).textSelection(.enabled)
                    if target.kind == .postgres {
                        NavigationLink { ExecutionPlanView(target: target, statement: q, sqlId: nil) } label: { Label("Show execution plan", systemImage: "point.topleft.down.to.point.bottomright.curvepath") }
                            .accessibilityIdentifier("showPlanButton")
                    }
                }
            }

            if target.allowKill {
                Section("Action") {
                    Picker("Mode", selection: $killMode) {
                        Text("Cancel query").tag(KillMode.cancel)
                        Text("Terminate session").tag(KillMode.terminate)
                    }
                    if let script {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Script that will run").font(.caption).foregroundStyle(.secondary)
                            Text(script.sql)
                                .font(.callout.monospaced()).textSelection(.enabled)
                                .accessibilityIdentifier("killScript")
                            if let note = script.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                            Button {
                                UIPasteboard.general.string = script.sql
                                copied = true
                                Task { try? await Task.sleep(nanoseconds: 2_000_000_000); copied = false }
                            } label: {
                                Label(copied ? "Copied" : "Copy script", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("copyKillScriptButton")
                        }
                    }
                    Button("Dry run") { Task { await run(dry: true) } }.disabled(busy)
                    Button(killMode == .cancel ? "Cancel query…" : "Terminate session…", role: .destructive) { confirming = true }
                        .disabled(busy)
                }
            } else {
                Section {
                    Text("Cancel / terminate is turned off for this database. Turn it on in Settings > edit the database.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let message {
                Section("Result") {
                    Text(message).font(.footnote).textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = message
                    } label: { Label("Copy result", systemImage: "doc.on.doc") }
                        .buttonStyle(.borderless).font(.footnote)
                }
            }
        }
        .navigationTitle("Session #\(session.id)")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("This cannot be undone.", isPresented: $confirming, titleVisibility: .visible) {
            Button(killMode == .cancel ? "Cancel query on \(target.name)" : "Terminate session on \(target.name)", role: .destructive) {
                Task { await run(dry: false) }
            }
        } message: {
            if let script { Text(script.sql) }  // read exactly what is about to run
        }
    }

    @ViewBuilder private func row(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { LabeledContent(title, value: value) }
    }

    private func run(dry: Bool) async {
        busy = true
        defer { busy = false }
        do {
            if !dry {  // dry runs change nothing, so only the real thing is gated: Face ID / passcode on this phone
                let action = killMode == .cancel ? "Cancel query" : "Terminate session"
                try await BiometricGate.authenticate(reason: "\(action) #\(session.id) on \(target.name)")
            }
            let r = try await backend.kill(sessionID: session.id, mode: killMode, dryRun: dry)
            message = r.message
            if r.executed { await onChanged(); dismiss() }
        } catch {
            message = error.localizedDescription
        }
    }
}
