import AVFoundation
import AppKit
import Foundation

/// What one dictation knows besides its audio: the target app, the focused
/// window's title and field text (read off the main thread at key-down), the
/// user's last dictations in the same app, and, once cleanup runs, the raw
/// and cleaned transcript. Super Cleanup builds its prompt from it, and
/// `DictateDictationLog` saves it as a training example.
nonisolated final class DictateDictationContext: @unchecked Sendable {
    struct Focus: Sendable {
        var windowTitle: String?
        var field: String?
    }

    struct Cleanup: Sendable {
        var raw: String
        var cleaned: String
        var model: String
        var milliseconds: Int
    }

    let id = UUID()
    let startedAt = Date()
    let app: String?
    let bundleID: String?
    let processID: pid_t?
    let dictionary: [String]
    let recent: [String]
    let focus: Task<Focus, Never>
    /// The focused window's Accessibility text, read only for training data.
    let accessibilityText: Task<DictateAccessibilityText.Snapshot?, Never>?
    private let lock = NSLock()
    private var cleanupResult: Cleanup?
    private var preparedAudio: DictatePreparedAudio?
    private var originalAudio: DictateAudioAccumulator.SealedCapture.OriginalAudio?

    init(
        app: String?,
        bundleID: String?,
        processID: pid_t?,
        dictionary: [String],
        recent: [String],
        accessibilityText: Task<DictateAccessibilityText.Snapshot?, Never>? = nil
    ) {
        self.app = app
        self.bundleID = bundleID
        self.processID = processID
        self.dictionary = dictionary
        self.recent = recent
        self.accessibilityText = accessibilityText
        focus = Task.detached(priority: .userInitiated) {
            guard let processID else { return Focus() }
            let started = CACurrentMediaTime()
            let title = DictateFocusedText.windowTitle(fromApplicationPID: processID)
            let field = DictateSuperCleanupModel.fieldContext(DictateFocusedText.textBeforeCursor(applicationPID: processID))
            DictateLog.info(
                "Dictate focus context captured; windowTitle=\(String(reflecting: title ?? "")); fieldChars=\(field?.count ?? 0); milliseconds=\(Int((CACurrentMediaTime() - started) * 1000)); field=\(String(reflecting: field ?? ""))"
            )
            return Focus(windowTitle: title, field: field)
        }
    }

    /// The latest cleanup of this dictation; a release speculation records
    /// one too, and the final transcript decides which was pasted.
    var cleanup: Cleanup? {
        lock.withLock { cleanupResult }
    }

    func recordCleanup(raw: String, cleaned: String, model: String, milliseconds: Int) {
        lock.withLock { cleanupResult = Cleanup(raw: raw, cleaned: cleaned, model: model, milliseconds: milliseconds) }
    }

    /// The 16 kHz mono audio the recognizer was given (silence trimmed).
    var audio: DictatePreparedAudio? {
        lock.withLock { preparedAudio }
    }

    func recordAudio(_ audio: DictatePreparedAudio) {
        lock.withLock { preparedAudio = audio }
    }

    func recordOriginalAudio(_ audio: DictateAudioAccumulator.SealedCapture.OriginalAudio) {
        lock.withLock { originalAudio = audio }
    }

    /// Transfers archive ownership to the background writer after a paste.
    func takeOriginalAudio() -> DictateAudioAccumulator.SealedCapture.OriginalAudio? {
        lock.withLock {
            defer { originalAudio = nil }
            return originalAudio
        }
    }

    func promptContext(screen: String?) async -> DictateSuperCleanupModel.PromptContext {
        let focus = await focus.value
        return DictateSuperCleanupModel.PromptContext(
            app: app,
            windowTitle: focus.windowTitle,
            dictionary: dictionary,
            screen: screen,
            recent: recent,
            field: focus.field
        )
    }
}

/// Super Cleanup's training data, collected from real use: every dictation
/// with everything its cleanup saw, its audio, and what the field held once
/// the user finished with it (their edits). One JSON object per line in
/// `super-cleanup-data/dictations.jsonl`, audio in `super-cleanup-data/audio`;
/// it never leaves this Mac. The format is documented in
/// Docs/super-cleanup-training-plan.md.
final class DictateDictationLog {
    static let shared = DictateDictationLog()

    /// Recent dictations count for the prompt only within this window.
    nonisolated static let recentInterval: TimeInterval = 10 * 60
    /// How long the field is watched for edits after a paste.
    nonisolated static let editWatchSeconds = 90
    nonisolated static let editPollSeconds = 2

    private var recentByApp: [String: [(date: Date, text: String)]] = [:]
    private let writer = DispatchQueue(label: "bartoszbak.org.Super.dictation-log", qos: .utility)
    private let directory: URL

