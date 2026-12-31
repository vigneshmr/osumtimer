import AppKit
import Observation

/// Single source of truth. One slot in, one menu bar item out — always.
///
/// One shared 1s tick recomputes every label. Firing does not ride that tick:
/// each live timer gets its own precise wake-up, so alerts are never late.
@Observable
@MainActor
final class TimerStore {
    /// Creation order, never re-sorted — a menu bar item that moves is a menu
    /// bar item you have to hunt for.
    private(set) var slots: [Slot] = []
    /// Recent inputs as typed ("@5pm", "45m"), most recent first.
    private(set) var recents: [String] = []

    /// Bumped once per second so views recompute; the real clock is `Date()`.
    private(set) var tick: Date = Date()

    private var displayTimer: Foundation.Timer?
    private var fireTimers: [UUID: DispatchSourceTimer] = [:]
    /// Between going to sleep and properly waking. The Mac stirs now and then
    /// in between, screen dark and speakers off; an alarm played then is lost.
    private var asleep = false
    /// Held while anything is counting, so App Nap cannot put off its alarm.
    private var activity: NSObjectProtocol?
    /// Ends each slot's pulse. Timed here rather than read back from the
    /// notifier: both are started from the same preference in the same breath,
    /// so they run out together, and neither type has to know about the other.
    private var ringWork: [UUID: DispatchWorkItem] = [:]
    private let notifier: Notifier
    private let store: Persistence
    private let preferences: Preferences

    init(
        notifier: Notifier = Notifier(),
        store: Persistence = Persistence(),
        // Optional rather than `= .shared`: a default argument is evaluated off
        // the main actor, where `shared` cannot be reached.
        preferences: Preferences? = nil
    ) {
        self.notifier = notifier
        self.store = store
        self.preferences = preferences ?? .shared

        let snapshot = store.load()
        // Untouched drafts carry no information, so they are dropped on launch:
        // all of them when some real timer survives — any item can spawn another,
        // so a draft earns its menu bar width only when nothing else is there —
        // otherwise all but the first, leaving exactly one way back in.
        // "Draft" means draft as saved: a slot whose countdown expired below
        // still keeps its item, so a finished timer stays visible.
        let hasTimer = snapshot.slots.contains { !$0.isDraft }
        var keptDraft = false
        let deduped = snapshot.slots.filter { slot in
            guard slot.isDraft else { return true }
            if hasTimer || keptDraft { return false }
            keptDraft = true
            return true
        }
        // A timer that expired while we were closed is stale: keep the item,
        // drop its countdown, so the app never alarms about yesterday on launch.
        self.slots = deduped.map { slot in
            var slot = slot
            slot.timer?.catchUp()
            if let timer = slot.timer, timer.hasFired() {
                slot.options = timer.options
                slot.timer = nil
            }
            return slot
        }
        self.recents = snapshot.recents
        // There is always at least one item, or the app has no way back in.
        if slots.isEmpty { slots = [Slot()] }

        startDisplayTick()
        observeSleep()
        for slot in slots { scheduleFire(slot) }
    }

    func slot(_ id: UUID) -> Slot? { slots.first { $0.id == id } }

    /// Cuts a ringing alarm short. Anything that shows you have noticed the timer
    /// counts — clicking its item, clearing it, starting another one.
    func silenceAlarm() { hush() }

    /// The slots whose alarm is sounding right now, so the menu bar can single
    /// them out while it lasts — with several items reading 0:00, the one making
    /// the noise is the one you are being asked about.
    private(set) var ringing: Set<UUID> = []

    /// Stops the sound and the pulse together: there is one alarm, so anything
    /// that silences it silences all of it.
    private func hush() {
        notifier.silence()
        for work in ringWork.values { work.cancel() }
        ringWork.removeAll()
        if !ringing.isEmpty { ringing = [] }
    }

    // MARK: - Slot lifecycle

