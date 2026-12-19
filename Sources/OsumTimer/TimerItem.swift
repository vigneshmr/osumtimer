import Foundation

/// One menu bar item, for its whole life.
///
/// A slot exists before it has a duration: you get an empty item, type into it,
/// and that same item becomes the countdown. `timer == nil` is the draft state.
/// Slots keep their creation order so an item never jumps around the menu bar.
struct Slot: Identifiable, Codable, Equatable {
    let id: UUID
    var timer: TimerItem?
    /// Text sitting in this slot's editor. Held here rather than in the view
    /// because the popover rebuilds its content every time it opens — anything
    /// kept in view state is lost the moment you click away.
    var draft: String = ""
    /// The ⋯ choices of the last timer this slot held, kept while it holds
    /// none — cleared, or reset back to its words — so the next timer typed
    /// here picks up where that one left off. They belong to this item, never
    /// to new ones.
    var options: TimerItem.Options?

    init(id: UUID = UUID(), timer: TimerItem? = nil, draft: String = "") {
        self.id = id
        self.timer = timer
        self.draft = draft
    }

    var isDraft: Bool { timer == nil }
}

/// One countdown.
///
/// State is an absolute `endsAt` date rather than a decrementing counter, so the
/// timer stays correct across sleep, wake, clock changes and app relaunch.
/// A paused timer drops `endsAt` and holds the frozen remainder instead.
struct TimerItem: Identifiable, Codable, Equatable {
    let id: UUID
    var tag: String?
    var duration: TimeInterval
    var endsAt: Date?
    var pausedRemaining: TimeInterval?
    var createdAt: Date
    /// Set when this timer was given a time of day rather than a length. Reset
    /// resolves it again: "@5pm" means five o'clock every time, while the length
    /// it worked out to when you set it goes stale the moment the clock moves.
    var target: ClockTarget?
    /// The words this timer was created from, kept so reset can hand them back
    /// to the editor.
    var input: String?
    /// How the countdown reads, in the bar and in the panel. Per timer, not an
    /// app setting: a 2h block wants "34%" — how much is left, at a glance —
    /// while a 3 minute egg wants the seconds.
    var display: DisplayMode = .clock

    /// Which way the clock reads: time left, falling to 0:00, or time gone,
    /// climbing to the full duration. The timer underneath is the same either
    /// way — it still ends at `endsAt` — and so is the ring.
    var direction: Direction = .down

    /// Whether the clock says what it is out of: "8:04 / 15:00", or
    /// "8:04 to 3pm". Per timer, like `display`, and independent of it.
    var showTotal: Bool = false

    /// Interval mode: the run cut into named segments, in order. nil is off.
    /// Each segment holds only where it starts, in elapsed seconds; it ends
    /// where the next one starts, and the last ends at the timer's own elapsed
    /// time — so pausing, stopping and finishing need no bookkeeping here.
    var intervals: [Interval]?

    /// Ended by hand, before the buzzer. Frozen like a pause, but over: the
    /// panel shows the intervals, and only reset or clear go on from here.
    var stopped: Bool = false

    /// A tone every this many seconds into the run. Nothing to do with
    /// intervals: either works without the other. nil is silent.
    var chimeEvery: TimeInterval?

    /// What a voice says after each chime. Rides on the chime; silent
    /// without one.
    var voice: Voice = .off

    /// A chain: each step's length, in order. When a step rings, the next
    /// starts at once — counted from the moment it rang, so a chain never
    /// drifts by however late the alarm was dealt with. nil is a single timer.
    var chain: [TimeInterval]?
    /// The step running now, an index into `chain`.
    var step: Int = 0
    /// After the last step comes the first again, for ever.
    var repeats: Bool = false
    /// Which time round a repeating chain is on, from 1.
    var round: Int = 1

    /// Everything set from the ⋯ menu: how the timer reads, interval mode and
    /// the chime. Carried across reset and across a new duration in the same slot.
    struct Options: Codable, Equatable {
        var display: DisplayMode
        var direction: Direction
        var showTotal: Bool
        var intervals: Bool
        var chimeEvery: TimeInterval?
        var voice: Voice = .off
    }

    var options: Options {
        get { Options(display: display, direction: direction, showTotal: showTotal,
                      intervals: intervals != nil, chimeEvery: chimeEvery, voice: voice) }
        set {
            display = newValue.display
            direction = newValue.direction
            showTotal = newValue.showTotal
            intervals = newValue.intervals ? (intervals ?? [Interval(name: "", start: 0)]) : nil
            chimeEvery = newValue.chimeEvery
            voice = newValue.voice
        }
    }

