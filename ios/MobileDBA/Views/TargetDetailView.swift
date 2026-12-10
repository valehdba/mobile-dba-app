import SwiftUI

/// The screens reached from the database screen's toolbar.
enum DatabaseTool: String, Identifiable, CaseIterable {
    case health, load, report, resources, connections, risks, autovacuum, xmin, bloat, logical, databases, security, partitions, sequences, undo, io, statistics, indexes, wal, extensions, queryChanges, backups, config, access, maintenance, users, changes, replication, tablespaces, waitEvents, sessionWaits, log, topSql, topCpu, topIo, progress, history, query, bulk
    var id: String { rawValue }
    var title: String {
        switch self {
        case .health: return "Health"
        case .load: return "Server load"
        case .report: return "Database report"
        case .resources: return "Server resources"
        case .connections: return "Connections"
        case .autovacuum: return "Autovacuum"
        case .xmin: return "What holds vacuum back"
        case .bloat: return "Bloat estimate"
        case .logical: return "Logical replication"
        case .databases: return "Databases"
        case .security: return "Security check"
        case .partitions: return "Partitions"
        case .sequences: return "Sequences"
        case .undo: return "Undo usage"
        case .io: return "I/O"
        case .statistics: return "Planner statistics"
        case .indexes: return "Indexes"
        case .wal: return "WAL & checkpoints"
        case .extensions: return "Extensions"
        case .queryChanges: return "Query changes"
        case .backups: return "Backups"
        case .risks: return "Risks"
        case .config: return "Configuration"
        case .access: return "Access rules"
        case .maintenance: return "Maintenance"
        case .users: return "Users"
        case .changes: return "Change log"
        case .replication: return "Replication"
        case .tablespaces: return "Tablespaces"
        case .waitEvents: return "Wait events"
        case .sessionWaits: return "Waits by session"
        case .topCpu: return "Top SQL by CPU"
        case .topIo: return "Top SQL by I/O"
        case .log: return "Log"
        case .topSql: return "Top SQL"
        case .progress: return "Job progress"
        case .history: return "History"
        case .query: return "Query"
        case .bulk: return "Bulk actions"
        }
    }
    var symbol: String {
        switch self {
        case .health: return "heart.text.square"
        case .load: return "speedometer"
        case .report: return "doc.text.magnifyingglass"
        case .resources: return "gauge.with.dots.needle.67percent"
        case .connections: return "person.3.sequence"
        case .autovacuum: return "leaf.arrow.triangle.circlepath"
        case .xmin: return "hourglass"
        case .bloat: return "arrow.down.right.and.arrow.up.left"
        case .logical: return "arrow.triangle.branch"
        case .databases: return "cylinder.split.1x2"
        case .security: return "checkmark.shield"
        case .partitions: return "rectangle.split.3x1"
        case .sequences: return "number"
        case .undo: return "arrow.uturn.backward.circle"
        case .io: return "internaldrive"
        case .statistics: return "chart.bar.doc.horizontal"
        case .indexes: return "list.bullet.indent"
        case .wal: return "waveform.path.ecg"
        case .extensions: return "puzzlepiece.extension"
        case .queryChanges: return "chart.line.uptrend.xyaxis"
        case .backups: return "externaldrive.badge.checkmark"
        case .risks: return "exclamationmark.shield"
        case .config: return "slider.horizontal.3"
        case .access: return "lock.shield"
        case .maintenance: return "wrench.and.screwdriver"
        case .users: return "person.2.badge.gearshape"
        case .changes: return "clock.arrow.circlepath"
        case .replication: return "arrow.left.arrow.right"
        case .tablespaces: return "chart.pie"
        case .waitEvents: return "chart.bar.xaxis"
        case .sessionWaits: return "person.2.wave.2"
        case .topCpu: return "cpu"
        case .topIo: return "internaldrive"
        case .log: return "doc.text.magnifyingglass"
        case .topSql: return "list.number"
        case .progress: return "gauge.with.dots.needle.50percent"
        case .history: return "chart.xyaxis.line"
        case .query: return "terminal"
        case .bulk: return "checklist"
        }
    }
    var identifier: String {
        switch self {
        case .health: return "healthButton"
        case .load: return "loadButton"
        case .report: return "reportButton"
        case .resources: return "resourcesButton"
        case .connections: return "connectionsButton"
        case .autovacuum: return "autovacuumButton"
        case .xmin: return "xminButton"
        case .bloat: return "bloatButton"
        case .logical: return "logicalButton"
        case .databases: return "databasesButton"
        case .security: return "securityButton"
        case .partitions: return "partitionsButton"
        case .sequences: return "sequencesButton"
        case .undo: return "undoButton"
        case .io: return "ioButton"
        case .statistics: return "statisticsButton"
        case .indexes: return "indexesButton"
        case .wal: return "walButton"
        case .extensions: return "extensionsButton"
        case .queryChanges: return "queryChangesButton"
        case .backups: return "backupsButton"
        case .risks: return "risksButton"
        case .config: return "configButton"
        case .access: return "accessButton"
        case .maintenance: return "maintenanceButton"
        case .users: return "usersButton"
        case .changes: return "changesButton"
        case .replication: return "replicationButton"
        case .tablespaces: return "tablespacesButton"
        case .waitEvents: return "waitEventsButton"
        case .sessionWaits: return "sessionWaitsButton"
        case .topCpu: return "topCpuButton"
        case .topIo: return "topIoButton"
        case .log: return "logButton"
        case .topSql: return "topSqlButton"
        case .progress: return "progressButton"
        case .history: return "historyButton"
        case .query: return "queryButton"
        case .bulk: return "bulkButton"
        }
    }
    /// Replication is PostgreSQL's, tablespaces are Oracle's; the rest are for both.
    static func available(for kind: DBKind) -> [DatabaseTool] {
        allCases.filter { ($0 != .replication || kind == .postgres) && ($0 != .report || kind == .postgres) && ($0 != .resources || kind == .postgres) && ($0 != .risks || kind == .postgres) && ($0 != .config || kind == .postgres) && ($0 != .access || kind == .postgres) && ($0 != .autovacuum || kind == .postgres) && ($0 != .xmin || kind == .postgres) && ($0 != .bloat || kind == .postgres) && ($0 != .logical || kind == .postgres) && ($0 != .databases || kind == .postgres) && ($0 != .security || kind == .postgres) && ($0 != .partitions || kind == .postgres) && ($0 != .sequences || kind == .postgres) && ($0 != .io || kind == .postgres) && ($0 != .statistics || kind == .postgres) && ($0 != .indexes || kind == .postgres) && ($0 != .wal || kind == .postgres) && ($0 != .extensions || kind == .postgres) && ($0 != .queryChanges || kind == .postgres) && ($0 != .backups || kind == .postgres) && ($0 != .maintenance || kind == .postgres) && ($0 != .tablespaces || kind == .oracle) && ($0 != .undo || kind == .oracle) }
    }
}

