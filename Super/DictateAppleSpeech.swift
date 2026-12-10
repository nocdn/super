@preconcurrency import AVFoundation
import Combine
import Foundation
import Speech

nonisolated enum DictateAppleSpeechError: LocalizedError, Sendable {
    case unavailable
    case unsupportedLanguage(String)
    case modelDownloading(String)
    case noAudioFormat
    case audioConversionFailed

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Apple's on-device speech model is not available on this Mac."
        case let .unsupportedLanguage(language):
            return "Apple's on-device speech model does not support \(language). Pick another language in Super Settings → Dictate."
        case let .modelDownloading(language):
            return "macOS is downloading the \(language) speech model. Try again in a moment."
        case .noAudioFormat:
            return "Apple's speech model reported no usable audio format."
        case .audioConversionFailed:
            return "The recording could not be converted for Apple's speech model."
        }
    }

    /// Language and model problems that the retry on the finished WAV
    /// would hit too.
    var isTerminal: Bool {
        switch self {
        case .unavailable, .unsupportedLanguage, .modelDownloading:
            return true
        case .noAudioFormat, .audioConversionFailed:
            return false
        }
    }
}

/// What one Apple dictation needs, captured at key-down.
nonisolated struct DictateAppleSpeechSettings: Sendable, Equatable {
    let modelID: String
    /// Empty follows the system language.
    let localeIdentifier: String

    var requestedLocale: Locale {
        localeIdentifier.isEmpty ? Locale.current : Locale(identifier: localeIdentifier)
    }
}