    /// The "+ Add timer" command: a new, empty menu bar item.
    @discardableResult
    func addSlot() -> UUID {
        let slot = Slot()
        slots.append(slot)
        persist()
        return slot.id
    }

    /// Turns a draft into a countdown — the same item, now ticking.
    func start(_ id: UUID, with parsed: ParsedTimer) {
        guard let index = slots.firstIndex(where: { $0.id == id }) else { return }
        hush()
        // A timer typed over one in this slot — or into a slot that held one —
        // keeps its ⋯ choices; only a brand-new item starts from settings.
        let kept = slots[index].timer?.options ?? slots[index].options
        var timer = TimerItem(
            duration: parsed.duration, tag: parsed.tag, target: parsed.target, input: parsed.input,
            display: preferences.showProgressBar ? .percent : .clock,
            direction: preferences.direction,
            showTotal: preferences.showTotal,
            voice: preferences.voice
        )
        if let kept { timer.options = kept }
        timer.chain = parsed.chain
        timer.repeats = parsed.repeats
        slots[index].timer = timer
        slots[index].options = nil
        catchUp()
        rememberRecent(parsed.expression)
        scheduleFire(slots[index])
        persist()
    }

    /// Removes the item entirely. The last one is emptied in place instead of
    /// vanishing, so the app is never left with no menu bar presence.
    ///
    /// Emptied, not replaced: tearing down the status item and building a new
    /// one makes the menu bar flicker and can land the item somewhere else.
    /// Reusing the slot keeps the same item exactly where it was.
    func remove(_ id: UUID) {
        cancelFire(id)
        hush()
        if slots.count == 1, slots[0].id == id {
            // Removed, not cleared: what is left is a new item.
            slots[0].timer = nil
            slots[0].options = nil
            persist()
            return
        }
        slots.removeAll { $0.id == id }
        if slots.isEmpty { slots = [Slot()] }
        persist()
    }

