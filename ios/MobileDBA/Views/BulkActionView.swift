import SwiftUI

/// F14: end many sessions by a rule. Preview first (exact sessions, exact SQL), then a typed confirmation and Face ID; each session is re-checked just before it is touched.
struct BulkActionView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var criteria = BulkCriteria()
    @State private var minutesText = "30"
    @State private var capText = String(BulkKill.defaultCap)
    @State private var plan: BulkKill.Plan?
    @State private var previewTaken: BulkCriteria?
    @State private var busy = false
    @State private var message: String?
    @State private var results: [String] = []
    @State private var typed = ""
    @State private var confirming = false
    @State private var copied = false

    private var backend: Backend { settings.backend(for: target) }

    /// The criteria as typed right now; nil when a field is not a number.
    private var current: BulkCriteria? {
        guard let m = Int(minutesText), let c = Int(capText) else { return nil }
        var x = criteria; x.minMinutes = m; x.cap = c; x.kind = target.kind
        return x
    }
    private var problem: String? { current.map(BulkKill.problem) ?? "Enter whole numbers for minutes and the limit." }
    private var previewIsCurrent: Bool { previewTaken != nil && previewTaken == current }
    private var armed: Bool { previewIsCurrent && (plan?.sessions.count ?? 0) > 0 && typed == String(plan?.sessions.count ?? -1) && !busy }

    var body: some View {
        List {
            if !target.allowKill {
                Section { Text("Cancel / terminate is turned off for this database. Turn it on in Settings > edit the database.").font(.footnote).foregroundStyle(.secondary) }
            } else {
                rulesSection
                if let problem { Section { Text(LocalizedStringKey(problem)).font(.footnote).foregroundStyle(.red) } }
                Section {
                    Button { Task { await preview() } } label: { Label("Preview", systemImage: "eye") }
                        .disabled(busy || problem != nil).accessibilityIdentifier("bulkPreviewButton")
                }
                if let plan, previewIsCurrent { planSections(plan) }
            }
            if let message { Section("Result") { Text(message).font(.footnote).textSelection(.enabled).accessibilityIdentifier("bulkMessage") } }
            if !results.isEmpty {
                Section("Per session") { ForEach(results, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) } }
            }
        }
        .navigationTitle("Bulk actions")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("This cannot be undone.", isPresented: $confirming, titleVisibility: .visible) {
            Button("\(criteria.rule.mode == .cancel ? "Cancel" : "Terminate") \(plan?.sessions.count ?? 0) sessions on \(target.name)", role: .destructive) { Task { await execute() } }
        } message: { Text(plan?.sql ?? "") }
    }

    private var rulesSection: some View {
        Section("Which sessions") {
            Picker("Rule", selection: $criteria.rule) {
                ForEach(BulkRule.choices(for: target.kind)) { Text(LocalizedStringKey($0.label)).tag($0) }
            }.accessibilityIdentifier("bulkRulePicker")
            HStack { Text("Older than (minutes)"); Spacer(); TextField("30", text: $minutesText).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 80).accessibilityIdentifier("bulkMinutes") }
            HStack { Text("User (optional)"); Spacer(); TextField("any", text: $criteria.user).textInputAutocapitalization(.never).autocorrectionDisabled().multilineTextAlignment(.trailing).frame(width: 140).accessibilityIdentifier("bulkUser") }
            HStack { Text("At most (sessions)"); Spacer(); TextField("10", text: $capText).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 80).accessibilityIdentifier("bulkCap") }
            Text("Only user sessions are listed: background and system processes are never touched.").font(.caption).foregroundStyle(.secondary)
            Text(criteria.rule == .longActive && target.kind == .postgres ? "Running queries are cancelled; the connections stay open." : "Sessions are ended; an open transaction is rolled back.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func planSections(_ plan: BulkKill.Plan) -> some View {
        Section("Will affect \(plan.sessions.count) session(s)") {
            if plan.sessions.isEmpty { Text("No session matches.").foregroundStyle(.secondary).accessibilityIdentifier("bulkNoMatch") }
            ForEach(plan.sessions) { s in
                VStack(alignment: .leading, spacing: 2) {
                    Text("#\(s.id) · \(s.user ?? "-") · \(s.durationText)").font(.callout.monospaced())
                    Text("\(s.database ?? "") \(s.application ?? "")").font(.caption).foregroundStyle(.secondary)
                    if let q = s.query, !q.isEmpty { Text(q).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
            if plan.cappedOff > 0 { Text("\(plan.cappedOff) more match but are over the limit and will not be touched.").font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("bulkCapped") }
            if plan.blockers > 0 { Text("\(plan.blockers) of these are blocking other sessions.").font(.footnote).foregroundStyle(.secondary) }
        }
        if !plan.sessions.isEmpty {
            Section("Script that will run") {
                Text(plan.sql).font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("bulkScript")
                Button { UIPasteboard.general.string = plan.sql; copied = true } label: { Label(copied ? "Copied" : "Copy script", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.borderless)
            }
            Section("Confirm") {
                Text("Type \(plan.sessions.count) to confirm.").font(.footnote)
                TextField("\(plan.sessions.count)", text: $typed).keyboardType(.numberPad).accessibilityIdentifier("bulkConfirmField")
                Button("Dry run") { Task { await execute(dry: true) } }.disabled(busy).accessibilityIdentifier("bulkDryRun")
                Button("\(criteria.rule.mode == .cancel ? "Cancel queries" : "Terminate sessions")…", role: .destructive) { confirming = true }
                    .disabled(!armed).accessibilityIdentifier("bulkRunButton")
            }
        }
    }

    private func preview() async {
        guard let c = current else { return }
        busy = true; defer { busy = false }
        message = nil; results = []; typed = ""
        do {
            let all = try await backend.sessions(minSeconds: 0)
            plan = BulkKill.plan(all, c)
            previewTaken = c
        } catch { message = error.localizedDescription }
    }

    private func execute(dry: Bool = false) async {
        guard let c = previewTaken, let plan, current == c else { message = "The rule changed after the preview. Preview again."; return }
        busy = true; defer { busy = false }
        results = []
        do {
            if !dry { try await BiometricGate.authenticate(reason: "End \(plan.sessions.count) sessions on \(target.name)") }
            // Fresh list: only sessions that still match the rule are touched.
            let fresh = try await backend.sessions(minSeconds: 0)
            let todo = BulkKill.stillMatching(plan.sessions, fresh: fresh, c)
            var done = 0, failed = 0
            for s in todo {
                do {
                    let r = try await backend.kill(sessionID: s.id, mode: c.rule.mode, dryRun: dry)
                    results.append("#\(s.id): \(r.message)"); done += 1
                } catch { results.append("#\(s.id): FAILED \(error.localizedDescription)"); failed += 1 }
            }
            let skipped = plan.sessions.count - todo.count
            message = (dry ? "Dry run, nothing changed. " : "") + "\(done) done, \(failed) failed, \(skipped) skipped because they no longer match."
            if !dry { typed = ""; self.plan = nil; previewTaken = nil }
        } catch { message = error.localizedDescription }
    }
}
