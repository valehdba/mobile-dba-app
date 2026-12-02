import SwiftUI

extension WidgetLevel {
    var labelKey: LocalizedStringKey {
        switch self {
        case .critical: return "Critical"
        case .unreachable: return "Unreachable"
        case .warning: return "Warning"
        case .limited: return "Limited"
        case .checking: return "Checking"
        case .healthy: return "Healthy"
        }
    }
    var symbol: String {
        switch self {
        case .checking: return "circle.dotted"
        case .healthy: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        case .unreachable: return "wifi.slash"
        case .limited: return "questionmark.circle"
        }
    }
    var color: Color {
        switch self {
        case .checking, .limited: return .secondary
        case .healthy: return .green
        case .warning: return .orange
        case .critical, .unreachable: return .red
        }
    }
}

/// The widget's picture. It is in the shared folder so the app's tests can render it to an image with fixture data.
struct StatusWidgetView: View {
    enum Size { case small, medium }

    let snapshot: WidgetSnapshot
    let group: String?
    let size: Size
    let now: Date

    private var all: [WidgetSnapshot.Item] { snapshot.items(inGroup: group) }
    private var counts: [WidgetLevel: Int] { WidgetSnapshot.counts(all) }
    private var capacity: Int { size == .small ? 3 : 4 }

    private var groupName: String? {
        let g = group?.trimmingCharacters(in: .whitespaces) ?? ""
        return g.isEmpty ? nil : g
    }

    private var headline: (text: LocalizedStringKey, level: WidgetLevel) {
        if all.isEmpty { return ("No databases", .checking) }
        let bad = (counts[.critical] ?? 0) + (counts[.unreachable] ?? 0)
        if bad > 0 { return ("\(bad) need attention", .critical) }
        if let w = counts[.warning], w > 0 { return (w == 1 ? "1 warning" : "\(w) warnings", .warning) }
        if counts[.checking] == all.count { return ("Checking", .checking) }
        return ("All healthy", .healthy)
    }

    private var ageText: Text {
        switch AgeText.make(snapshot.generatedAt, now: now) {
        case .never: return Text("Not checked yet")
        case .justNow: return Text("Checked just now")
        case let .minutes(n): return Text("Checked \(n) min ago")
        case let .hours(n): return Text("Checked \(n) h ago")
        case let .days(n): return Text("Checked \(n) d ago")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: headline.level.symbol).foregroundStyle(headline.level.color)
                VStack(alignment: .leading, spacing: 0) {
                    Group { if let g = groupName { Text(verbatim: g) } else { Text("Databases") } }
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    Text(headline.text).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            if all.isEmpty {
                Spacer(minLength: 0)
                Text(snapshot.generatedAt == .distantPast ? "Open MobileDBA once to fill this widget." : "Nothing in this group.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                let rows = WidgetSnapshot.rows(all, capacity: capacity)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(rows.shown.enumerated()), id: \.element.id) { i, item in
                        HStack(spacing: 6) {
                            Circle().fill(item.level.color).frame(width: 9, height: 9)
                            Group { if snapshot.showNames { Text(verbatim: item.name) } else { Text("Database \(i + 1)") } }
                                .font(.caption).lineLimit(1)
                            if size == .medium {
                                Spacer(minLength: 4)
                                Text(item.level.labelKey).font(.caption2).foregroundStyle(item.level == .healthy ? .secondary : item.level.color)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(snapshot.displayName(item, index: i + 1)), \(item.level.label)")
                    }
                    if rows.hidden > 0 {
                        Text("+\(rows.hidden) more").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            ageText.font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
