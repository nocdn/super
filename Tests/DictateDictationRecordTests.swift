import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import Foundation
import Vision

/// Links the real logger, OCR snapshot, and audio accumulator with stubs only
/// for app preferences, model lookup and UI access. No production preferences,
/// Keychain, microphone, screen capture, model or network is accessed.
@main
private enum DictateDictationRecordTests {
    /// Vision's error once macOS has deleted the model under a running app,
    /// and its refusal of a picture too small to read.
    private static func screenTextSurvivesALostModel() async throws {
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let picture = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)!.makeImage()!
        let lostModel = NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
        let tooSmall = NSError(domain: VNErrorDomain, code: VNErrorCode.invalidImage.rawValue)

        let direct = try await DictateScreenContext.readLines(
            in: picture, inProcess: { _ in ["direct"] }, inHelper: { _ in preconditionFailure("a working read needs no helper") }
        )
        precondition(direct == ["direct"])
        let rescued = try await DictateScreenContext.readLines(
            in: picture, inProcess: { _ in throw lostModel }, inHelper: { _ in ["helper"] }
        )
        precondition(rescued == ["helper"], "a lost model must fall back to the helper")
        do {
            _ = try await DictateScreenContext.readLines(
                in: picture, inProcess: { _ in throw tooSmall }, inHelper: { _ in preconditionFailure("no process can read it") }
            )
            preconditionFailure("Vision's refusal must reach the caller")
        } catch {
            precondition((error as NSError).domain == VNErrorDomain)
        }
    }

    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("super-record-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repeated = "Repeated café 🐈"
        let lines = [repeated, repeated] + (0..<120).map { "Line \($0): " + String(repeating: "long OCR text ", count: 8) }
        let snapshot = DictateScreenContext.Snapshot(recognizedLines: lines, captureMilliseconds: 12, ocrMilliseconds: 34)
        precondition(snapshot.fullText == lines.joined(separator: "\n"))
        precondition(snapshot.fullText.count > 6_000 && snapshot.text.count <= 6_000 && snapshot.truncated)
        precondition(snapshot.text.components(separatedBy: repeated).count == 2, "compact OCR still deduplicates")
        precondition(snapshot.fullText.components(separatedBy: repeated).count == 3, "full OCR preserves repetitions")
        let oversizedLine = String(repeating: "字", count: 7_000)
        let oversized = DictateScreenContext.Snapshot(recognizedLines: [oversizedLine, "tail"], captureMilliseconds: 0, ocrMilliseconds: 0)
        precondition(oversized.text.isEmpty && oversized.truncated && oversized.fullText == oversizedLine + "\ntail")
        let whitespace = DictateScreenContext.Snapshot(recognizedLines: ["  café  ", "", "café"], captureMilliseconds: 0, ocrMilliseconds: 0)
        precondition(whitespace.text == "café" && whitespace.fullText == "  café  \n\ncafé", "full OCR must preserve original recognized whitespace too")

        try await screenTextSurvivesALostModel()

        var samples = (0..<96_000).map { frame -> Float in
            let time = Double(frame) / 48_000
            return time < 0.3 || time >= 1.7 ? 0 : Float(sin(time * 2 * .pi * 173)) * 0.2
        }
        samples[0] = -0.0
        samples[1] = Float(bitPattern: 1)
        let accumulator = DictateAudioAccumulator(sampleRate: 48_000, preparesIncrementally: true)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_024)!
        for start in stride(from: 0, to: samples.count, by: 1_024) {
            let count = min(1_024, samples.count - start)
            buffer.frameLength = AVAudioFrameCount(count)
            for frame in 0..<count { buffer.floatChannelData![0][frame] = samples[start + frame] }
            precondition(!accumulator.append(from: buffer))
        }
        let capture = accumulator.seal()
        let retainedAt = DispatchTime.now().uptimeNanoseconds
        let original = try capture.retainOriginalAudio()
        let retainNanoseconds = DispatchTime.now().uptimeNanoseconds - retainedAt
        let prepared = try await capture.prepare()
        precondition(prepared.processedDuration < prepared.originalDuration, "fixture must actually trim edge silence")

        let log = DictateDictationLog(directory: directory)
        let legacy = "{\"event\":\"dictation\",\"id\":\"legacy\",\"screen\":\"old compact OCR\"}\n"
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("dictations.jsonl"))
        var context = makeContext(audio: prepared, original: original)
        // A late OCR result must be retained without blocking recordPaste.
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        let accessibility = DictateAccessibilityText.Snapshot(lines: ["Exact mlx-lm", "Shared"], elements: 9, truncated: false, milliseconds: 56)
        precondition(accessibility.text == "Exact mlx-lm\nShared")
        context = makeContext(audio: prepared, original: original, accessibility: Task { accessibility })
        let screen = Task<DictateScreenContext.Snapshot?, Never> {
            for await _ in gate { break }
            return snapshot
        }
        log.recordPaste("Cleaned text", context: context, provider: "test", transcriptionModel: "fixture", insertion: "clipboard", screen: screen)
        let recordsBeforeOCR = try records(in: directory)
        precondition(recordsBeforeOCR.count == 1, "late OCR must stay off the paste path")
        let backgroundStartedAt = DispatchTime.now().uptimeNanoseconds
        continuation.yield(()); continuation.finish()
        let record = try await waitForRecord(context.id, in: directory)
        let backgroundNanoseconds = DispatchTime.now().uptimeNanoseconds - backgroundStartedAt
        precondition(record["schemaVersion"] as? Int == 3)
        precondition(record["screenAccessibility"] as? String == accessibility.text)
        precondition(record["screenAccessibilityLineCount"] as? Int == 2 && record["screenAccessibilityElements"] as? Int == 9)
        precondition(record["screenAccessibilityTruncated"] as? Bool == false && record["screenAccessibilityMilliseconds"] as? Int == 56)
        precondition(record["screen"] as? String == snapshot.text)
        precondition(record["screenFull"] as? String == lines.joined(separator: "\n"))
        precondition(record["screenTruncated"] as? Bool == true)
        precondition(record["screenLineCount"] as? Int == snapshot.lineCount)
        precondition(record["screenFullLineCount"] as? Int == lines.count)
        precondition(record["raw"] as? String == "Raw text" && record["cleaned"] as? String == "Cleaned text")
        precondition(record["pasted"] as? String == "Cleaned text")
        precondition(record["audioOriginalSampleCount"] as? Int == samples.count)
        precondition(record["audioOriginalSampleRate"] as? Double == 48_000)
        let wav = directory.appendingPathComponent(record["audioWAV"] as! String)
        let savedWAV = try Data(contentsOf: wav)
        precondition(savedWAV == prepared.data, "recognizer WAV must be byte-identical")
        let native = try AVAudioFile(forReading: directory.appendingPathComponent(record["audioOriginal"] as! String))
        precondition(native.fileFormat.sampleRate == 48_000 && native.length == samples.count)
        let read = AVAudioPCMBuffer(pcmFormat: native.processingFormat, frameCapacity: AVAudioFrameCount(native.length))!
        try native.read(into: read)
        for frame in samples.indices { precondition(read.floatChannelData![0][frame].bitPattern == samples[frame].bitPattern) }
        let aac = try AVAudioFile(forReading: directory.appendingPathComponent(record["audio"] as! String))
        precondition(aac.length > 0, "existing M4A remains readable")
        precondition(context.takeOriginalAudio() == nil, "the writer must release the original buffers")
        let savedJSON = try String(contentsOf: directory.appendingPathComponent("dictations.jsonl"), encoding: .utf8)
        precondition(savedJSON.hasPrefix(legacy))

        DictatePreferences.shared.saveDictationAudio = false
        let noAudio = makeContext(audio: prepared, original: original)
        log.recordPaste("Cleaned text", context: noAudio, provider: "test", transcriptionModel: "fixture", insertion: "clipboard", screen: Task { snapshot })
        let withoutAudio = try await waitForRecord(noAudio.id, in: directory)
        precondition(withoutAudio["audio"] == nil && withoutAudio["audioWAV"] == nil && withoutAudio["audioOriginal"] == nil)
        precondition(withoutAudio["screenFull"] as? String == snapshot.fullText)
        precondition(withoutAudio["screenAccessibility"] == nil, "no Accessibility text without a capture")
        precondition(noAudio.takeOriginalAudio() == nil)
        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("audio").path)
        precondition(savedFiles.count == 3)

        DictatePreferences.shared.saveDictationAudio = true
        let blockedDirectory = directory.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blockedDirectory, withIntermediateDirectories: true)
        try Data("blocks audio directory".utf8).write(to: blockedDirectory.appendingPathComponent("audio"))
        let failedAudio = makeContext(audio: prepared, original: original)
        DictateDictationLog(directory: blockedDirectory).recordPaste("Cleaned text", context: failedAudio, provider: "test", transcriptionModel: "fixture", insertion: "clipboard", screen: nil)
        let failedRecord = try await waitForRecord(failedAudio.id, in: blockedDirectory)
        precondition(failedRecord["pasted"] as? String == "Cleaned text", "audio write failures must not lose text records")
        precondition(failedRecord["audio"] == nil && failedRecord["audioWAV"] == nil && failedRecord["audioOriginal"] == nil)
        precondition(failedRecord["screen"] as? String == "" && failedRecord["screenFull"] as? String == "")

        DictatePreferences.shared.saveDictationsForTraining = false
        log.recordPaste("Cleaned text", context: makeContext(audio: prepared, original: original), provider: "test", transcriptionModel: "fixture", insertion: "clipboard", screen: nil)
        let finalRecords = try records(in: directory)
        precondition(finalRecords.count == 3, "disabling training must prevent all record writes")
        print(String(format: "Original buffer retention: %.3f ms; background audio/JSON save (including polling): %.1f ms", Double(retainNanoseconds) / 1e6, Double(backgroundNanoseconds) / 1e6))
        print("Dictate dictation record tests passed")
    }

    private static func makeContext(
        audio: DictatePreparedAudio,
        original: DictateAudioAccumulator.SealedCapture.OriginalAudio,
        accessibility: Task<DictateAccessibilityText.Snapshot?, Never>? = nil
    ) -> DictateDictationContext {
        let context = DictateDictationContext(
            app: "Test", bundleID: "test.invalid", processID: nil, dictionary: ["Fixture"], recent: [], accessibilityText: accessibility
        )
        context.recordAudio(audio)
        context.recordOriginalAudio(original)
        context.recordCleanup(raw: "Raw text", cleaned: "Cleaned text", model: "none", milliseconds: 0)
        return context
    }

    private static func records(in directory: URL) throws -> [[String: Any]] {
        let path = directory.appendingPathComponent("dictations.jsonl")
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        return try Data(contentsOf: path).split(separator: 0x0a).map { try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any] }
    }

    private static func waitForRecord(_ id: UUID, in directory: URL) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let record = try? records(in: directory).first(where: { $0["id"] as? String == id.uuidString }) { return record }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "RecordTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for a saved record"])
    }
}

