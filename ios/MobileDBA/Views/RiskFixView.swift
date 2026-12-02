import SwiftUI

/// F38: drop an invalid index or an inactive replication slot found on the Risks screen. The state is read when this opens and again right before it runs.
struct RiskFixView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let fix: RiskFix
    let done: () -> Void

    @State private var state: RiskFixState?
    @State private var loaded = false
    @State private var error: String?
    @State private var typed = ""
    @State private var acknowledged = false
    @State private var busy = false
    @State private var message: String?
    @State private var outcome: RiskFixOutcome?
    @State private var copied = false

    private var backend: Backend { settings.backend(for: target) }
    private var result: Result<RiskFixPlan, RiskFixes.Refusal> { RiskFixes.plan(fix, state: state) }
    private var armed: Bool {
        guard case let .success(p) = result else { return false }
        return typed == p.confirmWord && (!p.needsAcknowledgement || acknowledged) && !busy && outcome == nil
    }

    var body: some View {
        List {
            if loaded {
                switch result {
                case let .failure(.why(why)):
                    Section { Text(why).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("fixRefusal") }
                case let .success(plan):
                    Section("Please note") { ForEach(plan.warnings, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) } }
                    Section("SQL that will run") {
                        Text(plan.statement + ";").font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("fixScript")
                        Text("It runs on its own connection (an index cannot be dropped concurrently inside a transaction), with a 5 second lock timeout: if something holds a lock it stops and changes nothing.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let def = plan.definition {
                        Section("The index as it was") {
                            Text(def).font(.caption.monospaced()).textSelection(.enabled).accessibilityIdentifier("fixDefinition")
                            Button { UIPasteboard.general.string = def; copied = true } label: { Label(copied ? "Copied" : "Copy the definition", systemImage: copied ? "checkmark" : "doc.on.doc") }
                        }
                    }
                    if outcome == nil {
                        Section("Confirm") {
                            if plan.needsAcknowledgement, let a = plan.acknowledgement {
                                Toggle(a, isOn: $acknowledged).accessibilityIdentifier("fixAcknowledge")
                            }
                            Text("Type \(plan.confirmWord) to confirm.").font(.footnote)
                            TextField(plan.confirmWord, text: $typed).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("fixConfirmField")
                            Button("Drop…", role: .destructive) { Task { await run(plan) } }.disabled(!armed).accessibilityIdentifier("fixRun")
                        }
                    }
                }
            }
            if busy { Section { HStack { ProgressView(); Text("Waiting for the server…").foregroundStyle(.secondary) } } }
            if let message { Section("Result") { Text(message).font(.footnote).textSelection(.enabled).accessibilityIdentifier("fixMessage") } }
            if let outcome {
                Section {
                    Label(outcome.verified ? "Confirmed: it is gone" : "Still there", systemImage: outcome.verified ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(outcome.verified ? .green : .orange).accessibilityIdentifier(outcome.verified ? "fixVerified" : "fixNotVerified")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read it", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if !loaded { ProgressView() }
        }
        .navigationTitle("Fix")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    @MainActor private func load() async {
        do { state = try await backend.riskFixState(fix); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
        loaded = true
    }

    @MainActor private func run(_ plan: RiskFixPlan) async {
        busy = true; message = nil
        defer { busy = false }
        do {
            try await BiometricGate.authenticate(reason: "\(plan.title) on \(target.name)")
            let o = try await backend.runRiskFix(plan)
            outcome = o; message = o.message; typed = ""
            done()
        } catch { message = error.localizedDescription }
    }
}
