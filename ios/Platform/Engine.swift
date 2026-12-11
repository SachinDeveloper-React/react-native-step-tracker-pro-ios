import CoreMotion
import Foundation
import HealthKit

/// Owns every piece of state, on one serial queue. HealthKit and CoreMotion
/// callbacks hop onto it; nothing on it waits for the main thread except
/// short UIKit reads, and the main thread never waits for it.
final class Engine {
    static let shared = Engine()

    let queue = DispatchQueue(label: "com.steptrackerpro.ios.engine", qos: .userInitiated)
    let motion = MotionSource()
    let health = HealthSource()
    private(set) var store: Store!
    var state = EngineState()
    var config = StepTrackerConfig()
    var events: [IntegrityEvent] = []
    var emitter: ((String, JSON) -> Void)?
    var emitterOwner: ObjectIdentifier?
    /// Uptime of the last weekly/monthly goal check: once a minute is plenty.
    var lastPeriodGoalCheck: Int64 = -1_000_000
    /// What needs the engine started waits here while it cannot start yet.
    private lazy var gate = StartGate(queue: queue, start: { [unowned self] in self.start() },
                                      whenReady: Lifecycle.whenUnlocked)

    /// The pedometer's settled hours of today and yesterday, also on disk:
    /// a wake in a new process does not count the day again minute by minute.
    var hourCache = HourCache(bootTimeMs: 0)
    // Caches, in memory only.
    var lastFull: (date: String, at: Int64, record: DayRecord)?
    var sourceCache: [String: (at: Int64, list: [StepSource])] = [:]
    /// Days whose cached sources are totals alone - a long range of stats.
    /// They serve that range and are dropped with it: a day read after it
    /// wants its samples, which carry the hours the watch merge goes by.
    var totalsOnlySources = Set<String>()
    var grantCache: (at: Int64, value: Grants)?
    var charging = false
    /// What an Apple device's samples said it was, for sources known only by totals.
    var learnedKinds: [String: StepSourceKind] = [:]
    var currentActivity: ActivitySample?
    var lastEventUptime: Int64 = -1_000_000
    var trailingQueued = false
    var liveDate: String?
    /// `kern.boottime` at the last look, this run: a clock edit moves it.
    var clockBaselineMs: Int64 = 0
    var midnightTimer: DispatchSourceTimer?
    /// Runs while the phone is plugged in: see `onBatteryChanged`.
    var chargerTimer: DispatchSourceTimer?
    var lastStatusFingerprint: String?

    struct Grants: Equatable {
        /// The sheet was answered.
        var requested: Bool
        var steps: Bool
        var distance: Bool
        /// iOS 27+: the user granted only a recent window of history; steps
        /// before this instant cannot be read. Nil for full access - which
        /// HealthKit does not tell apart from a refusal.
        var stepsReadableFrom: Int64? = nil
    }

