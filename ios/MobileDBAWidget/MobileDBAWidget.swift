import AppIntents
import SwiftUI
import WidgetKit

/// The group the widget shows. Empty means every database.
struct SelectGroupIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Group"
    static var description = IntentDescription("Show one group of databases, or leave it empty for all of them.")

    @Parameter(title: "Group", optionsProvider: GroupOptions())
    var group: String?
}

struct GroupOptions: DynamicOptionsProvider {
    func results() async throws -> [String] { WidgetStore.read().groups }
}

struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let group: String?
}

/// Reads the file the app wrote. It never connects to a database: the data is only as fresh as the app's last check, and the widget says so.
struct StatusProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: Date(), snapshot: WidgetSnapshot(generatedAt: Date(), items: [
            .init(id: "1", name: "Orders", group: "", level: .healthy),
            .init(id: "2", name: "Billing", group: "", level: .warning),
            .init(id: "3", name: "Reports", group: "", level: .healthy),
        ]), group: nil)
    }

    func snapshot(for configuration: SelectGroupIntent, in context: Context) async -> StatusEntry {
        StatusEntry(date: Date(), snapshot: context.isPreview ? placeholder(in: context).snapshot : WidgetStore.read(), group: configuration.group)
    }

    func timeline(for configuration: SelectGroupIntent, in context: Context) async -> Timeline<StatusEntry> {
        let snap = WidgetStore.read()
        let now = Date()
        // the same data drawn at 15 minute steps, so "checked 20 min ago" stays true; the app asks for a redraw when it has newer data
        let entries = (0 ..< 4).map { StatusEntry(date: now.addingTimeInterval(Double($0) * 900), snapshot: snap, group: configuration.group) }
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600)))
    }
}

struct MobileDBAStatusWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: StatusEntry

    var body: some View {
        StatusWidgetView(snapshot: entry.snapshot, group: entry.group, size: family == .systemSmall ? .small : .medium, now: entry.date)
            .containerBackground(.fill.tertiary, for: .widget)
    }
}

@main
struct MobileDBAStatusWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetStore.kind, intent: SelectGroupIntent.self, provider: StatusProvider()) { entry in
            MobileDBAStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("Database status")
        .description("The status dots of your databases, or of one group. Updated when the app checks them.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
