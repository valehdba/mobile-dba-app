import SwiftUI

/// F42: every saved database side by side. Reads each one when the screen opens and when pulled (not in the background), all in parallel.
struct FleetView: View {
    @EnvironmentObject var settings: Settings
    @State private var rows: [FleetRow] = []
    @State private var loading = false
    @State private var sort: FleetSort = .worst
    @State private var loaded = false

    var body: some View {
        List {
            Section {
                Picker("Sort", selection: $sort) { ForEach(FleetSort.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).accessibilityIdentifier("fleetSort")
            }
            Section {
                ForEach(Fleet.sorted(rows, by: sort)) { r in row(r) }
            } header: {
                if loaded { Text("\(rows.count) databases · \(rows.filter { $0.level == .healthy }.count) healthy") }
            } footer: {
                Text("Read when this screen opens or you pull down. Size is the total of the databases on the server; the version, role and uptime come from the server itself.")
            }
        }
        .overlay { if !loaded && loading { ProgressView() } else if rows.isEmpty && loaded { ContentUnavailableView("No databases yet", systemImage: "externaldrive.badge.plus") } }
        .navigationTitle("Fleet")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: Fleet.text(rows)) { Image(systemName: "square.and.arrow.up") }.disabled(rows.isEmpty).accessibilityIdentifier("fleetShare")
            }
        }
        .refreshable { await load() }
        .task { await load() }
    }

    private func row(_ r: FleetRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: r.level.symbol).foregroundStyle(r.level.color)
                Text(r.name).font(.headline)
                Spacer()
                if let role = r.info?.role { Text(role).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule()) }
            }
            Text([r.info?.version.map { "\(r.kind.label) \($0)" } ?? r.kind.label, r.info?.uptimeSeconds.map { "up \(OracleHealth.duration($0))" },
                  r.info?.sizeBytes.map(formatBytes)].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            if let f = r.info?.connectionFraction, let c = r.info?.connections, let m = r.info?.maxConnections {
                HStack(spacing: 8) {
                    ProgressView(value: min(1, f)).tint(f >= 0.9 ? .red : (f >= 0.8 ? .orange : .accentColor))
                    Text("\(c)/\(m)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if r.level != .healthy { Text(r.summary).font(.caption).foregroundStyle(r.level.textColor).lineLimit(3) }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fleetRow-\(r.name)")
    }

    @MainActor private func load() async {
        loading = true
        defer { loading = false }
        let pairs = settings.databases.map { ($0, settings.backend(for: $0.asTarget)) }          // made here, on the main actor
        rows = await Fleet.rows(for: pairs)
        loaded = true
    }
}
