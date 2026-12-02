import SwiftUI

/// F44: Tools > Query changes. The workload now against an earlier snapshot kept on this phone.
struct QueryChangesView: View {
    @EnvironmentObject var settings: Settings
    @ObservedObject private var store = QuerySnapshotStore.shared
    let target: Target

    @State private var now: QuerySnapshot?
    @State private var error: String?
    @State private var busy = false
    @State private var hours: Double = 24
    @State private var dbID: UUID?

    private var backend: Backend { settings.backend(for: target) }
    private var snapshots: [QuerySnapshot] { dbID.map { store.snapshots($0) } ?? [] }
    private var base: QuerySnapshot? { QuerySnapshotStore.baseline(in: snapshots.filter { $0.time < (now?.time ?? Date()) }, olderThanHours: hours) }
    private var result: QueryChanges.Result? { guard let now, let base, base.time < now.time else { return nil }; return QueryChanges.compare(now: now, base: base) }

    var body: some View {
        List {
            Section {
                Picker("Compare with", selection: $hours) {
                    Text("3 h").tag(3.0); Text("12 h").tag(12.0); Text("24 h").tag(24.0); Text("7 d").tag(168.0)
                }.pickerStyle(.segmented).accessibilityIdentifier("qcWindow")
            } footer: {
                if !QuerySnapshotStore.enabled() { Text("Snapshots are switched off in Settings > Query snapshots.").accessibilityIdentifier("qcOff") }
                else { Text("\(snapshots.count) snapshot\(snapshots.count == 1 ? "" : "s") kept on this iPhone (one is taken every few hours while the app is open or runs in the background). The comparison uses the oldest one at least this old, or the oldest there is.") }
            }
            if let result {
                Section {
                    if result.statisticsReset {
                        Label("The statistics were reset since that snapshot, so there is nothing to compare. A new baseline builds up from now.", systemImage: "arrow.counterclockwise").font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("qcReset")
                    } else {
                        Text("Window: \(OracleHealth.duration(result.windowSeconds)) · \(result.compared) statements · \(QueryChanges.ms(result.totalMs)) of statement time").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("qcWindowInfo")
                    }
                }
                if !result.statisticsReset {
                    group("Got slower", result.slower)
                    group("New and expensive", result.new)
                    group("Where the time went", result.top)
                    if result.slower.isEmpty && result.new.isEmpty {
                        Section { Label("Nothing got slower and nothing new is expensive", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("qcNone") }
                    }
                }
            } else if now != nil, !busy {
                Section { Text(snapshots.count < 2 ? "Not enough yet: the first snapshot was just taken. Come back in a few hours (or switch the window to 3 h) and this compares the workload with it." : "There is no older snapshot to compare with yet.")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("qcNotEnough") }
            }
            Section {
                Button { Task { await take() } } label: { Label("Take a snapshot now", systemImage: "camera") }.disabled(busy).accessibilityIdentifier("qcTake")
            }
        }
        .overlay { if let error, now == nil { ContentUnavailableView("Query changes are not available", systemImage: "exclamationmark.triangle", description: Text(error)) } else if now == nil && busy { ProgressView() } }
        .navigationTitle("Query changes")
        .navigationBarTitleDisplayMode(.inline)
        .task { dbID = settings.database(for: target)?.id; await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private func group(_ title: LocalizedStringKey, _ changes: [QueryChanges.Change]) -> some View {
        if !changes.isEmpty {
            Section {
                ForEach(changes) { c in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(c.text).font(.caption.monospaced()).lineLimit(3)
                        HStack(spacing: 8) {
                            if let f = c.factor, c.kind == .slower { Text(String(format: "%.0f× slower", f)).font(.caption.bold()).foregroundStyle(.orange) }
                            Text(line(c)).font(.caption).foregroundStyle(.secondary)
                        }
                        ProgressView(value: min(1, c.share)).tint(c.kind == .time ? .accentColor : .orange)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("qc-\(c.kind.rawValue)")
                }
            } header: { Text(title) }
        }
    }

    private func line(_ c: QueryChanges.Change) -> String {
        var s = "\(c.windowCalls.formatted()) calls · mean \(QueryChanges.ms(c.windowMeanMs))"
        if let b = c.baseMeanMs, c.kind != .new { s += " (was \(QueryChanges.ms(b)))" }
        return s + " · \(Int((c.share * 100).rounded())) % of the time"
    }

    @MainActor private func load() async {
        busy = true; defer { busy = false }
        do {
            var snap = try await backend.querySnapshot()
            #if DEBUG
            if UserDefaults.standard.double(forKey: "qcBaselineHoursAgo") > 0 { snap.statsReset = nil }          // UI tests: the harness reset the counters a moment ago, which would count as a reset since the aged baseline
            let ago = UserDefaults.standard.double(forKey: "qcBaselineHoursAgo")           // UI tests: the first snapshot is kept as if it had been taken this long ago
            if ago > 0, let id = dbID, store.snapshots(id).count <= 1 {          // the home list may already have taken the first one: make it a day old either way
                store.replaceOnlyForTesting(id, with: { var old = snap; old.time = snap.time.addingTimeInterval(-ago * 3600); return old }())
            } else if let id = dbID { store.record(snap, for: id) }
            #else
            if let id = dbID { store.record(snap, for: id) }          // kept only when it is due
            #endif
            now = snap; error = nil
        } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }

    @MainActor private func take() async {
        busy = true; defer { busy = false }
        do {
            var snap = try await backend.querySnapshot()
            #if DEBUG
            if UserDefaults.standard.double(forKey: "qcBaselineHoursAgo") > 0 { snap.statsReset = nil }          // UI tests, as in load()
            #endif
            if let id = dbID { store.record(snap, for: id, force: true) }
            now = snap; error = nil
        } catch { self.error = error.localizedDescription }
    }
}

/// Settings > Query snapshots.
struct QuerySnapshotsSection: View {
    @ObservedObject private var store = QuerySnapshotStore.shared
    @State private var enabled = QuerySnapshotStore.enabled()
    @State private var confirm = false

    var body: some View {
        Section {
            Toggle("Keep query snapshots on this iPhone", isOn: Binding(get: { enabled }, set: { on in
                enabled = on
                UserDefaults.standard.set(on, forKey: QuerySnapshotStore.enabledKey)
                if !on { store.clear() }
            })).accessibilityIdentifier("querySnapshotsToggle")
            if enabled {
                Text(store.count == 0 ? "Nothing stored yet." : "\(store.count) snapshots, \(ByteCountFormatter.string(fromByteCount: Int64(max(store.fileBytes, store.count * 1000)), countStyle: .file))").font(.footnote).foregroundStyle(.secondary)
                Button("Clear query snapshots", role: .destructive) { confirm = true }.disabled(store.count == 0).accessibilityIdentifier("querySnapshotsClear")
            }
        } header: { Text("Query snapshots") } footer: {
            Text("A few snapshots of the 300 most expensive statements of each PostgreSQL database (Tools > Query changes compares the workload with them): the first 160 characters of each statement as pg_stat_statements stores it, so constants are already $1, $2, plus calls and times. In a file inside this app, not in backups, never sent anywhere.")
        }
        .confirmationDialog("Clear every query snapshot?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Clear query snapshots", role: .destructive) { store.clear() }
        }
    }
}
