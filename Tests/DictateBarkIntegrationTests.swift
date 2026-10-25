import Foundation
import MLX

// Standalone checks for the native Bark 3.0 Pro runtime: no app preferences,
// Keychain or cloud clients are linked; only the model files are read.
// usage: Checks MODEL_DIRECTORY [MANIFEST.jsonl OUTPUT.jsonl [PASSES]]
//        Checks --download EMPTY_DIRECTORY   (fetches the pinned files there first)
// A manifest line is {"id": ..., "path": "mono 16 kHz WAV"}; each pass writes
// id, text and seconds per clip, for scoring and timing.

enum DictateProvider { case localParakeet }
enum DictateTranscriptionError: Error {
    case emptyAudio
    case recordingTooLarge(DictateProvider)
}
enum SuperLog {
    static func info(_ message: String) { print(message) }
    static func warning(_ message: String) { print(message) }
}

@main
private enum DictateBarkIntegrationTests {
    static func main() async throws {
        var arguments = CommandLine.arguments
        precondition(arguments.count >= 2, "usage: Checks MODEL_DIRECTORY [MANIFEST OUTPUT [PASSES]]")
        if arguments[1] == "--lifecycle" {
            try await verifySelectionLifecycle()
            return
        }
        if arguments[1] == "--download" {
            arguments.remove(at: 1)
            let target = URL(fileURLWithPath: arguments[1])
            precondition(!FileManager.default.fileExists(atPath: target.path), "Download into a new directory")
            let started = Date()
            let reported = Progress()
            try await DictateBarkFiles.download(into: target) { fraction in reported.note(fraction) }
            for file in DictateBarkFiles.files {
                let url = target.appendingPathComponent(file.path)
                let digest = try DictateFileDownload.sha256(of: url)
                precondition(digest == file.sha256, "Checksum: \(file.path)")
            }
            precondition(!FileManager.default.fileExists(atPath: target.path + ".download"), "Staging folder left behind")
            precondition(reported.last == 1 && reported.count > 10, "Progress was not reported")
            print("Downloaded in \(Int(Date().timeIntervalSince(started))) s with \(reported.count) progress updates")
        }
        let directory = URL(fileURLWithPath: arguments[1])

        // WAV parsing: Dictate's own format round-trips; other formats are refused.
        let samples: [Int16] = [0, 16_384, -16_384, 32_767, -32_768]
        precondition(DictateBarkModel.samples(fromWAV: wav(samples)) == samples.map { Float($0) / 32_768 })
        precondition(DictateBarkModel.samples(fromWAV: wav(samples, sampleRate: 44_100)) == nil)
        precondition(DictateBarkModel.samples(fromWAV: Data("not a wav".utf8)) == nil)

        var started = Date()
        let model = try DictateBarkModel(directory: directory)
        print("Loaded in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        started = Date()
        model.warmUp()
        print("Warmed up in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        precondition(model.transcribe([]).isEmpty, "Empty audio has no words")
        // Pure digital silence decodes to "Yeah." in the reference
        // implementation too; Dictate trims silence and drops empty audio first.
        // A long tone exercises a long encoder pass and decoding end to end.
        let tone = (0 ..< 35 * 16_000).map { Float(sin(Double($0) * 0.05)) * 0.01 }
        started = Date()
        _ = model.transcribe(tone)
        print("35 s tone in \(Int(Date().timeIntervalSince(started) * 1000)) ms")

        if arguments.count >= 4 {
            let rows = try String(contentsOfFile: arguments[2], encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
            let passes = arguments.count >= 5 ? Int(arguments[4])! : 1
            FileManager.default.createFile(atPath: arguments[3], contents: nil)
            let output = try FileHandle(forWritingTo: URL(fileURLWithPath: arguments[3]))
            for pass in 0 ..< passes {
                for row in rows {
                    let data = try Data(contentsOf: URL(fileURLWithPath: row["path"] as! String))
                    guard let audio = DictateBarkModel.samples(fromWAV: data) else {
                        preconditionFailure("Not a mono 16 kHz 16-bit WAV: \(row["path"]!)")
                    }
                    let start = Date()
                    let text = model.transcribe(audio)
                    let record: [String: Any] = [
                        "id": row["id"]!, "pass": pass, "text": text,
                        "secs": Date().timeIntervalSince(start), "audioSeconds": Double(audio.count) / 16_000,
                    ]
                    output.write(try JSONSerialization.data(withJSONObject: record) + Data([0x0A]))
                }
            }
            try output.close()
            print("Transcribed \(rows.count) clips × \(passes)")
        }
        print("Native Bark integration checks passed")
    }

    @MainActor private static func verifySelectionLifecycle() async throws {
        let baseline = Memory.activeMemory
        let engine = DictateBark(idleUnloadDelay: .seconds(120))
        let recording = UUID()
        engine.beginRecording(id: recording)
        try await engine.ensureReady()
        let loaded = Memory.activeMemory
        precondition(loaded > baseline + 512 * 1024 * 1024, "The actual model must be loaded for this check")
        engine.setSelected(false)
        try await Task.sleep(for: .milliseconds(30))
        precondition(engine.isReady, "Switching must preserve a model used by a recording")
        engine.endRecording(id: recording)
        try await waitForRelease(engine, baseline: baseline)
        print("Bark selection released GPU memory: \(loaded) -> \(Memory.activeMemory) active bytes; cache=\(Memory.cacheMemory)")

        engine.setSelected(true)
        try await engine.ensureReady()
        precondition(engine.isReady, "A released model must reload")
        engine.setSelected(false)
        engine.setSelected(true)
        try await Task.sleep(for: .milliseconds(30))
        precondition(engine.isReady, "Rapid reselection must cancel a pending release")
        engine.setSelected(false)
        try await waitForRelease(engine, baseline: baseline)
        print("Native Bark selection, recording protection, memory release and reload checks passed")
    }

    @MainActor private static func waitForRelease(_ engine: DictateBark, baseline: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while (engine.isReady || Memory.activeMemory > baseline + 64 * 1024 * 1024), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!engine.isReady && Memory.activeMemory <= baseline + 64 * 1024 * 1024,
                     "Switching must release the model's GPU buffers promptly")
        precondition(Memory.cacheMemory == 0, "Released weights must not stay in MLX's cache")
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func note(_ value: Double) { lock.withLock { values.append(value) } }
        var last: Double? { lock.withLock { values.last } }
        var count: Int { lock.withLock { values.count } }
    }

    private static func wav(_ samples: [Int16], sampleRate: Int = 16_000) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(samples.count * 2))
        for sample in samples { append(sample) }
        return data
    }
}
