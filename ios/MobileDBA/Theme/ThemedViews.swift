import SwiftUI

/// Theme-aware pieces of the home list and the session lists. Classic keeps the original views exactly; the others draw cards, bars or tiles.

extension DatabaseStatus.Level {
    var shortLabel: String {
        switch self {
        case .checking: return "Checking"
        case .healthy: return "Healthy"
        case .warning: return "Warning"
        case .critical: return "Critical"
        case .unreachable: return "Unreachable"
        case .limited: return "Limited"
        }
    }
}

private struct ThemedFont: ViewModifier {
    let mono: Bool
    func body(content: Content) -> some View { content.fontDesign(mono ? .monospaced : nil) }
}

extension View {
    func themedFont(_ p: Palette) -> some View { modifier(ThemedFont(mono: p.mono)) }

    /// A list row that draws its own card: no separator, no row background, small insets.
    func cardRow() -> some View {
        self.listRowSeparator(.hidden).listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
    }
}

/// A database on the home list in the chosen theme.
struct ThemedDatabaseRow: View {
    @EnvironmentObject var themes: ThemeStore
    let target: Target
    let name: String
    let subtitle: String
    let status: DatabaseStatus
    let refreshing: Bool

    var body: some View {
        let p = themes.palette
        let c = p.color(for: status.level)
        Group {
            switch themes.theme {
            case .calm: calm(p, c)
            case .console: console(p, c)
            default: signal(p, c)
            }
        }
        .overlay { NavigationLink(value: target) { EmptyView() }.opacity(0) }   // the whole card is the link, without the list's arrow
    }

    private func pill(_ c: Color, _ p: Palette) -> some View {
        HStack(spacing: 4) {
            if refreshing { ProgressView().controlSize(.mini) }
            Text(LocalizedStringKey(status.level.shortLabel)).font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10).padding(.vertical, 4).background(c.opacity(0.18), in: Capsule()).foregroundStyle(c)
    }

    private func calm(_ p: Palette, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.name).font(.headline).foregroundStyle(p.text)
                    Text(subtitle).font(.caption).foregroundStyle(p.secondary)
                }
                Spacer()
                pill(c, p).accessibilityIdentifier("dbStatusDot-\(name)").accessibilityValue(status.level.accessibilityName)
            }
            Text(status.summary).font(.footnote).foregroundStyle(status.level == .healthy ? p.secondary : c).lineLimit(3)
                .accessibilityIdentifier("dbStatus-\(name)")
        }
        .padding(16).background(p.card, in: RoundedRectangle(cornerRadius: p.radius))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
    }

    private func console(_ p: Palette, _ c: Color) -> some View {
        HStack(spacing: 0) {
            Rectangle().fill(c).frame(width: 4)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(target.name).font(.subheadline.bold()).foregroundStyle(p.text)
                    Spacer()
                    Text(status.level.shortLabel.uppercased()).font(.system(size: 10, weight: .bold)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(c.opacity(0.2), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(c)
                        .accessibilityIdentifier("dbStatusDot-\(name)").accessibilityValue(status.level.accessibilityName)
                }
                Text(subtitle).font(.caption2).foregroundStyle(p.secondary)
                Text(status.summary).font(.caption).foregroundStyle(status.level == .healthy ? p.secondary : c).lineLimit(3)
                    .accessibilityIdentifier("dbStatus-\(name)")
            }
            .padding(10)
        }
        .background(p.card, in: RoundedRectangle(cornerRadius: p.radius))
        .overlay(RoundedRectangle(cornerRadius: p.radius).stroke(Color(hex: 0x1E2935), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: p.radius))
    }

    private func signal(_ p: Palette, _ c: Color) -> some View {
        let loud = status.level == .critical || status.level == .warning || status.level == .unreachable
        let fg: Color = loud ? Color(hex: 0x1A0A06) : .white
        let bg: Color = loud ? c : (status.level == .healthy ? Color(hex: 0x1F3D33) : p.card)
        return VStack(alignment: .leading, spacing: loud ? 14 : 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.name).font(loud ? .title3.weight(.heavy) : .headline).foregroundStyle(fg)
                    Text(subtitle).font(.caption.weight(.semibold)).foregroundStyle(fg.opacity(0.7))
                }
                Spacer()
                Text(LocalizedStringKey(status.level.shortLabel)).font(.caption2.weight(.heavy)).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(loud ? fg : c, in: Capsule()).foregroundStyle(loud ? bg : Color(hex: 0x0B1F14))
                    .accessibilityIdentifier("dbStatusDot-\(name)").accessibilityValue(status.level.accessibilityName)
            }
            Text(status.summary).font(loud ? .title3.weight(.bold) : .footnote.weight(.semibold)).foregroundStyle(fg.opacity(loud ? 1 : 0.8)).lineLimit(3)
                .accessibilityIdentifier("dbStatus-\(name)")
        }
        .padding(loud ? 20 : 16).frame(maxWidth: .infinity, alignment: .leading)
        .background(bg, in: RoundedRectangle(cornerRadius: p.radius))
    }
}

