import AppKit
import XCTest
@testable import OsumTimer

@MainActor
final class TimerStoreTests: XCTestCase {
    private var scratchFiles: [String] = []
    private var scratchSuites: [String] = []

    /// Preferences in a throwaway defaults suite, so toggling a timer in one
    /// test never changes what the next one starts with.
    private func scratchPreferences() -> Preferences {
        let suite = "test-\(UUID().uuidString)"
        scratchSuites.append(suite)
        return Preferences(defaults: UserDefaults(suiteName: suite)!)
    }

    /// A store backed by a throwaway file, preloaded with `snapshot`.
    private func store(_ snapshot: Snapshot, preferences: Preferences? = nil) -> TimerStore {
        let filename = "test-\(UUID().uuidString).json"
        scratchFiles.append(filename)
        let persistence = Persistence(filename: filename)
        persistence.save(snapshot)
        return TimerStore(store: persistence, preferences: preferences ?? scratchPreferences())
    }

    override func tearDown() {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OsumTimer", isDirectory: true)
        for file in scratchFiles {
            try? FileManager.default.removeItem(at: base.appendingPathComponent(file))
        }
        scratchFiles = []
        for suite in scratchSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        scratchSuites = []
        super.tearDown()
    }

    /// A live timer is itself a way to make new timers, so drafts all go.
    func testDraftsAreDroppedWhenATimerSurvives() {
        let live = Slot(timer: TimerItem(duration: 600))
        let loaded = store(Snapshot(slots: [Slot(), Slot(), live, Slot()]))

        XCTAssertEqual(loaded.slots.map(\.id), [live.id])
    }

    /// With nothing else left, drafts coalesce to one rather than to none.
    func testDraftsCoalesceToOneWhenNoTimerSurvives() {
        let first = Slot()
        let loaded = store(Snapshot(slots: [first, Slot(), Slot()]))

        XCTAssertEqual(loaded.slots.map(\.id), [first.id])
    }

    func testSingleDraftIsUntouched() {
        let draft = Slot()
        let loaded = store(Snapshot(slots: [draft]))

        XCTAssertEqual(loaded.slots.map(\.id), [draft.id])
    }

    /// An expired countdown is reset to a draft, but it was not a draft on disk:
    /// it keeps its item, and counts as the survivor that displaces real drafts.
    func testExpiredTimerKeepsItsItemAndDisplacesDrafts() {
        let stale = Slot(timer: TimerItem(duration: 60, now: Date(timeIntervalSinceNow: -600)))
        let loaded = store(Snapshot(slots: [Slot(), stale]))

        XCTAssertEqual(loaded.slots.map(\.id), [stale.id])
        XCTAssertNil(loaded.slots[0].timer)
    }

    /// A chain whose first step rang while the app was closed is still going:
    /// it relaunches on the step that is running now, not as a stale timer.
    func testChainRelaunchesOnTheStepRunningNow() {
        var timer = TimerItem(duration: 60, now: Date(timeIntervalSinceNow: -90))
        timer.chain = [60, 60]
        let loaded = store(Snapshot(slots: [Slot(timer: timer)]))

        XCTAssertEqual(loaded.slots[0].timer?.step, 1)
        XCTAssertFalse(loaded.slots[0].timer?.hasFired() ?? true)
    }

    func testStartingAChainCarriesItsSteps() {
        let loaded = store(Snapshot(slots: [Slot()]))
        let id = loaded.slots[0].id
        loaded.start(id, with: try! Parser.parse("12m,repeat").get())

        XCTAssertEqual(loaded.slots[0].timer?.chain, [720])
        XCTAssertEqual(loaded.slots[0].timer?.repeats, true)
    }

    /// Timers started at any sub-second phase share one rollover boundary, so
    /// their menu bar digits change together.
    func testEndDatesSnapToWholeSeconds() {
        let base = Date(timeIntervalSinceReferenceDate: 1_000.0)
        for offset in [0.0, 0.13, 0.4, 0.61, 0.99] {
            let timer = TimerItem(duration: 600, now: base.addingTimeInterval(offset))
            let end = try! XCTUnwrap(timer.endsAt).timeIntervalSinceReferenceDate
            XCTAssertEqual(end, end.rounded(), accuracy: 0.0001, "offset \(offset) left a fractional end date")
        }
    }

