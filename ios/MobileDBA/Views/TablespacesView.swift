import Charts
import SwiftUI

// Oracle tablespaces: how full each one is (list + chart), and from a tablespace's page the datafiles, with "grow" and "add a datafile".
// Every change shows the exact SQL first, can be copied, and needs a confirmation and Face ID.

struct UsageBar: View {
    let used: Int64
    let free: Int64        // free inside the allocated space
    let growth: Int64      // autoextend headroom that is not allocated yet
    let severity: Severity

    var body: some View {
        GeometryReader { geo in
            let total = max(1, Double(used + free + growth))
            HStack(spacing: 1) {
                Rectangle().fill(severity.color).frame(width: geo.size.width * Double(used) / total)
                Rectangle().fill(Color.blue.opacity(0.4)).frame(width: geo.size.width * Double(free) / total)
                Rectangle().fill(Color.secondary.opacity(0.25))
            }
            .clipShape(Capsule())
        }
        .frame(height: 10)
        .accessibilityElement()
        .accessibilityLabel("\(Tablespaces.format(used)) used, \(Tablespaces.format(free)) free, \(Tablespaces.format(growth)) can still be added by autoextend")
    }
}

struct UsageLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            swatch(.green, "Used")
            swatch(Color.blue.opacity(0.4), "Free")
            swatch(Color.secondary.opacity(0.25), "Can grow")
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func swatch(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) { RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10); Text(text) }
    }
}

struct TablespacesView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var list: [TablespaceInfo] = []
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if !list.isEmpty {
                Section { UsageLegend() } footer: {
                    Text("Used share is measured against what the tablespace can grow to (autoextend counts). Warning from 85 %, critical from 95 %.")
                }
            }
            ForEach(Tablespaces.ranked(list)) { ts in
                NavigationLink { TablespaceDetailView(target: target, tablespace: ts) } label: { row(ts) }
                    .accessibilityIdentifier("tablespace-\(ts.name)")
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read tablespaces", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if list.isEmpty && !loading { ContentUnavailableView("No tablespaces", systemImage: "externaldrive") }
        }
        .navigationTitle("Tablespaces")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ ts: TablespaceInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SeverityIcon(severity: ts.severity)
                Text(ts.name).font(.headline)
                Text(ts.contents.capitalized).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.2), in: Capsule())
                if !ts.isWritable { Text(ts.status).font(.caption2).foregroundStyle(.orange) }
                Spacer()
                Text(String(format: "%.0f%%", ts.usedFractionOfCapacity * 100)).font(.headline.monospacedDigit()).foregroundStyle(ts.severity.color)
            }
            UsageBar(used: ts.usedBytes, free: ts.freeBytes, growth: ts.growthBytes, severity: ts.severity)
            Text("\(Tablespaces.format(ts.usedBytes)) used · \(Tablespaces.format(ts.freeBytes)) free of \(Tablespaces.format(ts.allocatedBytes))"
                 + (ts.growthBytes > 0 ? " · can grow to \(Tablespaces.format(ts.capacityBytes))" : ""))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            list = try await backend.tablespaces()
            error = nil
        } catch {
            list = []
            self.error = error.localizedDescription
        }
    }
}

// MARK: - one tablespace

