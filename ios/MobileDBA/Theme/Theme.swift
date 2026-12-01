import SwiftUI

/// The look of the app. `calm` (design A in DESIGN_VARIANTS.md) is the default; `classic` is the native iOS look the app always had, kept as a choice; `console` and `signal` are designs B and C. A theme changes colours, type and the shape of the home list and the session rows; what the app does is the same in all of them
/// (Face ID, the SQL preview and the typed confirmation before anything is ended are not part of a theme).
enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case classic, calm, console, signal
    var id: String { rawValue }
    static let `default`: AppTheme = .calm

    var title: String {
        switch self {
        case .classic: return "Classic"
        case .calm: return "Calm"
        case .console: return "Console"
        case .signal: return "Signal"
        }
    }

    var blurb: String {
        switch self {
        case .classic: return "The standard iOS look. Follows the phone's light or dark setting."
        case .calm: return "Light, soft cards, one teal accent."
        case .console: return "Dark and dense, monospace, like a terminal."
        case .signal: return "Bold colour tiles; the worst database first."
        }
    }

    var palette: Palette {
        switch self {
        case .classic:
            return Palette(scheme: nil, background: Color(.systemGroupedBackground), card: Color(.secondarySystemGroupedBackground), text: .primary, secondary: .secondary,
                           accent: .accentColor, ok: .green, warn: .orange, crit: .red, off: .secondary, radius: 10, mono: false)
        case .calm:
            return Palette(scheme: .light, background: Color(hex: 0xF3F5F7), card: .white, text: Color(hex: 0x10212B), secondary: Color(hex: 0x6B7B86),
                           accent: Color(hex: 0x0F766E), ok: Color(hex: 0x16A34A), warn: Color(hex: 0xD97706), crit: Color(hex: 0xDC2626), off: Color(hex: 0x5B6770), radius: 22, mono: false)
        case .console:
            return Palette(scheme: .dark, background: Color(hex: 0x0A0E13), card: Color(hex: 0x111821), text: Color(hex: 0xD6DEE6), secondary: Color(hex: 0x6C7B89),
                           accent: Color(hex: 0x3DDC97), ok: Color(hex: 0x3DDC97), warn: Color(hex: 0xF5B942), crit: Color(hex: 0xFF5C5C), off: Color(hex: 0x4B5866), radius: 10, mono: true)
        case .signal:
            return Palette(scheme: .dark, background: Color(hex: 0x14161F), card: Color(hex: 0x242838), text: .white, secondary: Color(hex: 0x9AA0B5),
                           accent: Color(hex: 0xFFB020), ok: Color(hex: 0x4ADE80), warn: Color(hex: 0xFFB020), crit: Color(hex: 0xFF5A52), off: Color(hex: 0x7C8196), radius: 28, mono: false)
        }
    }
}

struct Palette {
    let scheme: ColorScheme?        // nil: follow the phone
    let background, card, text, secondary, accent, ok, warn, crit, off: Color
    let radius: CGFloat
    let mono: Bool

    func color(for level: DatabaseStatus.Level) -> Color {
        switch level {
        case .healthy: return ok
        case .warning: return warn
        case .critical, .unreachable: return crit
        case .checking, .limited: return off
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The chosen theme. Stored on the phone only; an unknown or missing value means Calm, the default.
@MainActor
final class ThemeStore: ObservableObject {
    static let key = "appTheme"
    @Published private(set) var theme: AppTheme
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        theme = defaults.string(forKey: Self.key).flatMap(AppTheme.init(rawValue:)) ?? AppTheme.default
    }

    func select(_ t: AppTheme) {
        theme = t
        defaults.set(t.rawValue, forKey: Self.key)
    }

    var palette: Palette { theme.palette }
}

/// How the home list orders databases inside a group: Signal puts the worst first. Pure, so it is unit-tested.
enum HomeOrder {
    static func rank(_ level: DatabaseStatus.Level) -> Int {
        switch level {
        case .critical: return 0
        case .unreachable: return 1
        case .warning: return 2
        case .limited: return 3
        case .checking: return 4
        case .healthy: return 5
        }
    }

    /// Stable: databases of the same level keep the order they had.
    static func worstFirst<T>(_ items: [T], level: (T) -> DatabaseStatus.Level) -> [T] {
        items.enumerated().sorted { a, b in
            let (ra, rb) = (rank(level(a.element)), rank(level(b.element)))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// Counts for the summary on the home list.
    struct Summary: Equatable {
        var healthy = 0, warning = 0, critical = 0, other = 0
        var needAttention: Int { warning + critical + other }
    }

    static func summarize(_ levels: [DatabaseStatus.Level]) -> Summary {
        var s = Summary()
        for l in levels {
            switch l {
            case .healthy: s.healthy += 1
            case .warning: s.warning += 1
            case .critical: s.critical += 1
            case .unreachable, .limited: s.other += 1
            case .checking: break       // not known yet: counted nowhere rather than guessed
            }
        }
        return s
    }
}
