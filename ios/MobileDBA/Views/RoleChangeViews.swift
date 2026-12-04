import SwiftUI

/// F30: the last step of every change: the exact SQL, the warnings, a typed confirmation, Face ID, one transaction, and what is true afterwards.
struct ApplyChangeView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let plan: RolePlan
    var revealPassword: String?                 // shown once after a successful change (a new user's password), never stored
    let onChanged: () -> Void

    @State private var typed = ""
    @State private var busy = false
    @State private var message: String?
    @State private var outcome: RoleOutcome?
    @State private var applied = false
    @State private var copied = false

    private var backend: Backend { settings.backend(for: target) }
    private var script: String { plan.statements.map { $0.display + ";" }.joined(separator: "\n") }
    private var armed: Bool { typed == plan.confirmWord && !busy && !applied }

    var body: some View {
        List {
            if !plan.warnings.isEmpty {
                Section("Please note") {
                    ForEach(plan.warnings, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) }
                }
            }
            Section("SQL that will run") {
                Text(script).font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("changeScript")
                if target.kind == .oracle {
                    Text("Oracle commits each statement as it runs, so there is no rollback: if one fails, the ones before it stay applied and the message says which. Names are checked and quoted; nothing you typed is sent as SQL.").font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("changeOracleNote")
                } else {
                    Text("All of it runs in one transaction: everything, or nothing. Names are quoted; nothing you typed is sent as SQL.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !applied {
                Section("Confirm") {
                    Text("Type \(plan.confirmWord) to confirm.").font(.footnote)
                    TextField(plan.confirmWord, text: $typed)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("changeConfirmField")
                    if target.kind != .oracle {   // Oracle's DDL cannot be rolled back, so there is nothing a dry run could undo
                        Button("Dry run (changes nothing)") { Task { await run(dry: true) } }
                            .disabled(busy).accessibilityIdentifier("changeDryRun")
                    }
                    Button("Apply…", role: .destructive) { Task { await run(dry: false) } }
                        .disabled(!armed).accessibilityIdentifier("changeApply")
                }
            }
            if let message { Section("Result") { Text(message).font(.footnote).textSelection(.enabled).accessibilityIdentifier("changeMessage") } }
            if let outcome {
                Section(outcome.dryRun ? "What would be true afterwards" : "What is true now") {
                    ForEach(Array(outcome.checks.enumerated()), id: \.offset) { _, c in
                        Label {
                            Text(RoleAdmin.describe(c)).font(.footnote)
                        } icon: {
                            Image(systemName: c.met ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(c.met ? .green : .orange)
                        }
                        .accessibilityIdentifier(c.met ? "changeCheckOK" : "changeCheckWarn")
                    }
                }
            }
            if applied, let pw = revealPassword {
                Section {
                    Text(pw).font(.title3.monospaced()).textSelection(.enabled).accessibilityIdentifier("newPassword")
                    Button { UIPasteboard.general.setItems([["public.utf8-plain-text": pw]], options: [.expirationDate: Date().addingTimeInterval(120)]); copied = true } label: {
                        Label(copied ? "Copied for 2 minutes" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } header: { Text("Password") } footer: {
                    if target.kind == .oracle { Text("Shown once. This app does not keep it. It was sent inside the statement (which does not stay in V$SQL, but an audit policy on CREATE USER / ALTER USER may record its text). Give it to the user over a safe channel.") }
                    else { Text("Shown once. This app does not keep it and the server never saw it: only a SCRAM-SHA-256 verifier was sent. Give it to the user over a safe channel.") }
                }
            }
        }
        .navigationTitle(plan.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func run(dry: Bool) async {
        busy = true; defer { busy = false }
        message = nil
        do {
            if !dry { try await BiometricGate.authenticate(reason: "\(plan.title) on \(target.name)") }
            let result = try await backend.applyRoleChange(plan, dryRun: dry)
            outcome = result
            let unmet = result.checks.filter { !$0.met }.count
            if dry {
                message = "Dry run: the statements were accepted and rolled back. Nothing was changed." + (unmet > 0 ? " Not everything below would come out as asked." : "")
            } else {
                applied = true; typed = ""
                message = "Done." + (unmet > 0 ? " Not everything below is as asked: see the warnings." : "")
                onChanged()
            }
        } catch { message = error.localizedDescription }
    }
}

/// Grant or revoke privileges for one user on the database, a schema, or all tables of a schema.
struct PrivilegeBuilderView: View {
    let target: Target
    let catalog: PGRoleCatalog
    let role: String
    let revoking: Bool
    let onChanged: () -> Void

    enum Kind: String, CaseIterable, Identifiable { case database = "Database", schema = "Schema", tables = "All tables in a schema"
        var id: String { rawValue } }

    @State private var kind: Kind = .tables
    @State private var schema = ""
    @State private var chosen: Set<RolePrivilege> = []

    private var object: RoleObject {
        switch kind { case .database: return .database; case .schema: return .schema(schema); case .tables: return .tablesInSchema(schema) }
    }
    private var change: RoleChange {
        let privs = RolePrivilege.allCases.filter { chosen.contains($0) && object.allowed.contains($0) }
        return revoking ? .revoke(privs, on: object, from: role) : .grant(privs, on: object, to: role)
    }
    private var result: Result<RolePlan, RoleAdmin.Refusal> { RoleAdmin.plan(change, catalog: catalog) }

    var body: some View {
        Form {
            Section("What") {
                Picker("On", selection: $kind) { ForEach(Kind.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    .accessibilityIdentifier("privKind")
                    .onChange(of: kind) { chosen = [] }
                if kind != .database {
                    Picker("Schema", selection: $schema) {
                        ForEach(catalog.schemas, id: \.self) { Text($0).tag($0) }
                    }.accessibilityIdentifier("privSchema")
                }
            }
            Section("Privileges") {
                ForEach(object.allowed, id: \.self) { p in
                    Toggle(p.rawValue, isOn: Binding(get: { chosen.contains(p) }, set: { on in if on { chosen.insert(p) } else { chosen.remove(p) } }))
                        .accessibilityIdentifier("priv-\(p.rawValue)")
                }
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }
                        .accessibilityIdentifier("privPreview")
                case let .failure(.why(text)):
                    Text(text).font(.footnote).foregroundStyle(chosen.isEmpty ? Color.secondary : Color.red).accessibilityIdentifier("privProblem")
                }
            }
        }
        .navigationTitle(revoking ? "Revoke from \(role)" : "Grant to \(role)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if schema.isEmpty { schema = catalog.schemas.contains("public") ? "public" : (catalog.schemas.first ?? "") } }
    }
}

/// Add a user to a role, or take one out.
struct MembershipBuilderView: View {
    let target: Target
    let catalog: PGRoleCatalog
    let member: String
    let removing: Bool
    let onChanged: () -> Void
    @State private var role = ""

    /// Roles worth offering: not the user itself, nothing this app refuses to hand out.
    private var choices: [String] {
        catalog.roles.filter { r in
            r.name != member && !r.isPrivileged && !RoleAdmin.dangerousPredefined.contains(r.name.lowercased())
                && (removing ? (catalog.roles.first { $0.name == member }?.memberOf.contains(r.name) ?? false) : true)
        }.map(\.name)
    }
    private var result: Result<RolePlan, RoleAdmin.Refusal> {
        RoleAdmin.plan(removing ? .revokeRole(role, from: member) : .grantRole(role, to: member), catalog: catalog)
    }

    var body: some View {
        Form {
            Section(removing ? "Remove from" : "Add to") {
                if choices.isEmpty { Text("No role to pick.").foregroundStyle(.secondary) }
                Picker("Role", selection: $role) { ForEach(choices, id: \.self) { Text($0).tag($0) } }
                    .accessibilityIdentifier("membershipRole")
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }
                        .accessibilityIdentifier("membershipPreview")
                case let .failure(.why(text)):
                    Text(text).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(removing ? "Remove \(member) from a role" : "Add \(member) to a role")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if role.isEmpty { role = choices.first ?? "" } }
    }
}

/// A new password for an existing user.
struct PasswordBuilderView: View {
    let target: Target
    let catalog: PGRoleCatalog
    let role: String
    let onChanged: () -> Void
    @State private var password = ""
    @State private var shown = false

    private var result: Result<RolePlan, RoleAdmin.Refusal> { RoleAdmin.plan(.setPassword(role: role), catalog: catalog, password: password) }

    var body: some View {
        Form {
            Section {
                if shown { Text(password).font(.body.monospaced()).textSelection(.enabled).accessibilityIdentifier("passwordShown") }
                else { SecureField("New password", text: $password).textContentType(.newPassword).accessibilityIdentifier("passwordField") }
                Button("Generate a strong password") { password = RoleAdmin.generatePassword(); shown = true }.accessibilityIdentifier("passwordGenerate")
            } header: { Text("Password") } footer: {
                Text("At least \(RoleAdmin.minPasswordLength) plain keyboard characters. The phone turns it into a SCRAM-SHA-256 verifier before sending: the server never sees the password.")
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, revealPassword: password, onChanged: onChanged) }
                        .accessibilityIdentifier("passwordPreview")
                case let .failure(.why(text)):
                    Text(text).font(.footnote).foregroundStyle(password.isEmpty ? Color.secondary : Color.red)
                }
            }
        }
        .navigationTitle("New password for \(role)")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Create a user (or a role that cannot log in, to group privileges).
struct NewUserView: View {
    let target: Target
    let catalog: PGRoleCatalog
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var login = true
    @State private var password = ""
    @State private var shown = false
    @State private var limitText = ""
    @State private var expires = false
    @State private var expiry = Calendar.current.date(byAdding: .month, value: 3, to: Date()) ?? Date()
    @State private var memberOf: Set<String> = []

    private var limit: Int? { Int(limitText) }
    private var limitBad: Bool { !limitText.isEmpty && limit == nil }
    private var offered: [String] {
        catalog.roles.filter { !$0.isPrivileged && !RoleAdmin.dangerousPredefined.contains($0.name.lowercased()) && ($0.isSystem ? $0.name.lowercased() != "pg_database_owner" : true) }.map(\.name)
    }
    private var result: Result<RolePlan, RoleAdmin.Refusal> {
        if limitBad { return .failure(.why("The connection limit must be a whole number, or empty.")) }
        return RoleAdmin.plan(.createUser(name: name, login: login, connectionLimit: limit, validUntil: expires ? expiry : nil, memberOf: Array(memberOf)),
                              catalog: catalog, password: login ? password : nil)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("newUserName")
                Toggle("Can log in", isOn: $login).accessibilityIdentifier("newUserLogin")
            } header: { Text("User") } footer: {
                Text("A role that cannot log in is a group: give it privileges, then add users to it. A new user has no special attributes (no superuser, no create database, no create role).")
            }
            if login {
                Section {
                    if shown { Text(password).font(.body.monospaced()).textSelection(.enabled).accessibilityIdentifier("newUserPasswordShown") }
                    else { SecureField("Password", text: $password).textContentType(.newPassword).accessibilityIdentifier("newUserPassword") }
                    Button("Generate a strong password") { password = RoleAdmin.generatePassword(); shown = true }.accessibilityIdentifier("newUserGenerate")
                } header: { Text("Password") } footer: {
                    Text("At least \(RoleAdmin.minPasswordLength) plain keyboard characters. Prepared on the phone as a SCRAM-SHA-256 verifier: the server never sees it.")
                }
                Section("Limits (optional)") {
                    HStack { Text("Connection limit"); Spacer(); TextField("none", text: $limitText).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 90).accessibilityIdentifier("newUserLimit") }
                    Toggle("Expires", isOn: $expires)
                    if expires { DatePicker("On", selection: $expiry, in: Date()..., displayedComponents: .date) }
                }
            }
            Section {
                ForEach(offered, id: \.self) { r in
                    Toggle(r, isOn: Binding(get: { memberOf.contains(r) }, set: { on in if on { memberOf.insert(r) } else { memberOf.remove(r) } }))
                }
            } header: { Text("Member of (optional)") } footer: {
                Text("Roles that could be used to become a superuser, or that reach the server's files and programs, are not offered.")
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") {
                        ApplyChangeView(target: target, plan: plan, revealPassword: login ? password : nil, onChanged: onChanged)
                    }.accessibilityIdentifier("newUserPreview")
                case let .failure(.why(text)):
                    Text(text).font(.footnote).foregroundStyle(name.isEmpty ? Color.secondary : Color.red).accessibilityIdentifier("newUserProblem")
                }
            }
        }
        .navigationTitle("New user")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.accessibilityIdentifier("newUserClose") } }
    }
}