    /// Snapping must never round a timer up: a 25:00 timer reads "25:00" the
    /// instant it starts, from any sub-second phase.
    func testTimerNeverRendersASecondTooHigh() {
        for offset in [0.0, 0.13, 0.4, 0.61, 0.99] {
            let now = Date(timeIntervalSinceReferenceDate: 1_000 + offset)
            let timer = TimerItem(duration: 1500, now: now)
            XCTAssertEqual(Parser.clock(for: timer.remaining(at: now)), "25:00", "offset \(offset)")
        }
    }

    /// Reset returns the full duration and holds it there — no ticking, and no
    /// end date left behind that could still fire.
    func testResetRewindsAndStops() {
        var timer = TimerItem(duration: 600, now: Date(timeIntervalSinceReferenceDate: 1_000))
        timer.restart()

        XCTAssertTrue(timer.isPaused)
        XCTAssertNil(timer.endsAt)
        // Whenever you look at it afterwards, it still reads the full duration.
        XCTAssertEqual(timer.remaining(at: Date(timeIntervalSinceReferenceDate: 5_000)), 600)
        XCTAssertFalse(timer.hasFired(at: Date(timeIntervalSinceReferenceDate: 99_000)))
    }

    /// A reset timer reads "ready", not "paused" — paused means stopped partway.
    func testResetIsReadyButPausedPartwayIsNot() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var timer = TimerItem(duration: 600, now: start)

        timer.pause(at: start.addingTimeInterval(120))
        XCTAssertFalse(timer.isReady)

        timer.restart()
        XCTAssertTrue(timer.isReady)

