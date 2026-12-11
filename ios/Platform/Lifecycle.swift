import Foundation
import HealthKit
import UIKit

/// The engine's ties to the system: launch, foreground and background, the
/// clock, the charger, midnight, live pedometer updates and Apple Health's
/// background delivery.
enum Lifecycle {
    /// From the engine's boot, on its queue.
    static func install(_ engine: Engine) {
        let center = NotificationCenter.default
        let q = engine.queue
        func on(_ name: Notification.Name, _ work: @escaping (Engine) -> Void) {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in q.async { work(engine) } }
        }
        on(UIApplication.willEnterForegroundNotification) { $0.onForeground() }
        on(UIApplication.didBecomeActiveNotification) { $0.startLiveIfNeeded() }
        on(UIApplication.didEnterBackgroundNotification) { engine in
            engine.motion.stopLive()
            // About to be suspended: how far the charger was watched is kept
            // now, or a process killed while suspended would take it along.
            engine.watchCharger()
            engine.saveState()
        }
        on(UIApplication.significantTimeChangeNotification) { $0.checkDay() }
        on(.NSSystemClockDidChange) { $0.onClockChanged() }
        on(.NSSystemTimeZoneDidChange) { $0.onTimeZoneChanged() }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { engine in
            // A locked phone's reads failed; now they can run. A launch before
            // the first unlock could not read the observer settings either.
            engine.sourceCache.removeAll()
            engine.observeHealthIfGranted()
            engine.recompute(reason: "unlocked")
        }
        on(UIDevice.batteryStateDidChangeNotification) { $0.onBatteryChanged(announce: true) }
        DispatchQueue.main.async {
            UIDevice.current.isBatteryMonitoringEnabled = true
            q.async { engine.onBatteryChanged(announce: false) }
        }
        engine.scheduleMidnight()
        engine.checkClockAtBoot()
        engine.observeHealthIfGranted()
        engine.startLiveIfNeeded()
    }

    /// Calls [ready] once protected data is available - at once, when it
    /// already is. The first unlock after a reboot is what makes this
    /// package's files readable.
    static func whenUnlocked(_ ready: @escaping () -> Void) {
        // On the main thread, where UIKit posts the notification: observed
        // before the check, so no unlock goes unseen.
        DispatchQueue.main.async {
            let center = NotificationCenter.default
            var token: NSObjectProtocol?
            func done() {
                if let token { center.removeObserver(token) }
                token = nil
                ready()
            }
            token = center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                       object: nil, queue: nil) { _ in done() }
            if UIApplication.shared.isProtectedDataAvailable { done() }
        }
    }
}

extension Engine {
    // ---- the clock -----------------------------------------------------------------------------

    func checkClockAtBoot() {
        let zone = TimeZone.current.identifier
        if let previous = state.lastTimeZone, previous != zone {
            keepDayStarts(leaving: previous)
            log(IntegrityEvent.timezoneChanged, .object([("from", .string(previous)), ("to", .string(zone))]))
            state.lastTimeZone = zone
        }
        // Clock edits are measured within one run: across a reboot the boot
        // time moves as well.
        clockBaselineMs = DeviceInfo.bootTimeMs
        saveState()
        checkDay()
    }

    /// `clock_changed` with how far the clock was set. Measured by
    /// `kern.boottime`, which the kernel moves with every setting of the
    /// clock and with nothing else - not by wall clock minus uptime, which
    /// also moves with sleep: iOS's uptime stops while the phone sleeps.
    func onClockChanged() {
        let bootTime = DeviceInfo.bootTimeMs
        let jump = bootTime - clockBaselineMs
        if abs(jump) > 5_000 { log(IntegrityEvent.clockChanged, .object([("jumpMs", .int(jump))])) }
        clockBaselineMs = bootTime
        checkDay()
        scheduleMidnight()
    }

    func onTimeZoneChanged() {
        let zone = TimeZone.current.identifier
        if state.lastTimeZone != zone {
            keepDayStarts(leaving: state.lastTimeZone)
            log(IntegrityEvent.timezoneChanged, .object([("from", .optional(state.lastTimeZone)), ("to", .string(zone))]))
            state.lastTimeZone = zone
            saveState()
        }
        hourCache.removeAll()
        saveHourCache()
        lastFull = nil
        checkDay()
        scheduleMidnight()
    }