// App dependencies are deliberately inert. Any accidental UI read fails.
final class DictatePreferences {
    static let shared = DictatePreferences()
    var saveDictationsForTraining = true
    var saveDictationAudio = true
}
enum DictateCleanupModel: String { case superCleanup = "super-cleanup", superCleanupV11 = "super-cleanup-v11" }
enum DictateSuperCleanup {
    static func modelDirectory() -> URL { URL(fileURLWithPath: "/nonexistent-test-model") }
}
enum DictateSuperCleanupNanbeige {
    static func modelDirectory() -> URL { URL(fileURLWithPath: "/nonexistent-test-model-v11") }
}
enum DictateSuperCleanupModel {
    static let maximumRecentDictations = 2
    static func version(in directory: URL) -> String? { nil }
    static func fieldContext(_ text: String?) -> String? { text }
    struct PromptContext {
        var app: String?
        var windowTitle: String?
        var dictionary: [String]
        var screen: String?
        var recent: [String]
        var field: String?
    }
}
enum DictateFocusedText {
    static func windowTitle(fromApplicationPID pid: pid_t) -> String? { fatalError("UI access forbidden in tests") }
    static func textBeforeCursor(applicationPID pid: pid_t) -> String? { fatalError("UI access forbidden in tests") }
    static func focusedTextElement(applicationPID pid: pid_t) -> AXUIElement? { fatalError("UI access forbidden in tests") }
    static func textValue(of element: AXUIElement) -> String? { fatalError("UI access forbidden in tests") }
}
enum DictateLog {
    static func info(_ text: String) {}
    static func warning(_ text: String) { print(text) }
}