    /// Off; "1 of 4"; or the clock read aloud, "5 minutes remaining" counting
    /// down and "5 minutes done" counting up.
    enum Voice: String, Codable, CaseIterable, Identifiable {
        case off, count, duration, time

        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: "Off"
            case .count: "Count"
            case .duration: "Duration"
            case .time: "Time"
            }
        }
    }

    struct Interval: Codable, Equatable {
        var name: String
        var start: TimeInterval
    }

    enum DisplayMode: String, Codable {
        case clock, percent
    }

    enum Direction: String, Codable, CaseIterable, Identifiable {
        case down, up

        var id: String { rawValue }
    }

    private enum CodingKeys: String, CodingKey {
        case id, tag, duration, endsAt, pausedRemaining, createdAt, target, input, display, direction, showTotal
        case intervals, stopped, chimeEvery, voice
        case chain, step, repeats, round
    }

    /// `display`, `direction` and `showTotal` arrived after timers were already
    /// on disk; a file without them is a clock counting down, not an unreadable
    /// one.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        tag = try c.decodeIfPresent(String.self, forKey: .tag)
        duration = try c.decode(TimeInterval.self, forKey: .duration)
        endsAt = try c.decodeIfPresent(Date.self, forKey: .endsAt)
        pausedRemaining = try c.decodeIfPresent(TimeInterval.self, forKey: .pausedRemaining)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        target = try c.decodeIfPresent(ClockTarget.self, forKey: .target)
        input = try c.decodeIfPresent(String.self, forKey: .input)
        display = try c.decodeIfPresent(DisplayMode.self, forKey: .display) ?? .clock
        direction = try c.decodeIfPresent(Direction.self, forKey: .direction) ?? .down
        showTotal = try c.decodeIfPresent(Bool.self, forKey: .showTotal) ?? false
        intervals = try c.decodeIfPresent([Interval].self, forKey: .intervals)
        stopped = try c.decodeIfPresent(Bool.self, forKey: .stopped) ?? false
        chimeEvery = try c.decodeIfPresent(TimeInterval.self, forKey: .chimeEvery)
        voice = try Self.decodeVoice(decoder)
        chain = try c.decodeIfPresent([TimeInterval].self, forKey: .chain)
        step = try c.decodeIfPresent(Int.self, forKey: .step) ?? 0
        repeats = try c.decodeIfPresent(Bool.self, forKey: .repeats) ?? false
        round = try c.decodeIfPresent(Int.self, forKey: .round) ?? 1
    }

    init(
        duration: TimeInterval,
        tag: String? = nil,
        target: ClockTarget? = nil,
        input: String? = nil,
        display: DisplayMode = .clock,
        direction: Direction = .down,
        showTotal: Bool = false,
        voice: Voice = .off,
        now: Date = Date()
    ) {
        self.id = UUID()
        self.tag = tag
        self.duration = duration
        self.endsAt = Self.onSecond(now.addingTimeInterval(duration))
        self.pausedRemaining = nil
        self.createdAt = now
        self.target = target
        self.input = input
        self.display = display
        self.direction = direction
        self.showTotal = showTotal
        self.voice = voice
    }

    /// End dates are snapped to a whole second so every timer's display rolls
    /// over on the same boundary — two timers started 400ms apart would
    /// otherwise flip their digits 400ms apart.
    ///
    /// Down, not to nearest: the label rounds remaining time up, so an end date
    /// even slightly past `now + duration` renders a 25:00 timer as "25:01".
    /// The cost is firing up to a second early, which no one can perceive; a
    /// wrong number on screen at the moment you set the timer is obvious.
    private static func onSecond(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
    }

    var isPaused: Bool { pausedRemaining != nil }

    /// Held at its full duration: reset, or never started. Mechanically paused,
    /// but "paused" describes a timer stopped partway — this one has not run.
    var isReady: Bool { pausedRemaining == duration }

    func remaining(at now: Date = Date()) -> TimeInterval {
        if let pausedRemaining { return pausedRemaining }
        guard let endsAt else { return 0 }
        return max(0, endsAt.timeIntervalSince(now))
    }

    /// The seconds the clock shows, in this timer's direction. Counting up is
    /// taken off the whole-second remainder, so both directions roll over on
    /// the same tick and a timer just set reads 0:00, not 0:01.
    func clockValue(at now: Date = Date()) -> TimeInterval {
        let remaining = remaining(at: now)
        switch direction {
        case .down: return remaining
        case .up: return max(0, duration.rounded(.up) - remaining.rounded(.up))
        }
    }

    /// A clock reading with what it is out of: "8:04 / 15:00", or for a timer
    /// set to a time of day, "8:04 to 3pm" — the length it worked out to is
    /// not what was asked for. Without `showTotal`, just the clock.
    func clock(_ value: TimeInterval, showTotal: Bool? = nil) -> String {
        let showTotal = showTotal ?? self.showTotal
        let clock = Parser.clock(for: value)
        guard showTotal else { return clock }
        if let target { return "\(clock) to \(target.shortLabel())" }
        return "\(clock) / \(Parser.clock(for: duration))"
    }

    /// Whole seconds run so far, on the same tick as the clock.
    func elapsed(at now: Date = Date()) -> TimeInterval {
        max(0, duration.rounded(.up) - remaining(at: now).rounded(.up))
    }

    /// Over, one way or the other: the buzzer went, or it was stopped.
    func isOver(at now: Date = Date()) -> Bool { stopped || hasFired(at: now) }

    /// How many chimes the run has earned by now — 0 until the first. nil
    /// when nothing should chime: no chime set, or not counting. The buzzer
    /// is never a chime: once over, nothing is due.
    ///
    /// Chimes land on round numbers of what the clock shows. Counting down,
    /// that is time left: 31:00 chiming every 3 min goes at 30:00, 27:00… —
    /// not 28:00, 25:00, as counting from the start would. Counting up, it is
    /// time done: 3:00, 6:00…
    func chimesDue(at now: Date = Date()) -> Int? {
        guard let every = chimeEvery, every > 0, !isPaused, !isOver(at: now) else { return nil }
        switch direction {
        case .down:
            let left = remaining(at: now).rounded(.up)
            return chimeTotal - Int((left / every).rounded(.up))
        case .up:
            return Int((elapsed(at: now) / every).rounded(.down))
        }
    }

    /// What the voice says at the `count`th chime, or nil for nothing.
    /// `now` is the time of day the time voice reads out.
    func spoken(atChime count: Int, at now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let every = chimeEvery, every > 0, count > 0 else { return nil }
        switch voice {
        case .off:
            return nil
        case .count:
            let total = chimeTotal
            return total > 0 ? "\(count) of \(total)" : nil
        case .duration:
            switch direction {
            case .down: return "\(Self.spoken(Double(max(0, chimeTotal - count)) * every)) remaining"
            case .up: return "\(Self.spoken(Double(count) * every)) done"
            }
        case .time:
            return Self.spokenTime(now, calendar: calendar)
        }
    }

    /// The time of day as said aloud: "3:27 PM", and on the hour just
    /// "3 PM" — ":00" is noise. Seconds never.
    static func spokenTime(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let hour = parts.hour ?? 0, minute = parts.minute ?? 0
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        let suffix = hour < 12 ? "AM" : "PM"
        return minute == 0 ? "\(twelve) \(suffix)" : String(format: "%d:%02d %@", twelve, minute, suffix)
    }

    /// "2 minutes 30 seconds"; past an hour, "1 hour 5 minutes" — seconds
    /// there are more words than they are worth.
    static func spoken(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var pieces: [String] = []
        if h > 0 { pieces.append(unit(h, "hour")) }
        if m > 0 { pieces.append(unit(m, "minute")) }
        if s > 0, h == 0 { pieces.append(unit(s, "second")) }
        return pieces.isEmpty ? "0 seconds" : pieces.joined(separator: " ")
    }

    /// How many stretches the whole run holds, the last one ending at the
    /// buzzer: 1:00:00 chiming every 30 sec holds 120, so chimes say "1 of 120"
    /// up to "119 of 120" and the buzzer is the 120th. 2:05 holds 5.
    var chimeTotal: Int {
        guard let every = chimeEvery, every > 0 else { return 0 }
        return Int((duration.rounded(.up) / every).rounded(.up))
    }

    /// Each segment with its length; the last one runs to now.
    func segments(at now: Date = Date()) -> [(name: String, length: TimeInterval)] {
        guard let intervals else { return [] }
        let end = elapsed(at: now)
        return intervals.enumerated().map { index, interval in
            let next = index + 1 < intervals.count ? intervals[index + 1].start : end
            return (interval.name, max(0, next - interval.start))
        }
    }

    /// The segments as a Markdown table, ready to paste. Unnamed ones are
    /// numbered, so the table never has a blank cell.
    func intervalsMarkdown(at now: Date = Date()) -> String {
        let segments = segments(at: now)
        var lines = ["## \(tag.map { "#\($0)" } ?? "Intervals")", "", "| # | Interval | Time |", "|---|---|---|"]
        for (index, segment) in segments.enumerated() {
            let name = segment.name.trimmingCharacters(in: .whitespaces)
            let cell = (name.isEmpty ? "Interval \(index + 1)" : name).replacingOccurrences(of: "|", with: "\\|")
            lines.append("| \(index + 1) | \(cell) | \(Parser.clock(for: segment.length)) |")
        }
        lines.append("| | **Total** | **\(Parser.clock(for: elapsed(at: now)))** |")
        return lines.joined(separator: "\n")
    }

    func hasFired(at now: Date = Date()) -> Bool {
        !isPaused && remaining(at: now) <= 0
    }

    /// How far along, as a whole percentage climbing from 0 to 100. Rounded
    /// down: a timer with any time on it never reads 100%, and one just started
    /// reads 0%, not 1%.
    func percentElapsed(at now: Date = Date()) -> Int {
        Int((progress(at: now) * 100).rounded(.down))
    }

    /// 0 at the start, 1 at the buzzer. Drives the ring.
    func progress(at now: Date = Date()) -> Double {
        guard duration > 0 else { return 1 }
        return min(1, max(0, 1 - remaining(at: now) / duration))
    }

    /// Holds the whole second on screen, not the exact remainder. `resume` snaps
    /// the end date down, so a fraction kept here could tip it into the next
    /// second: the clock would skip ahead on play, and every pause would add
    /// time nobody ran to the running interval.
    mutating func pause(at now: Date = Date()) {
        guard !isPaused else { return }
        pausedRemaining = min(duration, remaining(at: now).rounded(.up))
        endsAt = nil
    }

    mutating func resume(at now: Date = Date()) {
        guard let pausedRemaining else { return }
        endsAt = Self.onSecond(now.addingTimeInterval(pausedRemaining))
        self.pausedRemaining = nil
    }

    /// Back to the full duration and held there: reset puts the timer where it
    /// started, it does not start it. Pressing play is the separate decision.
    ///
    /// A timer set to a time of day resets to that time as it stands now, not to
    /// the length it once was — resetting a "@5pm" timer at 4:30 gives half an
    /// hour, not the two hours it ran for when you set it at three.
    mutating func restart(at now: Date = Date()) {
        if let target, let interval = target.interval(from: now) {
            duration = interval
        }
        pausedRemaining = duration
        endsAt = nil
        stopped = false
        if intervals != nil { intervals = [Interval(name: "", start: 0)] }
        if let chain {
            step = 0
            round = 1
            duration = chain[0]
            pausedRemaining = duration
        }
    }

    // MARK: - Chains

    /// Something comes after this step: a later one, or the first again.
    var hasNextStep: Bool {
        guard let chain, !stopped else { return false }
        return repeats || step + 1 < chain.count
    }

    /// "2/3", "↻2", "2/3 ↻2" — where in the chain this is. nil for a single timer.
    var stepLabel: String? {
        guard let chain else { return nil }
        let place = chain.count > 1 ? "\(step + 1)/\(chain.count)" : nil
        let lap = repeats ? "↻\(round)" : nil
        return [place, lap].compactMap { $0 }.joined(separator: " ")
    }

    /// The next step, started from where this one ended rather than from now.
    mutating func advance(at now: Date = Date()) {
        guard let chain, hasNextStep else { return }
        let from = endsAt ?? now
        step += 1
        if step == chain.count { step = 0; round += 1 }
        duration = chain[step]
        endsAt = from.addingTimeInterval(duration)
        pausedRemaining = nil
        if intervals != nil { intervals = [Interval(name: "", start: 0)] }
    }

    /// Runs the chain forward over time that passed unseen — asleep, or the
    /// app closed — so it lands on the step that would be running now. Whole
    /// rounds of a repeating chain are skipped in one go.
    mutating func catchUp(to now: Date = Date()) {
        guard let chain, !isPaused else { return }
        while hasFired(at: now), hasNextStep {
            if repeats, step == chain.count - 1, let endsAt {
                let cycle = chain.reduce(0, +)
                let rounds = Int((now.timeIntervalSince(endsAt) / cycle).rounded(.down))
                self.endsAt = endsAt.addingTimeInterval(Double(rounds) * cycle)
                round += rounds
            }
            advance(at: now)
        }
    }
}

extension TimerItem.Options {
    /// The voice arrived after options were already on disk.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        display = try c.decode(TimerItem.DisplayMode.self, forKey: .display)
        direction = try c.decode(TimerItem.Direction.self, forKey: .direction)
        showTotal = try c.decode(Bool.self, forKey: .showTotal)
        intervals = try c.decode(Bool.self, forKey: .intervals)
        chimeEvery = try c.decodeIfPresent(TimeInterval.self, forKey: .chimeEvery)
        voice = try TimerItem.decodeVoice(decoder)
    }
}

extension TimerItem {
    /// `voice`, or the on/off `voiceCount` it replaced — on was the count.
    private enum VoiceKeys: String, CodingKey { case voice, voiceCount }

    fileprivate static func decodeVoice(_ decoder: Decoder) throws -> Voice {
        let c = try decoder.container(keyedBy: VoiceKeys.self)
        if let voice = try c.decodeIfPresent(Voice.self, forKey: .voice) { return voice }
        return try c.decodeIfPresent(Bool.self, forKey: .voiceCount) == true ? .count : .off
    }
}
