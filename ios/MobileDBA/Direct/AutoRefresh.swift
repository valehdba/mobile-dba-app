import Foundation

/// F9: how often the session lists reload on their own. Off by default: every reload is a connection to the database.
enum AutoRefresh: Int, CaseIterable, Identifiable {
    case off = 0, every5 = 5, every10 = 10, every30 = 30
    var id: Int { rawValue }
    var seconds: Double? { self == .off ? nil : Double(rawValue) }
    var label: String { self == .off ? "Off" : "Every \(rawValue) s" }

    /// Whether the list should reload now: only on the tabs that show a list from the database, and only while the app is in front.
    static func shouldReload(active: Bool, listTab: Bool) -> Bool { active && listTab }

    /// "Updated 14:03:07" or "Not updated yet".
    static func stamp(_ date: Date?, calendar: Calendar = .current) -> String {
        guard let date else { return "Not updated yet" }
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "Updated %02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}
