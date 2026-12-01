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
            if let q = session.query { Section("Query") { Text(q).font(.footnote.monospaced()).textSelection(.enabled) } }

            if target.allowKill {
                Section("Action") {
                    Picker("Mode", selection: $killMode) {
                        Text("Cancel query").tag(KillMode.cancel)
                        Text("Terminate session").tag(KillMode.terminate)
                    }
                    Button("Dry run") { Task { await run(dry: true) } }.disabled(busy)
                    Button(killMode == .cancel ? "Cancel query…" : "Terminate session…", role: .destructive) { confirming = true }
                        .disabled(busy)
                }
            } else {
                Section {
                    Text(target.id.hasPrefix(DirectDatabase.targetPrefix)
                         ? "Cancel / terminate is turned off for this database. Turn it on in Settings > edit the database."
                         : "Kill is not available for your account on this database.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let message { Section("Result") { Text(message).font(.footnote) } }
        }
        .navigationTitle("Session #\(session.id)")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("This cannot be undone.", isPresented: $confirming, titleVisibility: .visible) {
            Button(killMode == .cancel ? "Cancel query on \(target.name)" : "Terminate session on \(target.name)", role: .destructive) {
                Task { await run(dry: false) }
            }
        }
    }

    @ViewBuilder private func row(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { LabeledContent(title, value: value) }
    }

    private func run(dry: Bool) async {
        busy = true
        defer { busy = false }
        do {
            var proof: KillProof?
            if !dry {  // dry runs change nothing, so only the real thing is gated
                let action = killMode == .cancel ? "Cancel query" : "Terminate session"
                let reason = "\(action) #\(session.id) on \(target.name)"
                if target.needsProof {
                    // The gateway wants a signature from this iPhone's Secure Enclave key. Signing is what shows Face ID,
                    // so there is no separate prompt, and a stolen token without this phone cannot produce it.
                    guard let keyId = DeviceKey.enrolledKeyId, DeviceKey.isEnrolled else {
                        throw KeyCrypto.Failure(message: "This database needs approval from an enrolled iPhone. Ask your admin for an enrollment code, then enroll in Settings > Kill approval. Nothing was changed.")
                    }
                    let challenge = try await backend.killChallenge(sessionID: session.id, mode: killMode)
                    guard challenge.message.contains("\ntarget:\(target.id)\n"),
                          challenge.message.contains("\nsession:\(session.id)\n"),
                          challenge.message.contains("\nmode:\(killMode.rawValue)\n") else {
                        throw KeyCrypto.Failure(message: "The gateway's approval request does not match this action, so it was not signed. Nothing was changed.")
                    }
                    let signature = try DeviceKey.sign(challenge.message, reason: reason)
                    proof = KillProof(challengeId: challenge.challengeId, keyId: keyId, signature: signature.base64EncodedString())
                } else {
                    try await BiometricGate.authenticate(reason: reason)
                }
            }
            let r = try await backend.kill(sessionID: session.id, mode: killMode, dryRun: dry, proof: proof)
            message = r.message
            if r.executed { await onChanged(); dismiss() }
        } catch {
            message = error.localizedDescription
        }
    }
}
