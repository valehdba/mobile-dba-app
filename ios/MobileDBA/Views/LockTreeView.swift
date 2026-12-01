import SwiftUI

/// One section per root blocker, with the sessions it blocks nested and indented beneath it.
struct LockTreeSection: View {
    let roots: [LockNode]
    let target: Target
    let onChanged: () async -> Void

    var body: some View {
        ForEach(roots) { root in
            Section {
                if root.cycle {
                    Label("Blocking cycle (deadlock): the longest waiter is shown as the head", systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote).foregroundStyle(.orange)
                }
                ForEach(root.flattened()) { row in
                    NavigationLink {
                        SessionDetailView(target: target, session: row.node.session, onChanged: onChanged)
                    } label: {
                        LockTreeRow(row: row)
                    }
                    .accessibilityIdentifier("treeRow-\(row.node.session.id)")
                }
            } header: {
                Text("\(root.descendants) waiting · longest \(formatDuration(root.maxWaitSeconds))")
            }
        }
    }
}

struct LockTreeRow: View {
    let row: LockNode.Row

    private var s: DBSession { row.node.session }
    private var isRoot: Bool { row.depth == 0 }

    var body: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: CGFloat(min(row.depth, 6)) * 14, height: 1)  // cap indent on narrow screens
            if !isRoot { Image(systemName: "arrow.turn.down.right").font(.caption).foregroundStyle(.secondary) }
            Image(systemName: isRoot ? "lock.fill" : "hourglass").foregroundStyle(isRoot ? .red : .orange)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(s.user ?? "Unknown session").font(.headline)
                    Text("#\(s.id)").font(.caption).foregroundStyle(.secondary)
                }
                if s.state == "not visible" {
                    Text("not visible to this account").font(.caption).foregroundStyle(.secondary)
                } else if let st = s.state {
                    Text(st).font(.caption).foregroundStyle(.secondary)
                }
                if let q = s.query, !q.isEmpty {
                    Text(q).font(.caption2.monospaced()).lineLimit(1).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(s.durationText).font(.subheadline.monospacedDigit())
                if row.node.descendants > 0 { Badge(text: "blocks \(row.node.descendants)", color: .red) }
            }
        }
    }
}