/// The summary at the top of the home list (not shown in Classic).
struct ThemedHomeSummary: View {
    @EnvironmentObject var themes: ThemeStore
    let levels: [DatabaseStatus.Level]

    var body: some View {
        let p = themes.palette
        let s = HomeOrder.summarize(levels)
        Group {
            switch themes.theme {
            case .calm:
                VStack(alignment: .leading, spacing: 10) {
                    Text("Right now").font(.footnote).opacity(0.8)
                    Text(s.needAttention == 0 ? "All healthy" : "\(s.needAttention) need attention").font(.title2.weight(.heavy))
                    HStack(spacing: 8) {
                        chip("\(s.healthy) healthy", .white.opacity(0.2))
                        if s.warning > 0 { chip("\(s.warning) warning", p.warn.opacity(0.45)) }
                        if s.critical + s.other > 0 { chip("\(s.critical + s.other) critical or down", p.crit.opacity(0.5)) }
                    }
                }
                .foregroundStyle(.white).padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [Color(hex: 0x0F766E), Color(hex: 0x115E59)], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: p.radius))
            case .console:
                HStack {
                    kpi(levels.count, "DBS", p.text, p)
                    kpi(s.healthy, "OK", p.ok, p)
                    kpi(s.warning, "WARN", p.warn, p)
                    kpi(s.critical, "CRIT", p.crit, p)
                    kpi(s.other, "DOWN", p.off, p)
                }
                .padding(.vertical, 12).background(p.card, in: RoundedRectangle(cornerRadius: p.radius))
                .overlay(RoundedRectangle(cornerRadius: p.radius).stroke(Color(hex: 0x1E2935), lineWidth: 1))
            default:
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(levels.count) databases").font(.largeTitle.weight(.black))
                    Text(s.needAttention == 0 ? "Everything is healthy" : "Needs you first: worst at the top").font(.footnote.weight(.bold)).foregroundStyle(p.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("homeSummary")
        .cardRow()
    }

    private func chip(_ text: String, _ bg: Color) -> some View {
        Text(LocalizedStringKey(text)).font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 4).background(bg, in: Capsule())
    }

    private func kpi(_ n: Int, _ label: String, _ c: Color, _ p: Palette) -> some View {
        VStack(spacing: 2) {
            Text("\(n)").font(.title3.bold()).foregroundStyle(c)
            Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(p.secondary)
        }.frame(maxWidth: .infinity)
    }
}

/// A session in the chosen theme (Classic is `SessionRow`).
struct ThemedSessionRow: View {
    @EnvironmentObject var themes: ThemeStore
    let session: DBSession
    var matchedIn: [SessionField] = []

    private func stateColor(_ p: Palette) -> Color {
        let st = (session.state ?? "").lowercased()
        if !session.blocking.isEmpty { return p.crit }
        if st.hasPrefix("idle in transaction") || !session.blockedBy.isEmpty { return p.warn }
        if st == "active" { return p.ok }
        return p.off
    }

    var body: some View {
        let p = themes.palette
        let c = stateColor(p)
        Group {
            switch themes.theme {
            case .console: console(p, c)
            case .signal: signal(p, c)
            default: calm(p, c)
            }
        }
        .cardRow()
    }

    private var matches: some View {
        Group {
            if !matchedIn.isEmpty {
                Text("matches: " + matchedIn.map(\.label).joined(separator: ", ")).font(.caption2).foregroundStyle(.tint).accessibilityIdentifier("matchedIn")
            }
        }
    }