struct TablespaceDetailView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    @State var tablespace: TablespaceInfo

    @State private var files: [DataFileInfo] = []
    @State private var error: String?
    @State private var resizing: DataFileInfo?
    @State private var adding = false
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }
    private var canChange: Bool { settings.database(for: target)?.allowStorageChanges ?? false }

    var body: some View {
        List {
            Section("Usage") {
                donut
                    .frame(height: 210)
                    .listRowSeparator(.hidden)
                UsageLegend()
                Text("\(Tablespaces.format(tablespace.usedBytes)) used · \(Tablespaces.format(tablespace.freeBytes)) free · allocated \(Tablespaces.format(tablespace.allocatedBytes))"
                     + (tablespace.growthBytes > 0 ? " · can grow to \(Tablespaces.format(tablespace.capacityBytes))" : " · fixed size (no autoextend headroom)"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                ForEach(files) { file in fileRow(file) }
            } header: {
                Text(tablespace.isTemp ? "Tempfiles" : "Datafiles")
            } footer: {
                if !canChange {
                    Text("Storage changes are turned off for this database. Turn on \"Allow storage changes\" in Settings > edit the database.")
                } else if tablespace.contents == "UNDO" {
                    Text("Undo space shows expired undo as free only after it is reclaimed, so it can look fuller than it is.")
                }
            }
            if canChange && !tablespace.bigfile {
                Section {
                    Button { adding = true } label: { Label(tablespace.isTemp ? "Add tempfile…" : "Add datafile…", systemImage: "plus.circle") }
                        .accessibilityIdentifier("addDatafileButton")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read datafiles", systemImage: "exclamationmark.triangle", description: Text(error)) }
        }
        .navigationTitle(tablespace.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .sheet(item: $resizing) { file in
            ResizeFileSheet(target: target, tablespace: tablespace, file: file) { Task { await load() } }
        }
        .sheet(isPresented: $adding) {
            AddFileSheet(target: target, tablespace: tablespace, files: files) { Task { await load() } }
        }
    }

    private var donut: some View {
        let t = tablespace
        return Chart {
            SectorMark(angle: .value("Used", max(t.usedBytes, 1)), innerRadius: .ratio(0.62), angularInset: 1.5)
                .foregroundStyle(t.severity.color)
            SectorMark(angle: .value("Free", t.freeBytes), innerRadius: .ratio(0.62), angularInset: 1.5)
                .foregroundStyle(Color.blue.opacity(0.4))
            if t.growthBytes > 0 {
                SectorMark(angle: .value("Can grow", t.growthBytes), innerRadius: .ratio(0.62), angularInset: 1.5)
                    .foregroundStyle(Color.secondary.opacity(0.25))
            }
        }
        .overlay {
            VStack(spacing: 2) {
                Text(String(format: "%.0f%%", t.usedFractionOfCapacity * 100)).font(.largeTitle.bold().monospacedDigit()).foregroundStyle(t.severity.color)
                Text("of capacity").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("tablespaceDonut")
    }

    private func fileRow(_ f: DataFileInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(f.name).font(.footnote.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            UsageBar(used: f.usedBytes, free: f.freeBytes, growth: max(0, f.growableTo - f.bytes), severity: tablespace.severity)
            Text("\(Tablespaces.format(f.bytes)) · \(Tablespaces.format(f.usedBytes)) used · "
                 + (f.autoextend ? "autoextend +\(Tablespaces.format(f.nextBytes)) up to \(Tablespaces.format(f.maxBytes))" : "no autoextend")
                 + (f.status == "ONLINE" || f.status == "AVAILABLE" ? "" : " · \(f.status)"))
                .font(.caption).foregroundStyle(.secondary)
            if canChange {
                Button { resizing = f } label: { Label("Increase size…", systemImage: "arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.borderless).font(.footnote)
                    .accessibilityIdentifier("resizeFile-\(f.id)")
            }
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            files = try await backend.datafiles(tablespace: tablespace.name)
            if let fresh = try? await backend.tablespaces().first(where: { $0.name == tablespace.name }) { tablespace = fresh }
            error = nil
        } catch {
            files = []
            self.error = error.localizedDescription
        }
    }
}

// MARK: - the SQL, shown and copyable

struct ScriptBox: View {
    let script: String?
    let problem: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Script that will run").font(.caption).foregroundStyle(.secondary)
            if let script {
                Text(script).font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("storageScript")
                Button {
                    UIPasteboard.general.string = script
                    copied = true
                    Task { try? await Task.sleep(nanoseconds: 2_000_000_000); copied = false }
                } label: { Label(copied ? "Copied" : "Copy script", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.borderless).accessibilityIdentifier("copyStorageScriptButton")
            } else {
                Text(problem ?? "Fill in the fields above.").font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("storageProblem")
            }
        }
    }
}

/// Confirm + Face ID + run, shared by both sheets.
@MainActor
private func applyStorageChange(_ change: StorageChange, on target: Target, settings: Settings) async throws -> String {
    try await BiometricGate.authenticate(reason: change.summary + " on \(target.name)")
    return try await settings.backend(for: target).changeStorage(change)
}

struct ResizeFileSheet: View {
    @EnvironmentObject var settings: Settings
    @Environment(\.dismiss) private var dismiss
    let target: Target
    let tablespace: TablespaceInfo
    let file: DataFileInfo
    let onDone: () -> Void

    @State private var newMiB: Int
    @State private var confirming = false
    @State private var busy = false
    @State private var result: String?
    @FocusState private var focused: Bool

    init(target: Target, tablespace: TablespaceInfo, file: DataFileInfo, onDone: @escaping () -> Void) {
        self.target = target; self.tablespace = tablespace; self.file = file; self.onDone = onDone
        let current = Int(file.bytes / 1_048_576)
        _newMiB = State(initialValue: current + max(100, current / 10))
    }

    private var currentMiB: Int { Int(file.bytes / 1_048_576) }
    private var built: (change: StorageChange?, problem: String?) {
        do { return (try StorageScript.resize(file: file, toMiB: newMiB), nil) } catch { return (nil, error.localizedDescription) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(file.name).font(.footnote.monospaced()).textSelection(.enabled)
                    LabeledContent("Current size", value: Tablespaces.format(file.bytes))
                    HStack {
                        Text("New size (MiB)")
                        Spacer()
                        TextField("MiB", value: $newMiB, format: .number.grouping(.never))
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing).focused($focused)
                            .accessibilityIdentifier("resizeMiBField")
                    }
                    HStack {
                        ForEach([("+100 MiB", 100), ("+1 GiB", 1024), ("+10 GiB", 10240)], id: \.1) { label, add in
                            Button(label) { newMiB = currentMiB + add }.buttonStyle(.bordered)
                        }
                    }
                }
                Section { ScriptBox(script: built.change?.script, problem: built.problem) }
                Section {
                    Button("Increase size…") { confirming = true }
                        .disabled(built.change == nil || busy)
                        .accessibilityIdentifier("applyStorageButton")
                    if let result { Text(result).font(.footnote).accessibilityIdentifier("storageResult") }
                }
            }
            .navigationTitle("Increase datafile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focused = false }.accessibilityIdentifier("keyboardDoneButton") }
            }
            .confirmationDialog("This changes the database.", isPresented: $confirming, titleVisibility: .visible) {
                Button("Run on \(target.name)", role: .destructive) { Task { await run() } }
            } message: {
                if let script = built.change?.script { Text(script) }
            }
        }
    }

    private func run() async {
        guard let change = built.change else { return }
        busy = true
        defer { busy = false }
        do {
            let done = try await applyStorageChange(change, on: target, settings: settings)
            result = "Done: \(done)"
            onDone()
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            dismiss()
        } catch {
            result = error.localizedDescription
        }
    }
}

struct AddFileSheet: View {
    @EnvironmentObject var settings: Settings
    @Environment(\.dismiss) private var dismiss
    let target: Target
    let tablespace: TablespaceInfo
    let files: [DataFileInfo]
    let onDone: () -> Void

    @State private var path: String
    @State private var sizeMiB = 1024
    @State private var autoextend = true
    @State private var nextMiB = 128
    @State private var maxText = ""
    @State private var confirming = false
    @State private var busy = false
    @State private var result: String?
    @FocusState private var focused: Bool

    init(target: Target, tablespace: TablespaceInfo, files: [DataFileInfo], onDone: @escaping () -> Void) {
        self.target = target; self.tablespace = tablespace; self.files = files; self.onDone = onDone
        _path = State(initialValue: StorageScript.suggestedPath(for: tablespace, existing: files))
    }

    private var maxMiB: Int? { Int(maxText.trimmingCharacters(in: .whitespaces)) }
    private var built: (change: StorageChange?, problem: String?) {
        if autoextend, !maxText.trimmingCharacters(in: .whitespaces).isEmpty, maxMiB == nil { return (nil, "The maximum size must be a number of MiB, or empty for unlimited.") }
        do {
            return (try StorageScript.addFile(to: tablespace, path: path, sizeMiB: sizeMiB, autoextend: autoextend, nextMiB: nextMiB, maxMiB: maxMiB), nil)
        } catch { return (nil, error.localizedDescription) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("File name (blank: Oracle chooses)", text: $path, axis: .vertical)
                        .font(.callout.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focused)
                        .accessibilityIdentifier("addFilePathField")
                    numberRow("Size (MiB)", $sizeMiB, id: "addFileSizeField")
                    Toggle("Autoextend", isOn: $autoextend)
                    if autoextend {
                        numberRow("Grow by (MiB)", $nextMiB, id: "addFileNextField")
                        HStack {
                            Text("Max size (MiB)")
                            Spacer()
                            TextField("unlimited", text: $maxText).keyboardType(.numberPad).multilineTextAlignment(.trailing).focused($focused)
                        }
                    }
                } footer: {
                    Text("A blank file name works when the database uses Oracle Managed Files or ASM. Otherwise give the full path on the database server.")
                }
                Section { ScriptBox(script: built.change?.script, problem: built.problem) }
                Section {
                    Button(tablespace.isTemp ? "Add tempfile…" : "Add datafile…") { confirming = true }
                        .disabled(built.change == nil || busy)
                        .accessibilityIdentifier("applyStorageButton")
                    if let result { Text(result).font(.footnote).accessibilityIdentifier("storageResult") }
                }
            }
            .navigationTitle(tablespace.isTemp ? "Add tempfile" : "Add datafile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focused = false }.accessibilityIdentifier("keyboardDoneButton") }
            }
            .confirmationDialog("This changes the database.", isPresented: $confirming, titleVisibility: .visible) {
                Button("Run on \(target.name)", role: .destructive) { Task { await run() } }
            } message: {
                if let script = built.change?.script { Text(script) }
            }
        }
    }

    private func numberRow(_ title: String, _ value: Binding<Int>, id: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("MiB", value: value, format: .number.grouping(.never))
                .keyboardType(.numberPad).multilineTextAlignment(.trailing).focused($focused).accessibilityIdentifier(id)
        }
    }

    private func run() async {
        guard let change = built.change else { return }
        busy = true
        defer { busy = false }
        do {
            let done = try await applyStorageChange(change, on: target, settings: settings)
            result = "Done: \(done)"
            onDone()
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            dismiss()
        } catch {
            result = error.localizedDescription
        }
    }
}
