import AudioToolbox
import CoreAudio
import Foundation

/// Selects the input before starting audio I/O. AVAudioEngine.inputNode
/// first binds the default input, which can block on AirPods even when the
/// caller immediately asks to use the built-in microphone instead.
final class DeviceMicrophoneCapture {
    struct Failure: LocalizedError {
        let operation: String
        let status: OSStatus
        var errorDescription: String? { "\(operation) failed (\(status))" }
    }

    private var queue: AudioQueueRef?
    private let callbacks = DispatchQueue(label: "SuperMicrophone.device-input")

    func start(deviceUID: CFString, samples: @escaping (Data) -> Void) throws -> Double {
        // Audio Queue converts the explicitly selected input to a fixed mono
        // stream, so a device's hardware format cannot invalidate our tap.
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        var created: AudioQueueRef?
        try check(AudioQueueNewInputWithDispatchQueue(&created, &format, 0, callbacks) { queue, buffer, _, _, _ in
            if buffer.pointee.mAudioDataByteSize > 0 {
                samples(Data(bytes: buffer.pointee.mAudioData, count: Int(buffer.pointee.mAudioDataByteSize)))
            }
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }, "Create microphone queue")
        guard let created else { throw Failure(operation: "Create microphone queue", status: kAudio_ParamError) }
        queue = created
        do {
            var uid = deviceUID
            try check(AudioQueueSetProperty(created, kAudioQueueProperty_CurrentDevice, &uid, UInt32(MemoryLayout<CFString>.size)), "Select microphone")
            for _ in 0..<3 {
                var buffer: AudioQueueBufferRef?
                try check(AudioQueueAllocateBuffer(created, 1_024 * 4, &buffer), "Allocate microphone buffer")
                guard let buffer else { throw Failure(operation: "Allocate microphone buffer", status: kAudio_MemFullError) }
                try check(AudioQueueEnqueueBuffer(created, buffer, 0, nil), "Queue microphone buffer")
            }
            try check(AudioQueueStart(created, nil), "Start microphone")
            return format.mSampleRate
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        guard let queue else { return }
        self.queue = nil
        AudioQueueStop(queue, true)
        AudioQueueDispose(queue, true)
    }

    deinit { stop() }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw Failure(operation: operation, status: status) }
    }
}