        timer.resume(at: start.addingTimeInterval(300))
        XCTAssertFalse(timer.isReady, "a running timer is never ready")
    }

    /// "@5pm" means five o'clock whenever you reset it, not the gap it once was.
    func testResetOnAnAbsoluteTargetResolvesTheTimeAgain() {
        func at(_ hour: Int, _ minute: Int = 0) -> Date {
            var components = DateComponents()
            components.year = 2026; components.month = 8; components.day = 12
            components.hour = hour; components.minute = minute
            return Calendar.current.date(from: components)!
        }

        // Set at 3pm for 5pm: two hours.
        let parsed = try! Parser.parse("@5pm", now: at(15)).get()
        XCTAssertEqual(parsed.duration, 2 * 3600)
        var timer = TimerItem(duration: parsed.duration, target: parsed.target, now: at(15))

        // Reset at 4:30 means half an hour, not two.
        timer.restart(at: at(16, 30))
        XCTAssertEqual(timer.remaining(at: at(16, 30)), 1800, accuracy: 1)

        // Past it, the next occurrence is tomorrow.
        timer.restart(at: at(18))
        XCTAssertEqual(timer.remaining(at: at(18)), 23 * 3600, accuracy: 1)
    }

    /// A plain duration is unaffected: it resets to the length it was given.
    func testResetOnAPlainDurationKeepsItsLength() {
        var timer = TimerItem(duration: 600, now: Date(timeIntervalSinceReferenceDate: 1_000))
        timer.restart(at: Date(timeIntervalSinceReferenceDate: 9_999))

        XCTAssertEqual(timer.remaining(at: Date(timeIntervalSinceReferenceDate: 9_999)), 600)
    }

    /// Reset on an "@3pm" timer hands the words back rather than leaving a
    /// stopped timer counting the distance to tomorrow's 3pm.
    func testResetOnATargetTimerReturnsItToADraft() {
        let loaded = store(Snapshot(slots: [Slot()]))
        let id = loaded.slots[0].id
        let parsed = try! Parser.parse("@3pm #focus").get()
        loaded.start(id, with: parsed)
        XCTAssertNotNil(loaded.slots[0].timer)

        loaded.restart(id)

        XCTAssertNil(loaded.slots[0].timer, "the countdown is gone")
        XCTAssertEqual(loaded.slots[0].draft, "@3pm #focus", "its words are waiting in the editor")
    }

    /// The draft survives the panel closing, which is why it lives in the store.
    func testDraftIsKeptOnTheSlot() {
        let loaded = store(Snapshot(slots: [Slot()]))
        let id = loaded.slots[0].id

        loaded.setDraft(id, "@5pm")
        XCTAssertEqual(loaded.slots[0].draft, "@5pm")

        loaded.setDraft(id, "")
        XCTAssertEqual(loaded.slots[0].draft, "")
    }

    /// Recents keep the words, so reusing one resolves it afresh. The tag is
    /// dropped: it belonged to that timer, not to the shortcut.
    func testRecentsKeepTheExpressionAsTyped() {
        // One slot, not two: drafts coalesce on load, so the second is added here.
        let loaded = store(Snapshot(slots: [Slot()]))
        loaded.start(loaded.slots[0].id, with: try! Parser.parse("@5pm #therapy").get())
        loaded.start(loaded.addSlot(), with: try! Parser.parse("45m").get())

        XCTAssertEqual(loaded.recents, ["45m", "@5pm"])
    }

    /// Starting from a recent "@5pm" re-resolves it rather than replaying the
    /// length it happened to be the first time.
    func testStartingARecentTargetResolvesAgainstTheClockNow() {
        let loaded = store(Snapshot(slots: [Slot()]))
        let id = loaded.slots[0].id

        loaded.start(id, recent: "@5pm")
        let timer = try! XCTUnwrap(loaded.slots[0].timer)

        XCTAssertEqual(timer.target, ClockTarget(hour: 17, minute: 0))
        let expected = ClockTarget(hour: 17, minute: 0).interval(from: Date())!
        XCTAssertEqual(timer.remaining(), expected, accuracy: 2)
    }

    /// Recents used to be stored as seconds; an old file must still load, since
    /// a decode failure would take the saved timers with it.
    func testOldNumericRecentsStillDecode() throws {
        let json = #"{"slots":[],"recents":[1500,600]}"#.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: json)

        XCTAssertEqual(snapshot.recents, ["25:00", "10:00"])
    }

    func testResumeAfterResetSnapsToAWholeSecond() {
        var timer = TimerItem(duration: 600, now: Date(timeIntervalSinceReferenceDate: 1_000.3))
        timer.restart()
        timer.resume(at: Date(timeIntervalSinceReferenceDate: 2_200.83))

        let end = try! XCTUnwrap(timer.endsAt).timeIntervalSinceReferenceDate
        XCTAssertEqual(end, end.rounded(), accuracy: 0.0001)
        XCTAssertFalse(timer.isPaused)
    }

    /// Pausing and resuming must not move the clock or the running interval,
    /// and the rounding must not pile up over many pauses.
    func testPauseAndResumeDoNotSkipTheClockAhead() {
        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        var timer = TimerItem(duration: 1_500, now: now)
        timer.intervals = [.init(name: "", start: 0)]
        var ran: TimeInterval = 0

        for _ in 1...40 {
            now += 10.7
            ran += 10.7
            let before = timer.elapsed(at: now)
            timer.pause(at: now)
            XCTAssertEqual(timer.elapsed(at: now), before)
            now += 5.6
            timer.resume(at: now)
            XCTAssertEqual(timer.elapsed(at: now), before)
            XCTAssertEqual(timer.segments(at: now)[0].length, before)
        }
        XCTAssertEqual(timer.elapsed(at: now), ran, accuracy: 2)
    }

    /// Deleting the last timer reuses its slot, so the menu bar item stays put
    /// rather than being torn down and rebuilt.
    func testRemovingTheLastSlotEmptiesItInPlace() {
        let only = Slot(timer: TimerItem(duration: 600))
        let loaded = store(Snapshot(slots: [only]))

        loaded.remove(only.id)

        XCTAssertEqual(loaded.slots.map(\.id), [only.id])
        XCTAssertNil(loaded.slots[0].timer)
    }

    func testRemovingOneOfSeveralDropsItEntirely() {
        let first = Slot(timer: TimerItem(duration: 600))
        let second = Slot(timer: TimerItem(duration: 900))
        let loaded = store(Snapshot(slots: [first, second]))

        loaded.remove(first.id)

        XCTAssertEqual(loaded.slots.map(\.id), [second.id])
    }

    func testEmptySnapshotStillYieldsOneSlot() {
        XCTAssertEqual(store(Snapshot()).slots.count, 1)
    }

    // MARK: - Percent mode

    /// 0% at the start, 100% only when done, and never 100% while time is left.
    func testPercentClimbsFrom0AndRoundsDown() {
        // On a whole second: end dates are snapped down to one.
        let start = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        let timer = TimerItem(duration: 200, now: start)

        XCTAssertEqual(timer.percentElapsed(at: start), 0)
        XCTAssertEqual(timer.percentElapsed(at: start.addingTimeInterval(1)), 0)
        XCTAssertEqual(timer.percentElapsed(at: start.addingTimeInterval(100)), 50)
        XCTAssertEqual(timer.percentElapsed(at: start.addingTimeInterval(199.5)), 99)
        XCTAssertEqual(timer.percentElapsed(at: start.addingTimeInterval(200)), 100)
        XCTAssertEqual(timer.percentElapsed(at: start.addingTimeInterval(500)), 100)
    }

    // MARK: - Direction

    /// Counting up starts at 0:00, ends on the duration, and ticks over on the
    /// same second as counting down would.
    func testCountingUpMirrorsTheCountdown() {
        let start = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        let timer = TimerItem(duration: 1500, direction: .up, now: start)

        XCTAssertEqual(Parser.clock(for: timer.clockValue(at: start)), "0:00")
        XCTAssertEqual(Parser.clock(for: timer.clockValue(at: start.addingTimeInterval(0.4))), "0:00")
        XCTAssertEqual(Parser.clock(for: timer.clockValue(at: start.addingTimeInterval(61))), "1:01")
        XCTAssertEqual(Parser.clock(for: timer.clockValue(at: start.addingTimeInterval(1500))), "25:00")
        XCTAssertEqual(Parser.clock(for: timer.clockValue(at: start.addingTimeInterval(9000))), "25:00")
        // Progress does not care which way the clock runs.
        XCTAssertEqual(timer.progress(at: start.addingTimeInterval(750)), 0.5, accuracy: 0.001)
    }

    func testTimersFromBeforeDirectionDecodeAsCountingDown() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(TimerItem(duration: 60))) as! [String: Any]
        json.removeValue(forKey: "direction")
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertEqual(try JSONDecoder().decode(TimerItem.self, from: data).direction, .down)
    }

    func testDisplayModeTogglesAndSurvivesARelaunch() {
        let slot = Slot(timer: TimerItem(duration: 600))
        let filename = "test-\(UUID().uuidString).json"
        scratchFiles.append(filename)
        let persistence = Persistence(filename: filename)
        persistence.save(Snapshot(slots: [slot]))

        let first = TimerStore(store: persistence, preferences: scratchPreferences())
        XCTAssertEqual(first.slots[0].timer?.display, .clock)
        first.toggleDisplay(slot.id)
        XCTAssertEqual(first.slots[0].timer?.display, .percent)

        let second = TimerStore(store: persistence, preferences: scratchPreferences())
        XCTAssertEqual(second.slots[0].timer?.display, .percent)
        second.toggleDisplay(slot.id)
        XCTAssertEqual(second.slots[0].timer?.display, .clock)
    }

    /// Timers saved before the mode existed decode as clock timers.
    func testTimerWithoutDisplayKeyDecodesAsClock() throws {
        let json = """
        {"id":"\(UUID().uuidString)","duration":60,"createdAt":0,"pausedRemaining":60}
        """
        let timer = try JSONDecoder().decode(TimerItem.self, from: Data(json.utf8))
        XCTAssertEqual(timer.display, .clock)
        XCTAssertFalse(timer.showTotal)
    }

    /// ⋯ choices stay with their timer: through reset, through a new
    /// duration typed into the same item, through clear — never to a new item.
    func testOptionsStayWithTheirSlot() {
        let preferences = scratchPreferences()
        let loaded = store(Snapshot(slots: []), preferences: preferences)
        let first = loaded.slots[0].id
        loaded.start(first, with: try! Parser.parse("15m").get())
        loaded.toggleDisplay(first)
        loaded.toggleShowTotal(first)
        loaded.toggleDirection(first)
        loaded.toggleIntervals(first)
        loaded.setChime(first, every: 300)
        let options = loaded.slot(first)!.timer!.options

        XCTAssertFalse(preferences.showTotal)
        XCTAssertEqual(preferences.direction, .down)

        loaded.restart(first)
        XCTAssertEqual(loaded.slot(first)!.timer!.options, options)

        loaded.start(first, with: try! Parser.parse("5m").get())
        XCTAssertEqual(loaded.slot(first)!.timer!.options, options)
        XCTAssertEqual(loaded.slot(first)!.timer!.intervals, [.init(name: "", start: 0)])

        loaded.clear(first)
        loaded.start(first, with: try! Parser.parse("5m").get())
        XCTAssertEqual(loaded.slot(first)!.timer!.options, options)

        let next = loaded.addSlot()
        loaded.start(next, with: try! Parser.parse("5m").get())
        let fresh = loaded.slot(next)!.timer!
        XCTAssertEqual(fresh.display, .clock)
        XCTAssertFalse(fresh.showTotal)
        XCTAssertNil(fresh.intervals)
        XCTAssertNil(fresh.chimeEvery)
    }

    /// A time-of-day timer resets to its words; its choices wait in the slot.
    func testOptionsSurviveResetToDraft() {
        let loaded = store(Snapshot(slots: []))
        let id = loaded.slots[0].id
        loaded.start(id, with: try! Parser.parse("@11:59pm").get())
        loaded.toggleShowTotal(id)
        loaded.restart(id)
        XCTAssertNil(loaded.slot(id)!.timer)
        loaded.start(id, with: try! Parser.parse(loaded.slot(id)!.draft).get())
        XCTAssertTrue(loaded.slot(id)!.timer!.showTotal)
    }

    // MARK: - Intervals

    func testIntervalsSplitTheRunAndStopFreezesIt() {
        let timer = TimerItem(duration: 600, now: Date().addingTimeInterval(-120))
        let slot = Slot(timer: timer)
        let loaded = store(Snapshot(slots: [slot]))

        loaded.toggleIntervals(slot.id)
        loaded.nameInterval(slot.id, "Warm up")
        loaded.nextInterval(slot.id)
        loaded.nameInterval(slot.id, "Sets")
        loaded.stop(slot.id)

        let stopped = loaded.slot(slot.id)!.timer!
        XCTAssertTrue(stopped.stopped)
        XCTAssertTrue(stopped.isOver())
        let segments = stopped.segments()
        XCTAssertEqual(segments.map(\.name), ["Warm up", "Sets"])
        XCTAssertEqual(segments[0].length, 120, accuracy: 1)
        XCTAssertEqual(segments[1].length, 0, accuracy: 1)

        // Stopped is over: no resuming, no more segments.
        loaded.togglePause(slot.id)
        loaded.nextInterval(slot.id)
        XCTAssertTrue(loaded.slot(slot.id)!.timer!.isPaused)
        XCTAssertEqual(loaded.slot(slot.id)!.timer!.intervals!.count, 2)

        let markdown = stopped.intervalsMarkdown()
        XCTAssertTrue(markdown.contains("| 1 | Warm up | 2:00 |"), markdown)
        XCTAssertTrue(markdown.contains("**Total**"), markdown)

        // Reset starts a fresh, single segment and un-stops.
        loaded.restart(slot.id)
        let reset = loaded.slot(slot.id)!.timer!
        XCTAssertFalse(reset.stopped)
        XCTAssertEqual(reset.intervals, [.init(name: "", start: 0)])
    }

    func testUnnamedIntervalsAreNumberedInMarkdown() {
        var timer = TimerItem(duration: 600, now: Date().addingTimeInterval(-60))
        timer.intervals = [.init(name: "", start: 0), .init(name: "a|b", start: 30)]
        let markdown = timer.intervalsMarkdown()
        XCTAssertTrue(markdown.contains("| 1 | Interval 1 | 0:30 |"), markdown)
        XCTAssertTrue(markdown.contains("a\\|b"), markdown)
    }

    /// The chime and intervals are separate: setting or dropping one leaves
    /// the other alone, reset and clear included.
    func testChimeAndIntervalsAreIndependent() {
        let loaded = store(Snapshot(slots: []))
        let id = loaded.slots[0].id
        loaded.start(id, with: try! Parser.parse("15m").get())

        loaded.setChime(id, every: 300)
        XCTAssertNil(loaded.slot(id)!.timer!.intervals)
        loaded.restart(id)
        loaded.clear(id)
        loaded.start(id, with: try! Parser.parse("5m").get())
        XCTAssertEqual(loaded.slot(id)!.timer!.chimeEvery, 300)
        XCTAssertNil(loaded.slot(id)!.timer!.intervals)

        loaded.toggleIntervals(id)
        loaded.toggleIntervals(id)
        XCTAssertEqual(loaded.slot(id)!.timer!.chimeEvery, 300)

        loaded.toggleIntervals(id)
        loaded.setChime(id, every: nil)
        XCTAssertNotNil(loaded.slot(id)!.timer!.intervals)
    }

    func testChimesCountFromTheStartOfTheRun() {
        let now = Date()
        var timer = TimerItem(duration: 1200, now: now.addingTimeInterval(-430))
        XCTAssertNil(timer.chimesDue(at: now))
        timer.chimeEvery = 60
        XCTAssertEqual(timer.chimesDue(at: now), 7)
        // A new interval leaves the count alone.
        timer.intervals = [.init(name: "", start: 0), .init(name: "", start: 400)]
        XCTAssertEqual(timer.chimesDue(at: now), 7)
        XCTAssertEqual(timer.chimesDue(at: now.addingTimeInterval(51)), 8)
        // Paused or stopped, nothing is due.
        timer.pause(at: now)
        XCTAssertNil(timer.chimesDue(at: now))
    }

    /// Counting down, chimes fall on round time left: 31 min every 3 min goes
    /// at 30:00, 27:00… — and never at 0:00, where the buzzer has the say.
    func testCountdownChimesLandOnRoundTimeLeft() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var timer = TimerItem(duration: 31 * 60, now: start)
        timer.chimeEvery = 180
        timer.voice = .duration
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(59)), 0)
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(60)), 1)
        XCTAssertEqual(timer.spoken(atChime: 1), "30 minutes remaining")
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(239)), 1)
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(240)), 2)
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(31 * 60 - 180)), 10)
        XCTAssertEqual(timer.spoken(atChime: 10), "3 minutes remaining")
        XCTAssertNil(timer.chimesDue(at: start.addingTimeInterval(31 * 60)))
        // Counting up, from the start: 3:00, 6:00…
        timer.direction = .up
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(179)), 0)
        XCTAssertEqual(timer.chimesDue(at: start.addingTimeInterval(180)), 1)
    }

    func testChimeTotalCountsEveryStretchUpToTheEnd() {
        var timer = TimerItem(duration: 125)
        XCTAssertEqual(timer.chimeTotal, 0)
        timer.chimeEvery = 30
        XCTAssertEqual(timer.chimeTotal, 5)
        // The buzzer closes the last stretch, so it counts too.
        timer.duration = 3600
        XCTAssertEqual(timer.chimeTotal, 120)
        timer.duration = 20
        XCTAssertEqual(timer.chimeTotal, 1)
    }

    func testVoiceIsPerTimerAndOldOnOffStillDecodes() throws {
        var timer = TimerItem(duration: 60)
        XCTAssertEqual(timer.voice, .off)
        timer.voice = .duration
        XCTAssertEqual(timer.options.voice, .duration)
        let none = #"{"display":"clock","direction":"down","showTotal":false,"intervals":false}"#
        XCTAssertEqual(try JSONDecoder().decode(TimerItem.Options.self, from: Data(none.utf8)).voice, .off)
        let old = #"{"display":"clock","direction":"down","showTotal":false,"intervals":false,"voiceCount":true}"#
        XCTAssertEqual(try JSONDecoder().decode(TimerItem.Options.self, from: Data(old.utf8)).voice, .count)
    }

    func testSpokenWordsFollowTheVoiceAndDirection() {
        var timer = TimerItem(duration: 125)
        timer.chimeEvery = 30
        XCTAssertNil(timer.spoken(atChime: 1))
        timer.voice = .count
        XCTAssertEqual(timer.spoken(atChime: 1), "1 of 5")
        timer.voice = .duration
        XCTAssertEqual(timer.spoken(atChime: 1), "2 minutes remaining")
        timer.direction = .up
        XCTAssertEqual(timer.spoken(atChime: 3), "1 minute 30 seconds done")
        XCTAssertEqual(TimerItem.spoken(3900 + 30), "1 hour 5 minutes")
        XCTAssertEqual(TimerItem.spoken(300), "5 minutes")
    }

    func testTimeVoiceSaysTheClockWithoutZeroMinutes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func at(_ h: Int, _ m: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: h, minute: m, second: 40))!
        }
        XCTAssertEqual(TimerItem.spokenTime(at(15, 27), calendar: calendar), "3:27 PM")
        XCTAssertEqual(TimerItem.spokenTime(at(15, 0), calendar: calendar), "3 PM")
        XCTAssertEqual(TimerItem.spokenTime(at(9, 5), calendar: calendar), "9:05 AM")
        XCTAssertEqual(TimerItem.spokenTime(at(0, 0), calendar: calendar), "12 AM")
        XCTAssertEqual(TimerItem.spokenTime(at(12, 30), calendar: calendar), "12:30 PM")
        var timer = TimerItem(duration: 600)
        timer.chimeEvery = 60
        timer.voice = .time
        XCTAssertEqual(timer.spoken(atChime: 1, at: at(15, 0), calendar: calendar), "3 PM")
    }

    /// Due while the Mac is asleep: held, then rung once on waking.
    func testAlarmDueDuringSleepRingsOnWake() async throws {
        let center = NSWorkspace.shared.notificationCenter
        let slot = Slot(timer: TimerItem(duration: 2))
        let loaded = store(Snapshot(slots: [slot]))

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await Task.sleep(for: .seconds(2.3))
        XCTAssertTrue(loaded.slots[0].timer!.hasFired())
        XCTAssertTrue(loaded.ringing.isEmpty)

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .seconds(1.4))
        XCTAssertEqual(loaded.ringing, [slot.id])
        loaded.silenceAlarm()

        // Already rung: another sleep must not bring it back.
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .seconds(1.4))
        XCTAssertTrue(loaded.ringing.isEmpty)
    }

    func testVolumeIsOffByDefaultAndPersists() {
        let suite = "test-\(UUID().uuidString)"
        scratchSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let first = Preferences(defaults: defaults)
        XCTAssertNil(first.volumeLevel)
        first.volume = 0.3
        XCTAssertNil(first.volumeLevel)
        first.customVolume = true

        XCTAssertEqual(Preferences(defaults: defaults).volumeLevel, 0.3)
    }

    /// Scaled down to the level asked for, never up past the Mac's own.
    func testVolumeGainIsCappedAtTheMac() {
        XCTAssertEqual(Volume.gain(for: nil), 1)
        XCTAssertEqual(Volume.gain(decibels: -30, current: -10), 0.1, accuracy: 0.0001)
        XCTAssertEqual(Volume.gain(decibels: -10, current: -30), 1)
        XCTAssertEqual(Volume.gain(level: 0.5, current: 1), 0.25)
        XCTAssertEqual(Volume.gain(level: 0.5, current: 0.2), 1)
        XCTAssertEqual(Volume.gain(level: 0.5, current: 0), 1)
        XCTAssertEqual(Volume.gain(for: 1), 1)
    }
}
