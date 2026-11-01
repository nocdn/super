import AVFoundation
import CoreAudio

enum MicrophoneConfigurationRecovery {
    enum Action: Equatable {
        case keepRecording
        case restart
        case invalidate
    }

    static let maximumRestartAttempts = 3

    /// The pipe's Float32 sample rate is fixed by the started frame. Only
    /// resume the same input in the same format; a real route/format change
    /// must invalidate rather than silently mix incompatible audio.
    static func action(
        originalDevice: AudioDeviceID,
        currentDevice: AudioDeviceID,
        originalFormat: AVAudioFormat,
        currentFormat: AVAudioFormat,
        isRunning: Bool,
        restartAttempts: Int
    ) -> Action {
        guard originalDevice != kAudioObjectUnknown,
              currentDevice == originalDevice,
              currentFormat.isEqual(originalFormat) else { return .invalidate }
        if isRunning { return .keepRecording }
        return restartAttempts < maximumRestartAttempts ? .restart : .invalidate
    }
}
