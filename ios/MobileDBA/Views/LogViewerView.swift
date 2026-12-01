import SwiftUI

/// The database log, like `tail -n 100 -f` with search. PostgreSQL: the server log files. Oracle: the alert log.
struct LogViewerView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    private struct FollowKey: Equatable { let file: String?; let following: Bool }

    @State private var files: [LogFile] = []
    @State private var file: String?
    @State private var buffer = LogBuffer()
    @State private var lineCount = 100
    @State private var following = false
    @State private var query = ""
    @State private var problemsOnly = false
    @State private var error: String?
    @State private var notice: String?          // a follow poll that failed or skipped data, without hiding what is on screen
    @State private var newerFile: String?
    @State private var loading = false
    @State private var searchResult: LogSearchResult?
    @State private var searchedFor = ""
    @State private var searching = false
    @State private var jumpToEnd = false        // after a fresh tail, show the newest lines first, like `tail`

    private var backend: Backend { settings.backend(for: target) }
    private var shown: [LogEntry] { LogFilter.apply(searchResult?.matches ?? buffer.entries, query: searchResult == nil ? query : "", problemsOnly: problemsOnly) }
    private var highlight: String { searchResult == nil ? query : searchedFor }

    var body: some View {
        VStack(spacing: 0) {
            if let newerFile {
                Button { Task { await switchTo(newerFile) } } label: {
                    Label("A newer log file exists: \(newerFile). Tap to switch.", systemImage: "arrow.right.circle").font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8).background(Color.orange.opacity(0.2)).accessibilityIdentifier("newerLogBanner")
            }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(Color.orange.opacity(0.12)).accessibilityIdentifier("logNotice")
            }
            if let r = searchResult {
                HStack {
                    Text(summary(r)).font(.footnote).accessibilityIdentifier("wholeSearchSummary")
                    Spacer()
                    Button("Back to live view") { searchResult = nil }.font(.footnote).accessibilityIdentifier("backToLiveButton")
                }
                .padding(8).background(Color.blue.opacity(0.15))
            }
            ScrollViewReader { proxy in
                List {
                    ForEach(shown) { e in
                        VStack(alignment: .leading, spacing: 2) {
                            if let t = e.time { Text(t.formatted(date: .numeric, time: .standard)).font(.caption2).foregroundStyle(.secondary) }
                            Text(LogFilter.highlighted(e.text, query: highlight))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(e.severity == .ok ? Color.primary : e.severity.color)
                                .textSelection(.enabled)
                        }
                        .listRowInsets(EdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8))
                        .id(e.id)
                        .accessibilityIdentifier("logLine")
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if let error {
                        ContentUnavailableView("Cannot read the log", systemImage: "exclamationmark.triangle", description: Text(error))
                    } else if shown.isEmpty && !loading && !searching {
                        ContentUnavailableView(emptyTitle, systemImage: query.isEmpty && !problemsOnly ? "doc.text" : "magnifyingglass")
                            .accessibilityIdentifier("logEmpty")
                    }
                }
                .onChange(of: shown.last?.id) { _, last in
                    guard searchResult == nil, let last else { return }
                    if jumpToEnd { jumpToEnd = false; proxy.scrollTo(last, anchor: .bottom) }
                    else if following { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
                }
                .refreshable { await loadTail() }
            }
            if searchResult == nil && !query.trimmingCharacters(in: .whitespaces).isEmpty {
                HStack {
                    Text("\(shown.count) of \(buffer.entries.count) lines match").font(.footnote).accessibilityIdentifier("logMatchCount")
                    Spacer()
                    Button { Task { await searchWhole() } } label: { Label("Search the whole log", systemImage: "magnifyingglass.circle") }
                        .font(.footnote).disabled(searching).accessibilityIdentifier("searchWholeLogButton")
                }
                .padding(8).background(.bar)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search the lines on screen")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { following.toggle() } label: { Image(systemName: following ? "pause.circle.fill" : "play.circle") }
                    .accessibilityLabel(following ? "Stop following" : "Follow").accessibilityIdentifier("followButton")
                Menu {
                    if files.count > 1 {
                        Picker("File", selection: Binding(get: { file ?? "" }, set: { name in Task { await switchTo(name) } })) {
                            ForEach(files) { f in Text(f.title).tag(f.id) }
                        }
                    }
                    Picker("Lines", selection: $lineCount) {
                        ForEach([100, 500, 1000], id: \.self) { Text("Last \($0) lines").tag($0) }
                    }
                    Toggle("Warnings and errors only", isOn: $problemsOnly)
                    Button { UIPasteboard.general.string = shown.map(\.text).joined(separator: "\n") } label: { Label("Copy these lines", systemImage: "doc.on.doc") }
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Log options").accessibilityIdentifier("logOptionsMenu")
            }
        }
        .task { await start() }
        .onChange(of: lineCount) { Task { await loadTail() } }
        .task(id: FollowKey(file: file, following: following)) { await followLoop() }
    }

    private var emptyTitle: String {
        if !query.trimmingCharacters(in: .whitespaces).isEmpty { return "No line matches" }
        return problemsOnly ? "No warnings or errors" : "The log is empty"
    }

    private func summary(_ r: LogSearchResult) -> String {
        var s = "\(r.matches.count) matches for \"\(searchedFor)\", newest first"
        if r.limitHit { s += " (more exist)" }
        if let bytes = r.scannedBytes { s += " · searched \(Tablespaces.format(bytes))" + (r.reachedStart ? ", the whole file" : " back from the end") }
        return s
    }

    // MARK: loading

    private func start() async {
        loading = true
        defer { loading = false }
        do {
            files = try await backend.logFiles()
            file = files.first?.id
            error = nil
        } catch {
            self.error = error.localizedDescription
            return
        }
        await loadTail()
    }

    private func loadTail() async {
        guard let file else { return }
        loading = true
        defer { loading = false }
        do {
            let chunk = try await backend.logTail(file: file, lines: lineCount)
            jumpToEnd = true
            buffer.replace(with: chunk)
            newerFile = chunk.newerFile
            error = nil
            notice = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func switchTo(_ name: String) async {
        file = name
        newerFile = nil
        searchResult = nil
        buffer.clear()
        await loadTail()
    }

    private func followLoop() async {
        while following, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard following, !Task.isCancelled, let file, let cursor = buffer.cursor else { continue }
            do {
                let chunk = try await backend.logFollow(file: file, after: cursor, tailLines: lineCount)
                buffer.apply(chunk)
                newerFile = chunk.newerFile
                notice = chunk.skippedBytes > 0 ? "A burst of log output was too large to show in full: \(Tablespaces.format(chunk.skippedBytes)) were skipped." : nil
                error = nil
            } catch {
                notice = "Could not fetch new lines: \(error.localizedDescription)"
            }
        }
    }

    private func searchWhole() async {
        guard let file else { return }
        searching = true
        defer { searching = false }
        searchedFor = query.trimmingCharacters(in: .whitespaces)
        do {
            searchResult = try await backend.logSearch(file: file, query: searchedFor, limit: 200)
            following = false
            error = nil
        } catch {
            notice = error.localizedDescription
        }
    }
}
