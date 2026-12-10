import SwiftUI

// F55: the tools of a database, by purpose. With about thirty tools a flat menu is a long scroll: this groups them, puts the ones used last on top and has a
// search field. The grouping, the recent list and the search are plain functions, so they are tested.

enum ToolGroup: String, CaseIterable, Identifiable {
    case monitor = "Monitor", performance = "Performance", storage = "Storage and vacuum", replication = "Replication and backups", security = "Users and security", run = "Run"
    var id: String { rawValue }
}

extension DatabaseTool {
    var group: ToolGroup {
        switch self {
        case .health, .load, .report, .resources, .risks, .history, .changes, .progress, .log, .waitEvents, .sessionWaits, .connections: return .monitor
        case .topSql, .topCpu, .topIo, .queryChanges, .indexes, .wal, .io, .statistics, .config, .databases: return .performance
        case .autovacuum, .xmin, .bloat, .partitions, .sequences, .maintenance, .extensions, .tablespaces, .undo: return .storage
        case .replication, .logical, .backups: return .replication
        case .security, .access, .users: return .security
        case .query, .bulk: return .run
        }
    }
}

enum ToolCatalog {
    struct Section: Equatable { let title: String; let tools: [DatabaseTool] }

    /// The tools in sections: "Recent" first (when there is no search), then each group in its fixed order. Every tool appears once in its group.
    static func sections(_ tools: [DatabaseTool], query: String = "", recent: [String] = [], localized: (DatabaseTool) -> String = { $0.title }) -> [Section] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let matching = q.isEmpty ? tools : tools.filter { $0.title.localizedCaseInsensitiveContains(q) || localized($0).localizedCaseInsensitiveContains(q) || $0.group.rawValue.localizedCaseInsensitiveContains(q) }
        var out: [Section] = []
        if q.isEmpty {
            let r = recent.compactMap { id in tools.first { $0.rawValue == id } }.prefix(4)
            if !r.isEmpty { out.append(Section(title: "Recent", tools: Array(r))) }
        }
        for g in ToolGroup.allCases {
            let t = matching.filter { $0.group == g }
            if !t.isEmpty { out.append(Section(title: g.rawValue, tools: t)) }
        }
        return out
    }

    /// The tool just opened goes first; no repeats; at most `limit`.
    static func remembering(_ tool: DatabaseTool, in recent: [String], limit: Int = 4) -> [String] {
        Array(([tool.rawValue] + recent.filter { $0 != tool.rawValue }).prefix(limit))
    }
}

/// The sheet behind the Tools button.
struct ToolsSheet: View {
    let tools: [DatabaseTool]
    let open: (DatabaseTool) -> Void
    let close: () -> Void

    @State private var query = ""
    @AppStorage("recentTools") private var recentRaw = ""

    private var recent: [String] { recentRaw.split(separator: ",").map(String.init) }

    var body: some View {
        NavigationStack {
            List {
                let sections = ToolCatalog.sections(tools, query: query, recent: recent, localized: { String(localized: String.LocalizationValue($0.title)) })
                ForEach(sections, id: \.title) { s in
                    Section(LocalizedStringKey(s.title)) {
                        ForEach(s.tools) { t in
                            Button {
                                recentRaw = ToolCatalog.remembering(t, in: recent).joined(separator: ",")
                                open(t)
                            } label: { Label(LocalizedStringKey(t.title), systemImage: t.symbol).foregroundStyle(.primary) }
                                .accessibilityIdentifier(t.identifier)
                        }
                    }
                }
                if sections.isEmpty { Text("No tool matches.").foregroundStyle(.secondary).accessibilityIdentifier("toolsNoMatch") }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a tool")
            .navigationTitle("Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close).accessibilityIdentifier("toolsDone") } }
        }
        .presentationDetents([.large])
    }
}