    /// Empties the item back to its input state, keeping its place in the bar.
    func clear(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }) else { return }
        cancelFire(id)
        slots[index].options = slots[index].timer?.options
        slots[index].timer = nil
        hush()
        persist()
    }

    // MARK: - Timer commands

    func togglePause(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), slots[index].timer != nil,
              !slots[index].timer!.stopped else { return }
        if slots[index].timer!.isPaused {
            slots[index].timer!.resume()
            catchUp()
            scheduleFire(slots[index])
        } else {
            slots[index].timer!.pause()
            cancelFire(id)
        }
        persist()
    }

    /// Reset: full duration again, and paused. The pending alarm goes with it —
    /// a reset timer is not counting down, so it must not fire.
    ///
    /// A timer written as a time of day resets to its own words instead: the
    /// slot goes back to being a draft holding "@3pm", ready to start again.
    /// Rewinding it in place would leave a stopped timer showing the distance to
    /// the *next* 3pm, which after 3pm is most of a day — a number nobody asked
    /// for and could not have meant.
    func restart(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), let timer = slots[index].timer else { return }
        cancelFire(id)
        hush()

        if timer.target != nil, let input = timer.input, !input.isEmpty {
            slots[index].options = timer.options
            slots[index].timer = nil
            slots[index].draft = input
        } else {
            // Keeps its own ⋯ choices: it is the same timer, rewound.
            slots[index].timer!.restart()
        }
        persist()
    }

    /// Flips a timer between reading as a clock and as a percentage. Display
    /// only — the countdown itself is untouched.
    func toggleDisplay(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), let timer = slots[index].timer else { return }
        slots[index].timer!.display = timer.display == .clock ? .percent : .clock
        persist()
    }

    /// Flips a timer between counting down to 0:00 and up to its duration.
    /// Display only, like `toggleDisplay`.
    func toggleDirection(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), let timer = slots[index].timer else { return }
        slots[index].timer!.direction = timer.direction == .down ? .up : .down
        persist()
    }

    /// Shows or hides what a timer's clock is out of. Display only, like
    /// `toggleDisplay`.
    func toggleShowTotal(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), slots[index].timer != nil else { return }
        slots[index].timer!.showTotal.toggle()
        persist()
    }

    /// Interval mode on or off. On cuts the run so far into its first
    /// segment, from 0:00, so the segments always add up to the whole run.
    func toggleIntervals(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), let timer = slots[index].timer else { return }
        slots[index].timer!.intervals = timer.intervals == nil ? [.init(name: "", start: 0)] : nil
        persist()
    }

    /// Sets what this timer's voice says; the default stays as set.
    func setVoice(_ id: UUID, _ voice: TimerItem.Voice) {
        guard let index = slots.firstIndex(where: { $0.id == id }), slots[index].timer != nil else { return }
        slots[index].timer!.voice = voice
        persist()
    }

    /// Sets how often the timer chimes, or silences it.
    func setChime(_ id: UUID, every seconds: TimeInterval?) {
        guard let index = slots.firstIndex(where: { $0.id == id }), slots[index].timer != nil else { return }
        slots[index].timer!.chimeEvery = seconds
        persist()
    }

    /// Names the segment running now.
    func nameInterval(_ id: UUID, _ name: String) {
        guard let index = slots.firstIndex(where: { $0.id == id }),
              let count = slots[index].timer?.intervals?.count, count > 0,
              slots[index].timer!.intervals![count - 1].name != name else { return }
        slots[index].timer!.intervals![count - 1].name = name
        persist()
    }

    /// Closes the running segment and opens the next, at 0:00. The timer
    /// itself carries on untouched.
    func nextInterval(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), let timer = slots[index].timer,
              timer.intervals != nil, !timer.isReady, !timer.isOver(at: Date()) else { return }
        slots[index].timer!.intervals!.append(.init(name: "", start: timer.elapsed(at: Date())))
        persist()
    }

    /// Ends the run here, before the buzzer: frozen, never to fire, and showing
    /// its intervals. Reset or clear take it from there.
    func stop(_ id: UUID) {
        guard let index = slots.firstIndex(where: { $0.id == id }), slots[index].timer != nil else { return }
        cancelFire(id)
        hush()
        slots[index].timer!.pause()
        slots[index].timer!.stopped = true
        persist()
    }

    /// Keeps what is being typed with the slot, so it survives the panel closing.
    func setDraft(_ id: UUID, _ text: String) {
        guard let index = slots.firstIndex(where: { $0.id == id }), slots[index].draft != text else { return }
        slots[index].draft = text
        persist()
    }

    // MARK: - Ticking

    /// Pulls the shared clock up to now. Anything that hands a timer a fresh
    /// `endsAt` has to call this: the labels read `endsAt - tick`, and a tick up
    /// to a second old measured against a brand-new end date rounds up — a 20:00
    /// timer shows "20:01" and counts *up* to 20:00 before it starts counting
    /// down. Pausing needs no such thing; it stores the second on screen.
    private func catchUp() {
        tick = Date()
    }

    private func startDisplayTick() {
        // Fire just after each whole second, matching the boundary every timer's
        // end date is snapped to, so all countdowns change digit together — and
        // a hair late rather than a hair early, or a label can repaint on the
        // wrong side of its own rollover and show the same second twice.
        let nextSecond = Date().timeIntervalSinceReferenceDate.rounded(.down) + 1.01
        let timer = Foundation.Timer(
            fire: Date(timeIntervalSinceReferenceDate: nextSecond),
            interval: 1,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                self?.tick = Date()
                self?.chime()
            }
        }
        // .common keeps countdowns moving while a menu or resize is tracking.
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    /// Per slot, the chime count last seen, so each chime sounds once, on the
    /// tick its boundary is crossed.
    private var chimeMarks: [UUID: Int] = [:]

    /// Rides the display tick: a second late is nothing for a chime, and there
    /// is no wake-up per boundary to keep in step with pause, resume and a
    /// changed chime. The first look at a timer — or after a pause, or a jump
    /// of more than one chime, as after sleep — only takes note, so nothing
    /// sounds for time that passed unseen.
    private func chime() {
        var sounded = false
        for slot in slots {
            guard let timer = slot.timer, let count = timer.chimesDue(at: tick) else {
                chimeMarks[slot.id] = nil
                continue
            }
            if let mark = chimeMarks[slot.id], count == mark + 1, !sounded {
                notifier.cue(preferences.cueSound, volume: preferences.volumeLevel, then: timer.spoken(atChime: count, at: tick))
                sounded = true
            }
            chimeMarks[slot.id] = count
        }
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.asleep = true }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake() }
        }
    }

    /// Rings what came due during sleep, a moment in so the speakers are back.
    /// A slot still in `fireTimers` has not rung; one that has never rings twice.
    private func wake() {
        asleep = false
        for slot in slots where fireTimers[slot.id] != nil {
            scheduleFire(slot, noSoonerThan: 1)
        }
    }

    private func scheduleFire(_ slot: Slot, noSoonerThan delay: TimeInterval = 0) {
        cancelFire(slot.id)
        guard let endsAt = slot.timer?.endsAt else { return }

        let source = DispatchSource.makeTimerSource(queue: .main)
        // Wall time: the plain clock stands still while the Mac sleeps, which
        // made an alarm late by however long it slept.
        source.schedule(wallDeadline: .now() + max(delay, endsAt.timeIntervalSinceNow), leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.fire(slot.id) }
        }
        source.resume()
        fireTimers[slot.id] = source
        updateActivity()
    }

    private func cancelFire(_ id: UUID) {
        fireTimers.removeValue(forKey: id)?.cancel()
        updateActivity()
    }

    private func updateActivity() {
        if fireTimers.isEmpty {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
        } else if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Timer running"
            )
        }
    }

    private func fire(_ id: UUID) {
        // Left in `fireTimers`, so `wake` rings it.
        guard !asleep, let timer = slot(id)?.timer else { return }
        cancelFire(id)
        let playing = notifier.fire(
            tag: timer.tag,
            duration: timer.duration,
            sound: preferences.alarmSound,
            volume: preferences.volumeLevel,
            ringFor: preferences.alarmRing.seconds
        )
        // The menu bar goes dark for as long as the sound plays — a tone played
        // once included — and stops with it.
        startRinging(id, for: playing)
        // A chain goes straight on to its next step while the alarm rings:
        // the next step's clock is not held up by you getting to the first.
        if timer.hasNextStep, let index = slots.firstIndex(where: { $0.id == id }) {
            slots[index].timer!.advance()
            slots[index].timer!.catchUp()
            scheduleFire(slots[index])
            persist()
        }
        // The item stays, reading 0:00, until you deal with it — an item that
        // clears itself leaves you unsure whether it ever ran.
        tick = Date()
    }

    private func startRinging(_ id: UUID, for seconds: TimeInterval) {
        guard seconds > 0 else { return }
        ringing.insert(id)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.ringWork.removeValue(forKey: id)
            self.ringing.remove(id)
        }
        ringWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func rememberRecent(_ expression: String) {
        guard !expression.isEmpty else { return }
        recents.removeAll { $0 == expression }
        recents.insert(expression, at: 0)
        recents = Array(recents.prefix(4))
    }

    /// Starts a slot from a remembered input, resolving it against the clock as
    /// it stands now — the point of keeping the words rather than the length.
    func start(_ id: UUID, recent expression: String) {
        guard case .success(let parsed) = Parser.parse(expression) else { return }
        start(id, with: parsed)
    }

    private func persist() {
        store.save(.init(slots: slots, recents: recents))
    }
}