    private func calm(_ p: Palette, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(session.user ?? "?").font(.headline).foregroundStyle(p.text)
                Text("#\(session.id)").font(.caption).foregroundStyle(p.secondary)
                Spacer()
                if let st = session.state { Text(st).font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 3).background(c.opacity(0.18), in: Capsule()).foregroundStyle(c) }
            }
            if let q = session.query, !q.isEmpty { Text(q).font(.caption.monospaced()).lineLimit(2).foregroundStyle(p.secondary) }
            HStack { Text(session.durationText).font(.footnote).foregroundStyle(p.secondary); Spacer(); extras(p) }
            matches
        }
        .padding(14).background(p.card, in: RoundedRectangle(cornerRadius: p.radius)).shadow(color: .black.opacity(0.06), radius: 8, y: 3)
    }

    private func console(_ p: Palette, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(session.id)").font(.footnote.bold()).foregroundStyle(p.text)
                Text(session.user ?? "?").font(.footnote).foregroundStyle(p.secondary)
                Spacer()
                if let st = session.state { Text(st.uppercased()).font(.system(size: 9, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 2).background(c.opacity(0.2), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(c) }
                Text(session.durationText).font(.caption.monospacedDigit()).foregroundStyle(p.secondary)
            }
            if let q = session.query, !q.isEmpty { Text(q).font(.caption2).lineLimit(1).foregroundStyle(p.secondary) }
            extras(p)
            matches
        }
        .padding(.horizontal, 10).padding(.vertical, 8).background(p.card, in: RoundedRectangle(cornerRadius: p.radius))
        .overlay(RoundedRectangle(cornerRadius: p.radius).stroke(Color(hex: 0x1E2935), lineWidth: 1))
    }

    private func signal(_ p: Palette, _ c: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 3).fill(c).frame(width: 5)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.user ?? "?").font(.subheadline.weight(.bold)).foregroundStyle(.white)
                    Text("#\(session.id)").font(.caption.weight(.semibold)).foregroundStyle(p.secondary)
                    Spacer()
                    Text(session.durationText).font(.headline.weight(.heavy)).foregroundStyle(c).fixedSize()
                }
                if let q = session.query, !q.isEmpty { Text(q).font(.caption).lineLimit(1).foregroundStyle(p.secondary) }
                HStack { if let st = session.state { Text(st.uppercased()).font(.caption2.weight(.heavy)).foregroundStyle(c) }; Spacer(); extras(p) }
                matches
            }
        }
        .padding(14).background(p.card, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private func extras(_ p: Palette) -> some View {
        if !session.blocking.isEmpty { Text("blocking \(session.blocking.count)").font(.caption2.bold()).foregroundStyle(p.crit) }
        if !session.blockedBy.isEmpty { Text("blocked").font(.caption2.bold()).foregroundStyle(p.warn) }
    }
}

/// Appearance section of Settings: pick a theme. Each option is a small preview card.
struct AppearanceSection: View {
    @EnvironmentObject var themes: ThemeStore

    var body: some View {
        Section {
            ForEach(AppTheme.allCases) { t in
                Button { themes.select(t) } label: {
                    HStack(spacing: 12) {
                        swatch(t)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(t.title)).font(.headline).foregroundStyle(.primary)
                            Text(LocalizedStringKey(t.blurb)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        }
                        Spacer()
                        if themes.theme == t { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("themeOption-\(t.rawValue)")
                .accessibilityAddTraits(themes.theme == t ? .isSelected : [])
            }
        } header: { Text("Appearance") } footer: {
            Text("Changes colours and how the database and session lists look. What the app does, and the Face ID and confirmation before anything is ended, are the same in every theme.")
        }
    }

    private func swatch(_ t: AppTheme) -> some View {
        let p = t.palette
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10).fill(t == .classic ? Color(.systemGray5) : p.background)
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: t == .console ? 2 : 6).fill(t == .classic ? Color(.systemBackground) : p.card).frame(height: 12)
                HStack(spacing: 4) {
                    Circle().fill(p.ok).frame(width: 7, height: 7)
                    Circle().fill(p.warn).frame(width: 7, height: 7)
                    Circle().fill(p.crit).frame(width: 7, height: 7)
                }
                RoundedRectangle(cornerRadius: 2).fill(p.accent).frame(width: 22, height: 4)
            }.padding(8)
        }
        .frame(width: 56, height: 56)
    }
}

extension View {
    /// Plain lists get the theme's background; Classic is left alone.
    @ViewBuilder func themedList(_ themes: ThemeStore) -> some View {
        if themes.theme == .classic { self }
        else { self.listStyle(.plain).scrollContentBackground(.hidden).background(themes.palette.background).themedFont(themes.palette) }
    }
}