enum Mode: String, CaseIterable, Identifiable {
    case all = "All", longRunning = "Long", blocking = "Blocking", lockTree = "Tree", ssh = "SSH"
    var id: String { rawValue }
}

struct TargetDetailView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var mode: Mode = .longRunning
    @StateObject private var sshSession = SSHSession()     // lives as long as this screen: the terminal stays connected across tabs
    @State private var rows: [DBSession] = []
    @State private var tree: [LockNode] = []
    @State private var stateFilter: SessionStateFilter = .all
    @State private var query = ""
    @State private var sort: SessionSort = .natural
    @State private var thresholdSeconds = 60
    @State private var error: String?
    @State private var loading = false
    @State private var autoRefresh: AutoRefresh = .off
    @State private var updatedAt: Date?
    @State private var includeSQL = false
    @State private var copiedSnapshot = false
    @Environment(\.scenePhase) private var scenePhase

    private var backend: Backend { settings.backend(for: target) }

    /// The state filter applies to the All and Blocking lists. Long is already active / idle-in-transaction, and the Tree is blocking chains only.
    private var filterApplies: Bool { mode == .all || mode == .blocking }
    private var parsedQuery: SessionQuery { SessionQuery.parse(query) }
    /// State filter, then search, then sort: all on the sessions already fetched.
    private var shownRows: [DBSession] {
        mode == .lockTree ? rows : SessionView.shown(rows, state: filterApplies ? stateFilter : .all, query: parsedQuery, sort: sort)
    }
    /// F10: what is on screen as text.
    private var snapshotText: String {
        mode == .lockTree
            ? SnapshotText.lockTree(tree, name: target.name, kind: target.kind, includeSQL: includeSQL)
            : SnapshotText.sessions(shownRows, name: target.name, kind: target.kind, what: mode.rawValue.lowercased() + " sessions", includeSQL: includeSQL)
    }
    private var narrowed: Bool { mode != .lockTree && shownRows.count != rows.count }

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var tool: DatabaseTool?
    @State private var showTools = false
    @EnvironmentObject private var themes: ThemeStore

    private var tools: [DatabaseTool] { DatabaseTool.available(for: target.kind).filter { ($0 != .bulk || target.allowKill) && ($0 != .query || target.allowQuery) && ($0 != .users || target.allowAdmin) && ($0 != .backups || database?.ssh.enabled == true) && ($0 != .resources || database?.ssh.enabled == true) && ($0 != .maintenance || target.allowMaintenance) } }

    @ViewBuilder private func destination(_ t: DatabaseTool) -> some View {
        switch t {
        case .health: if target.kind == .postgres { PostgresHealthView(target: target) } else { OracleHealthView(target: target) }
        case .load: ServerLoadView(target: target)
        case .connections: ConnectionsView(target: target)
        case .autovacuum: AutovacuumView(target: target)
        case .xmin: XminHoldersView(target: target)
        case .bloat: BloatView(target: target)
        case .logical: LogicalView(target: target)
        case .databases: DatabaseStatsView(target: target)
        case .security: SecurityCheckView(target: target)
        case .partitions: PartitionsView(target: target)
        case .sequences: SequencesView(target: target)
        case .undo: OracleUndoView(target: target)
        case .io: IOStatsView(target: target)
        case .statistics: PlannerStatsView(target: target)
        case .indexes: IndexHintsView(target: target)
        case .wal: WalView(target: target)
        case .extensions: ExtensionsView(target: target)
        case .queryChanges: QueryChangesView(target: target)
        case .backups: PgBackrestView(target: target)
        case .risks: RisksView(target: target)
        case .report: HealthReportView(target: target)
        case .resources: ServerResourcesView(target: target)
        case .config: ConfigView(target: target)
        case .access: HBAView(target: target)
        case .maintenance: MaintenanceView(target: target)
        case .users: if target.kind == .oracle { OracleUsersView(target: target) } else { UsersView(target: target) }
        case .changes: ChangeLogView(onlyDatabase: settings.database(for: target)?.id)
        case .replication: ReplicationView(target: target)
        case .tablespaces: TablespacesView(target: target)
        case .waitEvents: WaitEventsView(target: target)
        case .sessionWaits: SessionWaitsView(target: target)
        case .topCpu: TopCpuView(target: target)
        case .topIo: TopIoView(target: target)
        case .log: LogViewerView(target: target)
        case .topSql: TopSqlView(target: target)
        case .progress: JobProgressView(target: target)
        case .history: HistoryView(target: target)
        case .query: QueryView(target: target)
        case .bulk: BulkActionView(target: target)
        }
    }

    private var database: DirectDatabase? { settings.database(for: target) }
    private var modes: [Mode] { Mode.allCases.filter { $0 != .ssh || database?.ssh.enabled == true } }
    private var modePicker: some View {
        Picker("View", selection: $mode) {
            ForEach(modes) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }.pickerStyle(.segmented)
    }

    var body: some View {
        if mode == .ssh, let database {
            VStack(spacing: 0) {
                modePicker.padding(.horizontal).padding(.vertical, 8)
                SSHTerminalView(session: sshSession, database: database)
            }
            .navigationTitle(target.name)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            sessionList
        }
    }

    private var sessionList: some View {
        List {
            Section {
                modePicker
                if mode == .longRunning {
                    Stepper("Older than \(thresholdSeconds)s", value: $thresholdSeconds, in: 5 ... 3600, step: 15)
                }
                if filterApplies {
                    let counts = SessionFilter.counts(rows)
                    Picker("Show", selection: $stateFilter) {
                        ForEach(SessionStateFilter.choices(for: target.kind)) { f in Text("\(Text(LocalizedStringKey(f.label))) (\(counts[f] ?? 0))").tag(f) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("stateFilterPicker")
                }
                Picker("Refresh", selection: $autoRefresh) {
                    ForEach(AutoRefresh.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("refreshPicker")
                Text(AutoRefresh.stamp(updatedAt)).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("lastUpdated")
                Toggle("Include SQL text in snapshot", isOn: $includeSQL).accessibilityIdentifier("snapshotSQLToggle")
                HStack {
                    Button(copiedSnapshot ? "Copied" : "Copy as text", systemImage: copiedSnapshot ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = snapshotText; copiedSnapshot = true
                    }
                    .buttonStyle(.borderless).accessibilityIdentifier("copySnapshot")
                    Spacer()
                    ShareLink(item: snapshotText) { Label("Share", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderless).accessibilityIdentifier("shareSnapshot")
                }
                if mode != .lockTree {
                    Picker("Sort", selection: $sort) {
                        ForEach(SessionSort.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("sortPicker")
                    if narrowed {
                        Text("\(shownRows.count) of \(rows.count) sessions").font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("sessionCount")
                    }
                }
            }
            .listRowBackground(themes.theme == .classic ? nil : Color.clear)
            if mode == .lockTree {
                LockTreeSection(roots: tree, target: target) { await load() }
            } else {
                let query = parsedQuery
                ForEach(shownRows) { s in
                    if themes.theme == .classic {
                        NavigationLink { SessionDetailView(target: target, session: s) { await load() } } label: {
                            SessionRow(session: s, matchedIn: query.isEmpty ? [] : query.matchedFields(in: s))
                        }
                    } else {
                        ThemedSessionRow(session: s, matchedIn: query.isEmpty ? [] : query.matchedFields(in: s))
                            .overlay { NavigationLink { SessionDetailView(target: target, session: s) { await load() } } label: { EmptyView() }.opacity(0) }   // whole card is the link
                    }
                }
            }
        }
        .themedList(themes)
        .overlay {
            if let error { ContentUnavailableView("Error", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if (mode == .lockTree ? tree.isEmpty : shownRows.isEmpty) && !loading {
                if mode != .lockTree && !rows.isEmpty {
                    ContentUnavailableView(parsedQuery.isEmpty ? "No \(stateFilter.label.lowercased()) sessions" : "No session matches",
                                           systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("\(rows.count) sessions are hidden by the search or the filter."
                                                             + (parsedQuery.isEmpty ? " Choose All to see them." : "\nTry: user:name  db:name  app:name  sql:text  wait:event  -word  \"exact phrase\"")))
                        .accessibilityIdentifier("filteredEmpty")
                } else {
                    ContentUnavailableView(mode == .lockTree ? "No blocking right now" : "Nothing to show", systemImage: "checkmark.circle")
                }
            }
        }
        .navigationTitle(target.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchableIf(mode != .lockTree, text: $query, prompt: "Search user, SQL, database, wait…")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                // F55: one Tools button (a sheet with the tools by purpose, the recent ones on top and a search) on every screen size
                Button { showTools = true } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Tools").accessibilityIdentifier("toolsMenu")
            }
        }
        .sheet(isPresented: $showTools) {
            ToolsSheet(tools: tools, open: { t in showTools = false; tool = t }, close: { showTools = false })
        }
        .navigationDestination(item: $tool) { t in destination(t) }
        .refreshable { await load() }
        .task(id: "\(mode.rawValue)-\(thresholdSeconds)-\(autoRefresh.rawValue)") {
            await load()
            // F9: reload on a timer while this tab is open; cancelled (and restarted) whenever the tab, the threshold or the interval changes
            while let every = autoRefresh.seconds, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
                if Task.isCancelled { break }
                if AutoRefresh.shouldReload(active: scenePhase == .active, listTab: mode != .ssh) { await load() }
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            switch mode {
            case .all: rows = try await backend.sessions(minSeconds: 0)
            case .longRunning: rows = try await backend.longRunning(minSeconds: thresholdSeconds)
            case .blocking: rows = try await backend.blocking()
            case .lockTree: tree = try await backend.lockTree()
            case .ssh: return
            }
            error = nil
            updatedAt = Date()
        } catch {
            rows = []
            tree = []
            self.error = error.localizedDescription
        }
    }
}

extension View {
    /// The search bar only where there is a list to search (not on the lock tree).
    @ViewBuilder func searchableIf(_ condition: Bool, text: Binding<String>, prompt: String) -> some View {
        if condition { self.searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(prompt)).textInputAutocapitalization(.never).autocorrectionDisabled() }
        else { self }
    }
}

struct SessionRow: View {
    let session: DBSession
    var matchedIn: [SessionField] = []     // where the search words were found, when searching

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(session.user ?? "?").font(.headline)
                Text("#\(session.id)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(session.durationText).font(.subheadline.monospacedDigit())
            }
            HStack(spacing: 6) {
                if let st = session.state { Badge(text: st, color: .blue) }
                if !session.blocking.isEmpty { Badge(text: "blocking \(session.blocking.count)", color: .red) }
                if !session.blockedBy.isEmpty { Badge(text: "blocked", color: .orange) }
            }
            if let q = session.query, !q.isEmpty {
                Text(q).font(.caption.monospaced()).lineLimit(2).foregroundStyle(.secondary)
            }
            if !matchedIn.isEmpty {
                Text("matches: " + matchedIn.map(\.label).joined(separator: ", ")).font(.caption2).foregroundStyle(.tint)
                    .accessibilityIdentifier("matchedIn")
            }
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule()).foregroundStyle(color)
    }
}
