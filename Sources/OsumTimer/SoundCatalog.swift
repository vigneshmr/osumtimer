import AppKit
import Observation

/// The sounds available as an alarm tone.
///
/// Two sources. The app ships its own — soft, slow-decaying tones synthesised
/// by `scripts/make-sounds.swift` into the bundle's Resources — and macOS keeps
/// its fourteen as loose files in two system-wide directories. `NSSound(named:)`
/// searches the main bundle first and then those directories, so a bare name
/// resolves wherever it lives. `~/Library/Sounds` is deliberately not scanned:
/// under the App Sandbox `NSHomeDirectory()` points into the app's container,
/// so the lookup would find nothing anyway.
enum SoundCatalog {
    /// Short, bright, and not a notification chime. Lives here rather than on
    /// `Preferences` so the alarm path can reach it without hopping to the main
    /// actor.
    static let fallback = "Pop"

    private static let systemDirectories = [
        "/Library/Sounds",         // installed for everyone
        "/System/Library/Sounds",  // the fourteen that ship with macOS
    ]

    private static let playable: Set<String> = ["aiff", "aif", "wav", "m4a", "caf", "mp3"]

    /// Bundled sounds named this way are chimes, not alarms.
    static let cuePrefix = "Cue-"
    static let fallbackCue = "Cue-Glass"

    /// The app's own alarm sounds, alphabetical. Empty under `swift run`,
    /// which has no bundle to carry them.
    static func bundledNames() -> [String] {
        allBundled().filter { !$0.hasPrefix(cuePrefix) }
    }

    /// The short, mild tones a chime can play, alphabetical. Under
    /// `swift run`, with no bundle, a few quiet system sounds stand in.
    static func cueNames() -> [String] {
        let cues = allBundled().filter { $0.hasPrefix(cuePrefix) }
        return cues.isEmpty ? ["Pop", "Tink", "Morse"].filter { NSSound(named: $0) != nil } : cues
    }

    /// What a sound is called on screen: a cue without its prefix.
    static func displayName(_ name: String) -> String {
        name.hasPrefix(cuePrefix) ? String(name.dropFirst(cuePrefix.count)) : name
    }

    private static func allBundled() -> [String] {
        names(in: [Bundle.main.resourcePath].compactMap { $0 })
    }

    /// The system's sounds, alphabetical, minus any the bundle shadows.
    static func systemNames() -> [String] {
        let bundled = Set(allBundled())
        return names(in: systemDirectories).filter { !bundled.contains($0) }
    }

    /// Sound names, alphabetical, without duplicates or file extensions.
    private static func names(in directories: [String]) -> [String] {
        var seen = Set<String>()
        var found: [String] = []

        for directory in directories {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            for file in contents {
                let url = URL(fileURLWithPath: file)
                guard playable.contains(url.pathExtension.lowercased()) else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                // A name that AppKit cannot resolve would be a dead entry in the
                // list, so only offer what will actually play.
                guard !seen.contains(name), NSSound(named: name) != nil else { continue }
                seen.insert(name)
                found.append(name)
            }
        }

        return found.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

}

/// The sound being auditioned in Settings, if any.
///
/// A preview is one sound at a time and always interruptible: whatever starts a
/// new one stops the old one, and the window closing stops it outright — a sound
/// you cannot see the source of is a sound you cannot turn off.
@MainActor
@Observable
final class SoundPreview {
    static let shared = SoundPreview()

    /// The name currently sounding. Drives the button's play/stop face, so it is
    /// cleared when the sound ends on its own as well as when it is stopped.
    private(set) var playing: String?

    private var sound: NSSound?
    private var end: DispatchWorkItem?

    private init() {}

    /// What the button does: press it while a sound is playing and it stops.
    func toggle(_ name: String) {
        if playing == name { stop() } else { play(name) }
    }

    func play(_ name: String) {
        stop()
        guard let sound = NSSound(named: name) else { return }
        self.sound = sound
        playing = name
        sound.volume = Volume.gain(for: Preferences.shared.volumeLevel)
        sound.play()

        // NSSound reports when it finishes only through a delegate, which means
        // an NSObject; its own duration says the same thing without one. Being a
        // frame out only means the button's face changes a frame late.
        let work = DispatchWorkItem { [weak self] in self?.stop() }
        end = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, sound.duration), execute: work)
    }

    func stop() {
        end?.cancel()
        end = nil
        sound?.stop()
        sound = nil
        playing = nil
    }
}
