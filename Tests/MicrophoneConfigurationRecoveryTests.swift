import AVFoundation
import CoreAudio

@main
private enum MicrophoneConfigurationRecoveryTests {
    static func main() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        func action(device: AudioDeviceID = 78, currentFormat: AVAudioFormat? = nil, running: Bool = false, attempts: Int = 0) -> MicrophoneConfigurationRecovery.Action {
            MicrophoneConfigurationRecovery.action(
                originalDevice: 78, currentDevice: device,
                originalFormat: format, currentFormat: currentFormat ?? format,
                isRunning: running, restartAttempts: attempts
            )
        }
        // The startup route notification stops the engine even though it
        // still has the Mac's 48 kHz mic. Preserve the session and restart.
        precondition(action() == .restart)
        precondition(action(running: true) == .keepRecording)
        precondition(action(attempts: 2) == .restart)
        precondition(action(attempts: 3) == .invalidate, "do not loop forever on a broken device")
        precondition(action(running: true, attempts: 3) == .keepRecording)

        // Same-rate audio from another device is still a real route change.
        precondition(action(device: 333) == .invalidate)
        precondition(action(device: kAudioObjectUnknown) == .invalidate)
        for changed in [
            AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!,
            AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!,
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false)!,
        ] {
            precondition(action(currentFormat: changed) == .invalidate)
            precondition(action(currentFormat: changed, running: true) == .invalidate)
        }
        // Mono interleaved and planar formats have the same sample layout.
        let monoInterleaved = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: true)!
        precondition(action(currentFormat: monoInterleaved) == .restart)
        print("Microphone configuration recovery tests passed")
    }
}
