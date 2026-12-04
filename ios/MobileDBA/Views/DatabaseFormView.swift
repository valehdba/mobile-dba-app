import SwiftUI

/// The "Databases" section of Settings: the list of databases the phone connects to directly, and a way to add one.
struct DatabasesSection: View {
    @EnvironmentObject var settings: Settings

    var body: some View {
        Section {
            ForEach(settings.databases) { db in
                NavigationLink {
                    DatabaseFormView(db: db, isNew: false, password: settings.password(for: db), sshPassword: settings.sshPassword(for: db), sshKey: settings.sshKey(for: db))
                } label: {
                    // (identifier on the label's own container so the row is addressable apart from the list behind the sheet)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(db.name.isEmpty ? db.host : db.name)
                        Text(db.summary + (db.group.isEmpty ? "" : " · \(db.group)")).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("dbRow-\(db.name)")
                }
            }
            .onDelete { offsets in offsets.map { settings.databases[$0] }.forEach { settings.delete($0) } }
            NavigationLink {
                DatabaseFormView(db: DirectDatabase(), isNew: true, password: "")
            } label: {
                Label("Add database", systemImage: "plus.circle.fill")
            }
            .accessibilityIdentifier("addDatabaseButton")
            if !settings.groupNames.isEmpty {
                NavigationLink { GroupsView() } label: { Label("Manage groups", systemImage: "folder.badge.gearshape") }
                    .accessibilityIdentifier("manageGroupsButton")
            }
        } header: {
            Text("Databases")
        } footer: {
            Text("The phone connects straight to each database. Passwords are kept in this iPhone's Keychain.")
        }
    }
}

/// Add or edit one database: address, port, database or service name, user, password and type.
struct DatabaseFormView: View {
    @EnvironmentObject var settings: Settings
    @Environment(\.dismiss) private var dismiss

    @State private var draft: DirectDatabase
    @State private var password: String
    @State private var sshPassword: String
    @State private var sshKey: String
    @State private var sshKeyText = ""
    @State private var sshKeyError: String?
    @State private var sshTesting = false
    @State private var sshTestOK: Bool?
    @State private var sshTestText: String?
    @State private var pasted = ""
    @State private var pasteMessage: String?
    @State private var pasteOK = false
    @State private var testing = false
    @State private var testOK: Bool?
    @State private var testText: String?
    @State private var confirmDelete = false
    let isNew: Bool

    init(db: DirectDatabase, isNew: Bool, password: String, sshPassword: String = "", sshKey: String = "") {
        _draft = State(initialValue: db)
        _password = State(initialValue: password)
        _sshPassword = State(initialValue: sshPassword)
        _sshKey = State(initialValue: sshKey)
        self.isNew = isNew
    }

    @MainActor private func fill(_ text: String) {
        switch ConnectionString.parse(text) {
        case let .success(p):
            draft.apply(p)
            if !p.password.isEmpty { password = p.password }
            pasted = ""; pasteOK = true
            pasteMessage = "Filled: " + p.summary + (p.notes.isEmpty ? "" : "\n" + p.notes.joined(separator: "\n"))
        case let .failure(e): pasteOK = false; pasteMessage = e.localizedDescription
        }
    }

    private var problem: String? { draft.validationProblem(password: password, sshPassword: sshPassword, sshKey: sshKey) }

    /// These are database credentials kept in this app's own device-only Keychain, not a website login. An explicitly empty content
    /// type switches off iOS's password heuristics, so it does not offer to save them in iCloud Keychain / the Passwords app.
    static let noAutofill = UITextContentType(rawValue: "")

