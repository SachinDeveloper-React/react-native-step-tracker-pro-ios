import Foundation

/// When a day stops changing, and what an aged-out day is settled on.
enum DayPolicy {
    /// How long after midnight a day is still recomputed. The iPhone writes
    /// its step records late - each covers up to ten minutes and lands when
    /// it ends, or later on an idle phone - so a day closed at once loses the
    /// walk at its end. Two hours is long past any record that ends it.
    static let settleAfterMs: Int64 = 2 * 3_600_000

    /// A count computed at [computedAt] never changes again.
    static func isSettled(computedAt: Int64, dayEndExclusive: Int64) -> Bool {
        computedAt >= dayEndExclusive + settleAfterMs
    }

    /// What a day past the pedometer's week is settled on, given what was
    /// counted (nil when nothing was) and what Apple Health's record of this
    /// iPhone holds (nil when it could not be read).
    enum AgedDay: Equatable {
        /// Leave it as it is, and ask again later.
        case keep
        /// What was counted stands; it never changes again.
        case settle
        /// Apple Health holds more of the day: take its count.
        case replace
    }

    static func agedDay(counted: Int?, health: Int?) -> AgedDay {
        // A read that failed - a locked phone, no grant - decides nothing.
        guard let health else { return .keep }
        if let counted, counted >= health {
            // Apple Health answers a refused read with no data, so a zero
            // settles nothing.
            return health > 0 ? .settle : .keep
        }
        return health > 0 ? .replace : .keep
    }
}

/// A day's bounds that hold when the time zone changes.
///
/// This phone's count is read back from the pedometer's history by instant,
/// so a day is the stretch between two midnights - of the zone the phone is
/// in when the day is counted. In another zone those midnights fall
/// elsewhere: next to a day settled before the move, the hours between its
/// end and the new midnight were counted in two days (travelling east) or in
/// none (west). Android has no such seam: it files each step under the date
/// it was taken on.
///
/// So a change of zone keeps, for every day that had begun, the start it
/// had; and a day ends where the next one starts. No instant is in two
/// days, none in no day. Only this phone's own count uses it: Apple Health's
/// sources are read by the calendar day, as Android reads Health Connect.
enum DayBounds {
    /// Starts are kept this many days back: past the pedometer's week.
    static let keptDays = 9

    /// Where [date] starts: where it was kept, else its midnight in
    /// [clock]'s zone - and not before the day before it, when that was kept.
    static func start(_ date: String, kept: [String: Int64], clock: DayClock) -> Int64 {
        if let start = kept[date] { return start }
        let midnight = clock.startOfDayMs(date)
        guard let before = kept[clock.minusDays(date, 1)] else { return midnight }
        return max(midnight, before)
    }

    /// Where [date] ends: where the next day starts.
    static func end(_ date: String, kept: [String: Int64], clock: DayClock) -> Int64 {
        max(start(date, kept: kept, clock: clock), start(clock.adding(1, to: date), kept: kept, clock: clock))
    }

    /// [kept], with the start of every day up to the one [now] falls in as
    /// [old] - the clock of the zone being left - has them. A start already
    /// kept stands.
    static func keeping(_ kept: [String: Int64], old: DayClock, now: Int64) -> [String: Int64] {
        var out = kept
        let today = old.key(ms: now)
        // Oldest first: a day's start leans on the day before it.
        for back in stride(from: keptDays - 1, through: 0, by: -1) {
            let date = old.minusDays(today, back)
            if out[date] == nil { out[date] = start(date, kept: out, clock: old) }
        }
        return out
    }

    /// Without the starts of days too old to be counted again.
    static func pruned(_ kept: [String: Int64], today: String, clock: DayClock) -> [String: Int64] {
        let first = clock.minusDays(today, keptDays)
        return kept.filter { $0.key >= first }
    }
}

/// The Health app's way of not losing a walk: where the phone and a watch
/// both counted, the larger of the two; where only one did, that one. Done
/// per local hour, never summing the same hour twice.
///
/// Android's resolver picks one origin for the whole day, so a morning
/// walked with only the watch and an evening with only the phone loses one
/// of them. On iOS the `auto` policy (with nothing pinned) also merges this
/// phone with every trusted wearable hour by hour, and takes the merge when
/// it is larger. Each source's own figures are untouched, for a server.
enum HourMerge {
    /// This phone's counted steps by local clock hour, fitted to [total] -
    /// its count after the gate and, under exclude mode, the flagged steps.
    ///
    /// @param currentHour today's hour now. A total ahead of the minutes is
    ///   steps taken since they were last counted - now, not in the morning:
    ///   spread over the day's earlier hours, they would be counted again
    ///   wherever a watch saw the same walk this hour.
    static func phoneHours(_ minutes: [MinuteSample], total: Int, clock: DayClock, currentHour: Int? = nil) -> [Int] {
        var hours = [Int](repeating: 0, count: 24)
        for m in minutes { hours[clock.hour(ofMs: m.minuteStart)] += m.totalSteps }
        let counted = hours.reduce(0, +)
        if counted == total { return hours }
        if total > counted, let hour = currentHour, (0..<24).contains(hour) {
            hours[hour] += total - counted
            return hours
        }
        return DayCounting.fit(max(0, total), hours) ?? hours
    }

    static func apply(
        _ resolution: StepSourceResolver.Resolution,
        device: DayTotals,
        phoneHours: [Int],
        sources: [StepSource],
        trust: WearableTrust,
        allowlist: Set<String>,
        catalog: SourceCatalog,
        ignoreManualEntries: Bool,
        metrics: MetricsCalculator
    ) -> StepSourceResolver.Resolution {
        guard phoneHours.count == 24 else { return resolution }
        let wearables = sources.filter { source in
            !source.isSelf
                && StepSourceTrust.isTrustedWearable(source, trust: trust, allowlist: allowlist, catalog: catalog)
                && source.hourlySteps.count == 24 && !source.hourlySteps.contains { $0 < 0 }
                // A typed-in number never rides along when it is to be left out.
                && !(ignoreManualEntries && source.manualSteps > 0)
        }
        guard !wearables.isEmpty else { return resolution }
        var total = 0
        for hour in 0..<24 {
            total += max(phoneHours[hour], wearables.map { $0.hourlySteps[hour] }.max() ?? 0)
        }
        guard total > resolution.totals.steps else { return resolution }
        let lead = wearables.reduce(wearables[0]) { $1.steps > $0.steps ? $1 : $0 }
        return StepSourceResolver.Resolution(
            totals: DayTotals(date: device.date, steps: total, distance: metrics.distance(total),
                              calories: metrics.calories(total), synced: device.synced,
                              syncedRemote: device.syncedRemote, recoveredSteps: device.recoveredSteps),
            kind: lead.kind, sourcePackage: lead.packageName, sourceName: lead.appName,
            deviceSteps: device.steps, externalSteps: lead.steps, usedExternal: true,
            merged: true, baselineSteps: total - device.steps,
            manualStepsExcluded: resolution.manualStepsExcluded,
            suspectStepsExcluded: resolution.suspectStepsExcluded,
            distanceSource: DistanceSource.derived)
    }
}