    init(directory: URL = DictateDictationLog.dataDirectory()) {
        self.directory = directory
    }

    nonisolated static func dataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let bundleID = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("super-cleanup-data", isDirectory: true)
    }

    nonisolated static func fileURL() -> URL {
        dataDirectory().appendingPathComponent("dictations.jsonl")
    }

    /// The user's last dictations into this app within `recentInterval`,
    /// oldest first.
    func recent(app key: String?) -> [String] {
        guard let key else { return [] }
        let cutoff = Date().addingTimeInterval(-Self.recentInterval)
        return (recentByApp[key] ?? []).filter { $0.date > cutoff }.map(\.text)
            .suffix(DictateSuperCleanupModel.maximumRecentDictations).map { $0 }
    }

    /// Notes a pasted dictation for later prompts and, when the user keeps
    /// training data, saves it with its audio and, when it was pasted into
    /// a field, watches that field for their edits.
    func recordPaste(
        _ pasted: String,
        context: DictateDictationContext,
        provider: String,
        transcriptionModel: String,
        insertion: String,
        screen: Task<DictateScreenContext.Snapshot?, Never>?
    ) {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if insertion == "inserted", let key = context.bundleID ?? context.app {
            let cutoff = Date().addingTimeInterval(-Self.recentInterval)
            var entries = (recentByApp[key] ?? []).filter { $0.date > cutoff }
            entries.append((Date(), text))
            recentByApp[key] = Array(entries.suffix(DictateSuperCleanupModel.maximumRecentDictations))
        }
        let preferences = DictatePreferences.shared
        guard preferences.saveDictationsForTraining else { return }
        let saveAudio = preferences.saveDictationAudio
        let superCleanupVersion = DictateSuperCleanupModel.version(in: DictateSuperCleanup.modelDirectory())
        let superCleanupV11Version = DictateSuperCleanupModel.version(in: DictateSuperCleanupNanbeige.modelDirectory())
        let writer = writer
        let directory = directory
        Task.detached(priority: .utility) {
            let focus = await context.focus.value
            let snapshot = await screen?.value
            let accessibility = await context.accessibilityText?.value
            // A cleanup whose text was not the one pasted (a discarded
            // release speculation) says nothing about this paste.
            let cleanup = context.cleanup.flatMap {
                $0.cleaned.trimmingCharacters(in: .whitespacesAndNewlines) == text ? $0 : nil
            }
            var record: [String: Any] = [
                "schemaVersion": 3,
                "id": context.id.uuidString,
                "event": "dictation",
                "date": ISO8601DateFormatter().string(from: context.startedAt),
                "provider": provider,
                "transcriptionModel": transcriptionModel,
                "app": context.app ?? "",
                "bundleID": context.bundleID ?? "",
                "windowTitle": focus.windowTitle ?? "",
                "dictionary": context.dictionary,
                "screen": snapshot?.text ?? "",
                "screenFull": snapshot?.fullText ?? "",
                "recent": context.recent,
                "field": focus.field ?? "",
                "pasted": text,
                "insertion": insertion,
            ]
            if let snapshot {
                record["screenLineCount"] = snapshot.lineCount
                record["screenFullLineCount"] = snapshot.recognizedLines.count
                record["screenTruncated"] = snapshot.truncated
                record["screenCaptureMilliseconds"] = snapshot.captureMilliseconds
                record["screenOCRMilliseconds"] = snapshot.ocrMilliseconds
            }
            if let accessibility {
                record["screenAccessibility"] = accessibility.text
                record["screenAccessibilityLineCount"] = accessibility.lines.count
                record["screenAccessibilityElements"] = accessibility.elements
                record["screenAccessibilityTruncated"] = accessibility.truncated
                record["screenAccessibilityMilliseconds"] = accessibility.milliseconds
            }
            if let cleanup {
                record["raw"] = cleanup.raw
                record["cleaned"] = cleanup.cleaned
                record["cleanupModel"] = cleanup.model
                record["cleanupMilliseconds"] = cleanup.milliseconds
                if cleanup.model == DictateCleanupModel.superCleanup.rawValue {
                    record["superCleanupVersion"] = superCleanupVersion ?? ""
                } else if cleanup.model == DictateCleanupModel.superCleanupV11.rawValue {
                    record["superCleanupVersion"] = superCleanupV11Version ?? ""
                }
            }
            if let audio = context.audio {
                record["audioSeconds"] = (audio.processedDuration * 100).rounded() / 100
                record["recordedSeconds"] = (audio.originalDuration * 100).rounded() / 100
                if saveAudio {
                    let relative = "audio/\(context.id.uuidString).wav"
                    do {
                        let target = directory.appendingPathComponent(relative)
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try audio.data.write(to: target, options: .atomic)
                        record["audioWAV"] = relative
                    } catch {
                        DictateLog.warning("Dictate training WAV failed; error=\(error.localizedDescription)")
                    }
                    if let path = Self.saveAudio(audio.data, id: context.id, directory: directory) {
                        record["audio"] = path
                    }
                }
            }
            if let original = context.takeOriginalAudio(), saveAudio {
                let relative = "audio/\(context.id.uuidString)-original.wav"
                let target = directory.appendingPathComponent(relative)
                let pending = target.deletingLastPathComponent().appendingPathComponent(".\(context.id.uuidString)-pending.wav")
                defer { try? FileManager.default.removeItem(at: pending) }
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try original.writeWAV(to: pending)
                    try FileManager.default.moveItem(at: pending, to: target)
                    record["audioOriginal"] = relative
                    record["audioOriginalSampleRate"] = original.sampleRate
                    record["audioOriginalSampleCount"] = original.sampleCount
                    record["audioOriginalChannels"] = 1
                    record["audioOriginalFormat"] = "float32"
                } catch {
                    DictateLog.warning("Dictate original training WAV failed; error=\(error.localizedDescription)")
                }
            }
            Self.append(record, directory: directory, on: writer)
            guard insertion == "inserted", let processID = context.processID,
                  let edit = await Self.watchEdits(processID: processID, pasted: text) else { return }
            Self.append([
                "id": context.id.uuidString,
                "event": "edit",
                "date": ISO8601DateFormatter().string(from: Date()),
                "afterPaste": edit.afterPaste,
                "final": edit.final,
                "changed": edit.afterPaste != edit.final,
                "seconds": edit.seconds,
            ], directory: directory, on: writer)
        }
    }

    /// Encodes the dictation's 16 kHz WAV as AAC in `audio/<id>.m4a` (about
    /// 0.4 MB a minute); the path relative to the data folder, or nil.
    private nonisolated static func saveAudio(_ wav: Data, id: UUID, directory: URL) -> String? {
        let fileManager = FileManager.default
        let relative = "audio/\(id.uuidString).m4a"
        let target = directory.appendingPathComponent(relative)
        let source = fileManager.temporaryDirectory.appendingPathComponent("super-dictation-\(id.uuidString).wav")
        defer { try? fileManager.removeItem(at: source) }
        do {
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try wav.write(to: source)
            let input = try AVAudioFile(forReading: source)
            let format = input.processingFormat
            let output = try AVAudioFile(forWriting: target, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 32_000,
            ])
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else { return nil }
            while input.framePosition < input.length {
                try input.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try output.write(from: buffer)
            }
            return relative
        } catch {
            try? fileManager.removeItem(at: target)
            DictateLog.warning("Dictate training audio failed; error=\(error.localizedDescription)")
            return nil
        }
    }

    private nonisolated static func append(_ record: [String: Any], directory: URL, on queue: DispatchQueue) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        queue.async {
            let url = directory.appendingPathComponent("dictations.jsonl")
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data + Data([0x0A]))
            } catch {
                DictateLog.warning("Dictate training record failed; error=\(error.localizedDescription)")
            }
        }
    }

    /// The field's text right after the paste and once the user is done with
    /// it: its last non-empty value before it emptied (a sent message), lost
    /// focus or `editWatchSeconds` passed. Nil when the paste is not in a
    /// readable text field. Long values keep a window around the paste.
    private nonisolated static func watchEdits(processID: pid_t, pasted: String) async -> (afterPaste: String, final: String, seconds: Int)? {
        try? await Task.sleep(for: .milliseconds(500))
        guard let element = DictateFocusedText.focusedTextElement(applicationPID: processID),
              let afterPaste = DictateFocusedText.textValue(of: element),
              let pasteRange = afterPaste.range(of: pasted, options: .backwards) else { return nil }
        let start = afterPaste.distance(from: afterPaste.startIndex, to: pasteRange.lowerBound)
        var final = afterPaste
        var seconds = 0
        while seconds < editWatchSeconds {
            try? await Task.sleep(for: .seconds(editPollSeconds))
            seconds += editPollSeconds
            guard let value = DictateFocusedText.textValue(of: element),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }
            final = value
        }
        return (window(afterPaste, around: start), window(final, around: start), seconds)
    }

    /// At most 4,000 characters of `text`, from 500 before `offset`.
    private nonisolated static func window(_ text: String, around offset: Int) -> String {
        guard text.count > 4_000 else { return text }
        let from = text.index(text.startIndex, offsetBy: max(0, min(offset - 500, text.count)))
        return String(text[from...].prefix(4_000))
    }
}