/// Apple's on-device speech-to-text (Speech framework, macOS 26+).
/// SpeechTranscriber is the new long-form model. The older
/// DictationTranscriber is left out: it had about three times the word
/// error rate on hard speech and dropped quiet audio. Models are system assets: macOS downloads and shares them, so
/// nothing ships in the app and audio never leaves the Mac.
nonisolated enum DictateAppleSpeech {
    /// Keeps the model loaded between holds, so only the first dictation
    /// after launch pays for loading it.
    static let analyzerOptions = SpeechAnalyzer.Options(
        priority: .userInitiated,
        modelRetention: .processLifetime
    )

    struct Prepared {
        let module: SpeechTranscriber
        let locale: Locale
    }

    static func makeModule(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
    }

    static func supportedLocales() async -> [Locale] {
        await SpeechTranscriber.supportedLocales
    }

    static func supportedLocale(for settings: DictateAppleSpeechSettings) async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: settings.requestedLocale)
    }

    static func languageName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// Resolves the locale and checks the model is installed. A missing
    /// model starts its download and fails this dictation with a message
    /// saying so, rather than blocking the hold on a download.
    static func prepare(_ settings: DictateAppleSpeechSettings) async throws -> Prepared {
        guard SpeechTranscriber.isAvailable else {
            throw DictateAppleSpeechError.unavailable
        }
        guard let locale = await supportedLocale(for: settings) else {
            throw DictateAppleSpeechError.unsupportedLanguage(languageName(settings.requestedLocale))
        }
        let module = makeModule(locale: locale)
        switch try await assetState(module, locale: locale) {
        case .ready:
            return Prepared(module: module, locale: locale)
        case .unsupported:
            throw DictateAppleSpeechError.unsupportedLanguage(languageName(locale))
        case .needsDownload:
            await DictateAppleSpeechAssets.shared.install(settings)
            throw DictateAppleSpeechError.modelDownloading(languageName(locale))
        }
    }

    enum AssetState {
        case ready
        case needsDownload
        case unsupported
    }

    /// Reserves the locale when the model is on disk. A model installed by
    /// macOS (or another app) but not yet reserved by Super also reports
    /// `.supported`; a nil installation request tells it apart from one
    /// that still has to download.
    static func assetState(_ module: any SpeechModule, locale: Locale) async throws -> AssetState {
        switch await AssetInventory.status(forModules: [module]) {
        case .installed:
            break
        case .unsupported:
            return .unsupported
        default:
            if try await AssetInventory.assetInstallationRequest(supporting: [module]) != nil {
                return .needsDownload
            }
        }
        await reserve(locale)
        return .ready
    }

    /// Installed assets still need a reservation for this app. The system
    /// caps reservations, so the oldest other one makes room if needed.
    static func reserve(_ locale: Locale) async {
        let reserved = await AssetInventory.reservedLocales
        guard !reserved.contains(where: { $0.identifier == locale.identifier }) else { return }
        if reserved.count >= AssetInventory.maximumReservedLocales, let oldest = reserved.first {
            await AssetInventory.release(reservedLocale: oldest)
        }
        do {
            try await AssetInventory.reserve(locale: locale)
        } catch {
            DictateLog.warning("Dictate Apple speech locale reservation failed; locale=\(locale.identifier); error=\(error.localizedDescription)")
        }
    }

    /// Joins the module's final results until the analyzer finishes.
    static func collectText(_ module: SpeechTranscriber) async throws -> String {
        var text = ""
        for try await result in module.results where result.isFinal {
            text += String(result.text.characters)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Batch path over the finished WAV, for when the live stream failed.
    static func transcribe(wavData: Data, settings: DictateAppleSpeechSettings) async throws -> String {
        let prepared = try await prepare(settings)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("super-dictate-apple-\(UUID().uuidString).wav")
        try wavData.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        let analyzer = SpeechAnalyzer(modules: [prepared.module], options: analyzerOptions)
        async let text = collectText(prepared.module)
        do {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        return try await text
    }
}

/// One Apple dictation that transcribes while the key is held. Tap audio
/// is downmixed, converted to the analyzer's format on a worker queue, and
/// fed to SpeechAnalyzer as it arrives, so at key-up only the last moment
/// of speech is left to finalize.
nonisolated final class DictateAppleSpeechStream: @unchecked Sendable {
    /// Release-to-text budget; past it the controller falls back to batch.
    private static let drainTimeout: Duration = .seconds(5)
    private static let conversionCallLimit = 64

    let settings: DictateAppleSpeechSettings
    private let lock = NSLock()
    private let worker = DispatchQueue(
        label: "bartoszbak.org.Super.DictateAppleSpeechStream",
        qos: .userInitiated
    )
    private let inputs: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private var analysis: Task<String, any Error>?

    // Lock-guarded.
    private var boundSampleRate: Double?
    private var pendingFloat = Data()
    private var audioEnded = false
    private var cancelled = false
    private var streamError: (any Error)?
    private var analyzerFormat: AVAudioFormat?
    private var analyzer: SpeechAnalyzer?
    private let startedAt = CACurrentMediaTime()
    private var releasedAt: CFTimeInterval?

    // Worker queue only.
    private var converter: AVAudioConverter?
    private var inputFinished = false
    private var streamedFrames: Int64 = 0

    init(settings: DictateAppleSpeechSettings) {
        self.settings = settings
        (inputs, inputContinuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        analysis = Task.detached(priority: .userInitiated) { [self] in
            try await run()
        }
    }

    // MARK: - Audio thread

    /// Realtime tap thread: copies (and downmixes) samples, never blocks.
    func appendTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let format = buffer.format
        guard format.commonFormat == .pcmFormatFloat32,
              format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount >= 1, buffer.frameLength > 0,
              let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)

        lock.lock()
        if boundSampleRate == nil {
            boundSampleRate = format.sampleRate
        }
        let usable = !cancelled && !audioEnded && boundSampleRate == format.sampleRate
        if usable {
            if channelCount == 1, !format.isInterleaved {
                pendingFloat.append(
                    UnsafeRawPointer(channels[0]).assumingMemoryBound(to: UInt8.self),
                    count: frames * MemoryLayout<Float>.size
                )
            } else {
                let stride = max(1, Int(buffer.stride))
                let scale = 1 / Float(channelCount)
                pendingFloat.reserveCapacity(pendingFloat.count + frames * MemoryLayout<Float>.size)
                for frame in 0..<frames {
                    var sum: Float = 0
                    for channel in 0..<channelCount {
                        let sample = format.isInterleaved
                            ? channels[0][frame * stride + channel]
                            : channels[channel][frame]
                        sum += sample.isFinite ? sample : 0
                    }
                    var mono = sum * scale
                    withUnsafeBytes(of: &mono) { pendingFloat.append(contentsOf: $0) }
                }
            }
        }
        lock.unlock()
        if usable {
            worker.async { [weak self] in self?.drainPending() }
        }
    }

    // MARK: - Finishing

    /// Call once capture has stopped: converts the remaining audio and ends
    /// the input, so the analyzer finalizes while the WAV prepares.
    func endAudio() {
        lock.lock()
        guard !audioEnded else {
            lock.unlock()
            return
        }
        audioEnded = true
        releasedAt = CACurrentMediaTime()
        lock.unlock()
        worker.async { [weak self] in self?.drainPending() }
    }

    func finish() async throws -> String {
        endAudio()
        guard let analysis else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { try await analysis.value }
                group.addTask {
                    try await Task.sleep(for: Self.drainTimeout)
                    throw DictateTranscriptionError.timedOut(.apple)
                }
                do {
                    guard let text = try await group.next() else { throw CancellationError() }
                    group.cancelAll()
                    return text
                } catch {
                    // Ends the analysis so the group's other child returns.
                    cancel()
                    throw error
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        pendingFloat = Data()
        let analyzer = analyzer
        lock.unlock()
        inputContinuation.finish()
        analysis?.cancel()
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    // MARK: - Analysis

    private func run() async throws -> String {
        let prepared = try await DictateAppleSpeech.prepare(settings)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [prepared.module]
        ) else {
            throw DictateAppleSpeechError.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [prepared.module], options: DictateAppleSpeech.analyzerOptions)
        guard bind(analyzer, format: format) else { throw CancellationError() }
        // Audio buffered while the model was resolved converts now.
        worker.async { [weak self] in self?.drainPending() }

        try await analyzer.prepareToAnalyze(in: format)
        let readyMilliseconds = Int((CACurrentMediaTime() - startedAt) * 1_000)
        async let text = DictateAppleSpeech.collectText(prepared.module)
        do {
            try await analyzer.start(inputSequence: inputs)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        let transcript = try await text

        let (wasCancelled, failure, releaseToText) = completionState()
        if wasCancelled { throw CancellationError() }
        if let failure { throw failure }
        let streamedSeconds = worker.sync { Double(streamedFrames) / format.sampleRate }
        DictateLog.info(
            "Dictate Apple speech stream finished; model=\(settings.modelID); locale=\(prepared.locale.identifier); readyMilliseconds=\(readyMilliseconds); streamedSeconds=\(String(format: "%.2f", streamedSeconds)); releaseToTextMilliseconds=\(releaseToText.map(String.init) ?? "unknown"); chars=\(transcript.count)"
        )
        return transcript
    }

    /// Hands the analyzer to `cancel()` and lets buffered audio convert.
    /// False when the hold was already cancelled.
    private func bind(_ analyzer: SpeechAnalyzer, format: AVAudioFormat) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        self.analyzer = analyzer
        analyzerFormat = format
        return true
    }

    private func completionState() -> (cancelled: Bool, failure: (any Error)?, releaseToTextMilliseconds: Int?) {
        lock.lock()
        defer { lock.unlock() }
        return (cancelled, streamError, releasedAt.map { Int((CACurrentMediaTime() - $0) * 1_000) })
    }

    // MARK: - Worker queue

    private func drainPending() {
        lock.lock()
        guard !cancelled, !inputFinished, let format = analyzerFormat else {
            lock.unlock()
            return
        }
        var chunk = Data()
        swap(&chunk, &pendingFloat)
        let sampleRate = boundSampleRate
        let ended = audioEnded
        lock.unlock()

        do {
            if let sampleRate {
                if !chunk.isEmpty {
                    try convert(chunk, sampleRate: sampleRate, to: format, flush: false)
                }
                if ended {
                    try convert(Data(), sampleRate: sampleRate, to: format, flush: true)
                }
            }
        } catch {
            lock.lock()
            streamError = error
            lock.unlock()
            inputFinished = true
            inputContinuation.finish()
            return
        }
        if ended {
            inputFinished = true
            inputContinuation.finish()
        }
    }

    private func convert(_ chunk: Data, sampleRate: Double, to format: AVAudioFormat, flush: Bool) throws {
        if converter == nil {
            guard let source = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: source, to: format) else {
                throw DictateAppleSpeechError.audioConversionFailed
            }
            self.converter = converter
        }
        guard let converter else { return }

        let frames = chunk.count / MemoryLayout<Float>.size
        var input: AVAudioPCMBuffer?
        if frames > 0 {
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: converter.inputFormat,
                frameCapacity: AVAudioFrameCount(frames)
            ), let destination = buffer.floatChannelData?[0] else {
                throw DictateAppleSpeechError.audioConversionFailed
            }
            chunk.withUnsafeBytes { raw in
                destination.update(from: raw.baseAddress!.assumingMemoryBound(to: Float.self), count: frames)
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            input = buffer
        }
        let capacity = AVAudioFrameCount(Double(frames) * format.sampleRate / sampleRate) + 4_096
        for _ in 0..<Self.conversionCallLimit {
            // Fresh buffers: the analyzer keeps each one it is handed.
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw DictateAppleSpeechError.audioConversionFailed
            }
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                if let buffer = input {
                    input = nil
                    inputStatus.pointee = .haveData
                    return buffer
                }
                inputStatus.pointee = flush ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error || conversionError != nil {
                throw DictateAppleSpeechError.audioConversionFailed
            }
            if output.frameLength > 0 {
                streamedFrames += Int64(output.frameLength)
                inputContinuation.yield(AnalyzerInput(buffer: output))
            }
            if status != .haveData { return }
        }
        throw DictateAppleSpeechError.audioConversionFailed
    }
}