/// F46: what tables made later get (ALTER DEFAULT PRIVILEGES), for one user.
struct DefaultPrivilegeBuilderView: View {
    let target: Target
    let catalog: PGRoleCatalog
    let role: String
    let revoking: Bool
    let onChanged: () -> Void

    @State private var schema = ""
    @State private var owner = ""
    @State private var chosen: Set<RolePrivilege> = []

    private var owners: [String] {
        [catalog.me] + catalog.roles.filter { $0.name != catalog.me && !$0.isSystem && !$0.isPrivileged && $0.name != role }.map(\.name)
    }
    private var privs: [RolePrivilege] { RolePrivilege.allCases.filter { chosen.contains($0) && RoleObject.tablesInSchema("").allowed.contains($0) } }
    private var result: Result<RolePlan, RoleAdmin.Refusal> {
        RoleAdmin.plan(revoking ? .defaultRevoke(privs, inSchema: schema, owner: owner, from: role) : .defaultGrant(privs, inSchema: schema, owner: owner, to: role), catalog: catalog)
    }

    var body: some View {
        Form {
            Section {
                Picker("Schema", selection: $schema) { ForEach(catalog.schemas, id: \.self) { Text($0).tag($0) } }.accessibilityIdentifier("defSchema")
                Picker("Tables created by", selection: $owner) { ForEach(owners, id: \.self) { Text($0 == catalog.me ? "\($0) (you)" : $0).tag($0) } }.accessibilityIdentifier("defOwner")
            } header: { Text("Which new tables") } footer: {
                Text("A default only applies to tables that the chosen user creates later. Tables that exist now are not changed.")
            }
            Section("Privileges") {
                ForEach(RoleObject.tablesInSchema("").allowed, id: \.self) { p in
                    Toggle(p.rawValue, isOn: Binding(get: { chosen.contains(p) }, set: { on in if on { chosen.insert(p) } else { chosen.remove(p) } }))
                        .accessibilityIdentifier("defPriv-\(p.rawValue)")
                }
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }.accessibilityIdentifier("defPreview")
                case let .failure(.why(text)):
                    Text(text).font(.footnote).foregroundStyle(chosen.isEmpty ? Color.secondary : Color.red).accessibilityIdentifier("defProblem")
                }
            }
        }
        .navigationTitle(revoking ? "Stop defaults for \(role)" : "Defaults for \(role)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if schema.isEmpty { schema = catalog.schemas.contains("public") ? "public" : (catalog.schemas.first ?? "") }
            if owner.isEmpty { owner = catalog.me }
        }
    }
}

