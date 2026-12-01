import Charts
import SwiftUI

/// Average active sessions by wait type (PostgreSQL wait type, Oracle wait class), sampled from the database.
struct WaitEventsView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    /// Sampling windows: samples every 200 ms. Longer = steadier numbers but a slower refresh.
    enum Window: Int, CaseIterable, Identifiable {
        case short = 5, medium = 15, long = 25
        var id: Int { rawValue }
        var label: String { "\(rawValue * 200 / 1000) s" }
    }

    @State private var window: Window = .short
    @State private var summary: WaitSummary?
    @State private var error: String?
    @State private var loading = false

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            Section {
                Picker("Sampling window", selection: $window) {
                    ForEach(Window.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
            } footer: {
                Text("Snapshots of active sessions taken every 200 ms. One snapshot is noisy; a longer window is steadier.")
            }

            if let s = summary, !s.groups.isEmpty {
                Section("Average active sessions: \(String(format: "%.1f", s.avgActiveSessions))") {
                    Chart(s.groups) { g in
                        BarMark(x: .value("Avg sessions", g.avgSessions), y: .value("Type", g.waitType))
                            .foregroundStyle(WaitColor.color(for: g.waitType))
                            .annotation(position: .trailing) { Text(String(format: "%.1f", g.avgSessions)).font(.caption2) }
                            .annotation(position: .top, alignment: .leading, spacing: 2) {  // label rides on its own bar
                                Text(g.waitType).font(.caption).foregroundStyle(.secondary)
                            }
                    }
                    .chartLegend(.hidden)
                    .chartYAxis(.hidden)  // names are annotations on the bars; axis labels collide with them on iOS 26
                    .frame(height: CGFloat(s.groups.count) * 48 + 28)
                }
                ForEach(s.groups) { g in
                    Section {
                        ForEach(g.events) { e in
                            HStack {
                                Text(e.waitEvent).font(.callout.monospaced())
                                Spacer()
                                VStack(alignment: .trailing) {
                                    Text("\(String(format: "%.1f", e.avgSessions)) avg · peak \(e.peakSessions)").font(.caption.monospacedDigit())
                                    Text("\(String(format: "%.0f", e.percent))%").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Circle().fill(WaitColor.color(for: g.waitType)).frame(width: 8, height: 8)
                            Text(g.waitType)
                            Spacer()
                            Text("\(String(format: "%.0f", g.percent))%")
                        }
                    } footer: {
                        Text(g.hint)
                    }
                }
            }
        }
        .overlay {
            if let error {
                ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if let s = summary, s.groups.isEmpty, !loading {
                ContentUnavailableView("No active sessions", systemImage: "moon.zzz",
                                       description: Text("Nothing was running during the sample."))
            } else if loading && summary == nil {
                ProgressView("Sampling…")
            }
        }
        .navigationTitle("Wait events")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: window) { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            summary = try await backend.waitEvents(samples: window.rawValue, intervalMs: 200)
            error = nil
        } catch {
            summary = nil
            self.error = error.localizedDescription
        }
    }
}

enum WaitColor {
    static func color(for waitType: String) -> Color {
        switch waitType {
        case "Lock", "Application": return .red                       // PostgreSQL heavyweight locks, Oracle application (row lock) waits
        case "LWLock", "Concurrency": return .orange
        case "IO", "User I/O": return .blue
        case "System I/O": return .indigo
        case "Commit": return .purple
        case "Configuration": return .yellow
        case "CPU": return .green
        case "IPC": return .purple
        case "Client": return .teal
        default: return .gray
        }
    }
}
