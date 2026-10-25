@preconcurrency import Foundation

/// Attribution for the on-device fallback (CC-BY-4.0 weights stay in the
/// local Hugging Face cache; nothing is redistributed).
nonisolated enum DictateParakeetAttribution {
    static let model = "Parakeet TDT 0.6B v3 (on-device)"
    static let statusLine =
        "Offline fallback: Parakeet TDT 0.6B v3, on-device, private"
}

nonisolated enum DictateParakeetError: LocalizedError, Sendable {
    case sidecarMissing(String)
    case serverUnavailable
    case requestFailed(String)
    case malformedResponse
    case timedOut

    var errorDescription: String? {
        switch self {
        case let .sidecarMissing(path):
            return "The Parakeet sidecar is missing (\(path))."
        case .serverUnavailable:
            return "The on-device transcription server is unavailable."
        case let .requestFailed(detail):
            return "On-device transcription failed (\(detail))."
        case .malformedResponse:
            return "On-device transcription returned malformed data."
        case .timedOut:
            return "On-device transcription took too long."
        }
    }
}

/// Thin HTTP client for the resident parakeet-mlx sidecar. Writes the WAV
/// to a temp file (the sidecar transcribes file paths), posts the path,
/// deletes the file. Nonisolated so the pipeline can call it anywhere.
nonisolated struct DictateParakeetTranscriber: Sendable {
    private static let requestTimeout: TimeInterval = 120
    private static let maximumAudioBytes = 64 * 1024 * 1024

    let baseURL: URL

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    nonisolated struct Result: Sendable {
        let text: String
        let audioDurationMs: Int?
        let inferenceMs: Int?
    }

    func transcribe(audioData: Data) async throws -> Result {
        guard !audioData.isEmpty else {
            throw DictateTranscriptionError.emptyAudio
        }
        guard audioData.count <= Self.maximumAudioBytes else {
            throw DictateTranscriptionError.recordingTooLarge(.localParakeet)
        }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "super-dictate-\(UUID().uuidString).wav",
                isDirectory: false
            )
        do {
            try audioData.write(to: fileURL, options: .atomic)
        } catch {
            throw DictateParakeetError.requestFailed("snapshot")
        }
        defer { try? FileManager.default.removeItem(at: fileURL) }
        return try await post(path: fileURL.path)
    }

    private func post(path: String) async throws -> Result {
        let payload: Data
        do {
            payload = try JSONSerialization.data(
                withJSONObject: ["path": path]
            )
        } catch {
            throw DictateParakeetError.requestFailed("encoding")
        }
        var request = URLRequest(
            url: baseURL.appendingPathComponent("transcribe"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw DictateParakeetError.timedOut
        } catch {
            throw DictateParakeetError.serverUnavailable
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DictateParakeetError.malformedResponse
        }
        if let message = json["error"] as? String {
            throw DictateParakeetError.requestFailed(message)
        }
        guard let text = json["text"] as? String else {
            throw DictateParakeetError.malformedResponse
        }
        return Result(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            audioDurationMs: json["audio_duration_ms"] as? Int,
            inferenceMs: json["inference_ms"] as? Int
        )
    }
}

/// Owns the resident parakeet-mlx sidecar on localhost. Started on demand
/// (provider selected, fallback enabled, hold begun), kept resident while
/// the app runs: ~1.2 GB mmap'd is 5% of a 24 GB machine and makes every
/// transcription a warm ~100xRTF call with no load path in dictation.
@MainActor
final class DictateParakeetServer {
    static let shared = DictateParakeetServer()

