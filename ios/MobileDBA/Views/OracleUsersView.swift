import SwiftUI

/// F83: Tools > Users for Oracle (only when the database allows it). The list reads `dba_users`; a change goes through `OracleUserAdmin.plan` and the same confirm step as PostgreSQL's.
struct OracleUsersView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var catalog: OraUserCatalog?
    @State private var error: String?
    @State private var showMaintained = false
    @State private var query = ""
    @State private var creating = false

    private var backend: Backend { settings.backend(for: target) }
    private var shown: [OraUser] {
        (catalog?.users ?? []).filter { (showMaintained || !$0.maintained) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        List {
            if let catalog {
                Section {
                    ForEach(shown) { user in
                        NavigationLink {
                            OracleUserDetailView(target: target, userName: user.name, catalog: catalog, reload: { Task { await load() } })
                        } label: { row(user, me: catalog.me) }
                        .accessibilityIdentifier("roleRow-\(user.name)")
                    }
                } header: { Text("\(shown.count) of \(catalog.users.count) users") } footer: {
                    Text("You are connected as \(catalog.me) in \(catalog.service). Accounts Oracle provides, users that hold DBA or a power privilege, and the user the phone connects as can be looked at but are never changed from the phone. Oracle commits every change as it runs: there is no rollback.")
                }
                Section { Toggle("Show Oracle's own accounts", isOn: $showMaintained).accessibilityIdentifier("usersShowSystem") }
            }
        }
        .searchable(text: $query, prompt: "Find a user")
        .overlay {
            if let error { ContentUnavailableView("Cannot read the users", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if catalog == nil { ProgressView() }
        }
        .navigationTitle("Users")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button { creating = true } label: { Image(systemName: "plus") }.disabled(catalog == nil).accessibilityIdentifier("newUserButton") }
        .sheet(isPresented: $creating) {
            if let catalog { NavigationStack { NewOracleUserView(target: target, catalog: catalog, onChanged: { Task { await load() } }) } }
        }
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ u: OraUser, me: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: u.privileged ? "crown" : (u.locked ? "lock.fill" : "person.fill")).foregroundStyle(u.privileged ? .orange : (u.locked ? .red : .secondary))
                Text(u.name).font(.body)
                if u.name == me { Text("you").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
            }
            Text(summary(u)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func summary(_ u: OraUser) -> String {
        var parts: [String] = [u.status.lowercased()]
        if u.privileged && !u.maintained { parts.append("DBA or power privilege") }
        if u.maintained { parts.append("Oracle's own") }
        if u.authentication != "PASSWORD" { parts.append(u.authentication.lowercased() + " login") }
        if let e = u.expiry { parts.append(e < Date() ? "password expired" : "password expires \(e.formatted(date: .abbreviated, time: .omitted))") }
        if let l = u.lastLogin { parts.append("last login \(l.formatted(date: .abbreviated, time: .omitted))") }
        return parts.joined(separator: " · ")
    }

    @MainActor private func load() async {
        do { catalog = try await backend.oracleUserCatalog(); error = nil }
        catch { if !(error is CancellationError) { catalog = nil; self.error = error.localizedDescription } }
    }
}

/// One user: account state, what it holds directly, and the changes that are allowed.
struct OracleUserDetailView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let userName: String
    let catalog: OraUserCatalog
    let reload: () -> Void

    @State private var access: OraUserAccess?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }
    /// The reason this user is not changed from here, or nil when it is.
    private var refusal: String? {
        if case let .failure(.why(text)) = OracleUserAdmin.plan(.setLocked(user: userName, locked: !(catalog.users.first { $0.name == userName }?.locked ?? false)), catalog: catalog) {
            return text.hasPrefix("There is no user") || text.contains("already") || text.contains("is not locked") ? nil : text
        }
        return nil
    }

    var body: some View {
        List {
            if let a = access {
                Section("Account") {
                    kv("Status", a.user.status.lowercased())
                    kv("Profile", a.user.profile)
                    if let ts = a.user.defaultTablespace { kv("Default tablespace", ts) }
                    kv("Login", a.user.authentication.lowercased())
                    if let c = a.user.created { kv("Created", c.formatted(date: .abbreviated, time: .omitted)) }
                    if let e = a.user.expiry { kv("Password expires", e.formatted(date: .abbreviated, time: .omitted)) }
                    if let l = a.user.lastLogin { kv("Last login", l.formatted(date: .abbreviated, time: .shortened)) }
                    ForEach(a.quotas, id: \.tablespace) { q in kv("Quota on \(q.tablespace)", q.maxBytes < 0 ? "unlimited" : formatBytes(q.maxBytes)) }
                }
                if let refusal {
                    Section { Label(refusal, systemImage: "hand.raised").font(.footnote).accessibilityIdentifier("userRefusal") } header: { Text("Changes") }
                } else {
                    Section("Change") {
                        NavigationLink("New password") { OraPasswordView(target: target, catalog: catalog, user: userName, onChanged: changed) }.accessibilityIdentifier("userPassword")
                        let locked = a.user.locked
                        NavigationLink(locked ? "Unlock the account" : "Lock the account") {
                            planView(.setLocked(user: userName, locked: !locked))
                        }.accessibilityIdentifier("userLock")
                        NavigationLink("System privileges") { OraSystemPrivilegeView(target: target, catalog: catalog, access: a, onChanged: changed) }.accessibilityIdentifier("userSystemPrivileges")
                        NavigationLink("Roles") { OraRoleView(target: target, catalog: catalog, access: a, onChanged: changed) }.accessibilityIdentifier("userRoles")
                        NavigationLink("Table privileges") { OraObjectPrivilegeView(target: target, catalog: catalog, user: userName, held: a.objectPrivileges, onChanged: changed) }.accessibilityIdentifier("userTablePrivileges")
                    }
                }
                Section("Roles") {
                    if a.roles.isEmpty { Text("none").foregroundStyle(.secondary) }
                    ForEach(a.roles, id: \.role) { r in Text(r.role + (r.adminOption ? " · with admin option" : "")).font(.subheadline.monospaced()) }
                }
                Section("System privileges") {
                    if a.systemPrivileges.isEmpty { Text("none").foregroundStyle(.secondary) }
                    ForEach(a.systemPrivileges, id: \.privilege) { p in Text(p.privilege + (p.adminOption ? " · with admin option" : "")).font(.subheadline.monospaced()) }
                }
                Section {
                    if a.objectPrivileges.isEmpty { Text("none").foregroundStyle(.secondary) }
                    ForEach(Array(grouped(a.objectPrivileges).enumerated()), id: \.offset) { _, g in
                        VStack(alignment: .leading, spacing: 2) { Text(g.0).font(.subheadline.monospaced()); Text(g.1).font(.caption).foregroundStyle(.secondary) }
                    }
                } header: { Text("Privileges on tables and other objects") } footer: {
                    if a.objectPrivileges.count >= a.objectPrivilegesShown { Text("Only the first \(a.objectPrivilegesShown) are listed.") }
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read this user", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if access == nil { ProgressView() }
        }
        .navigationTitle(userName)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }.font(.subheadline)
    }

    private func grouped(_ g: [OraObjectGrant]) -> [(String, String)] {
        Dictionary(grouping: g, by: { $0.owner + "." + $0.object }).map { ($0.key, $0.value.map(\.privilege).sorted().joined(separator: ", ")) }.sorted { $0.0 < $1.0 }
    }

    @ViewBuilder private func planView(_ change: OraChange) -> some View {
        switch OracleUserAdmin.plan(change, catalog: catalog) {
        case let .success(plan): ApplyChangeView(target: target, plan: plan, onChanged: changed)
        case let .failure(.why(text)): Text(text).padding()
        }
    }

    private func changed() { reload(); Task { await load() } }

    @MainActor private func load() async {
        do { access = try await backend.oracleUserAccess(userName); error = nil }
        catch { if !(error is CancellationError) { access = nil; self.error = error.localizedDescription } }
    }
}

struct OraPasswordView: View {
    let target: Target
    let catalog: OraUserCatalog
    let user: String
    let onChanged: () -> Void
    @State private var password = ""
    @State private var shown = false

    private var result: Result<RolePlan, OracleUserAdmin.Refusal> { OracleUserAdmin.plan(.setPassword(user: user), catalog: catalog, password: password) }

    var body: some View {
        Form {
            Section {
                if shown { Text(password).font(.body.monospaced()).textSelection(.enabled).accessibilityIdentifier("passwordShown") }
                else { SecureField("New password", text: $password).textContentType(.newPassword).accessibilityIdentifier("passwordField") }
                Button("Generate a strong password") { password = RoleAdmin.generatePassword(); shown = true }.accessibilityIdentifier("passwordGenerate")
            } header: { Text("Password") } footer: {
                Text("At least \(OracleUserAdmin.minPasswordLength) plain keyboard characters, no double quote. It is sent inside the statement, so use TLS or Oracle native encryption.")
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, revealPassword: password, onChanged: onChanged) }.accessibilityIdentifier("passwordPreview")
                case let .failure(.why(text)):
                    Text(text).font(.footnote).foregroundStyle(password.isEmpty ? Color.secondary : Color.red)
                }
            }
        }
        .navigationTitle("New password for \(user)")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct NewOracleUserView: View {
    let target: Target
    let catalog: OraUserCatalog
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var password = ""
    @State private var shown = false
    @State private var tablespace = ""
    @State private var quotaText = ""
    @State private var profile = ""

    private var quota: Int? { Int(quotaText) }
    private var result: Result<RolePlan, OracleUserAdmin.Refusal> {
        if !quotaText.isEmpty && quota == nil { return .failure(.why("The quota must be a whole number of MB, or empty.")) }
        return OracleUserAdmin.plan(.createUser(name: name, tablespace: tablespace.isEmpty ? nil : tablespace, quotaMB: quota, profile: profile.isEmpty ? nil : profile), catalog: catalog, password: password)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name).textInputAutocapitalization(.characters).autocorrectionDisabled().accessibilityIdentifier("newUserName")
            } header: { Text("User") } footer: {
                Text("Letters, digits and _ $ #, up to 30 characters; Oracle stores it in capitals. The new user gets CREATE SESSION (to log in) and nothing else.")
            }
            Section {
                if shown { Text(password).font(.body.monospaced()).textSelection(.enabled).accessibilityIdentifier("newUserPasswordShown") }
                else { SecureField("Password", text: $password).textContentType(.newPassword).accessibilityIdentifier("newUserPassword") }
                Button("Generate a strong password") { password = RoleAdmin.generatePassword(); shown = true }.accessibilityIdentifier("newUserGenerate")
            } header: { Text("Password") } footer: {
                Text("At least \(OracleUserAdmin.minPasswordLength) plain keyboard characters, no double quote. It is sent inside the statement, so use TLS or Oracle native encryption.")
            }
            Section {
                Picker("Default tablespace", selection: $tablespace) {
                    Text("database default").tag("")
                    ForEach(catalog.tablespaces, id: \.self) { Text($0).tag($0) }
                }.accessibilityIdentifier("newUserTablespace")
                if !tablespace.isEmpty {
                    HStack { Text("Quota (MB)"); Spacer(); TextField("none", text: $quotaText).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 110).accessibilityIdentifier("newUserQuota") }
                }
                Picker("Profile", selection: $profile) {
                    Text("DEFAULT").tag("")
                    ForEach(catalog.profiles.filter { $0 != "DEFAULT" }, id: \.self) { Text($0).tag($0) }
                }
            } header: { Text("Storage and limits (optional)") } footer: {
                Text("A user can only create tables in a tablespace where it has a quota.")
            }
            Section {
                switch result {
                case let .success(plan):
                    NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, revealPassword: password, onChanged: onChanged) }.accessibilityIdentifier("newUserPreview")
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

