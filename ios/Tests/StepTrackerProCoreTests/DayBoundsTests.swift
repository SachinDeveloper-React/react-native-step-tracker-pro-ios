import XCTest
@testable import StepTrackerProCore

/// A day's bounds across a change of time zone - every instant in exactly
/// one day - and a `resetToday()` as Apple Health's sources see it.
final class DayBoundsTests: XCTestCase {
    let utc = DayClock(timeZone: TimeZone(identifier: "UTC")!)
    let h: Int64 = 3_600_000
    let d = "2026-09-14"

    func zone(_ hours: Int) -> DayClock { DayClock(timeZone: TimeZone(secondsFromGMT: hours * 3600)!) }

    func testWithNothingKeptADayRunsMidnightToMidnight() {
        XCTAssertEqual(DayBounds.start(d, kept: [:], clock: utc), utc.startOfDayMs(d))
        XCTAssertEqual(DayBounds.end(d, kept: [:], clock: utc), utc.endOfDayExclusiveMs(d))
    }

    /// Los Angeles to New York at 14:00. Counted midnight to midnight in the
    /// new zone, today began three hours before yesterday - settled in Los
    /// Angeles - ended: 21:00 to midnight there was counted in both.
    func testTravellingEastCountsNoHourTwice() {
        let la = zone(-7), ny = zone(-4)
        let now = la.startOfDayMs(d) + 14 * h
        let kept = DayBounds.keeping([:], old: la, now: now)
        // Today keeps the start it had in Los Angeles, three hours into New York's day.
        XCTAssertEqual(DayBounds.start(d, kept: kept, clock: ny), la.startOfDayMs(d))
        XCTAssertEqual(DayBounds.start(d, kept: kept, clock: ny), ny.startOfDayMs(d) + 3 * h)
        // It ends at New York's midnight, and yesterday is as it was counted.
        XCTAssertEqual(DayBounds.end(d, kept: kept, clock: ny), ny.endOfDayExclusiveMs(d))
        let yesterday = ny.minusDays(d, 1)
        XCTAssertEqual(DayBounds.start(yesterday, kept: kept, clock: ny), la.startOfDayMs(yesterday))
        XCTAssertEqual(DayBounds.end(yesterday, kept: kept, clock: ny), DayBounds.start(d, kept: kept, clock: ny))
    }

    /// New York to Los Angeles at 20:00. Counted midnight to midnight in the
    /// new zone, today began three hours after yesterday ended: what was
    /// walked in between was in no day.
    func testTravellingWestLeavesNoHourOut() {
        let ny = zone(-4), la = zone(-7)
        let now = ny.startOfDayMs(d) + 20 * h
        let kept = DayBounds.keeping([:], old: ny, now: now)
        XCTAssertEqual(DayBounds.start(d, kept: kept, clock: la), ny.startOfDayMs(d))
        XCTAssertEqual(DayBounds.start(d, kept: kept, clock: la), la.startOfDayMs(d) - 3 * h)
        XCTAssertEqual(DayBounds.end(d, kept: kept, clock: la), la.endOfDayExclusiveMs(d))
    }

    /// Fourteen hours east, into tomorrow: the day that was today ends where
    /// the new today begins.
    func testADateThatJumpsAheadSplitsTheDayWithoutOverlap() {
        let west = zone(0), east = zone(14)
        let now = west.startOfDayMs(d) + 20 * h
        let kept = DayBounds.keeping([:], old: west, now: now)
        let next = east.adding(1, to: d)
        XCTAssertEqual(east.key(ms: now), next)
        XCTAssertEqual(DayBounds.start(d, kept: kept, clock: east), west.startOfDayMs(d))
        XCTAssertEqual(DayBounds.end(d, kept: kept, clock: east), east.startOfDayMs(next))
        XCTAssertEqual(DayBounds.start(next, kept: kept, clock: east), east.startOfDayMs(next))
        XCTAssertEqual(east.startOfDayMs(next), west.startOfDayMs(d) + 10 * h)
    }

    /// Fourteen hours west, back into yesterday: the day that had closed
    /// stays closed, and what is walked now belongs to the day after it.
    func testADateThatFallsBackKeepsTheClosedDayAndLosesNothing() {
        let east = zone(14), west = zone(0)
        let next = east.adding(1, to: d)
        let now = east.startOfDayMs(next) + 10 * h
        let kept = DayBounds.keeping([:], old: east, now: now)
        XCTAssertEqual(west.key(ms: now), d)
        XCTAssertEqual(DayBounds.start(d, kept: kept, clock: west), east.startOfDayMs(d))
        XCTAssertEqual(DayBounds.end(d, kept: kept, clock: west), east.startOfDayMs(next))
        XCTAssertEqual(DayBounds.start(next, kept: kept, clock: west), east.startOfDayMs(next))
        XCTAssertEqual(DayBounds.end(next, kept: kept, clock: west), west.endOfDayExclusiveMs(next))
    }

    func testAStartAlreadyKeptStandsAndOldOnesGo() {
        let la = zone(-7), ny = zone(-4)
        let now = la.startOfDayMs(d) + 14 * h
        let once = DayBounds.keeping([:], old: la, now: now)
        XCTAssertEqual(once.count, DayBounds.keptDays)
        // Changing zone again the same day moves nothing.
        XCTAssertEqual(DayBounds.keeping(once, old: ny, now: now + h), once)
        XCTAssertEqual(DayBounds.pruned(once, today: d, clock: la), once)
        let later = la.adding(DayBounds.keptDays + 1, to: d)
        XCTAssertTrue(DayBounds.pruned(once, today: later, clock: la).isEmpty)
    }

    /// `resetToday()` starts this phone's count over. Its own samples in
    /// Apple Health are that same count: left whole, they led it by all that
    /// was walked before the reset and were put back on top of it.
    func testAResetStartsAnIPhonesOwnSamplesOverButNotAWatchs() {
        let t0 = utc.startOfDayMs(d)
        func sample(_ id: String, _ product: String, _ hour: Int64, _ steps: Double) -> HealthSample {
            HealthSample(uuid: id + String(hour), kind: .steps, startMs: t0 + hour * h, endMs: t0 + hour * h + 600_000,
                         value: steps, bundleId: id, sourceName: id, productType: product)
        }
        let samples = [sample("com.apple.health.P", "iPhone15,2", 9, 3_000), sample("com.apple.health.P", "iPhone15,2", 16, 400),
                       sample("com.apple.health.W", "Watch6,1", 9, 3_100)]
        var options = HealthSources.Options(dayStartMs: t0, dayEndMs: utc.endOfDayExclusiveMs(d))
        XCTAssertEqual(HealthSources.build(samples, options, clock: utc).first { $0.packageName == "com.apple.health.P" }?.steps, 3_400)
        options.phoneFloorMs = t0 + 15 * h
        let sources = HealthSources.build(samples, options, clock: utc)
        XCTAssertEqual(sources.first { $0.packageName == "com.apple.health.P" }?.steps, 400)
        XCTAssertEqual(sources.first { $0.packageName == "com.apple.health.W" }?.steps, 3_100)
    }
}
