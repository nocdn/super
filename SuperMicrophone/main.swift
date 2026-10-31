import AVFoundation
import CoreAudio
import Foundation

// Records the default microphone for Dictate in a process of its own.
//
// macOS's AirPods automatic switching rates an *app* that starts recording
// as an input source (501), which outranks an iPhone playing music (301), so
// the AirPods leave the iPhone. A bare tool without a bundle is rated as
// ambient audio (200), loses to the music, and the AirPods stay put. Super
// launches this tool, so recording still uses Super's microphone permission.
//
// Because it doesn't take the AirPods, their microphone would record silence
// while they're on the iPhone, so a Bluetooth default input is replaced by
// the Mac's built-in microphone.
//
// Protocol: commands on stdin, one per line: `start`, `stop`. Replies and
// audio on stdout, each frame [kind: UInt8][length: UInt32 LE][payload]:
//   F  started: sample rate (Float64 LE) then the device name (UTF-8)
//   A  mono Float32 LE samples at that rate
//   E  start failed: code (UInt8) then a UTF-8 message
//   C  the audio configuration changed; this recording is no longer valid
//   S  stopped (after `stop`)
// The tool exits when stdin closes.

enum Frame {
    static let started: UInt8 = 0x46
    static let audio: UInt8 = 0x41
    static let failed: UInt8 = 0x45
    static let configurationChanged: UInt8 = 0x43
    static let stopped: UInt8 = 0x53
}

enum FailureCode {
    static let noInputDevice: UInt8 = 1
    static let unsupportedInputFormat: UInt8 = 2
    static let engineDidNotStart: UInt8 = 3
}

let output = FileHandle.standardOutput
let writeQueue = DispatchQueue(label: "SuperMicrophone.write")

/// Only touched on `writeQueue`. Audio is written between the started
/// reply and `stop`, so no samples go out before the sample rate.
nonisolated(unsafe) var audioIsOpen = false

func send(_ kind: UInt8, _ payload: Data = Data()) {
    var frame = Data([kind])
    var length = UInt32(payload.count).littleEndian
    frame.append(Data(bytes: &length, count: 4))
    frame.append(payload)
    writeQueue.async {
        guard kind != Frame.audio || audioIsOpen else { return }
        do {
            try output.write(contentsOf: frame)
        } catch {
            exit(0)
        }
    }
}

func setAudioOpen(_ open: Bool) {
    writeQueue.async { audioIsOpen = open }
}

final class Recorder {
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?

    func start() {
        stop(reply: false)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        var deviceName = AudioDevices.defaultInput.flatMap(AudioDevices.name) ?? "default"
        if let builtIn = AudioDevices.builtInReplacementForBluetoothDefaultInput() {
            do {
                try input.auAudioUnit.setDeviceID(builtIn)
                deviceName = AudioDevices.name(of: builtIn) ?? "built-in microphone"
            } catch {
                deviceName += " (built-in microphone unavailable: \(error.localizedDescription))"
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            fail(FailureCode.noInputDevice, "no input device")
            return
        }
        guard format.commonFormat == .pcmFormatFloat32 else {
            fail(FailureCode.unsupportedInputFormat, "\(format)")
            return
        }
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            let stride = buffer.stride
            var mono = [Float](repeating: 0, count: frames)
            let scale = 1 / Float(channelCount)
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for frame in 0..<frames {
                    mono[frame] += samples[frame * stride] * scale
                }
            }
            send(Frame.audio, mono.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            send(Frame.configurationChanged)
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            fail(FailureCode.engineDidNotStart, error.localizedDescription)
            return
        }
        self.engine = engine
        var rate = format.sampleRate.bitPattern.littleEndian
        send(Frame.started, Data(bytes: &rate, count: 8) + Data(deviceName.utf8))
        setAudioOpen(true)
    }

    func stop(reply: Bool) {
        setAudioOpen(false)
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        engine = nil
        if reply {
            send(Frame.stopped)
        }
    }

    private func fail(_ code: UInt8, _ message: String) {
        send(Frame.failed, Data([code]) + Data(message.utf8))
    }
}

enum AudioDevices {
    static var defaultInput: AudioDeviceID? {
        let device: AudioDeviceID? = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        return device == kAudioObjectUnknown ? nil : device
    }

    static func builtInReplacementForBluetoothDefaultInput() -> AudioDeviceID? {
        guard let defaultInput else { return nil }
        let transport: UInt32? = value(defaultInput, kAudioDevicePropertyTransportType)
        guard transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE else {
            return nil
        }
        return devices().first { device in
            let transport: UInt32? = value(device, kAudioDevicePropertyTransportType)
            return transport == kAudioDeviceTransportTypeBuiltIn && inputStreamCount(of: device) > 0
        }
    }

    static func name(of device: AudioDeviceID) -> String? {
        var address = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    private static func devices() -> [AudioDeviceID] {
        var address = address(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices
    }

    private static func inputStreamCount(of device: AudioDeviceID) -> Int {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = address(selector)
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}

let recorder = Recorder()
while let line = readLine() {
    switch line {
    case "start": recorder.start()
    case "stop": recorder.stop(reply: true)
    default: break
    }
}
recorder.stop(reply: false)
writeQueue.sync {}
