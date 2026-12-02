import Foundation

// F28: the limits behind the dot and the alerts, per database. A database that is meant to run at 95 % connections, or a standby that is allowed to
// be a few minutes behind, should not be red all day. The defaults are the limits the app always used. Everything is clamped, so a typo cannot turn
// a check off by accident (the smallest allowed value is still a real limit) and "critical" is never below "warning".

struct AlertLimits: Codable, Hashable, Sendable {
    var connectionsWarn = 80, connectionsCritical = 90          // percent of max_connections
    var idleTxWarnMinutes = 5, idleTxCriticalMinutes = 30        // the oldest idle-in-transaction session
    var blockedWarnSeconds = 30, blockedCriticalSeconds = 300    // the longest wait for a lock
    var xidWarnMillions = 1000, xidCriticalMillions = 1500       // transaction ID age (wraparound is at about 2,100 million)
    var lagWarnSeconds = 60, lagCriticalSeconds = 600            // a standby's replay lag
    var sequenceWarn = 85, sequenceCritical = 95                 // percent of a sequence used up
    var slotWarnGiB = 1, slotCriticalGiB = 10                    // WAL kept back by a replication slot
    var spaceGiB = 0                                             // F31: how much space the databases may use (0: not set, so no forecast)
    var forecastWarnDays = 14, forecastCriticalDays = 3          // F31: days until that space runs out

    static let standard = AlertLimits()
    var isStandard: Bool { self == AlertLimits.standard }

    // Missing keys (a database saved before F28, or by a later version that dropped one) fall back to the standard value.
    private enum CodingKeys: String, CodingKey {
        case connectionsWarn, connectionsCritical, idleTxWarnMinutes, idleTxCriticalMinutes, blockedWarnSeconds, blockedCriticalSeconds
        case xidWarnMillions, xidCriticalMillions, lagWarnSeconds, lagCriticalSeconds, sequenceWarn, sequenceCritical, slotWarnGiB, slotCriticalGiB
        case spaceGiB, forecastWarnDays, forecastCriticalDays
    }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AlertLimits.standard
        connectionsWarn = try c.decodeIfPresent(Int.self, forKey: .connectionsWarn) ?? d.connectionsWarn
        connectionsCritical = try c.decodeIfPresent(Int.self, forKey: .connectionsCritical) ?? d.connectionsCritical
        idleTxWarnMinutes = try c.decodeIfPresent(Int.self, forKey: .idleTxWarnMinutes) ?? d.idleTxWarnMinutes
        idleTxCriticalMinutes = try c.decodeIfPresent(Int.self, forKey: .idleTxCriticalMinutes) ?? d.idleTxCriticalMinutes
        blockedWarnSeconds = try c.decodeIfPresent(Int.self, forKey: .blockedWarnSeconds) ?? d.blockedWarnSeconds
        blockedCriticalSeconds = try c.decodeIfPresent(Int.self, forKey: .blockedCriticalSeconds) ?? d.blockedCriticalSeconds
        xidWarnMillions = try c.decodeIfPresent(Int.self, forKey: .xidWarnMillions) ?? d.xidWarnMillions
        xidCriticalMillions = try c.decodeIfPresent(Int.self, forKey: .xidCriticalMillions) ?? d.xidCriticalMillions
        lagWarnSeconds = try c.decodeIfPresent(Int.self, forKey: .lagWarnSeconds) ?? d.lagWarnSeconds
        lagCriticalSeconds = try c.decodeIfPresent(Int.self, forKey: .lagCriticalSeconds) ?? d.lagCriticalSeconds
        sequenceWarn = try c.decodeIfPresent(Int.self, forKey: .sequenceWarn) ?? d.sequenceWarn
        sequenceCritical = try c.decodeIfPresent(Int.self, forKey: .sequenceCritical) ?? d.sequenceCritical
        slotWarnGiB = try c.decodeIfPresent(Int.self, forKey: .slotWarnGiB) ?? d.slotWarnGiB
        slotCriticalGiB = try c.decodeIfPresent(Int.self, forKey: .slotCriticalGiB) ?? d.slotCriticalGiB
        spaceGiB = try c.decodeIfPresent(Int.self, forKey: .spaceGiB) ?? d.spaceGiB
        forecastWarnDays = try c.decodeIfPresent(Int.self, forKey: .forecastWarnDays) ?? d.forecastWarnDays
        forecastCriticalDays = try c.decodeIfPresent(Int.self, forKey: .forecastCriticalDays) ?? d.forecastCriticalDays
        self = clamped          // a damaged or hand-edited file can never produce an impossible limit
    }

    /// Every value inside its allowed range, and critical at or above warning.
    var clamped: AlertLimits {
        func pair(_ w: Int, _ c: Int, _ range: ClosedRange<Int>) -> (Int, Int) {
            let warn = min(max(w, range.lowerBound), range.upperBound)
            return (warn, min(max(c, warn), range.upperBound))
        }
        var o = self
        (o.connectionsWarn, o.connectionsCritical) = pair(connectionsWarn, connectionsCritical, 1 ... 100)
        (o.idleTxWarnMinutes, o.idleTxCriticalMinutes) = pair(idleTxWarnMinutes, idleTxCriticalMinutes, 1 ... 1440)
        (o.blockedWarnSeconds, o.blockedCriticalSeconds) = pair(blockedWarnSeconds, blockedCriticalSeconds, 1 ... 86_400)
        (o.xidWarnMillions, o.xidCriticalMillions) = pair(xidWarnMillions, xidCriticalMillions, 100 ... 2000)
        (o.lagWarnSeconds, o.lagCriticalSeconds) = pair(lagWarnSeconds, lagCriticalSeconds, 1 ... 86_400)
        (o.sequenceWarn, o.sequenceCritical) = pair(sequenceWarn, sequenceCritical, 50 ... 100)
        (o.slotWarnGiB, o.slotCriticalGiB) = pair(slotWarnGiB, slotCriticalGiB, 1 ... 100_000)
        o.spaceGiB = min(max(spaceGiB, 0), 10_000_000)
        o.forecastWarnDays = min(max(forecastWarnDays, 1), 3650)
        o.forecastCriticalDays = min(max(forecastCriticalDays, 1), o.forecastWarnDays)      // sooner is worse: critical is never later than warning
        return o
    }

    /// The limits the PostgreSQL status check understands.
    var postgres: PostgresHealth.Thresholds {
        let l = clamped
        return PostgresHealth.Thresholds(
            connectionsWarn: Double(l.connectionsWarn) / 100, connectionsCritical: Double(l.connectionsCritical) / 100,
            idleInTransactionWarn: Double(l.idleTxWarnMinutes) * 60, idleInTransactionCritical: Double(l.idleTxCriticalMinutes) * 60,
            blockedWarn: Double(l.blockedWarnSeconds), blockedCritical: Double(l.blockedCriticalSeconds),
            xidWarn: Int64(l.xidWarnMillions) * 1_000_000, xidCritical: Int64(l.xidCriticalMillions) * 1_000_000)
    }
}
