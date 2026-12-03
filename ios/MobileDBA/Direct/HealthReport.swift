import Foundation

// F60: one report of everything the app can check on a PostgreSQL database, for a handover, a ticket or a monthly look: it runs the read-only checks of the
// other screens (risks, autovacuum, what holds vacuum back, bloat, indexes, sequences, partitions, security, configuration advice, databases, logical
// replication, WAL, extensions, and I/O where the server has it), each on its own, and writes what needs attention as Markdown. A check that cannot run says
// why instead of leaving a gap that looks like "fine". Read-only; a few connections at a time, so it never uses up a small server's connection limit.

struct ReportLine: Equatable, Sendable {
    let severity: Severity
    let text: String
}

struct ReportSection: Identifiable, Equatable, Sendable {
    enum Status: Equatable, Sendable { case ok, attention, notChecked(String) }
    let title: String
    let lines: [ReportLine]
    let status: Status
    var id: String { title }
}

struct ReportCheck: Sendable {
    let title: String
    let run: @Sendable () async throws -> [ReportLine]
}

enum HealthReport {
    /// Findings of `severity` ok are notes ("track_io_timing is off"): listed, but they do not make a section "needs attention".
    static func section(_ title: String, _ lines: [ReportLine]) -> ReportSection {
        ReportSection(title: title, lines: lines, status: lines.contains { $0.severity >= .warning } ? .attention : .ok)
    }

    /// The checks, in the order of the report. Each closure opens its own short connection.
    static func checks(backend b: Backend, limits: AlertLimits) -> [ReportCheck] {
        func lines(_ issues: [HealthIssue]) -> [ReportLine] { issues.map { ReportLine(severity: $0.severity, text: $0.text) } }
        return [
            ReportCheck(title: "Risks") { lines(try await b.risks().issues) },
            ReportCheck(title: "Autovacuum and wraparound") { Autovacuum.findings(try await b.autovacuum(), limits: limits).map { ReportLine(severity: $0.severity, text: $0.text) } },
            ReportCheck(title: "What holds vacuum back") { lines(XminRules.findings(try await b.xminReport())) },
            ReportCheck(title: "Bloat") { lines(BloatRules.findings(try await b.bloatEstimate())) },
            ReportCheck(title: "Indexes") { IndexHints.all(try await b.indexReport()).filter { $0.severity >= .warning }.map { ReportLine(severity: $0.severity, text: $0.title) } },
            ReportCheck(title: "Sequences") { SequenceRules.findings(try await b.sequenceDetails(), limits: limits).map { ReportLine(severity: $0.severity, text: $0.text) } },
            ReportCheck(title: "Planner statistics") { lines(PlannerStatsRules.findings(try await b.staleStatistics())) },
            ReportCheck(title: "Partitions") { lines(PartitionRules.findings(try await b.partitionedTables())) },
            ReportCheck(title: "Databases") { lines(DatabaseStatRules.findings(try await b.databaseStats(), limits: limits)) },
            ReportCheck(title: "WAL and checkpoints") { WalHealth.findings(try await b.walReport()).map { ReportLine(severity: $0.severity, text: $0.text) } },
            ReportCheck(title: "Logical replication") { lines(LogicalRules.findings(try await b.logicalReport(), limits: limits)) },
            ReportCheck(title: "Extensions") { Extensions.findings(try await b.extensionReport()).map { ReportLine(severity: $0.severity, text: $0.text) } },
            ReportCheck(title: "Security") { lines(SecurityRules.findings(SecurityRules.items(try await b.securityFacts()))) },
            ReportCheck(title: "Configuration advice") {
                ConfigAdvisor.advise(try await b.settings()).filter { $0.level >= .warning }.map { ReportLine(severity: $0.level == .critical ? .critical : .warning, text: "\($0.setting) (now \($0.current)): \($0.text)") }
            },
            ReportCheck(title: "I/O") { lines(IORules.findings(try await b.ioReport()).filter { $0.severity >= .warning }) },
        ]
    }

    /// Runs the checks `width` at a time and hands each finished section to `progress` as it completes (in completion order); returns them in report order.
    static func run(_ checks: [ReportCheck], width: Int = 3, progress: @Sendable @escaping (ReportSection) async -> Void = { _ in }) async -> [ReportSection] {
        var results: [String: ReportSection] = [:]
        var index = 0
        while index < checks.count {
            let batch = Array(checks[index ..< min(index + width, checks.count)]); index += width
            await withTaskGroup(of: ReportSection.self) { group in
                for c in batch {
                    group.addTask {
                        do { return section(c.title, try await c.run()) }
                        catch { return ReportSection(title: c.title, lines: [], status: .notChecked(reason(error))) }
                    }
                }
                for await s in group { results[s.title] = s; await progress(s) }
            }
        }
        return checks.compactMap { results[$0.title] }
    }

    /// One short sentence for why a check could not run.
    static func reason(_ error: Error) -> String {
        let t = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(t.split(separator: "\n").first ?? "failed").prefix(240).description
    }

    static func markdown(name: String, version: String?, date: Date, sections: [ReportSection]) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        let attention = sections.filter { $0.status == .attention }, unchecked = sections.filter { if case .notChecked = $0.status { return true } else { return false } }
        let critical = sections.flatMap(\.lines).filter { $0.severity == .critical }.count, warnings = sections.flatMap(\.lines).filter { $0.severity == .warning }.count
        var md = "# Database report: \(name)\n\n"
        md += "- Taken: \(f.string(from: date))\n"
        if let version { md += "- PostgreSQL \(version)\n" }
        md += "- Needs attention: \(critical) critical, \(warnings) warning" + (warnings == 1 ? "" : "s") + " in \(attention.count) of \(sections.count) areas"
        md += unchecked.isEmpty ? "\n" : "; \(unchecked.count) could not be checked\n"
        md += "- Read-only: nothing was changed.\n"
        for s in sections {
            md += "\n## \(s.title)\n\n"
            switch s.status {
            case let .notChecked(why): md += "_Not checked: \(why)_\n"
            case .ok where s.lines.isEmpty: md += "Nothing needs attention.\n"
            default:
                for l in s.lines.sorted(by: { $0.severity > $1.severity }) {
                    md += "- " + (l.severity == .critical ? "**Critical:** " : (l.severity == .warning ? "**Warning:** " : "Note: ")) + l.text.replacingOccurrences(of: "\n", with: " ") + "\n"
                }
            }
        }
        return md
    }
}
