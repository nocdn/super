import AVFoundation
import Foundation

/// cuelume's "ready" and "success" cues for recording start and submission
/// (Default theme, MIT, see Sounds/cuelume-LICENSE.txt).
@MainActor
enum DictateRecordingCue {
    private enum Cue: String, Sendable {
        case ready = "cuelume-ready"
        case success = "cuelume-success"
    }

    private static let player = Player()

    /// The microphone is actually recording, rather than just key-down.
    static func playReady() {
        play(.ready)
    }

    /// The recording was submitted and transcription is beginning.
    static func playSuccess() {
        play(.success)
    }

    private static func play(_ cue: Cue) {
        let preferences = DictatePreferences.shared
        guard preferences.recordingSoundsEnabled else { return }
        let volume = Float(preferences.recordingSoundVolumePercent) / 100
        player.play(cue, volume: volume)
    }

    /// Confines CoreAudio output startup to a dedicated background queue so
    /// waking an idle output device never stalls capture start or release-to-
    /// transcription on the main thread.
    private nonisolated final class Player: @unchecked Sendable {
        private let queue = DispatchQueue(
            label: "bartoszbak.org.Super.dictate-cue",
            qos: .userInteractive
        )
        private var cachedData: [Cue: Data] = [:]
        private var activePlayer: AVAudioPlayer?

        func play(_ cue: Cue, volume: Float) {
            queue.async { [self] in
                activePlayer?.stop()
                activePlayer = nil
                guard let data = audioData(for: cue),
                      let audioPlayer = try? AVAudioPlayer(data: data) else { return }
                audioPlayer.volume = volume
                audioPlayer.play()
                activePlayer = audioPlayer
            }
        }

        private func audioData(for cue: Cue) -> Data? {
            if let cached = cachedData[cue] { return cached }
            guard let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "wav"),
                  let data = try? Data(contentsOf: url) else { return nil }
            cachedData[cue] = data
            return data
        }
    }
}