    nonisolated static let port = 17_871
    nonisolated static var healthURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
            .appendingPathComponent("health")
    }
    private static let parakeetModelID = "mlx-community/parakeet-tdt-0.6b-v3"
    private static let healthPollInterval: Duration = .milliseconds(250)
    private static let healthDeadline: Duration = .seconds(120)

    enum Status: Equatable {
        case idle
        case starting
        case ready
        case failed(String)
    }

    private(set) var status: Status = .idle
    private var process: Process?
    private var startTask: Task<Void, Never>?
    private lazy var residency = DictateLocalModelResidency(idleDelay: nil) { [weak self] reason in
        self?.stop()
        SuperLog.info("Dictate Parakeet unloaded after \(reason.rawValue)")
    }

    func setSelected(_ selected: Bool) { residency.setSelected(selected) }
    func beginRecording(id: UUID) { residency.beginRecording(id: id) }
    func endRecording(id: UUID) { residency.endRecording(id: id) }

    func transcribe(audioData: Data) async throws -> DictateParakeetTranscriber.Result {
        residency.beginOperation()
        defer { residency.endOperation() }
        await ensureReady()
        try Task.checkCancellation()
        guard let baseURL else { throw DictateParakeetError.serverUnavailable }
        return try await DictateParakeetTranscriber(baseURL: baseURL).transcribe(audioData: audioData)
    }

    var baseURL: URL? {
        status == .ready ? Self.loopbackBaseURL : nil
    }

    private static var loopbackBaseURL: URL {
        URL(string: "http://127.0.0.1:\(Self.port)")!
    }

    var statusText: String {
        switch status {
        case .idle:
            return "On-device transcription is not running."
        case .starting:
            return "On-device transcription is loading Parakeet…"
        case .ready:
            return "Ready"
        case let .failed(message):
            return "On-device transcription unavailable: \(message)"
        }
    }

    /// Idempotent: concurrent callers share one startup; a ready server
    /// re-validates with a health check and restarts when wedged.
    func ensureReady() async {
        residency.beginOperation()
        defer { residency.endOperation() }
        await residency.waitForUnload()
        if status == .ready {
            if await isHealthy() { return }
            stop()
        }
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.start()
        }
        startTask = task
        await task.value
        startTask = nil
    }

    func stop() {
        residency.didUnload()
        startTask?.cancel()
        startTask = nil
        process?.terminate()
        process = nil
        if status != .idle {
            setStatus(.idle)
        }
    }

    private func setStatus(_ next: Status) {
        guard status != next else { return }
        status = next
        if next == .ready { residency.didLoad() }
        DictatePreferences.shared.setParakeetStatusText(statusText)
        switch next {
        case let .failed(message):
            SuperLog.error("Dictate on-device transcription failed; error=\(message)")
        default:
            SuperLog.info("Dictate on-device transcription; status=\(statusText)")
        }
    }

    private func start() async {
        guard !Task.isCancelled else { return }
        // A resident sidecar from an older app instance may already serve
        // the port: adopt it when it serves our model instead of burning a
        // full load on a child that can never bind.
        if await residentServesParakeet() {
            SuperLog.info(
                "Dictate on-device transcription adopted the resident sidecar"
            )
            setStatus(.ready)
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let python = home
            .appendingPathComponent("parakeet-bench/.venv/bin/python").path
        let script = home
            .appendingPathComponent("parakeet-bench/parakeet_server.py").path
        guard FileManager.default.isExecutableFile(atPath: python) else {
            setStatus(.failed("Python sidecar missing (~/parakeet-bench/.venv)."))
            return
        }
        guard FileManager.default.fileExists(atPath: script) else {
            setStatus(.failed("Sidecar script missing (~/parakeet-bench)."))
            return
        }
        setStatus(.starting)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [script, "--port", String(Self.port)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // Drained continuously: a resident server that blocks on a full
        // pipe would wedge dictation months later for want of log space.
        // NB: the handler must actually read, otherwise the dispatch source
        // stays signaled and refires in a tight loop burning CPU.
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }
        do {
            try process.run()
        } catch {
            setStatus(.failed("Could not launch the sidecar."))
            return
        }
        self.process = process
        guard await waitForReady() else {
            process.terminate()
            self.process = nil
            if !Task.isCancelled {
                setStatus(.failed("Sidecar did not become ready."))
            }
            return
        }
        guard !Task.isCancelled else {
            process.terminate()
            self.process = nil
            return
        }
        if !process.isRunning {
            // Lost the bind race to a resident sidecar: adopt it when it
            // serves our model instead of failing a healthy setup.
            self.process = nil
            guard await residentServesParakeet() else {
                if !Task.isCancelled {
                    setStatus(.failed("On-device port is busy."))
                }
                return
            }
            SuperLog.info(
                "Dictate on-device transcription adopted the resident sidecar"
            )
        }
        setStatus(.ready)
    }

    /// Model identity of whatever serves the port, for adopting a resident
    /// sidecar after losing the bind race instead of failing it.
    private func residentServesParakeet() async -> Bool {
        var request = URLRequest(
            url: Self.loopbackBaseURL.appendingPathComponent("health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 5
        )
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ready"] as? Bool == true,
                  json["model"] as? String == Self.parakeetModelID else {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    private func waitForReady() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.healthDeadline)
        while clock.now < deadline {
            if Task.isCancelled { return false }
            if await isReady() { return true }
            try? await Task.sleep(for: Self.healthPollInterval)
        }
        return false
    }

    private func isReady() async -> Bool {
        var request = URLRequest(
            url: Self.loopbackBaseURL.appendingPathComponent("health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 5
        )
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["ready"] as? Bool == true else {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    private func isHealthy() async -> Bool {
        var request = URLRequest(
            url: Self.loopbackBaseURL.appendingPathComponent("health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 5
        )
        request.httpMethod = "GET"
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}
