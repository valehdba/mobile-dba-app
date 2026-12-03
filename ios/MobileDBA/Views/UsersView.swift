import SwiftUI

/// F30: Tools > Users (PostgreSQL, only when the database allows it). The list reads `pg_roles`; a change goes through the builders and the confirm step.
struct UsersView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var catalog: PGRoleCatalog?
    @State private var error: String?
    @State private var showSystem = false
    @State private var query = ""
    @State private var creating = false

    private var backend: Backend { settings.backend(for: target) }
    private var shown: [PGRole] {
        (catalog?.roles ?? []).filter { (showSystem || !$0.isSystem) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        List {
            if let catalog {
                Section {
                    ForEach(shown) { role in
                        NavigationLink {
                            RoleDetailView(target: target, roleName: role.name, catalog: catalog, reload: { Task { await load() } })
                        } label: { row(role, me: catalog.me) }
                        .accessibilityIdentifier("roleRow-\(role.name)")
                    }
                } header: { Text("\(shown.count) of \(catalog.roles.count) roles") } footer: {
                    Text("You are connected as \(catalog.me). Superusers, roles that can manage users, PostgreSQL's own pg_* roles and the user the phone connects as can be looked at but are never changed from here.")
                }
                Section { Toggle("Show PostgreSQL's own roles (pg_*)", isOn: $showSystem).accessibilityIdentifier("usersShowSystem") }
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
            if let catalog { NavigationStack { NewUserView(target: target, catalog: catalog, onChanged: { Task { await load() } }) } }
        }
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ r: PGRole, me: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: r.superuser ? "crown" : (r.canLogin ? "person.fill" : "person.2.fill")).foregroundStyle(r.superuser ? .orange : .secondary)
                Text(r.name).font(.body)
                if r.name == me { Text("you").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
            }
            Text(summary(r)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func summary(_ r: PGRole) -> String {
        var parts: [String] = [r.superuser ? "superuser" : (r.canLogin ? "can log in" : "cannot log in")]
        if r.createRole { parts.append("manages users") }
        if r.createDb { parts.append("creates databases") }
        if r.replication { parts.append("replication") }
        if let u = r.validUntil { parts.append(u < Date() ? "expired" : "expires \(u.formatted(date: .abbreviated, time: .omitted))") }
        if !r.memberOf.isEmpty { parts.append("in " + r.memberOf.prefix(3).joined(separator: ", ") + (r.memberOf.count > 3 ? "…" : "")) }
        return parts.joined(separator: " · ")
    }

    @MainActor private func load() async {
        do { catalog = try await backend.roleCatalog(); error = nil }
        catch { if !(error is CancellationError) { catalog = nil; self.error = error.localizedDescription } }
    }
}

/// One user: attributes, who it belongs to, what it can do, and the changes that are allowed.
struct RoleDetailView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let roleName: String
    let catalog: PGRoleCatalog
    let reload: () -> Void

    @State private var access: PGRoleAccess?
    @State private var latest: PGRoleCatalog?
    @State private var error: String?

    private var backend: Backend { settings.backend(for: target) }
    private var current: PGRoleCatalog { latest ?? catalog }
    private var role: PGRole? { current.roles.first { $0.name == roleName } }

    /// Why this role cannot be changed here, or nil.
    private var locked: String? {
        guard let role else { return nil }
        if role.isSystem { return "A role PostgreSQL provides." }
        if role.superuser { return "A superuser." }
        if role.createRole { return "Can create and change other users." }
        if role.name == current.me { return "The user this phone connects as." }
        return nil
    }

    var body: some View {
        List {
            if let role {
                Section("Attributes") {
                    kv("Can log in", role.canLogin ? "yes" : "no")
                    kv("Superuser", role.superuser ? "yes" : "no")
                    kv("Create databases", role.createDb ? "yes" : "no")
                    kv("Manage users", role.createRole ? "yes" : "no")
                    kv("Replication", role.replication ? "yes" : "no")
                    kv("Connection limit", role.connectionLimit < 0 ? "none" : "\(role.connectionLimit)")
                    kv("Password valid until", role.validUntil.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "no expiry")
                }
                Section("Member of") {
                    if role.memberOf.isEmpty { Text("No role").foregroundStyle(.secondary) }
                    ForEach(role.memberOf, id: \.self) { Text($0).font(.callout.monospaced()) }
                }
                if !role.members.isEmpty {
                    Section("Members") { ForEach(role.members, id: \.self) { Text($0).font(.callout.monospaced()) } }
                }
                if let access { accessSections(access) }
                Section {
                    if let locked {
                        Text("Not changed from the phone: \(locked)").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("roleLocked")
                    } else {
                        NavigationLink("Grant privileges…") { PrivilegeBuilderView(target: target, catalog: current, role: roleName, revoking: false, onChanged: changed) }
                            .accessibilityIdentifier("roleGrant")
                        NavigationLink("Revoke privileges…") { PrivilegeBuilderView(target: target, catalog: current, role: roleName, revoking: true, onChanged: changed) }
                            .accessibilityIdentifier("roleRevoke")
                        NavigationLink("Defaults for new tables…") { DefaultPrivilegeBuilderView(target: target, catalog: current, role: roleName, revoking: false, onChanged: changed) }
                            .accessibilityIdentifier("roleDefaults")
                        NavigationLink("Stop defaults for new tables…") { DefaultPrivilegeBuilderView(target: target, catalog: current, role: roleName, revoking: true, onChanged: changed) }
                            .accessibilityIdentifier("roleDefaultsStop")
                        NavigationLink("Add to a role…") { MembershipBuilderView(target: target, catalog: current, member: roleName, removing: false, onChanged: changed) }
                            .accessibilityIdentifier("roleAddMember")
                        if !role.memberOf.isEmpty {
                            NavigationLink("Remove from a role…") { MembershipBuilderView(target: target, catalog: current, member: roleName, removing: true, onChanged: changed) }
                                .accessibilityIdentifier("roleRemoveMember")
                        }
                        NavigationLink("New password…") { PasswordBuilderView(target: target, catalog: current, role: roleName, onChanged: changed) }
                            .accessibilityIdentifier("rolePassword")
                        if case let .success(plan) = RoleAdmin.plan(.setLogin(role: roleName, allowed: !role.canLogin), catalog: current) {
                            NavigationLink(role.canLogin ? "Stop it logging in…" : "Let it log in…") { ApplyChangeView(target: target, plan: plan, onChanged: changed) }
                                .accessibilityIdentifier("roleToggleLogin")
                        }
                        NavigationLink { DropUserView(target: target, catalog: current, role: roleName, onChanged: changed) } label: { Text("Drop this user…").foregroundStyle(.red) }
                            .accessibilityIdentifier("roleDrop")
                    }
                } header: { Text("Changes") }
            }
        }
        .overlay { if let error { ContentUnavailableView("Cannot read this user", systemImage: "exclamationmark.triangle", description: Text(error)) } }
        .navigationTitle(roleName)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func changed() { Task { await load() }; reload() }

    private func kv(_ k: LocalizedStringKey, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary) }.font(.subheadline)
    }

    @ViewBuilder private func accessSections(_ a: PGRoleAccess) -> some View {
        Section {
            kv("CONNECT", a.connect ? "yes" : "no")
            kv("CREATE", a.createInDatabase ? "yes" : "no")
            kv("TEMPORARY", a.temporary ? "yes" : "no")
        } header: { Text("In database \(current.database)") } footer: {
            Text("What the user can do now, counting what it gets through PUBLIC and through the roles it belongs to.")
        }
        ForEach(a.schemas) { s in
            Section("Schema \(s.schema)") {
                kv("USAGE", s.usage ? "yes" : "no")
                kv("CREATE", s.create ? "yes" : "no")
                if s.tables > 0 {
                    kv("SELECT", "\(s.canSelect) of \(s.tables) tables")
                    kv("INSERT", "\(s.canInsert) of \(s.tables) tables")
                    kv("UPDATE", "\(s.canUpdate) of \(s.tables) tables")
                    kv("DELETE", "\(s.canDelete) of \(s.tables) tables")
                }
            }
        }
    }

    @MainActor private func load() async {
        do {
            latest = try await backend.roleCatalog()
            access = try await backend.roleAccess(roleName)
            error = nil
        } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
