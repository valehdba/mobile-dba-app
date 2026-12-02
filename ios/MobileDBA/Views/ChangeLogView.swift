import SwiftUI

/// F32: what this app changed in the databases, newest first. For one database (Tools > Changes) or for all (Settings > Change log).
struct ChangeLogView: View {
    @EnvironmentObject var settings: Settings
    @ObservedObject private var store = ChangeLogStore.shared
    let onlyDatabase: UUID?
    @State private var kind: ChangeEntry.Kind?
    @State private var database: UUID?
    @State private var confirmClear = false
    @State private var message: String?

    init(onlyDatabase: UUID? = nil) { self.onlyDatabase = onlyDatabase }

    private var shown: [ChangeEntry] { ChangeLogFilter.apply(store.entries, database: onlyDatabase ?? database, kind: kind) }
    private var names: [(UUID, String)] {
        var seen = Set<UUID>(); var out: [(UUID, String)] = []
        for e in store.entries where !seen.contains(e.databaseID) { seen.insert(e.databaseID); out.append((e.databaseID, e.databaseName)) }
        return out.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    var body: some View {
        List {
            Section {
                Picker("Kind", selection: $kind) {
                    Text("All").tag(ChangeEntry.Kind?.none)
                    ForEach(ChangeEntry.Kind.allCases, id: \.self) { Text(LocalizedStringKey($0.label)).tag(ChangeEntry.Kind?.some($0)) }
                }.accessibilityIdentifier("changeLogKind")
                if onlyDatabase == nil, names.count > 1 {
                    Picker("Database", selection: $database) {
                        Text("All").tag(UUID?.none)
                        ForEach(names, id: \.0) { Text($0.1).tag(UUID?.some($0.0)) }
                    }.accessibilityIdentifier("changeLogDatabase")
                }
            }
            if shown.isEmpty {
                Section { Text(store.count == 0 ? "No change has been made from this phone yet." : "Nothing matches.").foregroundStyle(.secondary).accessibilityIdentifier("changeLogEmpty") }
            }
            Section {
                ForEach(shown) { e in
                    NavigationLink { ChangeEntryView(entry: e) } label: { row(e) }
                        .accessibilityIdentifier("changeRow")
                }
            } footer: {
                Text("Kept on this iPhone only (not in backups, never sent anywhere), at most 1,000 entries for a year. It records what the app sent to a database, as it was shown to you: a password is never in it, nor the text of a query. A dry run is not recorded because it changes nothing. A change made some other way, by another person or tool, is not here.")
            }
            if let message { Section { Text(message).font(.footnote).foregroundStyle(.secondary) } }
        }
        .navigationTitle("Change log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !shown.isEmpty {
                    ShareLink(item: ChangeLogFilter.text(shown)) { Image(systemName: "square.and.arrow.up") }.accessibilityIdentifier("changeLogShare")
                }
                if onlyDatabase == nil {
                    Button("Clear", role: .destructive) { confirmClear = true }.disabled(store.count == 0).accessibilityIdentifier("changeLogClear")
                }
            }
        }
        .confirmationDialog("Clear the whole change log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear the log", role: .destructive) { Task { await clear() } }
        } message: { Text("It is the record of what this phone changed. It cannot be brought back.") }
    }

    private func row(_ e: ChangeEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: e.outcome == .done ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(e.outcome == .done ? .green : .red)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.title).font(.subheadline).lineLimit(2)
                Text("\(e.databaseName) · \(e.time.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @MainActor private func clear() async {
        do {
            try await BiometricGate.authenticate(reason: "Clear the change log")      // the record of changes is not wiped by whoever holds an unlocked phone
            store.clear()
            message = nil
        } catch { message = error.localizedDescription }
    }
}

struct ChangeEntryView: View {
    let entry: ChangeEntry
    @State private var copied = false

    var body: some View {
        List {
            Section {
                HStack { Text("Result"); Spacer(); Text(entry.outcome == .done ? "Done" : "Failed").foregroundStyle(entry.outcome == .done ? .green : .red) }
                HStack { Text("Database"); Spacer(); Text(entry.databaseName).foregroundStyle(.secondary) }
                HStack { Text("When"); Spacer(); Text(entry.time.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary) }
                HStack { Text("Kind"); Spacer(); Text(LocalizedStringKey(entry.kind.label)).foregroundStyle(.secondary) }
            } header: { Text(entry.title) }
            Section("SQL that was sent") {
                Text(entry.sql.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("changeEntrySQL")
            }
            if let d = entry.detail, !d.isEmpty { Section("Result") { Text(d).font(.footnote).textSelection(.enabled).accessibilityIdentifier("changeEntryDetail") } }
            Section {
                Button { UIPasteboard.general.string = entry.text; copied = true } label: { Label(copied ? "Copied" : "Copy as text", systemImage: copied ? "checkmark" : "doc.on.doc") }
            }
        }
        .navigationTitle("Change")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings > Change log: how many entries, and a way in.
struct ChangeLogSection: View {
    @ObservedObject private var store = ChangeLogStore.shared

    var body: some View {
        Section {
            NavigationLink {
                ChangeLogView()
            } label: {
                HStack { Text("Change log"); Spacer(); Text("\(store.count)").foregroundStyle(.secondary).accessibilityIdentifier("changeLogCount") }
            }.accessibilityIdentifier("changeLogLink")
        } footer: {
            Text("What this app changed in your databases: ended sessions, users and permissions, storage. Kept on this phone only.")
        }
    }
}
