import AudioToolbox
import AVFoundation
import Foundation
import PhononCoreML
import CryptoKit

// Standalone native-runtime checks: no app preferences, Keychain or cloud
// clients are linked. The installed speech weights are the only app data read.
enum DictateProvider { case localParakeet }
enum DictateTranscriptionError: Error {
    case emptyAudio
    case recordingTooLarge(DictateProvider)
}
enum SuperLog { static func info(_ message: String) { print(message) } }

@main
private enum DictatePhononIntegrationTests {
    @MainActor static func main() async throws {
        precondition(DictatePhononModel.isInstalled, "Download the model before running native checks")
        for file in DictatePhononModel.files {
            let data = try Data(contentsOf: DictatePhononModel.directory.appendingPathComponent(file.path), options: .mappedIfSafe)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            precondition(hash == file.sha256, "Model asset differs from the pinned release: \(file.path)")
        }
        let engine = DictatePhonon.shared
        async let first: Void = engine.ensureReady()
        async let second: Void = engine.ensureReady()
        _ = try await (first, second)
        precondition(engine.isReady && !engine.isPreparing)
        do {
            _ = try await engine.transcribe(wavData: Data())
            preconditionFailure("Empty audio must fail")
        } catch DictateTranscriptionError.emptyAudio { }

        // Exactly 35 s previously overflowed the native encoder window. A
        // non-silent fixture exercises encoding, segmentation and decoding.
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("phonon-boundary-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: fixture) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 35 * 16_000)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.31)) * 0.001 }
        do {
            let file = try AVAudioFile(forWriting: fixture, settings: format.settings)
            try file.write(from: buffer)
        }
        _ = try await engine.transcribe(wavData: Data(contentsOf: fixture))
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--benchmark" {
            precondition(args.count == 3, "--benchmark MANIFEST OUTPUT")
            let rows = try String(contentsOfFile: args[1], encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
            let output = URL(fileURLWithPath: args[2])
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            for pass in 0..<3 {
                for row in rows {
                    let start = ContinuousClock.now
                    let data = try Data(contentsOf: URL(fileURLWithPath: row["path"] as! String))
                    let text = try await engine.transcribe(wavData: data)
                    let secs = (ContinuousClock.now - start) / .seconds(1)
                    let result: [String: Any] = ["id": row["id"]!, "pass": pass, "secs": secs, "text": text]
                    try handle.write(contentsOf: JSONSerialization.data(withJSONObject: result) + Data("\n".utf8))
                }
            }
            print("Native production path benchmark passed: \(rows.count) clips, three passes")
        } else {
            try await verifyIdleLifecycle(wavData: Data(contentsOf: fixture))
            for path in args {
                let text = try await engine.transcribe(wavData: Data(contentsOf: URL(fileURLWithPath: path)))
                precondition(!text.isEmpty, "Speech fixture returned no text")
                print("Speech fixture passed: \(URL(fileURLWithPath: path).lastPathComponent)")
            }
        }
        print("Native Phonon integration checks passed")
    }

    @MainActor private static func verifyIdleLifecycle(wavData: Data) async throws {
        let engine = DictatePhonon(idleUnloadDelay: .milliseconds(150))
        let firstRecording = UUID()
        engine.beginRecording(id: firstRecording)
        try await engine.ensureReady()
        try await Task.sleep(for: .milliseconds(350))
        precondition(engine.isReady, "An active recording must prevent idle unload")
        engine.endRecording(id: firstRecording)

        // Starting another hold before expiry cancels the previous deadline.
        try await Task.sleep(for: .milliseconds(75))
        let nextRecording = UUID()
        engine.beginRecording(id: nextRecording)
        try await Task.sleep(for: .milliseconds(350))
        precondition(engine.isReady, "A new recording must cancel a pending unload")
        engine.endRecording(id: nextRecording)
        await waitForUnload(engine)
        precondition(engine.statusText == "Not loaded · idle")

        // Inference must automatically reload a released model. Both calls
        // share startup and keep it resident until all work finishes.
        async let first = engine.transcribe(wavData: wavData)
        async let second = engine.transcribe(wavData: wavData)
        _ = try await (first, second)
        precondition(engine.isReady && !engine.isPreparing)
        await waitForUnload(engine)

        // Check release in the native worker, not just the published status.
        let worker = DictatePhononWorker()
        try await worker.prepare { _ in }
        await worker.unload()
        do {
            _ = try await worker.transcribe(wavData: wavData)
            preconditionFailure("The native transcriber must be released after unload")
        } catch DictatePhononError.runtimeUnavailable { }
        print("Idle unload, recording protection, automatic reload and native release passed")
    }

    @MainActor private static func waitForUnload(_ engine: DictatePhonon) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.isReady, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        precondition(!engine.isReady, "An idle model must unload after its timeout")
    }
}