/// F46: drop a user. First what it owns and holds is read; only a user that owns nothing and holds nothing gets the confirm step.
struct DropUserView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let catalog: PGRoleCatalog
    let role: String
    let onChanged: () -> Void

    @State private var deps: PGRoleDependencies?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        Form {
            Section {
                if let deps {
                    switch RoleAdmin.plan(.dropUser(role: role), catalog: catalog, dependencies: deps) {
                    case let .success(plan):
                        Label("\(role) owns nothing and holds nothing in this database, and has no open session.", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.footnote)
                            .accessibilityIdentifier("dropClean")
                        NavigationLink("Preview the drop…") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }.accessibilityIdentifier("dropPreview")
                    case let .failure(.why(text)):
                        Label(text, systemImage: "hand.raised.fill").foregroundStyle(.red).font(.footnote).accessibilityIdentifier("dropRefused")
                    }
                } else if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                } else { ProgressView() }
            } header: { Text("Can \(role) be dropped?") } footer: {
                Text("A user is dropped only when it owns no object and holds no privilege here. The phone never reassigns or throws away objects. Dropping cannot be undone.")
            }
        }
        .navigationTitle("Drop \(role)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    @MainActor private func load() async {
        do { deps = try await backend.roleDependencies(role); error = nil }
        catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
