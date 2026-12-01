import SwiftUI

/// F8: the plan of one statement, read-only. PostgreSQL gets an EXPLAIN of the text; Oracle gets the cursor's plan by SQL_ID.
struct ExecutionPlanView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let statement: String      // the SQL text (PostgreSQL)
    let sqlId: String?         // Oracle's SQL_ID

    @State private var plan: ExecutionPlan.Plan?
    @State private var error: String?
    @State private var loading = false
    @State private var copied = false

    var body: some View {
        List {
            if let plan {
                if !plan.notes.isEmpty {
                    Section("Worth a look") {
                        ForEach(plan.notes, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).accessibilityIdentifier("planNote") }
                    }
                }
                Section {
                    ScrollView(.horizontal) {
                        Text(plan.lines.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: true, vertical: false)
                            .accessibilityIdentifier("planText")
                    }
                    Button(copied ? "Copied" : "Copy plan", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = plan.lines.joined(separator: "\n"); copied = true
                    }
                } header: { Text("Plan") } footer: { Text("\(plan.source). The statement was not run.") }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("No plan", systemImage: "exclamationmark.triangle", description: Text(error)).accessibilityIdentifier("planError") }
            else if loading && plan == nil { ProgressView() }
        }
        .navigationTitle("Execution plan")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        guard let db = settings.database(for: target) else { error = "This database was removed."; return }
        let pw = settings.password(for: db)
        do {
            if db.kind == .oracle {
                guard let sqlId else { throw BackendError.invalid("This statement has no SQL_ID.") }
                plan = try await ExecutionPlan.oracle(db, password: pw, sqlId: sqlId)
            } else {
                plan = try await ExecutionPlan.postgres(db, password: pw, statement: statement)
            }
            error = nil
        } catch {
            plan = nil
            self.error = DirectErrors.describe(error)
        }
    }
}
