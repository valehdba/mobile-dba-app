import SwiftUI

/// Rename, reorder and delete the groups. Deleting a group never deletes a database: its databases just have no group any more.
struct GroupsView: View {
    @EnvironmentObject var settings: Settings
    @State private var renaming: String?
    @State private var newName = ""
    @State private var deleting: String?

    private func count(_ group: String) -> Int { settings.databases.filter { DatabaseGrouping.same($0.group, group) }.count }

    var body: some View {
        List {
            Section {
                ForEach(settings.groupNames, id: \.self) { name in
                    Button { newName = name; renaming = name } label: {
                        HStack {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(name).foregroundStyle(.primary)
                            Spacer()
                            Text("\(count(name)) database\(count(name) == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("group-\(name)")
                    .swipeActions(edge: .trailing) { Button("Delete", role: .destructive) { deleting = name } }
                    .contextMenu {
                        Button { newName = name; renaming = name } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) { deleting = name } label: { Label("Delete group", systemImage: "trash") }
                    }
                }
                .onMove { settings.moveGroups(from: $0, to: $1) }
            } footer: {
                Text("Tap a group to rename it (a name that already exists merges the two). Use Edit to drag them into the order you want on the home screen. Deleting a group keeps its databases: they just have no group.")
            }
        }
        .overlay {
            if settings.groupNames.isEmpty {
                ContentUnavailableView("No groups", systemImage: "folder", description: Text("Give a database a group in its settings and it appears here."))
            }
        }
        .navigationTitle("Groups")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !settings.groupNames.isEmpty { EditButton().accessibilityIdentifier("editGroupsButton") } }
        .alert("Rename group", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Group name", text: $newName).textInputAutocapitalization(.words)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") { if let old = renaming { settings.renameGroup(from: old, to: newName) }; renaming = nil }
        }
        .confirmationDialog("Delete this group?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete group, keep its databases", role: .destructive) { if let g = deleting { settings.deleteGroup(g) }; deleting = nil }
        } message: {
            if let g = deleting { Text("\(count(g)) database\(count(g) == 1 ? "" : "s") will have no group. Nothing is deleted from the databases themselves.") }
        }
    }
}