    var body: some View {
        Form {
            if isNew {
                Section {
                    SecureField("postgresql://user:password@host:5432/database", text: $pasted)
                        .textContentType(Self.noAutofill).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("dbConnStringField")
                    HStack {
                        Button("Fill the form") { fill(pasted) }.disabled(pasted.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("dbConnStringFill")
                        Spacer()
                        PasteButton(payloadType: String.self) { strings in if let s = strings.first { Task { @MainActor in pasted = ""; fill(s) } } }
                    }
                    if let pasteMessage { Text(pasteMessage).font(.footnote).foregroundStyle(pasteOK ? Color.secondary : Color.red).accessibilityIdentifier("dbConnStringMessage") }
                } header: { Text("From a connection string (optional)") } footer: {
                    Text("A PostgreSQL URL, libpq key=value, Oracle user/password@host:1521/service or a JDBC Oracle URL. Nothing is connected to; the password goes into the password field only.")
                }
            }
            Section("Database") {
                Picker("Type", selection: $draft.kind) {
                    ForEach(DBKind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("dbTypePicker")
                TextField("Name, e.g. Orders production", text: $draft.name)
                    .accessibilityIdentifier("dbNameField")
                TextField("Host or IP address", text: $draft.host)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityIdentifier("dbHostField")
                TextField("Port", value: $draft.port, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("dbPortField")
                TextField(draft.databaseLabel, text: $draft.database)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("dbDatabaseField")
                if draft.kind == .oracle {
                    Toggle("Use a SID instead of a service name", isOn: $draft.oracleUsesSID)
                    Picker("Connect as", selection: $draft.oracleRole) {
                        ForEach(OracleRole.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
                    }
                    .accessibilityIdentifier("dbOracleRolePicker")
                }
            }
            Section {
                HStack {
                    TextField("e.g. Production", text: $draft.group)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("dbGroupField")
                    Menu {
                        Button("No group") { draft.group = "" }
                        ForEach(settings.groupNames, id: \.self) { name in Button(name) { draft.group = name } }
                    } label: { Image(systemName: "folder") }
                        .accessibilityLabel("Choose a group").accessibilityIdentifier("dbGroupMenu")
                }
            } header: { Text("Group (optional)") } footer: {
                Text("Databases in the same group are listed together on the home screen, and the group shows its worst status.")
            }
            Section("Login") {
                TextField("User name", text: $draft.username)
                    .textContentType(Self.noAutofill)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("dbUserField")
                SecureField("Password", text: $password)
                    .textContentType(Self.noAutofill)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("dbPasswordField")
                if draft.kind == .oracle && draft.oracleRole != .normal {
                    Text("Connecting \(draft.oracleRole.label) gives full administrative access to the database. Use it only when you must (for example the SYS account); a dedicated monitoring user is safer.")
                        .font(.footnote).foregroundStyle(.orange)
                } else if draft.kind == .oracle && draft.username.lowercased() == "sys" {
                    Text("SYS cannot log in as a normal user: set \"Connect as\" to SYSDBA.").font(.footnote).foregroundStyle(.orange)
                }
            }
            Section {
                Picker("TLS", selection: $draft.tls) {
                    ForEach(TLSMode.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
                }
                Toggle("Allow cancel / terminate sessions", isOn: $draft.allowKill)
                    .accessibilityIdentifier("dbAllowKillToggle")
                if draft.kind == .postgres {
                    Toggle("Allow read-only queries (Tools > Query)", isOn: $draft.allowQuery)
                        .accessibilityIdentifier("dbAllowQueryToggle")
                    Toggle("Allow managing users and permissions (Tools > Users)", isOn: $draft.allowAdmin)
                        .accessibilityIdentifier("dbAllowAdminToggle")
                    Toggle("Allow maintenance: VACUUM, ANALYZE, REINDEX, and fixes from Risks", isOn: $draft.allowMaintenance)
                        .accessibilityIdentifier("dbAllowMaintenanceToggle")
                }
                if draft.kind == .oracle {
                    Toggle("Allow storage changes (resize / add datafile)", isOn: $draft.allowStorageChanges)
                        .accessibilityIdentifier("dbAllowStorageToggle")
                    Toggle("Allow managing users and permissions (Tools > Users)", isOn: $draft.allowAdmin)
                        .accessibilityIdentifier("dbAllowAdminToggle")
                }
            } header: {
                Text("Security")
            } footer: {
                Text("The password is stored in this iPhone's Keychain (this device only) and sent only to this database. The phone connects directly, so the database must be reachable from here (same network or VPN). Use TLS where you can, and a dedicated monitoring role rather than an admin account. Terminating a session asks for Face ID first.")
            }
            if draft.kind == .postgres { AlertLimitsSection(limits: $draft.limits) }
            Section {
                Toggle("Enable SSH terminal", isOn: $draft.ssh.enabled)
                    .accessibilityIdentifier("sshEnabledToggle")
                if draft.ssh.enabled {
                    TextField("SSH host (empty: \(draft.host.isEmpty ? "the database host" : draft.host))", text: $draft.ssh.host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("sshHostField")
                    TextField("SSH port", value: $draft.ssh.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("sshPortField")
                    TextField("SSH user name", text: $draft.ssh.username)
                        .textContentType(Self.noAutofill)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("sshUserField")
                    Picker("Log in with", selection: $draft.ssh.useKey) {
                        Text("Password").tag(false)
                        Text("Private key").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sshAuthPicker")
                    if draft.ssh.useKey {
                        sshKeyControls
                    } else {
                        SecureField("SSH password", text: $sshPassword)
                            .textContentType(Self.noAutofill)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("sshPasswordField")
                    }
                    Button {
                        Task { await testSSH() }
                    } label: {
                        HStack { Text("Test SSH login"); if sshTesting { ProgressView() } }
                    }
                    .disabled(draft.ssh.validationProblem(dbHost: draft.host, password: sshPassword, key: sshKey) != nil || sshTesting)
                    .accessibilityIdentifier("sshTestButton")
                    if let sshTestText {
                        Text(sshTestText).font(.footnote).foregroundStyle(sshTestOK == true ? .green : .red)
                            .accessibilityIdentifier("sshTestResult")
                    }
                }
            } header: { Text("SSH terminal (optional)") } footer: {
                Text("Adds an SSH tab to this database with a terminal on the server. The SSH password or private key is kept in this iPhone's Keychain and never leaves it: the server only receives a signature. The server's key is shown for you to trust the first time, and the connection is refused if it ever changes. Face ID is asked before each session. A shell can do anything its user can: use a limited account.")
            }
            Section {
                Button {
                    Task { await test() }
                } label: {
                    HStack { Text("Test connection"); if testing { ProgressView() } }
                }
                .disabled(problem != nil || testing)
                .accessibilityIdentifier("dbTestButton")
                if let problem, testText == nil { Text(problem).font(.footnote).foregroundStyle(.secondary) }
                if let testText {
                    Text(testText).font(.footnote).foregroundStyle(testOK == true ? .green : .red)
                        .accessibilityIdentifier("dbTestResult")
                }
            }
            if !isNew {
                Section { Button("Delete this database", role: .destructive) { confirmDelete = true } }
            }
        }
        .navigationTitle(isNew ? Text("Add database") : (draft.name.isEmpty ? Text("Database") : Text(verbatim: draft.name)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {  // the number pad has no Return key
                Spacer()
                Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                    .accessibilityIdentifier("keyboardDoneButton")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    settings.save(draft, password: password, sshPassword: sshPassword, sshKey: sshKey)
                    password = ""
                    sshKey = ""
                    sshPassword = ""  // empty the field before the form closes: iOS offers "Save Password?" when a filled password field goes away
                    dismiss()
                }
                .disabled(problem != nil)
                .accessibilityIdentifier("dbSaveButton")
            }
        }
        .onChange(of: draft.kind) { oldKind, newKind in  // keep the port at the new type's default unless the user changed it
            if draft.port == (oldKind == .postgres ? 5432 : 1521) { draft.port = newKind == .postgres ? 5432 : 1521 }
        }
        .confirmationDialog("Delete \(draft.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                settings.delete(draft)
                dismiss()
            }
        }
    }

    private func test() async {
        testing = true
        testOK = nil
        testText = nil
        defer { testing = false }
        do {
            testText = try await DirectBackend(db: draft, password: password).test()
            testOK = true
        } catch {
            testText = error.localizedDescription
            testOK = false
        }
    }

    /// The key part of the SSH section: what is stored, its public half to copy to the server, and how to add or replace it.
    @ViewBuilder private var sshKeyControls: some View {
        if let info = SSHKeys.publicInfo(sshKey) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Key stored in this iPhone's Keychain", systemImage: "key.fill").font(.subheadline)
                    .accessibilityIdentifier("sshKeyStored")
                Text(info.fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .accessibilityIdentifier("sshKeyFingerprint")
                Text(info.line).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                    .accessibilityIdentifier("sshKeyPublic")
            }
            Button("Copy public key (for authorized_keys)") { UIPasteboard.general.string = info.line }
                .accessibilityIdentifier("sshKeyCopyPublic")
            Button("Remove this key", role: .destructive) { sshKey = "" }
                .accessibilityIdentifier("sshKeyRemove")
        } else {
            Button("Generate a new Ed25519 key") { sshKey = SSHKeys.generateEd25519() }
                .accessibilityIdentifier("sshKeyGenerate")
            Button("Paste a private key from the clipboard") {
                sshKeyText = UIPasteboard.general.string ?? ""
                sshKey = sshKeyText
                sshKeyError = SSHKeys.problem(sshKeyText)
            }
            .accessibilityIdentifier("sshKeyPaste")
            if let sshKeyError {
                Text(sshKeyError).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("sshKeyError")
            }
            Text("Generating is the safest: the private key is made on this phone and never shown. Copy the public key to ~/.ssh/authorized_keys on the server. To use an existing key instead, copy the whole OpenSSH private key file and paste it here. Keys protected by a passphrase and RSA keys are not supported yet.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// Logs in and runs `true`, to check the user name and password, and shows the server's key fingerprint. Nothing is remembered here.
    private func testSSH() async {
        sshTesting = true
        sshTestOK = nil
        sshTestText = nil
        defer { sshTesting = false }
        let target = SSHTarget(host: draft.ssh.effectiveHost(dbHost: draft.host), port: draft.ssh.port, username: draft.ssh.username, password: sshPassword,
                               privateKey: draft.ssh.useKey ? sshKey : "")
        let known = settings.trustedFingerprint(host: target.host, port: target.port)
        let seen = FingerprintBox()
        do {
            let conn = try await SSHConnection.open(target, command: "true", timeout: 10,
                trust: { fp in
                    seen.fingerprint = fp
                    if case let .changed(old) = SSHHostKeys.verdict(stored: known, presented: fp) { return .changed(old: old) }
                    return .accept           // only looking: the key is trusted in the SSH tab, with the user's approval
                },
                onOutput: { _ in }, onClose: { _ in })
            conn.close()
            let trusted = known != nil ? "This is the key you trusted before." : "You will be asked to trust this key the first time you connect."
            sshTestText = "Login works. Server key \(seen.fingerprint ?? "?")\n\(trusted)"
            sshTestOK = true
        } catch {
            sshTestText = error.localizedDescription + (seen.fingerprint.map { "\nServer key \($0)" } ?? "")
            sshTestOK = false
        }
    }
}

private final class FingerprintBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var fingerprint: String? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}