/// Settings-side view of Apple's speech assets: the language list for the
/// picked model and whether that model is installed, downloading it on
/// request (or when a dictation finds it missing).
@MainActor
final class DictateAppleSpeechAssets: ObservableObject {
    static let shared = DictateAppleSpeechAssets()

    nonisolated struct Language: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
    }

    enum Status: Equatable {
        case checking
        case installed
        case notInstalled
        case downloading(Double)
        case unsupported
        case failed(String)
    }

    @Published private(set) var languages: [Language] = []
    @Published private(set) var status = Status.checking
    /// The language "System" resolves to, for the picker label.
    @Published private(set) var systemLanguageName = DictateAppleSpeech.languageName(Locale.current)

    private var current: DictateAppleSpeechSettings?
    private var installTask: Task<Void, Never>?
    private var installingSettings: DictateAppleSpeechSettings?

    var statusText: String {
        switch status {
        case .checking: return "Checking…"
        case .installed: return "Installed"
        case .notInstalled: return "Not downloaded"
        case let .downloading(fraction): return "Downloading \(Int(fraction * 100))%"
        case .unsupported: return "Language not supported"
        case let .failed(message): return message
        }
    }

    /// Reloads the language list and model status for the given choice.
    func refresh(_ settings: DictateAppleSpeechSettings) async {
        current = settings
        if case .downloading = status, installingSettings == settings {
            return
        }
        status = .checking
        let locales = await DictateAppleSpeech.supportedLocales()
        languages = locales
            .map { Language(id: $0.identifier, name: DictateAppleSpeech.languageName($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let systemLocale = await DictateAppleSpeech.supportedLocale(for: DictateAppleSpeechSettings(
            modelID: settings.modelID,
            localeIdentifier: ""
        ))
        systemLanguageName = DictateAppleSpeech.languageName(systemLocale ?? Locale.current)
        let next = await Self.status(for: settings)
        guard current == settings else { return }
        if case .downloading = status, installingSettings == settings { return }
        status = next
    }

    /// Starts downloading the model for these settings unless it is
    /// already installed or underway.
    func install(_ settings: DictateAppleSpeechSettings) {
        guard installingSettings != settings else { return }
        installTask?.cancel()
        installingSettings = settings
        if current == settings || current == nil {
            status = .downloading(0)
        }
        installTask = Task { [weak self] in
            await self?.runInstall(settings)
        }
    }

    private func runInstall(_ settings: DictateAppleSpeechSettings) async {
        defer {
            if installingSettings == settings {
                installingSettings = nil
                installTask = nil
            }
        }
        guard let locale = await DictateAppleSpeech.supportedLocale(for: settings) else {
            publish(.unsupported, for: settings)
            return
        }
        let module = DictateAppleSpeech.makeModule(locale: locale)
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
                await DictateAppleSpeech.reserve(locale)
                publish(.installed, for: settings)
                return
            }
            DictateLog.info("Dictate Apple speech model download started; model=\(settings.modelID); locale=\(locale.identifier)")
            let progress = request.progress
            let poller = Task { [weak self] in
                while !Task.isCancelled {
                    self?.publish(.downloading(progress.fractionCompleted), for: settings)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            defer { poller.cancel() }
            try await request.downloadAndInstall()
            await DictateAppleSpeech.reserve(locale)
            DictateLog.info("Dictate Apple speech model download finished; model=\(settings.modelID); locale=\(locale.identifier)")
            publish(.installed, for: settings)
        } catch {
            DictateLog.warning("Dictate Apple speech model download failed; model=\(settings.modelID); locale=\(locale.identifier); error=\(error.localizedDescription)")
            publish(.failed("Download failed"), for: settings)
        }
    }

    private func publish(_ status: Status, for settings: DictateAppleSpeechSettings) {
        guard current == settings || current == nil else { return }
        self.status = status
    }

    private nonisolated static func status(for settings: DictateAppleSpeechSettings) async -> Status {
        guard SpeechTranscriber.isAvailable else {
            return .failed("Not available on this Mac")
        }
        guard let locale = await DictateAppleSpeech.supportedLocale(for: settings) else {
            return .unsupported
        }
        let module = DictateAppleSpeech.makeModule(locale: locale)
        do {
            switch try await DictateAppleSpeech.assetState(module, locale: locale) {
            case .ready: return .installed
            case .needsDownload: return .notInstalled
            case .unsupported: return .unsupported
            }
        } catch {
            return .failed("Unavailable")
        }
    }
}