    var clock: DayClock { DayClock() }
    var metrics: MetricsCalculator { MetricsCalculator(config: config) }
    var nowMs: Int64 { DeviceInfo.nowMs() }
    var uptimeMs: Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }

    // ---- start-up --------------------------------------------------------------------------

    static let installMarker = "com.steptrackerpro.ios.installed"

    /// On the queue, before anything else touches state. False while this
    /// package's files are there but cannot be read - a launch before the
    /// first unlock after a reboot, for a VoIP push or a location event -
    /// and the engine then starts at the unlock (`StartGate`).
    @discardableResult
    func bootIfNeeded() -> Bool { gate.startIfNeeded() }

    /// Runs [work] on a started engine: at once, or - before the first
    /// unlock after a reboot - once it has started after it, in the order
    /// asked.
    func afterBoot(_ work: @escaping () -> Void) { gate.afterStart(work) }

    /// Reads what was kept and starts. False, with nothing done, while it is
    /// there but cannot be read: an engine started on a blank state would
    /// save it over everything kept as soon as the phone unlocked.
    private func start() -> Bool {
        if store == nil { store = Store() }
        let kept: EngineState?
        do {
            kept = try store.loadState()
        } catch {
            guard DeviceInfo.protectedDataAvailable else { return false }
            // Unreadable on an unlocked phone: not protection, and not coming back.
            kept = nil
        }
        // Keychain items survive an uninstall; this package's files and
        // defaults do not. A missing marker with no state file is a fresh
        // install: what an earlier install left in the Keychain goes. Not
        // judged before the first unlock, when the defaults cannot be read.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Engine.installMarker) && !store.stateExists && DeviceInfo.protectedDataAvailable {
            Attestation.wipeLeftovers()
        }
        if DeviceInfo.protectedDataAvailable || store.stateExists { defaults.set(true, forKey: Engine.installMarker) }

        state = kept ?? EngineState()
        hourCache = store.loadHourCache() ?? HourCache(bootTimeMs: DeviceInfo.bootTimeMs)
        if let stored = store.loadConfig() { config = StepTrackerConfig.fromStore(stored) }
        config.remoteSyncHeaders = Attestation.loadHeaders()
        events = store.events()
        if state.lastTimeZone == nil { state.lastTimeZone = TimeZone.current.identifier }
        if state.lastDate == nil { state.lastDate = clock.today() }
        saveState()
        Lifecycle.install(self)
        return true
    }

    func saveState() { store.saveState(state) }

    func emit(_ name: String, _ payload: JSON) {
        emitter?(name, payload)
    }

    // ---- integrity events ---------------------------------------------------------------------

    func log(_ type: String, _ detail: JSON = .object([]), force: Bool = false) {
        guard force || config.fraudDetectionEnabled else { return }
        events.append(IntegrityEvent(at: nowMs, type: type, detail: detail))
        let cutoff = clock.startOfDayMs(clock.minusDays(clock.today(), config.historyRetentionDays))
        events.removeAll { $0.at < cutoff }
        store.saveEvents(events)
    }

    func events(from: Int64, to: Int64) -> [IntegrityEvent] { events.filter { $0.at >= from && $0.at <= to } }

    // ---- counting ----------------------------------------------------------------------------------

    /// A day too old for retention, or before `clearHistory()`, is gone.
    func isGone(_ date: String) -> Bool {
        let today = clock.today()
        if let cleared = state.clearedBefore, date < cleared { return true }
        return date < clock.minusDays(today, config.historyRetentionDays)
    }

    /// The stretches of [date] this phone counted: tracking spans, cut by
    /// countFrom and by a `resetToday()`.
    func countingWindows(_ date: String, until: Int64) -> [(Int64, Int64)] {
        var floor = dayStartMs(date)
        if state.countFromAt > 0 { floor = max(floor, state.countFromAt) }
        if let reset = state.resetAt[date] { floor = max(floor, reset) }
        return TrackingSpans.windows(state.spans, from: floor, to: min(dayEndMs(date), until))
    }

    /// Where [date] starts as this phone counts it: its midnight, unless the
    /// time zone changed under it - then where it began in the zone it began
    /// in, so that no hour is counted in two days or in none (`DayBounds`).
    func dayStartMs(_ date: String) -> Int64 {
        state.dayStarts.isEmpty ? clock.startOfDayMs(date) : DayBounds.start(date, kept: state.dayStarts, clock: clock)
    }

    /// Where [date] ends as this phone counts it: where the next day starts.
    func dayEndMs(_ date: String) -> Int64 {
        state.dayStarts.isEmpty ? clock.endOfDayExclusiveMs(date) : DayBounds.end(date, kept: state.dayStarts, clock: clock)
    }

    /// Where today's coverage began, when not at midnight: the first
    /// `startTracking()` on the install day, a countFrom.
    func coverageStart(_ date: String) -> Int64 {
        let c = clock
        let start = c.startOfDayMs(date)
        var coverage = start
        if state.firstStartAt > 0 && c.key(ms: state.firstStartAt) == date { coverage = max(coverage, state.firstStartAt) }
        if state.countFromAt > 0 && c.key(ms: state.countFromAt) == date { coverage = max(coverage, state.countFromAt) }
        // Not a resetToday(): as on Android, a day started over is covered
        // from its start. What a source counted before coverage began is
        // added to this phone's count - and after a reset that put back
        // everything the reset had just taken out.
        return coverage > start ? coverage : 0
    }

    static let pedometerDays = 7

    func emptyRecord(_ date: String) -> DayRecord {
        DayRecord(date: date, deviceSteps: 0, gatedSteps: 0, minutes: [], sensor: "pedometer", computedAt: nowMs, final: false)
    }

    /// This phone's own count for [date]: a closed day as first computed
    /// after it closed, an open one recomputed from the pedometer, an old
    /// one never computed from Apple Health's record of this iPhone.
    func deviceDay(_ date: String, quick: Bool = false) -> DayRecord {
        let c = clock
        let now = nowMs
        let today = c.today()
        if date > today || isGone(date) { return emptyRecord(date) }
        let stored = store.day(date)
        // Final only while the day is over by this clock too. One settled
        // while the clock ran ahead - set forward a day and back again -
        // would otherwise be served as it stood for the rest of the day:
        // today's count frozen until midnight. It is counted again.
        if let stored, stored.final, DayPolicy.isSettled(computedAt: now, dayEndExclusive: dayEndMs(date)) { return stored }
        let reach = c.startOfDayMs(c.minusDays(today, Engine.pedometerDays - 1))
        let dayStart = c.startOfDayMs(date)
        if dayStart >= reach && motion.pedometerAvailable && motion.authorized {
            if quick, date == today, let last = lastFull, last.date == date, now - last.at < 60_000 {
                return quickToday(last.record)
            }
            if let record = pedometerDay(date, previous: stored) {
                return record
            }
            return stored ?? emptyRecord(date)
        }
        // Past the pedometer's week: what was counted then, unless Apple
        // Health holds more of the day - a day last computed at 6 pm and
        // never again must not keep its 6 pm count.
        if dayStart < reach { return healthFallbackDay(date, stored: stored) ?? emptyRecord(date) }
        return stored ?? emptyRecord(date)
    }

    /// The last full count with a fresh total: the minutes and the gate's
    /// verdict from up to a minute ago, the total as of now.
    private func quickToday(_ last: DayRecord) -> DayRecord {
        let windows = countingWindows(last.date, until: nowMs)
        let totals = motion.steps(windows)
        guard !totals.contains(where: { $0 == nil }) else { return last }
        var record = last
        record.deviceSteps = totals.reduce(0) { $0 + ($1 ?? 0) }
        // New steps since the full count are not in a minute yet; they are
        // in the count, and the next full count places them.
        return record
    }

    func pedometerDay(_ date: String, previous: DayRecord?) -> DayRecord? {
        // The charger, looked at again before its spans tag the minutes.
        watchCharger()
        let c = clock
        let now = nowMs
        let dayEnd = dayEndMs(date)
        let windows = countingWindows(date, until: now)
        let totals = motion.steps(windows)
        if totals.contains(where: { $0 == nil }) { return nil }
        // Hours settled before a reboot or a clock edit are not trusted after it.
        hourCache.check(bootTimeMs: DeviceInfo.bootTimeMs)
        let counted = hourCache.count(windows: windows, totals: totals.map { $0 ?? 0 }, clock: c, now: now,
                                      keepAfter: hourCacheFloor, query: { self.motion.steps($0) })
        saveHourCache()
        guard let counts = counted else { return nil }
        let count = DayCounting.build(windows: counts, activity: activityFor(date, counts: counts, until: min(dayEnd, now)),
                                      charging: chargingSpans(until: now),
                                      activityTags: config.fraudDetectionEnabled && config.fraudActivityRecognition)
        var record = DayRecord(date: date, deviceSteps: count.deviceSteps, gatedSteps: count.gatedSteps, minutes: count.minutes,
                               sensor: "pedometer", computedAt: now,
                               final: DayPolicy.isSettled(computedAt: now, dayEndExclusive: dayEnd))
        // A settled day was a whole one. A recount that finds fewer steps is
        // a partial one - the clock set back into that day - and never
        // replaces it.
        if let previous, previous.final, record.deviceSteps < previous.deviceSteps { return previous }
        record.sourcesJSON = previous?.sourcesJSON
        evaluate(&record)
        // Not a day tracking never ran on and nothing is kept of - one from
        // before the app was first started: it would be kept as a day of
        // zero steps, and listed by getHistory() as if it had been counted.
        if !isGone(date), !(windows.isEmpty && previous == nil) { store.saveDay(record) }
        if date == c.today() { lastFull = (date, now, record) }
        return record
    }

    /// Where the kept hours begin: yesterday, the oldest day still counted
    /// from the pedometer until it settles.
    var hourCacheFloor: Int64 { clock.startOfDayMs(clock.minusDays(clock.today(), 1)) }

    /// Writes the settled hours, when they changed.
    func saveHourCache() {
        hourCache.prune(endingBy: hourCacheFloor)
        guard hourCache.unsaved else { return }
        store.saveHourCache(hourCache)
        hourCache.markSaved()
    }

    /// The motion coprocessor's verdict per minute with steps, when the gate
    /// or the integrity tags want it.
    private func activityFor(_ date: String, counts: [WindowCount], until: Int64) -> [Int64: MinuteActivity] {
        guard config.wantsActivity, motion.activityAvailable, motion.authorized else { return [:] }
        var minutes: [Int64] = []
        for w in counts {
            for h in w.hours where h.total > 0 {
                minutes += h.minutes.filter { $0.total > 0 }.map { DayClock.minuteOf($0.startMs) }
            }
        }
        guard !minutes.isEmpty else { return [:] }
        let from = dayStartMs(date) - ActivityGate.vehicleMaxMs
        guard let acts = motion.activities(from: from, to: until) else { return [:] }
        if date == clock.today() { noteActivity(acts.last(where: { $0.informative })) }
        return ActivityGate.classify(minutes: minutes, activities: acts, untilMs: until, gateEnabled: config.motionGateEnabled)
    }

    func noteActivity(_ latest: ActivitySample?) {
        let previous = currentActivity?.state ?? .unknown
        currentActivity = latest
        let now = latest?.state ?? .unknown
        if now != previous && config.fraudActivityRecognition {
            log(IntegrityEvent.activityChanged, .object([("activity", .string(now.rawValue))]))
        }
    }

    /// The stretches the package saw the phone plugged in. An open span
    /// reaches as far as a running process last saw the charger in
    /// (`watchCharger`), never up to now on its own: left open by a process
    /// that was killed, or one suspended overnight on the charger, it would
    /// tag every step since as taken while charging - and `charging` is a
    /// strong flag.
    func chargingSpans(until: Int64) -> [(Int64, Int64)] {
        state.chargingSpans.compactMap { pair in
            guard pair.count == 2 else { return nil }
            return (pair[0], pair[1] == 0 ? min(until, max(pair[0], state.chargingSeenAt)) : pair[1])
        }
    }

    /// A day older than the pedometer remembers, not settled: this iPhone's
    /// own samples in Apple Health, untagged, when they hold more steps than
    /// were counted. Never settles on a read that may have been refused -
    /// Apple Health returns no data for a refused read, not an error - so a
    /// zero, or a read that failed, leaves the day to be asked again.
    func healthFallbackDay(_ date: String, stored: DayRecord?) -> DayRecord? {
        let windows = countingWindows(date, until: nowMs)
        guard !windows.isEmpty else {
            if let stored { return stored }
            // Nothing to count, and nothing to keep: see pedometerDay().
            var record = emptyRecord(date)
            record.final = true
            return record
        }
        let g = grants()
        if let limit = g.stepsReadableFrom, limit > dayStartMs(date) { return stored }
        guard health.available, HealthSource.missingDeclaration == nil, g.steps,
              case let .success(samples) = health.samples(.steps, from: dayStartMs(date), to: dayEndMs(date)) else {
            return stored
        }
        let count = DayCounting.fromHealthMinutes(HealthSources.iPhoneMinutes(samples, windows: windows, thisPhone: state.thisPhoneBundle))
        switch DayPolicy.agedDay(counted: stored?.deviceSteps, health: count.deviceSteps) {
        case .keep:
            return stored
        case .settle:
            guard var settled = stored else { return nil }
            settled.final = true
            store.saveDay(settled)
            return settled
        case .replace:
            break
        }
        var record = DayRecord(date: date, deviceSteps: count.deviceSteps, gatedSteps: 0, minutes: count.minutes,
                               sensor: "healthkit", computedAt: nowMs, final: true)
        evaluate(&record)
        store.saveDay(record)
        log(IntegrityEvent.sensorChanged, .object([("from", .string("pedometer")), ("to", .string("healthkit")), ("date", .string(date))]))
        return record
    }

    /// Judges the day, stores the verdict, and announces flags not seen before.
    func evaluate(_ record: inout DayRecord) {
        guard config.fraudDetectionEnabled else {
            record.flagsJSON = nil
            record.flaggedSteps = 0
            record.evaluatedAt = 0
            return
        }
        let c = clock
        let rules = config.integrityRules()
        // iOS history is averaged: the iPhone keeps steps in 6-10 minute records.
        let evaluation = FraudDetector.evaluate(record.minutes, windows: [], rules: rules, clock: c, resolution: .averaged)
        var flags = evaluation.flags
        if let volume = FraudDetector.dailyVolumeFlag(flaggedSteps: evaluation.flaggedSteps, deviceSteps: record.deviceSteps, rules: rules,
                                                      dayStart: c.startOfDayMs(record.date), dayEnd: c.endOfDayExclusiveMs(record.date)) {
            flags.append(volume)
        }
        record.flagsJSON = JSON.array(flags.map { $0.json() }).serialized()
        record.flaggedSteps = evaluation.flaggedSteps
        record.evaluatedAt = nowMs
        let known = Set(state.reportedFlags[record.date] ?? [])
        let fresh = flags.filter { !known.contains($0.key) }
        guard !fresh.isEmpty else { return }
        state.reportedFlags[record.date] = Array(known.union(fresh.map(\.key))).sorted()
        let keep = clock.minusDays(clock.today(), Engine.pedometerDays + 1)
        state.reportedFlags = state.reportedFlags.filter { $0.key >= keep }
        saveState()
        emit("suspiciousActivity", .object([
            ("date", .string(record.date)),
            ("flags", .array(fresh.map { $0.json() })),
            ("deviceSteps", .int(record.deviceSteps)),
            ("suspectSteps", .int(FraudDetector.suspectSteps(flaggedSteps: record.flaggedSteps, deviceSteps: record.deviceSteps, rules: rules))),
            ("mode", .string(config.fraudMode)),
        ]))
    }

    // ---- integrity arithmetic ------------------------------------------------------------------

    func suspect(_ record: DayRecord) -> Int {
        guard config.fraudDetectionEnabled else { return 0 }
        return FraudDetector.suspectSteps(flaggedSteps: record.flaggedSteps, deviceSteps: record.deviceSteps, rules: config.integrityRules())
    }

    /// Android's `adjusted`: the gate's steps always out, flagged ones under exclude.
    func adjusted(_ day: DayTotals, suspect: Int, excluded: Int) -> DayTotals {
        let gated = min(max(day.gatedSteps, 0), day.steps)
        let out = min(max(excluded, 0) + gated, day.steps)
        var copy = day
        copy.suspectSteps = suspect
        guard out > 0 else { return copy }
        let kept = day.steps - out
        copy.steps = kept
        copy.distance = metrics.distance(kept)
        copy.calories = metrics.calories(kept)
        copy.recoveredSteps = min(day.recoveredSteps, kept)
        copy.gatedSteps = gated
        return copy
    }

    func rawTotals(_ record: DayRecord) -> DayTotals {
        metrics.totals(date: record.date, steps: record.deviceSteps, gatedSteps: record.gatedSteps)
    }

    // ---- Apple Health ---------------------------------------------------------------------------

    var readKinds: [HealthSample.Kind] { config.healthReadKinds }

    /// What Apple Health lets this app read. HealthKit never says whether a
    /// read was refused, so: the sheet must have been answered; then a
    /// type counts as granted unless this iPhone's pedometer has data for
    /// the last week while Apple Health returns none from any source -
    /// which is what a refused read looks like.
    func grants(fresh: Bool = false) -> Grants {
        if !fresh, let cached = grantCache, nowMs - cached.at < 5 * 60_000 { return cached.value }
        var value = Grants(requested: false, steps: false, distance: false)
        if health.available, HealthSource.missingDeclaration == nil, health.requestStatus(readKinds) == .unnecessary {
            value.requested = true
            let recent = motion.authorized ? motion.recentTotals() : nil
            value.steps = !(health.hasRecentSample(.steps) == false && (recent?.steps ?? 0) > 0)
            // A limited grant is the one state HealthKit names: steps are readable, from then on.
            if let limit = health.earliestReadable(.steps) {
                value.steps = true
                value.stepsReadableFrom = DayClock.ms(limit)
            }
            if readKinds.contains(.distance) {
                value.distance = value.steps && !(health.hasRecentSample(.distance) == false && (recent?.distance ?? 0) > 0)
            }
        }
        grantCache = (nowMs, value)
        return value
    }

    var policy: StepSourcePolicy { StepSourcePolicy.from(config.stepSource) }

    var preferredSource: String? { config.preferredStepSourcePackage ?? state.preferredStepSource }

    func shouldConsultHealth() -> Bool {
        guard config.healthConnectEnabled, config.healthConnectReadEnabled, policy != .device, health.available,
              HealthSource.missingDeclaration == nil else { return false }
        return grants().steps
    }

    enum SourceMode { case cachedOnly, display, evidence }

    /// One day's Apple Health sources and how the read went.
    func sources(_ date: String, mode: SourceMode) -> (list: [StepSource], status: String) {
        guard shouldConsultHealth() else { return ([], HealthRead.notConsulted) }
        let c = clock
        let today = c.today()
        let ttl: Int64 = date == today ? 30_000 : 600_000
        if mode != .evidence, let cached = sourceCache[date], mode == .cachedOnly || nowMs - cached.at < ttl {
            return (cached.list, HealthRead.read)
        }
        if mode == .cachedOnly { return ([], HealthRead.read) }
        let start = c.startOfDayMs(date)
        let end = min(c.endOfDayExclusiveMs(date), nowMs)
        guard end > start else { return ([], HealthRead.read) }
        var samples: [HealthSample] = []
        var failure: HealthSource.ReadError?
        let g = grants()
        for kind in readKinds where kind == .steps || g.distance {
            switch health.samples(kind, from: start, to: end) {
            case let .success(list): samples += list
            case let .failure(error): failure = error
            }
            if failure != nil { break }
        }
        if let failure {
            let status: String
            if case .timedOut = failure { status = HealthRead.timedOut } else { status = HealthRead.failed }
            // A locked phone: what was read last, for a number on screen -
            // never for evidence, which says it failed.
            if mode == .display, let stored = store.day(date)?.sourcesJSON, let list = Engine.decodeSources(stored) {
                return (list, status)
            }
            return ([], status)
        }
        var options = HealthSources.Options(dayStartMs: start, dayEndMs: c.endOfDayExclusiveMs(date),
                                            coverageStartMs: date == today ? coverageStart(date) : 0,
                                            countFromMs: state.countFromAt, distanceRead: g.distance,
                                            thisPhone: state.thisPhoneBundle, phoneFloorMs: state.resetAt[date] ?? 0)
        var list = stampTrust(HealthSources.build(samples, options, clock: c))
        if state.thisPhoneBundle == nil, learnThisPhone(list, from: max(start, state.countFromAt, state.resetAt[date] ?? 0), to: end) {
            options.thisPhone = state.thisPhoneBundle
            list = stampTrust(HealthSources.build(samples, options, clock: c))
        }
        for source in list where source.isPlatform { learnedKinds[source.packageName] = source.kind }
        sourceCache[date] = (nowMs, list)
        if !isGone(date), var record = store.day(date) {
            record.sourcesJSON = JSON.array(list.map { $0.json() }).serialized()
            store.saveDay(record)
        }
        return (list, HealthRead.read)
    }

    /// Which of Apple Health's iPhone sources is this one: the one matching
    /// the pedometer's own count over the same stretch. Learned once, kept.
    func learnThisPhone(_ list: [StepSource], from: Int64, to: Int64) -> Bool {
        guard list.contains(where: { $0.isPlatform && $0.kind == .phone }), motion.authorized,
              to > from, to - from >= DayClock.hourMs, nowMs - from < Int64(Engine.pedometerDays) * 86_400_000,
              let pedometer = motion.steps(from: from, to: to),
              let found = HealthSources.identifyThisPhone(list, pedometerSteps: pedometer) else { return false }
        state.thisPhoneBundle = found
        saveState()
        return true
    }

    func stampTrust(_ list: [StepSource]) -> [StepSource] {
        StepSourceTrust.stamp(list, trust: WearableTrust.from(config.wearableTrust), allowlist: Set(config.wearableAllowlist),
                              catalog: IOSCatalog.catalog)
    }

    static func decodeSources(_ text: String) -> [StepSource]? {
        guard let array = JSON.parse(text)?.arrayValue else { return nil }
        return array.compactMap { j -> StepSource? in
            guard let pkg = j["packageName"]?.stringValue else { return nil }
            var methods: RecordingMethods?
            if let m = j["recordingMethods"], !m.isNull {
                methods = RecordingMethods(active: m["active"]?.intValue ?? 0, automatic: m["automatic"]?.intValue ?? 0,
                                           manual: m["manual"]?.intValue ?? 0, unknown: m["unknown"]?.intValue ?? 0)
            }
            return StepSource(packageName: pkg, appName: j["appName"]?.stringValue ?? pkg,
                              kind: StepSourceKind(rawValue: j["kind"]?.stringValue ?? "") ?? .unknown,
                              steps: j["steps"]?.intValue ?? 0, distance: j["distance"]?.doubleValue ?? 0, calories: 0,
                              lastRecordAt: j["lastRecordAt"]?.int64Value ?? 0, isSelf: false,
                              manualSteps: j["manualSteps"]?.intValue ?? -1, unknownMethodSteps: j["unknownMethodSteps"]?.intValue ?? -1,
                              recordingMethods: methods, trustedWearable: j["trustedWearable"]?.boolValue,
                              hourlySteps: j["hourlySteps"]?.arrayValue?.compactMap(\.intValue) ?? HourlySteps.unknown,
                              activeCalories: 0, distanceSource: j["distanceSource"]?.stringValue ?? DistanceSource.none,
                              isPlatform: j["isPlatform"]?.boolValue ?? false)
        }
    }

    // ---- resolution ----------------------------------------------------------------------------------

    func resolve(_ record: DayRecord, mode: SourceMode) -> StepSourceResolver.Resolution {
        let suspect = suspect(record)
        let excluded = config.excludeSuspect ? suspect : 0
        let device = adjusted(rawTotals(record), suspect: suspect, excluded: excluded)
        let today = record.date == clock.today()
        var resolution: StepSourceResolver.Resolution
        if !shouldConsultHealth() {
            resolution = StepSourceResolver.resolve(.device, device: device, sources: [], preferredPackage: nil, metrics: metrics)
            if policy == .auto && today { resolution = StepContinuity.apply(resolution, baseline: state.continuity, metrics: metrics) }
        } else {
            let list = sources(record.date, mode: mode).list
            resolution = StepSourceResolver.resolve(
                policy, device: device, sources: list, preferredPackage: preferredSource, metrics: metrics,
                deviceCoverageReliable: true, ignoreManualEntries: config.healthConnectIgnoreManualEntries,
                wearableTrust: WearableTrust.from(config.wearableTrust), wearableAllowlist: Set(config.wearableAllowlist),
                catalog: IOSCatalog.catalog, measuredDistance: DistanceSource.healthKit)
            if policy == .auto && preferredSource == nil {
                resolution = HourMerge.apply(
                    resolution, device: device,
                    phoneHours: HourMerge.phoneHours(record.minutes, total: device.steps, clock: clock,
                                                     currentHour: today ? clock.hour(ofMs: nowMs) : nil),
                    sources: list, trust: WearableTrust.from(config.wearableTrust),
                    allowlist: Set(config.wearableAllowlist), catalog: IOSCatalog.catalog,
                    ignoreManualEntries: config.healthConnectIgnoreManualEntries, metrics: metrics)
            }
            if policy == .auto && today {
                if mode != .cachedOnly {
                    let observed = StepContinuity.observe(state.continuity, raw: resolution, date: record.date, now: nowMs)
                    if observed != state.continuity {
                        state.continuity = observed
                        saveState()
                    }
                }
                resolution = StepContinuity.apply(resolution, baseline: state.continuity, metrics: metrics)
            }
        }
        if suspect != 0 || excluded != 0 {
            resolution.totals.suspectSteps = suspect
            resolution.suspectStepsExcluded = excluded
        }
        return resolution
    }

    /// Today's resolution, telling JS when the winner changed.
    func resolveToday(_ record: DayRecord, mode: SourceMode) -> StepSourceResolver.Resolution {
        let resolution = resolve(record, mode: mode)
        let key = resolution.sourcePackage ?? "self"
        if state.lastResolvedSource != key {
            let first = state.lastResolvedSource == nil
            state.lastResolvedSource = key
            saveState()
            if !first || resolution.usedExternal { emit("stepSourceChanged", resolution.json()) }
        }
        return resolution
    }

    // ---- what is shown ------------------------------------------------------------------------------

    var sensorName: String { motion.pedometerAvailable ? "step_counter" : "none" }

    func baseSnapshot(_ record: DayRecord) -> StepSnapshot {
        let goal = config.dailyGoal
        let steps = record.deviceSteps
        return StepSnapshot(date: record.date, steps: steps, distance: metrics.distance(steps), calories: metrics.calories(steps),
                            dailyGoal: goal, goalProgress: metrics.goalProgress(steps, goal: goal),
                            goalReached: goal > 0 && steps >= goal, state: state.trackingState, source: sensorName,
                            // Never 0: before the pedometer's first word it is now, as on Android.
                            timestamp: state.lastPedometerAt > 0 ? state.lastPedometerAt : nowMs, recoveredSteps: 0, suspectSteps: suspect(record),
                            gatedSteps: record.gatedSteps)
    }

    /// Android's `displaySnapshot`: the winner's numbers, other devices on top.
    func display(_ base: StepSnapshot, _ resolution: StepSourceResolver.Resolution) -> StepSnapshot {
        let totals = resolution.totals
        var shown = base
        if resolution.usedExternal || totals.steps != base.steps {
            shown.steps = totals.steps
            shown.distance = totals.distance
            shown.calories = totals.calories
            shown.goalProgress = metrics.goalProgress(totals.steps, goal: base.dailyGoal)
            shown.goalReached = base.dailyGoal > 0 && totals.steps >= base.dailyGoal
        }
        shown.suspectSteps = totals.suspectSteps
        let other = state.otherDevices[base.date] ?? 0
        guard other > 0 else { return shown }
        let steps = shown.steps + other
        shown.steps = steps
        shown.distance += metrics.distance(other)
        shown.calories += metrics.calories(other)
        shown.goalProgress = metrics.goalProgress(steps, goal: base.dailyGoal)
        shown.goalReached = base.dailyGoal > 0 && steps >= base.dailyGoal
        shown.otherDevicesSteps = other
        return shown
    }

    /// Today as JS sees it.
    func todayJSON(mode: SourceMode, quick: Bool = true) -> JSON {
        let record = deviceDay(clock.today(), quick: quick)
        let resolution = mode == .cachedOnly ? resolve(record, mode: mode) : resolveToday(record, mode: mode)
        let shown = display(baseSnapshot(record), resolution)
        followGoals(shown)
        return shown.json(stepSource: resolution.json())
    }

    func followGoals(_ shown: StepSnapshot) {
        var goals = GoalRules(values: state.goals)
        var changed = false
        let percent = metrics.goalPercent(shown.steps, goal: config.dailyGoal)
        if goals.progressBucketChanged(GoalRules.daily, percent: percent) {
            changed = true
            emit("goalProgressChanged", .object([
                ("type", .string(GoalRules.daily)), ("goal", .int(config.dailyGoal)), ("steps", .int(shown.steps)),
                ("progress", .double(Rounding.round(shown.goalProgress, 4))), ("date", .string(shown.date)),
            ]))
        }
        if let reached = goals.check(GoalRules.daily, periodKey: shown.date, steps: shown.steps, goal: config.dailyGoal) {
            changed = true
            emitGoal(reached, date: shown.date)
        }
        let c = clock
        // Summing the week and the month reads every stored day in them; the
        // hot path runs every few hundred ms while walking, so at most once a
        // minute - Android checks only when it commits.
        let checkPeriods = uptimeMs - lastPeriodGoalCheck >= 60_000
        if checkPeriods { lastPeriodGoalCheck = uptimeMs }
        for (type, window, goal) in [(GoalRules.weekly, c.calendarWeek(), config.weeklyGoal),
                                     (GoalRules.monthly, c.calendarMonth(), config.monthlyGoal)] where checkPeriods && goal > 0 {
            if goals.alreadyFired(type, periodKey: window.0) { continue }
            var sum = shown.steps - shown.otherDevicesSteps
            for date in c.range(window.0, window.1) where date < shown.date {
                if let stored = store.day(date) { sum += max(0, stored.deviceSteps - stored.gatedSteps) }
            }
            if let reached = goals.check(type, periodKey: window.0, steps: sum, goal: goal) {
                changed = true
                emitGoal(reached, date: shown.date)
            }
        }
        if changed {
            state.goals = goals.values
            saveState()
        }
    }

    private func emitGoal(_ reached: GoalRules.Reached, date: String) {
        emit("goalReached", .object([
            ("type", .string(reached.type)), ("goal", .int(reached.goal)), ("steps", .int(reached.steps)),
            ("date", .string(date)), ("timestamp", .int(nowMs)),
        ]))
    }

    /// Emits `stepsChanged`, throttled by `eventThrottleMs`, with a trailing
    /// event so JS never sits on a stale count after the user stops.
    func emitSteps(force: Bool = false) {
        let now = uptimeMs
        let throttle = config.eventThrottleMs
        if force || now - lastEventUptime >= throttle {
            lastEventUptime = now
            emit("stepsChanged", todayJSON(mode: .cachedOnly))
        } else if !trailingQueued {
            trailingQueued = true
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(throttle - (now - lastEventUptime)))) { [weak self] in
                guard let self else { return }
                self.trailingQueued = false
                self.lastEventUptime = self.uptimeMs
                self.emit("stepsChanged", self.todayJSON(mode: .cachedOnly))
            }
        }
    }
}
