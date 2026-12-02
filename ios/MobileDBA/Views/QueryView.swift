import SwiftUI

/// F22: Tools > Query. One read-only statement at a time, on PostgreSQL. See Direct/QueryRunner.swift for the three layers that keep it reading.
struct QueryView: View {
    @EnvironmentObject var settings: Settings
    @ObservedObject private var snippets = QuerySnippets.shared
    let target: Target

    @State private var unlocked = false
    @State private var lockMessage: String?
    @State private var sql = ""
    @State private var rowCap = QueryLimits.defaultRows
    @State private var seconds = QueryLimits.defaultSeconds
    @State private var running = false
    @State private var result: QueryResult?
    @State private var problem: String?
    @State private var showSnippets = false
    @State private var saveName = ""
    @State private var askName = false
    @State private var saveProblem: String?
    @State private var cell: CellDetail?
    @State private var copied = false

    struct CellDetail: Identifiable { let id = UUID(); let column: String; let value: String? }

    private var limits: QueryLimits { QueryLimits(rows: rowCap, seconds: seconds) }
    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        Group {
            if unlocked { content } else { locked }
        }
        .navigationTitle("Query")
        .navigationBarTitleDisplayMode(.inline)
        .task { await unlock() }
        .onDisappear { result = nil; sql = ""; unlocked = false }       // nothing stays in memory when the screen closes
    }

    private var locked: some View {
        ContentUnavailableView {
            Label("Locked", systemImage: "lock")
        } description: {
            Text(lockMessage ?? "Face ID is asked before this screen shows data.")
        } actions: {
            Button("Unlock") { Task { await unlock() } }.buttonStyle(.borderedProminent).accessibilityIdentifier("queryUnlock")
        }
        .accessibilityIdentifier("queryLocked")
    }

    private func unlock() async {
        guard !unlocked else { return }
        do {
            try await BiometricGate.authenticate(reason: "Run read-only queries on \(target.name)")
            unlocked = true; lockMessage = nil
        } catch { lockMessage = error.localizedDescription }
    }

    private var content: some View {
        List {
            Section {
                TextEditor(text: $sql)
                    .font(.callout.monospaced())
                    .frame(minHeight: 120)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("queryEditor")
                HStack {
                    Button { Task { await run() } } label: {
                        HStack { Image(systemName: "play.fill"); Text("Run"); if running { ProgressView() } }
                    }
                    .buttonStyle(.borderedProminent).disabled(running).accessibilityIdentifier("queryRun")
                    Spacer()
                    // borderless: buttons that share a list row would otherwise all fire on one tap
                    Button("Snippets") { showSnippets = true }.buttonStyle(.borderless).accessibilityIdentifier("querySnippets")
                    Button("Save") { saveName = ""; saveProblem = nil; askName = true }.buttonStyle(.borderless)
                        .disabled(sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("querySave")
                }
                Stepper("At most \(rowCap) rows", value: $rowCap, in: 50 ... QueryLimits.maxRows, step: 50).accessibilityIdentifier("queryRows")
                Stepper("Stop after \(seconds) s", value: $seconds, in: 1 ... QueryLimits.maxSeconds, step: 5).accessibilityIdentifier("querySeconds")
            } footer: {
                Text("Reads only. One statement: SELECT, WITH, VALUES, TABLE, SHOW or EXPLAIN. It runs in a read-only transaction that is always rolled back. This is not a security boundary: connect with a read-only role.")
            }

            if let problem {
                Section { Text(problem).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("queryProblem") }
            }

            if let r = result { resultSections(r) }

            if let r = result ?? nil {
                Section {
                    DisclosureGroup("How this ran") {
                        ForEach(Array(r.statements.enumerated()), id: \.offset) { _, s in
                            Text(s).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    .accessibilityIdentifier("queryHow")
                }
            } else if problem == nil {
                Section {
                    DisclosureGroup("How this runs") {
                        Text("BEGIN READ ONLY\nSET LOCAL statement_timeout = …\nSET LOCAL lock_timeout = '3000ms'\nDECLARE … CURSOR FOR SELECT row_to_json(q)::text FROM (your query) q\nFETCH FORWARD (rows + 1)\nROLLBACK")
                            .font(.caption.monospaced())
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .sheet(isPresented: $showSnippets) { snippetList }
        .sheet(item: $cell) { c in cellSheet(c) }
        .alert("Save snippet", isPresented: $askName) {
            TextField("Name", text: $saveName)
            Button("Save") { saveProblem = snippets.save(name: saveName, sql: sql); if saveProblem != nil { problem = saveProblem } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only the SQL text is saved, never a result.") }
    }

    // MARK: results

    @ViewBuilder private func resultSections(_ r: QueryResult) -> some View {
        Section {
            Text(summary(r)).font(.subheadline).accessibilityIdentifier("queryStatus")
            if r.hasMore {
                Label("More rows exist: only the first \(r.rows.count) are shown.", systemImage: "scissors").font(.footnote).foregroundStyle(.orange)
                    .accessibilityIdentifier("queryMore")
            }
            if r.cellsCut { Text("Some values were cut at \(QueryResult.cellLimit.formatted()) characters.").font(.footnote).foregroundStyle(.orange) }
            if !r.rows.isEmpty {
                Button { copyResult(r) } label: { Label(copied ? "Copied" : "Copy result", systemImage: "doc.on.doc") }.accessibilityIdentifier("queryCopy")
            }
        } header: { Text("Result") }
        if !r.rows.isEmpty { grid(r) }
    }

    private func summary(_ r: QueryResult) -> String {
        "\(r.rows.count) row\(r.rows.count == 1 ? "" : "s") · \(r.columns.count) column\(r.columns.count == 1 ? "" : "s") · \(r.milliseconds) ms"
    }

    private func grid(_ r: QueryResult) -> some View {
        Section {
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(r.columns.enumerated()), id: \.offset) { _, c in
                            Text(c).font(.caption.weight(.semibold).monospaced()).lineLimit(1).frame(width: 150, alignment: .leading).padding(.horizontal, 6)
                        }
                    }
                    .padding(.vertical, 4).background(Color.secondary.opacity(0.15))
                    ForEach(Array(r.rows.enumerated()), id: \.offset) { i, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { j, value in
                                Button { cell = CellDetail(column: j < r.columns.count ? r.columns[j] : "", value: value) } label: {
                                    Group {
                                        if let value { Text(String(value.prefix(120))).lineLimit(1) }
                                        else { Text("NULL").italic().foregroundStyle(.tertiary) }
                                    }
                                    .font(.caption.monospaced()).frame(width: 150, alignment: .leading).padding(.horizontal, 6)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 5)
                        .background(i % 2 == 1 ? Color.secondary.opacity(0.07) : Color.clear)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("queryRow")
                    }
                }
            }
            .listRowInsets(EdgeInsets())
        }
    }

    private func cellSheet(_ c: CellDetail) -> some View {
        NavigationStack {
            ScrollView { Text(c.value ?? "NULL").font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                .navigationTitle(c.column).navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { cell = nil } }
        }
    }

    private var snippetList: some View {
        NavigationStack {
            List {
                if snippets.items.isEmpty { Text("No saved snippets yet.").foregroundStyle(.secondary) }
                ForEach(snippets.items) { s in
                    Button { sql = s.sql; showSnippets = false } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).font(.headline)
                            Text(s.sql).font(.caption.monospaced()).lineLimit(2).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("snippet-\(s.name)")
                }
                .onDelete { for i in $0 { snippets.delete(snippets.items[i].id) } }
            }
            .navigationTitle("Snippets").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { showSnippets = false } }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: actions

    private func run() async {
        problem = nil; copied = false
        switch QueryCheck.check(sql) {
        case let .failure(refusal):
            result = nil
            problem = refusal.reason
        case let .success(accepted):
            running = true
            defer { running = false }
            do {
                result = try await backend.runQuery(accepted, limits: limits)
            } catch {
                result = nil
                problem = error.localizedDescription
            }
        }
    }

    private func copyResult(_ r: QueryResult) {
        func clean(_ v: String?) -> String { (v ?? "NULL").replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        let text = ([r.columns.joined(separator: "\t")] + r.rows.map { $0.map(clean).joined(separator: "\t") }).joined(separator: "\n")
        UIPasteboard.general.string = text
        copied = true
    }
}
