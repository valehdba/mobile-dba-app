import SwiftUI

/// F28: the limits behind this database's dot and alerts (in the database form, PostgreSQL only). Collapsed by default.
struct AlertLimitsSection: View {
    @Binding var limits: AlertLimits

    var body: some View {
        Section {
            DisclosureGroup("Alert limits") {
                pair("Connections (% of max)", \.connectionsWarn, \.connectionsCritical, 1 ... 100, id: "connections")
                pair("Idle in transaction (min)", \.idleTxWarnMinutes, \.idleTxCriticalMinutes, 1 ... 1440, id: "idleTx")
                pair("Blocked session (s)", \.blockedWarnSeconds, \.blockedCriticalSeconds, 1 ... 86_400, id: "blocked")
                pair("Transaction ID age (million)", \.xidWarnMillions, \.xidCriticalMillions, 100 ... 2000, id: "xid")
                pair("Standby lag (s)", \.lagWarnSeconds, \.lagCriticalSeconds, 1 ... 86_400, id: "lag")
                pair("Sequence used (%)", \.sequenceWarn, \.sequenceCritical, 50 ... 100, id: "sequence")
                pair("WAL kept by a slot (GiB)", \.slotWarnGiB, \.slotCriticalGiB, 1 ... 100_000, id: "slot")
                Button("Use the standard limits") { limits = AlertLimits() }
                    .disabled(limits.isStandard)
                    .accessibilityIdentifier("limitsReset")
            }
        } footer: {
            Text("When the dot turns orange (warning) or red (critical), and so when an alert is sent. The standard limits are what the app always used. Critical is never set below warning.")
        }
    }

    /// The warning limit and the critical limit of one check. Raising the warning pulls the critical limit up with it.
    private func pair(_ title: LocalizedStringKey, _ warn: WritableKeyPath<AlertLimits, Int>, _ critical: WritableKeyPath<AlertLimits, Int>,
                      _ range: ClosedRange<Int>, id: String) -> some View {
        let w = Binding(get: { limits[keyPath: warn] }, set: { v in
            limits[keyPath: warn] = v
            if limits[keyPath: critical] < v { limits[keyPath: critical] = v }
        })
        let c = Binding(get: { limits[keyPath: critical] }, set: { limits[keyPath: critical] = $0 })
        return VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.subheadline)
            Stepper(value: w, in: range) {
                HStack { Text("Warning"); Spacer(); Text(w.wrappedValue.formatted(.number.grouping(.never))).monospacedDigit().foregroundStyle(.orange) }
            }
            .accessibilityIdentifier("limit-\(id)-warn")
            Stepper(value: c, in: w.wrappedValue ... range.upperBound) {
                HStack { Text("Critical"); Spacer(); Text(c.wrappedValue.formatted(.number.grouping(.never))).monospacedDigit().foregroundStyle(.red) }
            }
            .accessibilityIdentifier("limit-\(id)-critical")
        }
    }
}
