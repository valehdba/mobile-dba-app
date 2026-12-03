import SwiftUI

/// F33: Tools > Configuration. What the server's settings are, what was changed from the default, what waits for a restart, what each one means,
/// and a comparison with another saved PostgreSQL database. Read-only.
struct ConfigView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var all: [PGSetting] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var filter: SettingsFilter = .changed
    @State private var query = ""
    @State private var revealed = false
    @State private var gateMessage: String?

    private var backend: Backend { settings.backend(for: target) }
    private var shown: [PGSetting] { SettingsFilter.apply(all, filter, query: query) }
    private var version: String? { all.first { $0.name == "server_version" }?.value }
    private var others: [DirectDatabase] {
        let me = settings.database(for: target)?.id
        return settings.databases.filter { $0.kind == .postgres && $0.id != me }
    }
    private var hasHidden: Bool { all.contains { $0.isSensitive && ($0.value ?? "").isEmpty == false } }

    var body: some View {
        List {
            Section {
                Picker("Show", selection: $filter) { ForEach(SettingsFilter.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("configFilter")
                if loaded {
                    Text("\(all.filter(\.changedFromDefault).count) changed from the default, \(all.filter(\.pendingRestart).count) waiting for a restart, \(all.count) settings" + (version.map { " · PostgreSQL \($0)" } ?? ""))
                        .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("configSummary")
                }
            }
            if loaded {
                Section {
                    NavigationLink { ConfigHistoryView(databaseID: settings.database(for: target)?.id) } label: { Label("Configuration history", systemImage: "clock.arrow.2.circlepath") }
                        .accessibilityIdentifier("configHistoryLink")
                }
            }
            if loaded {
                let advice = ConfigAdvisor.advise(all)
                Section {
                    NavigationLink { ConfigAdviceView(advice: advice) } label: {
                        Label(advice.isEmpty ? "Configuration advice: nothing to suggest" : "Configuration advice (\(advice.count))", systemImage: "lightbulb")
                    }.accessibilityIdentifier("configAdviceLink")
                }
            }
            if !others.isEmpty {
                Section {
                    NavigationLink { CompareChooser(target: target, others: others) } label: { Label("Compare with another database…", systemImage: "arrow.left.arrow.right") }
                        .accessibilityIdentifier("configCompareLink")
                }
            }
            if hasHidden, !revealed {
                Section {
                    Button { Task { await reveal() } } label: { Label("Show hidden values (Face ID)", systemImage: "eye") }.accessibilityIdentifier("configReveal")
                } footer: { Text("Connection strings and commands that run on the server can hold secrets, so they are hidden until you ask.") }
            }
            if let gateMessage { Section { Text(gateMessage).font(.footnote).foregroundStyle(.red) } }
            Section {
                ForEach(shown) { s in
                    NavigationLink { ConfigDetailView(setting: s, revealed: revealed) } label: { row(s) }
                        .accessibilityIdentifier("configRow-\(s.name)")
                }
            }
        }
        .searchable(text: $query, prompt: "Find a setting")
        .overlay {
            if let error { ContentUnavailableView("Cannot read the configuration", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if !loaded { ProgressView() }
            else if shown.isEmpty { ContentUnavailableView(filter == .pending ? "No restart is pending" : "Nothing matches", systemImage: "checkmark.circle").accessibilityIdentifier("configEmpty") }
        }
        .navigationTitle("Configuration")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ s: PGSetting) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(s.name).font(.callout.monospaced())
                Spacer()
                Text(s.isSensitive && !revealed ? "hidden" : s.display).font(.callout.monospaced()).foregroundStyle(s.changedFromDefault ? .primary : .secondary).lineLimit(1)
            }
            HStack(spacing: 6) {
                Text(s.source).font(.caption2).foregroundStyle(.secondary)
                if s.pendingRestart { Text("restart pending").font(.caption2).foregroundStyle(.orange) }
                else if s.context == "postmaster" { Text("needs restart to change").font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }

    @MainActor private func load() async {
        do {
            all = try await backend.settings(); error = nil
            if let id = settings.database(for: target)?.id { ConfigHistoryStore.shared.record(all, for: id) }          // F63: remembered for the next look
        }
        catch { if !(error is CancellationError) { all = []; self.error = error.localizedDescription } }
        loaded = true
    }

    @MainActor private func reveal() async {
        do { try await BiometricGate.authenticate(reason: "Show hidden settings of \(target.name)"); revealed = true; gateMessage = nil }
        catch { gateMessage = error.localizedDescription }
    }
}

struct ConfigDetailView: View {
    let setting: PGSetting
    let revealed: Bool
    @State private var copied = false

    private var hidden: Bool { setting.isSensitive && !revealed }

    var body: some View {
        List {
            Section("Value") {
                kv("Now", hidden ? "hidden (Face ID on the list)" : setting.display)
                kv("Default", hidden ? "hidden" : setting.defaultDisplay)
                if setting.pendingRestart { Label("A different value is waiting for a restart.", systemImage: "arrow.clockwise.circle").foregroundStyle(.orange).font(.footnote) }
            }
            Section("What it is") {
                Text(setting.shortDescription).font(.subheadline)
                if let extra = setting.extraDescription { Text(extra).font(.footnote).foregroundStyle(.secondary) }
                kv("Category", setting.category)
            }
            Section("How to change it") {
                Text(setting.contextExplanation).font(.subheadline).accessibilityIdentifier("configContext")
                if !setting.enumValues.isEmpty { kv("Allowed", setting.enumValues.joined(separator: ", ")) }
                else if setting.minValue != nil || setting.maxValue != nil {
                    kv("Range", "\(setting.minValue.map { PGSettingFormat.display($0, unit: setting.unit) } ?? "…") to \(setting.maxValue.map { PGSettingFormat.display($0, unit: setting.unit) } ?? "…")")
                }
            }
            Section("Where it comes from") {
                kv("Source", setting.source)
                if let f = setting.sourceFile { kv("File", f + (setting.sourceLine.map { ":\($0)" } ?? "")) }
                else if setting.source != "default" { Text("The file is shown only to a superuser or a member of pg_read_all_settings.").font(.footnote).foregroundStyle(.secondary) }
            }
            if !hidden, let v = setting.value {
                Section {
                    Button { UIPasteboard.general.string = "\(setting.name) = '\(v)'"; copied = true } label: { Label(copied ? "Copied" : "Copy as a configuration line", systemImage: copied ? "checkmark" : "doc.on.doc") }
                }
            }
        }
        .navigationTitle(setting.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func kv(_ k: LocalizedStringKey, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing).textSelection(.enabled) }.font(.subheadline)
    }
}

/// Pick the database to compare with.
struct CompareChooser: View {
    let target: Target
    let others: [DirectDatabase]

    var body: some View {
        List {
            Section {
                ForEach(others) { o in
                    NavigationLink { ConfigCompareView(target: target, other: o) } label: {
                        VStack(alignment: .leading) { Text(o.name.isEmpty ? o.host : o.name); Text(o.summary).font(.caption).foregroundStyle(.secondary) }
                    }.accessibilityIdentifier("compareWith-\(o.name)")
                }
            } footer: { Text("Both databases are read with their saved logins. Nothing is changed on either.") }
        }
        .navigationTitle("Compare with")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ConfigCompareView: View {
    @EnvironmentObject var settings: Settings
    let target: Target
    let other: DirectDatabase

    @State private var a: [PGSetting]?
    @State private var b: [PGSetting]?
    @State private var error: String?
    @State private var onlyChanged = true
    @State private var includeHost = false

    private var nameA: String { target.name }
    private var nameB: String { other.name.isEmpty ? other.host : other.name }
    private var diff: SettingsDiff? { (a != nil && b != nil) ? SettingsDiff.compare(a!, b!, onlyChanged: onlyChanged, includeHostSpecific: includeHost) : nil }
    private func version(_ l: [PGSetting]?) -> String? { l?.first { $0.name == "server_version" }?.value }

    var body: some View {
        List {
            Section {
                Toggle("Only settings changed on at least one side", isOn: $onlyChanged).accessibilityIdentifier("compareOnlyChanged")
                Toggle("Include settings that differ by design (paths, port ...)", isOn: $includeHost).accessibilityIdentifier("compareHost")
            }
            if let va = version(a), let vb = version(b), va != vb {
                Section { Text("The servers run different PostgreSQL versions (\(va) and \(vb)): settings that exist in only one version are listed as such.").font(.footnote).foregroundStyle(.orange) }
            }
            if let diff {
                if diff.rows.isEmpty {
                    Section { Label("No differences found", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("compareNone") }
                }
                group("Different", diff.different)
                group("Only on \(nameA)", diff.onlyA)
                group("Only on \(nameB)", diff.onlyB)
                Section {
                    Text("\(diff.same) settings are the same. Left out: \(diff.hiddenSensitive) that may hold secrets, \(diff.hostSpecific) that differ by design" + (onlyChanged ? ", \(diff.notChangedEither) that are at their default on both." : "."))
                        .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("compareSummary")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot compare", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if diff == nil { ProgressView() }
        }
        .navigationTitle("\(nameA) / \(nameB)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    @ViewBuilder private func group(_ title: String, _ rows: [SettingsDiff.Row]) -> some View {
        if !rows.isEmpty {
            Section("\(title) (\(rows.count))") {
                ForEach(rows) { r in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.name).font(.callout.monospaced())
                        if let x = r.a { Text("\(nameA): \(x.display)").font(.caption.monospaced()).foregroundStyle(.secondary) }
                        if let y = r.b { Text("\(nameB): \(y.display)").font(.caption.monospaced()).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("diffRow-\(r.name)")
                }
            }
        }
    }

    @MainActor private func load() async {
        do {
            async let first = settings.backend(for: target).settings()
            async let second = settings.backend(for: other.asTarget).settings()
            a = try await first; b = try await second; error = nil
        } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
    }
}
