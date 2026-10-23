import AppKit

/// Played once the microphone is actually recording, not at key-down:
/// cuelume's "ready" cue (Default theme, MIT, see Sounds/cuelume-LICENSE.txt).
@MainActor
enum DictateRecordingCue {
    /// Loaded once so it plays without a disk read.
    private static let sound: NSSound? = Bundle.main
        .url(forResource: "cuelume-ready", withExtension: "wav")
        .flatMap { NSSound(contentsOf: $0, byReference: false) }

    static func play() {
        sound?.stop()
        sound?.play()
    }
}