    /// The zone changed, while the app ran or since it last did: the days
    /// that had begun in the zone being left keep the start they had there.
    /// Without it the midnights move under days already counted, and the
    /// hours between the old one and the new are in two days or in none.
    func keepDayStarts(leaving previous: String?) {
        guard let previous, let zone = TimeZone(identifier: previous) else { return }
        let kept = DayBounds.keeping(state.dayStarts, old: DayClock(timeZone: zone), now: nowMs)
        state.dayStarts = DayBounds.pruned(kept, today: clock.today(), clock: clock)
    }

    func scheduleMidnight() {
        midnightTimer?.cancel()
        let c = clock
        let next = c.endOfDayExclusiveMs(c.today())
        let delay = max(1_000, next - nowMs + 1_000)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // By the wall clock: midnight is a time of day, and a deadline on the
        // uptime clock stands still while the phone sleeps.
        timer.schedule(wallDeadline: .now() + .milliseconds(Int(delay)))
        timer.setEventHandler { [weak self] in
            self?.checkDay()
            self?.scheduleMidnight()
        }
        timer.resume()
        midnightTimer = timer
    }

    /// `dayChanged` when the local date moved - midnight, a zone, a clock edit.
    func checkDay() {
        // The zone's own notification may come after this one - midnight's,
        // a clock edit's, a live update. The day that closes must not be
        // counted between the new zone's midnights before its start is kept.
        if let known = state.lastTimeZone, known != TimeZone.current.identifier { return onTimeZoneChanged() }
        let today = clock.today()
        guard let previous = state.lastDate, previous != today else {
            state.lastDate = today
            return
        }
        state.lastDate = today
        state.continuity = nil
        sourceCache.removeAll()
        lastFull = nil
        if !state.dayStarts.isEmpty { state.dayStarts = DayBounds.pruned(state.dayStarts, today: today, clock: clock) }
        // Yesterday's settled hours stay: it is counted again until it settles.
        if today > previous { hourCache.prune(endingBy: hourCacheFloor) }
        // The day that closed: its count as it stands, kept now - the first
        // computation after it closed (or the next one) makes it final.
        let closed = deviceDay(previous)
        saveState()
        emit("dayChanged", .object([
            ("previousDate", .string(previous)), ("currentDate", .string(today)), ("previousDaySteps", .int(closed.deviceSteps)),
        ]))
        startLiveIfNeeded()
    }

    // ---- foreground, charger -----------------------------------------------------------------

    func onForeground() {
        checkDay()
        grantCache = nil
        let status = healthStatus()
        let fingerprint = status.serialized()
        if let previous = state.healthFingerprint, previous != fingerprint {
            emit("healthConnectStatusChanged", status)
        }
        state.healthFingerprint = fingerprint
        saveState()
        observeHealthIfGranted()
        startLiveIfNeeded()
        recompute(reason: "foreground")
    }

    /// How late the charger may be looked at again and still be taken as
    /// plugged in all along. A process that was suspended, or is a new one,
    /// comes back later than this - and what the charger did in between,
    /// nobody saw.
    static let chargerWatchMs: Int64 = 180_000

