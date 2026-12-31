import AppKit
import AVFoundation
import UserNotifications

/// Alerting, layered.
///
/// Notifications alone are not enough: Focus modes silently swallow them, which is
/// fatal for a timer. So the sound is played directly by the app, never attached to
/// the notification, and the banner is best-effort on top.
final class Notifier {
    /// Held so a second alarm can cut the first one short rather than overlap it,
    /// and so anything that counts as "I heard you" can stop it early.
    private var sound: NSSound?

    /// Pending end of the current ring, cancelled whenever the sound is stopped.
    private var stopWork: DispatchWorkItem?

    /// `UNUserNotificationCenter.current()` traps in a bundle-less process
    /// (`swift run`, or the test runner, which has an id but no app), so
    /// notifications are only wired up inside a real .app.
    private var canNotify: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    func requestAuthorization() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// `named` is the alarm tone and `ringFor` how long it keeps sounding; the
    /// caller reads both from preferences, keeping this type unaware of settings.
    /// Returns how long the sound will actually play — the tone's own length
    /// when it plays once — so the menu bar can flash for exactly that long.
    @discardableResult
    func fire(tag: String?, duration: TimeInterval, sound named: String, ringFor seconds: TimeInterval) -> TimeInterval {
        let playing = playSound(named, ringFor: seconds)
        postNotification(tag: tag, duration: duration)
        return playing
    }

    /// The chime. Its own sound, so it never cuts an alarm short.
    private var cueSound: NSSound?

    /// Speaks the voice count. Kept alive here: a synthesizer that goes out
    /// of scope stops mid-word.
    private let voice = AVSpeechSynthesizer()
    private var speakWork: DispatchWorkItem?

    /// Plays a chime once, then speaks `words` once the tone has had its say,
    /// so the two never talk over each other.
    func cue(_ named: String, then words: String? = nil) {
        speakWork?.cancel()
        speakWork = nil
        let sound = NSSound(named: named) ?? NSSound(named: SoundCatalog.fallbackCue)
            ?? NSSound(named: SoundCatalog.fallback)
        cueSound?.stop()
        cueSound = sound
        sound?.play()
        guard let words else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.voice.stopSpeaking(at: .immediate)
            let utterance = AVSpeechUtterance(string: words)
            utterance.voice = Self.bestVoice()
            self.voice.speak(utterance)
        }
        speakWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(sound?.duration ?? 0, 2) + 0.1, execute: work)
    }

    /// The most natural voice installed for the system language. The system
    /// default is the compact Samantha, which sounds like a robot; premium and
    /// enhanced voices, where downloaded, sound like a person. Siri's own voices
    /// are skipped: they are listed but not always speakable outside Siri.
    static func bestVoice() -> AVSpeechSynthesisVoice? {
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let base = language.prefix(2)
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.hasPrefix(base) && !$0.identifier.contains(".siri.")
        }
        return candidates.max { a, b in
            let rank = { (v: AVSpeechSynthesisVoice) in (v.quality.rawValue, v.language == language ? 1 : 0) }
            return rank(a) < rank(b)
        } ?? AVSpeechSynthesisVoice(language: language)
    }

    /// Stops a ringing alarm. Called when you deal with the timer — the point of
    /// a long ring is to reach you, not to outlast you once it has.
    func silence() {
        stopWork?.cancel()
        stopWork = nil
        sound?.stop()
        sound = nil
    }

    private func playSound(_ named: String, ringFor seconds: TimeInterval) -> TimeInterval {
        // Resolved per alarm, not once at init: the preference can change, and a
        // sound the user has since deleted must still leave us with a beep.
        guard let sound = NSSound(named: named) ?? NSSound(named: SoundCatalog.fallback) else {
            NSSound.beep()
            return 1
        }
        silence()

        // The system sounds are all a second or two long, which is a chime, not
        // an alarm. Looping one turns it into something that keeps going until
        // it has your attention — no bundled audio needed.
        sound.loops = seconds > 0
        self.sound = sound
        sound.play()

        guard seconds > 0 else { return sound.duration }
        let work = DispatchWorkItem { [weak self] in
            self?.sound?.stop()
            self?.sound = nil
            self?.stopWork = nil
        }
        stopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        return seconds
    }

    private func postNotification(tag: String?, duration: TimeInterval) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = tag.map { "#\($0)" } ?? "Time"
        content.body = "\(Parser.echo(for: duration)) is up."
        content.interruptionLevel = .timeSensitive  // survives most Focus setups
        content.sound = nil                         // we play it ourselves

        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
