import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let mobileDBAExport = UTType(exportedAs: "az.postgresql.mobiledba.export", conformingTo: .data)
}

/// Settings > Move to another phone (F23).
struct TransferSection: View {
    @EnvironmentObject var settings: Settings

    var body: some View {
        Section {
            if !settings.databases.isEmpty {
                NavigationLink("Export databases…") { ExportView() }.accessibilityIdentifier("exportLink")
            }
            NavigationLink("Import from a file…") { ImportView() }.accessibilityIdentifier("importLink")
        } header: { Text("Move to another phone") } footer: {
            Text("One encrypted file with your saved databases, protected by a passphrase you choose. Passwords and SSH keys are left out unless you tick them. Hand the file over by AirDrop or Files.")
        }
    }
}

struct ExportView: View {
    @EnvironmentObject var settings: Settings
    @State private var selected: Set<UUID> = []
    @State private var includeSecrets = false
    @State private var pass = ""
    @State private var pass2 = ""
    @State private var working = false
    @State private var error: String?
    @State private var fileURL: URL?

    private var problem: String? {
        if selected.isEmpty { return "Choose at least one database." }
        if let p = Transfer.passphraseProblem(pass) { return p }
        if pass != pass2 { return "The two passphrases are different." }
        return nil
    }

    var body: some View {
        Form {
            Section("Databases") {
                ForEach(settings.databases) { db in
                    Toggle(isOn: Binding(get: { selected.contains(db.id) }, set: { on in if on { selected.insert(db.id) } else { selected.remove(db.id) } })) {
                        VStack(alignment: .leading) { Text(db.name.isEmpty ? db.host : db.name); Text(db.summary).font(.caption).foregroundStyle(.secondary) }
                    }
                    .accessibilityIdentifier("export-\(db.name)")
                }
            }
            Section {
                Toggle("Include passwords and SSH keys", isOn: $includeSecrets).accessibilityIdentifier("exportSecrets")
            } footer: {
                Text(includeSecrets
                     ? "The file will contain the database passwords and SSH keys of the databases above, protected only by the passphrase. Anyone who has the file and the passphrase can log in as you. Share it only with yourself, and delete it afterwards."
                     : "Off: only the connection details (host, port, user, options) are saved. Enter the passwords again on the other phone.")
                    .foregroundStyle(includeSecrets ? .orange : .secondary)
            }
            Section {
                SecureField("Passphrase", text: $pass).textContentType(.oneTimeCode).accessibilityIdentifier("exportPass")
                SecureField("Passphrase again", text: $pass2).textContentType(.oneTimeCode).accessibilityIdentifier("exportPass2")
                if let p = problem, !pass.isEmpty { Text(p).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("exportProblem") }
            } header: { Text("Passphrase") } footer: {
                Text("At least 10 characters. It is not stored anywhere: if it is lost the file cannot be opened. Tell it to yourself in another way than you send the file.")
            }
            Section {
                Button { Task { await create() } } label: { HStack { Text("Create the file"); if working { ProgressView() } } }
                    .disabled(problem != nil || working).accessibilityIdentifier("exportCreate")
                if let error { Text(error).foregroundStyle(.red).font(.footnote).accessibilityIdentifier("exportError") }
            }
            if let fileURL {
                Section {
                    ShareLink(item: fileURL) { Label("Share \(fileURL.lastPathComponent)", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("exportShare")
                    Button("Delete the file now", role: .destructive) { discard() }.accessibilityIdentifier("exportDelete")
                } footer: {
                    Text("The file is encrypted. It is kept only until you leave this screen.").accessibilityIdentifier("exportReady")
                }
            }
        }
        .navigationTitle("Export")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if selected.isEmpty { selected = Set(settings.databases.map(\.id)) } }
        .onDisappear { discard() }
    }

    private func discard() {
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
    }

    @MainActor private func create() async {
        error = nil; discard()
        working = true
        defer { working = false }
        do {
            try await BiometricGate.authenticate(reason: "Export your saved databases")
            let chosen = settings.databases.filter { selected.contains($0.id) }
            let payload = Transfer.payload(databases: chosen, groupOrder: settings.groupOrder, includeSecrets: includeSecrets) { db in
                (settings.password(for: db), settings.sshPassword(for: db), settings.sshKey(for: db))
            }
            let phrase = pass
            let data = try await Task.detached(priority: .userInitiated) { try Transfer.seal(payload, passphrase: phrase) }.value     // key derivation takes a moment
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(Transfer.fileName())
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #if DEBUG
            if let copy = UserDefaults.standard.string(forKey: "exportCopyTo") { try? data.write(to: URL(fileURLWithPath: copy)) }     // UI tests: hand the file to the next step
            #endif
            fileURL = url
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct OpenedFile: Identifiable { let id = UUID(); let url: URL }

struct ImportView: View {
    @EnvironmentObject var settings: Settings
    var preloaded: URL?
    @State private var chooser = false
    @State private var data: Data?
    @State private var fileName = ""
    @State private var pass = ""
    @State private var plan: Transfer.ImportPlan?
    @State private var working = false
    @State private var error: String?
    @State private var added: Int?

    var body: some View {
        Form {
            if let added {
                Section {
                    Label("\(added) database\(added == 1 ? "" : "s") imported.", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("importDone")
                    if let plan, !plan.includesSecrets, added > 0 {
                        Text("The file had no passwords. Open each database in Settings and enter its password (and SSH password or key).").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else if let plan {
                preview(plan)
            } else if data != nil {
                Section {
                    Text(fileName).font(.callout.monospaced())
                    SecureField("Passphrase", text: $pass).textContentType(.oneTimeCode).accessibilityIdentifier("importPass")
                    Button { Task { await open() } } label: { HStack { Text("Open the file"); if working { ProgressView() } } }
                        .disabled(pass.isEmpty || working).accessibilityIdentifier("importOpen")
                } footer: { Text("The passphrase that was chosen when the file was made.") }
            } else {
                Section {
                    Button("Choose a file…") { chooser = true }.accessibilityIdentifier("importChoose")
                } footer: { Text("A .mobiledba file made by Export on another phone. It can also be opened straight from Files or AirDrop.") }
            }
            if let error { Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("importError") } }
        }
        .navigationTitle("Import")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $chooser, allowedContentTypes: [.mobileDBAExport, .data]) { result in
            switch result {
            case let .success(url): load(url)
            case let .failure(e): error = e.localizedDescription
            }
        }
        .task { if let preloaded, data == nil { load(preloaded) } }
    }

    @ViewBuilder private func preview(_ plan: Transfer.ImportPlan) -> some View {
        Section {
            ForEach(plan.toAdd, id: \.database.id) { e in
                VStack(alignment: .leading) {
                    Text(e.database.name).font(.headline)
                    Text(e.database.summary).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("importRow")
            }
            if plan.toAdd.isEmpty { Text("Nothing new to import.").foregroundStyle(.secondary) }
        } header: { Text("Will be added (\(plan.toAdd.count))") } footer: {
            Text(plan.includesSecrets ? "The file includes passwords and SSH keys; they are stored in this iPhone's Keychain." : "The file has no passwords: enter them after importing.")
        }
        if !plan.alreadyHere.isEmpty {
            Section("Already on this phone, skipped (\(plan.alreadyHere.count))") { ForEach(plan.alreadyHere, id: \.self) { Text($0) } }
        }
        if !plan.problems.isEmpty {
            Section("Not valid, skipped (\(plan.problems.count))") { ForEach(plan.problems, id: \.self) { Text($0).font(.footnote) } }
        }
        Section {
            Button("Import \(plan.toAdd.count) database\(plan.toAdd.count == 1 ? "" : "s")") { added = settings.apply(plan) }
                .disabled(plan.toAdd.isEmpty).accessibilityIdentifier("importApply")
        }
    }

    private func load(_ url: URL) {
        error = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Transfer.maxFileBytes { error = TransferError.tooLarge.localizedDescription; return }
        do {
            let d = try Data(contentsOf: url)
            guard d.count <= Transfer.maxFileBytes else { error = TransferError.tooLarge.localizedDescription; return }
            data = d; fileName = url.lastPathComponent
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func open() async {
        guard let data else { return }
        error = nil; working = true
        defer { working = false }
        let phrase = pass
        let existing = settings.databases
        do {
            let result = try await Task.detached(priority: .userInitiated) { () -> Transfer.ImportPlan in
                let payload = try Transfer.open(data, passphrase: phrase)
                return try Transfer.plan(payload, existing: existing)
            }.value
            plan = result
            pass = ""
        } catch { self.error = error.localizedDescription }
    }
}