    /// The charger was plugged in or pulled out - or the process has just
    /// started, or is looking again after a while.
    ///
    /// A span covers only time a running process watched. iOS tells a
    /// suspended app nothing: one left on the charger overnight hears of the
    /// cable being pulled when it is next opened, hours later, and one that
    /// was killed never hears. A span closed at that late moment - or never
    /// closed - tagged every step taken since as taken while charging, a
    /// strong flag: the walk to work flagged, or under `mode: 'exclude'`
    /// taken out, and with a span left open by a dead process every day
    /// after it too. So a span ends where the charger was last seen in.
    func onBatteryChanged(announce: Bool) {
        let level = DeviceInfo.onMain { UIDevice.current.batteryState }
        let plugged = level == .charging || level == .full
        let was = charging
        let now = nowMs
        let seen = state.chargingSeenAt
        // This process saw the charger in, and has looked again since, often enough.
        let watched = was && now >= seen && now - seen <= Engine.chargerWatchMs
        var openIndex: Int?
        for i in state.chargingSpans.indices where state.chargingSpans[i].count == 2 && state.chargingSpans[i][1] == 0 {
            if was && i == state.chargingSpans.count - 1 {
                openIndex = i
            } else {
                // Left open by an earlier process: it ends where that one last saw the charger.
                let start = state.chargingSpans[i][0]
                state.chargingSpans[i][1] = i == state.chargingSpans.count - 1 ? max(start, seen) : start
            }
        }
        if let openIndex {
            if plugged && watched {
                state.chargingSeenAt = now
            } else {
                state.chargingSpans[openIndex][1] = watched ? now : max(state.chargingSpans[openIndex][0], seen)
                if plugged {
                    state.chargingSpans.append([now, 0])
                    state.chargingSeenAt = now
                }
            }
        } else if plugged {
            state.chargingSpans.append([now, 0])
            state.chargingSeenAt = now
        }
        charging = plugged
        // While plugged in and running, the charger is looked at once a
        // minute, so the span is whole for as long as this process watches.
        // A suspended process's timer does not run: it comes back late, and
        // the span ends where it was last seen.
        if plugged, chargerTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(60), repeating: .seconds(60))
            timer.setEventHandler { [weak self] in
                self?.watchCharger()
                self?.saveState()
            }
            timer.resume()
            chargerTimer = timer
        } else if !plugged {
            chargerTimer?.cancel()
            chargerTimer = nil
        }
        let cutoff = clock.startOfDayMs(clock.minusDays(clock.today(), Engine.pedometerDays + 1))
        state.chargingSpans.removeAll { $0.count == 2 && $0[1] != 0 && $0[1] < cutoff }
        saveState()
        if announce && plugged != was { log(plugged ? IntegrityEvent.chargingStarted : IntegrityEvent.chargingStopped) }
    }

    /// The charger, looked at again: before every full count and on every
    /// live update - as often as steps arrive while the app runs. While it
    /// is looked at in time the open span reaches up to now; after a gap
    /// the battery is read afresh, and the span ends where it was last seen.
    func watchCharger() {
        guard charging else { return }
        let now = nowMs
        if now >= state.chargingSeenAt && now - state.chargingSeenAt <= Engine.chargerWatchMs {
            // Kept with the next save: losing it only shortens the span.
            state.chargingSeenAt = now
        } else {
            onBatteryChanged(announce: true)
        }
    }

    // ---- live updates ----------------------------------------------------------------------------

    /// While tracking runs and the app is in front, the pedometer's live
    /// updates move the number on screen. The coprocessor counts anyway.
    func startLiveIfNeeded() {
        guard state.trackingState == .running, motion.pedometerAvailable, motion.authorized, DeviceInfo.isForeground else {
            motion.stopLive()
            return
        }
        let today = clock.today()
        let from = countingWindows(today, until: nowMs).last?.0 ?? nowMs
        if motion.liveFrom == from && liveDate == today { return }
        liveDate = today
        motion.startLive(from: from, onUpdate: { [weak self] _, at in
            self?.queue.async {
                guard let self else { return }
                self.state.lastPedometerAt = max(self.state.lastPedometerAt, at)
                self.watchCharger()
                if self.clock.today() != self.liveDate { self.checkDay() }
                self.emitSteps()
                if let last = self.lastFull, self.nowMs - last.at >= 60_000 { _ = self.deviceDay(self.clock.today()) }
            }
        }, onError: { [weak self] error in
            self?.queue.async {
                self?.emit("error", .object([("code", .string("E_SENSOR_UNAVAILABLE")),
                                             ("message", .string("Pedometer updates failed: \(error.localizedDescription)"))]))
            }
        })
    }

    // ---- recomputation and background delivery ---------------------------------------------

    /// Recomputes the open days, keeps them, and tells JS what moved: today's
    /// count, a past day Apple Health filled in late, a new winner.
    func recompute(reason: String) {
        // A zone change not yet heard of: its days' starts are kept first.
        if let known = state.lastTimeZone, known != TimeZone.current.identifier { onTimeZoneChanged() }
        let c = clock
        let today = c.today()
        state.lastPedometerAt = max(state.lastPedometerAt, nowMs)
        // Today first, so the number on screen never waits for history.
        let record = deviceDay(today)
        _ = resolveToday(record, mode: .display)
        emitSteps(force: true)
        // Then the open days: any recent day not yet final.
        for offset in 1..<Engine.pedometerDays {
            let date = c.minusDays(today, offset)
            if isGone(date) { continue }
            if let stored = store.day(date), stored.final { continue }
            if countingWindows(date, until: nowMs).isEmpty && store.day(date) == nil { continue }
            _ = deviceDay(date)
        }
        checkBackfill()
        // Retention, as Android prunes on its schedule.
        _ = pruneHistory(Double(config.historyRetentionDays))
        saveState()
    }

    /// `historyBackfilled` when a past day's resolved number grew - a watch
    /// syncing late into Apple Health.
    func checkBackfill() {
        guard shouldConsultHealth() else { return }
        let c = clock
        let today = c.today()
        for offset in 1..<Engine.pedometerDays {
            let date = c.minusDays(today, offset)
            if isGone(date) { continue }
            sourceCache.removeValue(forKey: date)
            let resolved = resolve(deviceDay(date), mode: .display).totals.steps
            let previous = state.lastResolvedSteps[date]
            state.lastResolvedSteps[date] = resolved
            if let previous, resolved > previous {
                emit("historyBackfilled", .object([
                    ("date", .string(date)), ("addedSteps", .int(resolved - previous)), ("totalSteps", .int(resolved)), ("reason", .string("late")),
                ]))
            }
        }
        let keep = c.minusDays(today, Engine.pedometerDays)
        state.lastResolvedSteps = state.lastResolvedSteps.filter { $0.key >= keep }
    }

    static let observeKey = "com.steptrackerpro.ios.observeHealth"

    /// From the launch notification, on the main thread, before anything
    /// else: the observers the last run decided on, registered at once.
    /// HealthKit calls them for a background delivery as soon as the app
    /// launches, and stops waking an app that misses three. Touches no
    /// engine state: the engine's queue may already be running.
    func registerObserversAtLaunch() {
        let kinds = (UserDefaults.standard.stringArray(forKey: Engine.observeKey) ?? []).compactMap(HealthSample.Kind.init(rawValue:))
        guard !kinds.isEmpty, health.available, DeviceInfo.hasInfoKey("NSHealthShareUsageDescription") else { return }
        health.observeAtLaunch(kinds, onChange: healthChangeHandler, onError: healthErrorHandler)
    }

    /// Observer queries and hourly background delivery for the types this
    /// app reads, once Apple Health's sheet has been answered - and kept, so
    /// the next launch registers them before it finishes. These types
    /// replace whatever the launch registered, in one step under the
    /// observers' lock; with Apple Health turned off, nothing is observed.
    func observeHealthIfGranted() {
        guard config.healthConnectEnabled, config.healthConnectReadEnabled else {
            UserDefaults.standard.removeObject(forKey: Engine.observeKey)
            health.observe([], onChange: healthChangeHandler, onError: healthErrorHandler)
            return
        }
        guard health.available, HealthSource.missingDeclaration == nil,
              health.requestStatus(readKinds) == .unnecessary else { return }
        UserDefaults.standard.set(readKinds.map(\.rawValue), forKey: Engine.observeKey)
        let started = health.observe(readKinds, onChange: healthChangeHandler, onError: healthErrorHandler)
        if !started.isEmpty, DeviceInfo.hasEntitlement("com.apple.developer.healthkit.background-delivery") == false {
            emit("error", .object([("code", .string("E_HEALTH_CONNECT_NOT_DECLARED")),
                                   ("message", .string("Background delivery needs the com.apple.developer.healthkit.background-delivery entitlement; Apple Health will only be read while the app runs."))]))
        }
    }

    /// What an observer calls when Apple Health saved or deleted samples.
    private var healthChangeHandler: HealthSource.OnChange {
        { [weak self] completion in
            guard let self else { return completion() }
            self.healthChanged(completion)
        }
    }

    /// What an observer calls when background delivery was refused.
    private var healthErrorHandler: (String) -> Void {
        { [weak self] message in
            self?.queue.async { self?.emit("error", .object([("code", .string("E_HEALTH_CONNECT_UNAVAILABLE")), ("message", .string(message))])) }
        }
    }

    /// Apple Health saved or deleted steps: recompute and tell JS. The
    /// completion handler is called within ten seconds whatever happens -
    /// on its own timer, not behind the work on the engine's queue, which
    /// before the first unlock after a reboot waits for the unlock.
    func healthChanged(_ completion: @escaping () -> Void) {
        let once = Once(completion)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) { once.run() }
        queue.async {
            self.afterBoot {
                self.sourceCache.removeAll()
                self.recompute(reason: "health")
                once.run()
            }
        }
    }
}
