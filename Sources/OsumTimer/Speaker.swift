import AppKit
import AVFoundation

/// Says a few words at a given volume.
///
/// The synthesizer only makes the audio; it is played as an `NSSound`, like the
/// bell and the chime, so one volume means the same thing for all three. Left
/// to play for itself, the synthesizer speaks through its own output, where the
/// volume it is asked for cannot be relied on.
///
/// Main thread only, which is also where the synthesizer calls back; the
/// delegate protocol is what asks for `Sendable`.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var buffers: [AVAudioPCMBuffer] = []
    private var volume: Double?
    private var earliest = Date.distantPast
    private var sound: NSSound?
    private var playWork: DispatchWorkItem?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Makes the audio straight away — it takes up to a second — and plays it
    /// once `delay` has passed. Replaces anything still being said.
    func say(_ words: String, voice: AVSpeechSynthesisVoice?, volume: Double?, after delay: TimeInterval) {
        stop()
        let utterance = AVSpeechUtterance(string: words)
        utterance.voice = voice
        current = utterance
        self.volume = volume
        earliest = Date().addingTimeInterval(delay)
        synthesizer.write(utterance) { [weak self] buffer in
            guard let self, self.current === utterance,
                  let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return }
            self.buffers.append(buffer)
        }
    }

    func stop() {
        current = nil
        buffers = []
        playWork?.cancel()
        playWork = nil
        sound?.stop()
        sound = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard utterance === current else { return }
        current = nil
        sound = Self.sound(from: buffers)
        buffers = []
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Read now, not when asked: the Mac's volume may have moved.
            self.sound?.volume = Volume.gain(for: self.volume)
            self.sound?.play()
        }
        playWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, earliest.timeIntervalSinceNow), execute: work)
    }

    /// By way of a file, the one form both sides speak.
    private static func sound(from buffers: [AVAudioPCMBuffer]) -> NSSound? {
        guard let format = buffers.first?.format else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? write(buffers, format: format, to: url)) != nil else { return nil }
        return NSSound(contentsOf: url, byReference: false)
    }

    /// On its own, so the file is let go of, and so closed, before it is read.
    private static func write(_ buffers: [AVAudioPCMBuffer], format: AVAudioFormat, to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        for buffer in buffers { try file.write(from: buffer) }
    }
}
