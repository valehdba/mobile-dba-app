import SwiftUI

/// F20: long jobs and how far they have got. Reloads every few seconds while the screen is open (and only then).
struct JobProgressView: View {
    @EnvironmentObject var settings: Settings
    let target: Target

    @State private var jobs: [JobProgress] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var updated: Date?
    static let interval: UInt64 = 4_000_000_000

    private var backend: Backend { settings.backend(for: target) }

    var body: some View {
        List {
            if !jobs.isEmpty {
                Section {
                    ForEach(jobs) { job in row(job) }
                } header: {
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 7, height: 7)
                        Text("Live").accessibilityIdentifier("jobsLive")
                        Spacer()
                        if let updated { Text(AutoRefresh.stamp(updated)).font(.caption2) }
                    }
                } footer: {
                    Text(target.kind == .postgres
                         ? "From the pg_stat_progress_* views, every 4 seconds while this screen is open. A bar marked \"this step\" shows the current step only: a vacuum, an index build or a CLUSTER goes through several steps and the bar starts again with each. Time left is shown only for jobs that move at a steady pace (a base backup, a COPY with a known size). Other users' jobs need the pg_monitor role."
                         : "From v$session_longops: the operations Oracle tracks that made progress in the last 5 minutes. The time left is Oracle's own estimate.")
                }
            }
        }
        .overlay {
            if let error { ContentUnavailableView("Cannot read job progress", systemImage: "exclamationmark.triangle", description: Text(error)) }
            else if jobs.isEmpty && loaded {
                ContentUnavailableView("Nothing long is running", systemImage: "checkmark.circle",
                                       description: Text("A vacuum, an index build, a backup or a bulk load shows up here while it runs."))
                    .accessibilityIdentifier("jobsEmpty")
            }
        }
        .navigationTitle("Job progress")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            while !Task.isCancelled {               // ends with the screen
                await load()
                try? await Task.sleep(nanoseconds: Self.interval)
            }
        }
    }

    @ViewBuilder private func row(_ job: JobProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(job.kind).font(.headline).lineLimit(1)
                Spacer()
                if let f = job.fraction {
                    Text(String(format: "%.0f%%", f * 100)).font(.headline.monospacedDigit()).accessibilityIdentifier("jobPercent")
                }
            }
            if let object = job.object { Text(object).font(.subheadline.monospaced()).lineLimit(1).truncationMode(.middle) }
            if let f = job.fraction {
                ProgressView(value: f).accessibilityIdentifier("jobBar")
            } else {
                ProgressView().controlSize(.small)
            }
            if let phase = job.phase {
                Text(job.stepOnly && job.fraction != nil ? "\(phase) · this step" : phase).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("jobPhase")
            }
            if let q = job.quantity { Text(q).font(.caption.monospacedDigit()).foregroundStyle(.secondary).accessibilityIdentifier("jobQuantity") }
            Text(timing(job)).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("jobTiming")
            Text([job.user, job.database, job.session].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2.monospaced()).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("jobRow")
    }

    private func timing(_ job: JobProgress) -> String {
        var parts: [String] = []
        if let e = job.elapsedSeconds { parts.append("running \(OracleHealth.duration(e))") }
        if let r = job.remainingSeconds { parts.append("about \(OracleHealth.duration(r)) left") }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    @MainActor private func load() async {
        do {
            jobs = try await backend.jobProgress()
            error = nil
            updated = Date()
        } catch {
            if !(error is CancellationError) { jobs = []; self.error = error.localizedDescription }
        }
        loaded = true
    }
}