/// Grant or revoke the system privileges this app hands out (to log in and to build one's own objects).
struct OraSystemPrivilegeView: View {
    let target: Target
    let catalog: OraUserCatalog
    let access: OraUserAccess
    let onChanged: () -> Void
    @State private var grant = true
    @State private var chosen: Set<OraSystemPrivilege> = []

    private var held: Set<String> { Set(access.systemPrivileges.map(\.privilege)) }
    private var offered: [OraSystemPrivilege] { OraSystemPrivilege.allCases.filter { grant ? !held.contains($0.rawValue) : held.contains($0.rawValue) } }
    private var result: Result<RolePlan, OracleUserAdmin.Refusal> {
        let list = OraSystemPrivilege.allCases.filter { chosen.contains($0) }
        return grant ? OracleUserAdmin.plan(.grantSystem(list, to: access.user.name), catalog: catalog) : OracleUserAdmin.plan(.revokeSystem(list, from: access.user.name), catalog: catalog)
    }

    var body: some View {
        Form {
            Picker("", selection: $grant) { Text("Grant").tag(true); Text("Revoke").tag(false) }.pickerStyle(.segmented).onChange(of: grant) { _, _ in chosen = [] }
                .accessibilityIdentifier("sysPrivMode")
            Section {
                if offered.isEmpty { Text(grant ? "It already holds all of them." : "It holds none of these directly.").foregroundStyle(.secondary) }
                ForEach(offered, id: \.self) { p in
                    Toggle(p.rawValue, isOn: Binding(get: { chosen.contains(p) }, set: { on in if on { chosen.insert(p) } else { chosen.remove(p) } })).accessibilityIdentifier("sysPriv-\(p.rawValue)")
                }
            } footer: { Text("Only privileges for logging in and for making one's own objects are offered. Nothing with ANY in its name, no ADMIN OPTION.") }
            Section {
                switch result {
                case let .success(plan): NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }.accessibilityIdentifier("sysPrivPreview")
                case let .failure(.why(text)): Text(text).font(.footnote).foregroundStyle(chosen.isEmpty ? Color.secondary : Color.red)
                }
            }
        }
        .navigationTitle("System privileges")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct OraRoleView: View {
    let target: Target
    let catalog: OraUserCatalog
    let access: OraUserAccess
    let onChanged: () -> Void
    @State private var grant = true
    @State private var role = ""

    private var held: Set<String> { Set(access.roles.map(\.role)) }
    private var offered: [String] {
        grant ? catalog.roles.filter { !$0.privileged && !held.contains($0.name) }.map(\.name) : access.roles.map(\.role)
    }
    private var result: Result<RolePlan, OracleUserAdmin.Refusal> {
        if role.isEmpty { return .failure(.why("Choose a role.")) }
        return grant ? OracleUserAdmin.plan(.grantRole(role, to: access.user.name), catalog: catalog) : OracleUserAdmin.plan(.revokeRole(role, from: access.user.name), catalog: catalog)
    }

    var body: some View {
        Form {
            Picker("", selection: $grant) { Text("Give a role").tag(true); Text("Take a role").tag(false) }.pickerStyle(.segmented).onChange(of: grant) { _, _ in role = "" }
                .accessibilityIdentifier("roleMode")
            Section {
                if offered.isEmpty { Text(grant ? "No role can be handed out." : "It holds no role.").foregroundStyle(.secondary) }
                ForEach(offered, id: \.self) { r in
                    Button { role = r } label: { HStack { Text(r).font(.body.monospaced()); Spacer(); if role == r { Image(systemName: "checkmark") } } }
                        .foregroundStyle(.primary).accessibilityIdentifier("role-\(r)")
                }
            } footer: { Text("Roles that hold DBA or a power privilege, directly or through another role, are not offered, nor are Oracle's own roles except \(OracleUserAdmin.grantableMaintainedRoles.sorted().joined(separator: ", ")).") }
            Section {
                switch result {
                case let .success(plan): NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }.accessibilityIdentifier("rolePreview")
                case let .failure(.why(text)): Text(text).font(.footnote).foregroundStyle(role.isEmpty ? Color.secondary : Color.red)
                }
            }
        }
        .navigationTitle("Roles")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Grant or revoke SELECT / INSERT / UPDATE / DELETE on chosen tables and views of one schema (one statement for each).
struct OraObjectPrivilegeView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let catalog: OraUserCatalog
    let user: String
    let held: [OraObjectGrant]
    let onChanged: () -> Void

    @State private var grant = true
    @State private var owner = ""
    @State private var objects: [OraObject] = []
    @State private var chosenObjects: Set<String> = []
    @State private var privileges: Set<OraObjectPrivilege> = [.select]
    @State private var loadError: String?

    private var backend: Backend { settings.backend(for: target) }
    private var owners: [String] { catalog.users.filter { !$0.maintained && !OracleUserAdmin.alwaysProtectedUsers.contains($0.name) && $0.name != user }.map(\.name) }
    private var result: Result<RolePlan, OracleUserAdmin.Refusal> {
        let picked = objects.filter { chosenObjects.contains($0.id) }
        let list = OraObjectPrivilege.allCases.filter { privileges.contains($0) }
        return grant ? OracleUserAdmin.plan(.grantObject(list, objects: picked, to: user), catalog: catalog) : OracleUserAdmin.plan(.revokeObject(list, objects: picked, from: user), catalog: catalog)
    }

    var body: some View {
        Form {
            Picker("", selection: $grant) { Text("Grant").tag(true); Text("Revoke").tag(false) }.pickerStyle(.segmented).accessibilityIdentifier("objPrivMode")
            Section("Privileges") {
                ForEach(OraObjectPrivilege.allCases, id: \.self) { p in
                    Toggle(p.rawValue, isOn: Binding(get: { privileges.contains(p) }, set: { on in if on { privileges.insert(p) } else { privileges.remove(p) } })).accessibilityIdentifier("objPriv-\(p.rawValue)")
                }
            }
            Section("Schema") {
                Picker("Owner", selection: $owner) {
                    Text("choose").tag("")
                    ForEach(owners, id: \.self) { Text($0).tag($0) }
                }.accessibilityIdentifier("objOwner")
            }
            if !owner.isEmpty {
                Section {
                    if let loadError { Text(loadError).font(.footnote).foregroundStyle(.red) }
                    else if objects.isEmpty { Text("No tables or views.").foregroundStyle(.secondary) }
                    else {
                        Button(chosenObjects.count == objects.count ? "Choose none" : "Choose all \(objects.count)") {
                            chosenObjects = chosenObjects.count == objects.count ? [] : Set(objects.map(\.id))
                        }.accessibilityIdentifier("objChooseAll")
                    }
                    ForEach(objects) { o in
                        Toggle(isOn: Binding(get: { chosenObjects.contains(o.id) }, set: { on in if on { chosenObjects.insert(o.id) } else { chosenObjects.remove(o.id) } })) {
                            VStack(alignment: .leading) { Text(o.name).font(.subheadline.monospaced()); Text(o.type.lowercased()).font(.caption).foregroundStyle(.secondary) }
                        }.accessibilityIdentifier("obj-\(o.name)")
                    }
                } header: { Text("Tables and views of \(owner)") } footer: { Text("One statement for each. Only tables and views of ordinary schemas are offered.") }
            }
            Section {
                switch result {
                case let .success(plan): NavigationLink("Preview the change") { ApplyChangeView(target: target, plan: plan, onChanged: onChanged) }.accessibilityIdentifier("objPrivPreview")
                case let .failure(.why(text)): Text(text).font(.footnote).foregroundStyle(chosenObjects.isEmpty ? Color.secondary : Color.red)
                }
            }
        }
        .navigationTitle("Table privileges")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: owner) { _, new in Task { await loadObjects(new) } }
    }

    @MainActor private func loadObjects(_ owner: String) async {
        objects = []; chosenObjects = []; loadError = nil
        guard !owner.isEmpty else { return }
        do { objects = try await backend.oracleSchemaObjects(owner: owner) } catch { if !(error is CancellationError) { loadError = error.localizedDescription } }
    }
}
