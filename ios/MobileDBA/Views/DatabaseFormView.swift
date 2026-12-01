import SwiftUI

/// The "Databases" section of Settings: the list of databases the phone connects to directly, and a way to add one.
struct DatabasesSection: View {
    @EnvironmentObject var settings: Settings

    var body: some View {
        Section {
            ForEach(settings.databases) { db in
                NavigationLink {
                    DatabaseFormView(db: db, isNew: false, password: settings.password(for: db))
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
    @State private var testing = false
    @State private var testOK: Bool?
    @State private var testText: String?
    @State private var confirmDelete = false
    let isNew: Bool

    init(db: DirectDatabase, isNew: Bool, password: String) {
        _draft = State(initialValue: db)
        _password = State(initialValue: password)
        self.isNew = isNew
    }

    private var problem: String? { draft.validationProblem(password: password) }

    /// These are database credentials kept in this app's own device-only Keychain, not a website login. An explicitly empty content
    /// type switches off iOS's password heuristics, so it does not offer to save them in iCloud Keychain / the Passwords app.
    static let noAutofill = UITextContentType(rawValue: "")

    var body: some View {
        Form {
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
                        ForEach(OracleRole.allCases) { Text($0.label).tag($0) }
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
                    ForEach(TLSMode.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Allow cancel / terminate sessions", isOn: $draft.allowKill)
                    .accessibilityIdentifier("dbAllowKillToggle")
                if draft.kind == .oracle {
                    Toggle("Allow storage changes (resize / add datafile)", isOn: $draft.allowStorageChanges)
                        .accessibilityIdentifier("dbAllowStorageToggle")
                }
            } header: {
                Text("Security")
            } footer: {
                Text("The password is stored in this iPhone's Keychain (this device only) and sent only to this database. The phone connects directly, so the database must be reachable from here (same network or VPN). Use TLS where you can, and a dedicated monitoring role rather than an admin account. Terminating a session asks for Face ID first.")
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
        .navigationTitle(isNew ? "Add database" : (draft.name.isEmpty ? "Database" : draft.name))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {  // the number pad has no Return key
                Spacer()
                Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                    .accessibilityIdentifier("keyboardDoneButton")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    settings.save(draft, password: password)
                    password = ""  // empty the field before the form closes: iOS offers "Save Password?" when a filled password field goes away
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
}
