import AppKit

/// cuelume's "ready" and "success" cues for recording start and submission
/// (Default theme, MIT, see Sounds/cuelume-LICENSE.txt).
@MainActor
enum DictateRecordingCue {
    /// Loaded once so each cue plays without repeated disk reads.
    private static let readySound = loadSound(named: "cuelume-ready")
    private static let successSound = loadSound(named: "cuelume-success")

    /// The microphone is actually recording, rather than just key-down.
    static func playReady() {
        play(readySound)
    }

    /// The recording was submitted and transcription is beginning.
    static func playSuccess() {
        play(successSound)
    }

    private static func play(_ sound: NSSound?) {
        guard DictatePreferences.shared.recordingSoundsEnabled else { return }
        readySound?.stop()
        successSound?.stop()
        sound?.volume = Float(DictatePreferences.shared.recordingSoundVolumePercent) / 100
        sound?.play()
    }

    private static func loadSound(named name: String) -> NSSound? {
        Bundle.main.url(forResource: name, withExtension: "wav")
            .flatMap { NSSound(contentsOf: $0, byReference: false) }
    }
}
