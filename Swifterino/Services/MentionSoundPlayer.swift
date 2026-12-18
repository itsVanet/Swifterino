import AppKit

/// Keeps mention pings audible when several messages arrive in quick
/// succession. `NSSound` does not restart an instance that is already
/// playing, so every notification gets its own copy and waits its turn.
final class MentionSoundPlayer: NSObject, NSSoundDelegate {
    /// One queue for mention, whisper and preview sounds, so they never cut
    /// each other off.
    static let shared = MentionSoundPlayer()

    private var pendingSounds: [NSSound] = []
    private var currentSound: NSSound?

    /// Queues `soundName` (a system or user Sounds-folder sound) at `volume`
    /// (0...1). An unavailable name falls back to "Glass".
    func enqueue(soundName: String, volume: Double) {
        dispatchPrecondition(condition: .onQueue(.main))
        // Streamer Mode: no alert sounds at all.
        guard !AppSettings.shared.streamerMode else { return }
        guard let template = NSSound(named: NSSound.Name(soundName)) ?? NSSound(named: NSSound.Name("Glass")),
              let sound = template.copy() as? NSSound else { return }
        sound.volume = Float(min(max(volume, 0), 1))
        sound.delegate = self
        pendingSounds.append(sound)
        playNextIfNeeded()
    }

    private func playNextIfNeeded() {
        guard currentSound == nil, !pendingSounds.isEmpty else { return }
        let sound = pendingSounds.removeFirst()
        currentSound = sound
        // A failed start has no delegate callback; discard it so a later
        // mention is not blocked behind an unavailable system sound.
        guard sound.play() else {
            currentSound = nil
            playNextIfNeeded()
            return
        }
    }

    func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        guard sound === currentSound else { return }
        currentSound = nil
        DispatchQueue.main.async { [weak self] in
            self?.playNextIfNeeded()
        }
    }
}
