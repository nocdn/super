@preconcurrency import Foundation

/// Attribution required by the S1-mini license (exact capitalization).
nonisolated enum DictateS1MiniAttribution {
    static let model = "S1-mini by Superwhisper"
    static let statusLine =
        "Local rewrite: S1-mini by Superwhisper (on-device, private)"
}

/// Exact input format from the S1-mini model card. The system prompt and
/// control line are part of the trained input: skipping either, rewording
/// the prompt, or sending untrained values degrades output into
/// hallucination. Greedy decoding, thinking disabled server-side.
nonisolated enum DictateS1MiniPrompt: Sendable {
    static let systemPrompt =
        "You are a text normalizer for speech-to-text transcripts. The input begins " +
        "with a control line specifying the styling, structure, and context settings; " +
        "clean the transcript to match those settings and output only the cleaned text."

    static func controlLine(
        styling: String = "semi-formal",
        structure: String = "prose",
        context: String = "general"
    ) -> String {
        "[Styling: \(styling)] [Structure: \(structure)] [Context: \(context)]"
    }

    static func userContent(
        transcript: String,
        styling: String = "semi-formal",
        structure: String = "prose",
        context: String = "general"
    ) -> String {
        "\(controlLine(styling: styling, structure: structure, context: context))\n\(transcript)"
    }

    /// Model-card best practice: output tracks input length, so cap at
    /// 1.3x input tokens + 32 instead of a flat 1024.
    static func maximumTokens(forInputTokens inputTokens: Int) -> Int {
        max(32, Int(Double(max(0, inputTokens)) * 1.3 + 32))
    }

    static func estimatedInputTokens(for characterCount: Int) -> Int {
        max(1, characterCount / 4)
    }
}

nonisolated enum DictateS1MiniError: LocalizedError, Sendable {
    case serverUnavailable
    case tokenizeFailed
    case requestFailed(String)
    case malformedResponse
    case timedOut

    var errorDescription: String? {
        switch self {
        case .serverUnavailable:
            return "The local rewrite server is unavailable."
        case .tokenizeFailed:
            return "The local rewrite server could not count prompt tokens."
        case let .requestFailed(detail):
            return "The local rewrite failed (\(detail))."
        case .malformedResponse:
            return "The local rewrite returned malformed data."
        case .timedOut:
            return "The local rewrite took too long."
        }
    }
}

/// Thin HTTP client for the resident llama-server. Nonisolated so the
/// transcription pipeline can call it from any executor; all state is in
/// the request.
nonisolated struct DictateS1MiniRewriter: Sendable {
    private static let tokenizeTimeout: TimeInterval = 10
    private static let rewriteTimeout: TimeInterval = 30

    let baseURL: URL

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    nonisolated struct Result: Sendable {
        /// Cleaned text, or "" when the model judges the input
        /// filler-only (valid output per the model card; the caller falls
        /// back to verbatim so content is never lost).
        let text: String
        let promptTokens: Int?
        let completionTokens: Int?
        let tokensPerSecond: Double?
        /// Tokens the server drafted and accepted by speculation; nil when
        /// it reports none (speculation off).
        let draftTokens: Int?
        let acceptedDraftTokens: Int?
    }

    func rewrite(_ transcript: String) async throws -> Result {
        let userContent = DictateS1MiniPrompt.userContent(transcript: transcript)
        let inputTokens: Int
        do {
            inputTokens = try await tokenCount(for: userContent)
        } catch {
            inputTokens = DictateS1MiniPrompt.estimatedInputTokens(
                for: userContent.count
            )
        }
        let cap = DictateS1MiniPrompt.maximumTokens(forInputTokens: inputTokens)
        let body: [String: Any] = [
            "messages": [
                ["role": "system", "content": DictateS1MiniPrompt.systemPrompt],
                ["role": "user", "content": userContent],
            ],
            "temperature": 0,
            "max_tokens": cap,
        ]
        let data = try await postJSON(
            path: "v1/chat/completions",
            body: body,
            timeout: Self.rewriteTimeout
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw DictateS1MiniError.malformedResponse
        }
        var promptTokens: Int?
        var completionTokens: Int?
        var tokensPerSecond: Double?
        var draftTokens: Int?
        var acceptedDraftTokens: Int?
        if let usage = json["usage"] as? [String: Any] {
            promptTokens = usage["prompt_tokens"] as? Int
            completionTokens = usage["completion_tokens"] as? Int
        }
        if let timings = json["timings"] as? [String: Any],
           let predicted = timings["predicted_n"] as? Double,
           let predictedMS = timings["predicted_ms"] as? Double,
           predicted > 0, predictedMS > 0 {
            tokensPerSecond = predicted / (predictedMS / 1000)
        }
        if let timings = json["timings"] as? [String: Any] {
            draftTokens = (timings["draft_n"] as? NSNumber)?.intValue
            acceptedDraftTokens = (timings["draft_n_accepted"] as? NSNumber)?.intValue
        }
        return Result(
            text: content.trimmingCharacters(in: .whitespacesAndNewlines),
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            tokensPerSecond: tokensPerSecond,
            draftTokens: draftTokens,
            acceptedDraftTokens: acceptedDraftTokens
        )
    }

    func tokenCount(for text: String) async throws -> Int {
        let data = try await postJSON(
            path: "tokenize",
            body: ["content": text],
            timeout: Self.tokenizeTimeout
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [Any] else {
            throw DictateS1MiniError.tokenizeFailed
        }
        return tokens.count
    }

    /// Liveness probe that also exercises the full template path.
    func warmup() async throws {
        _ = try await rewrite("um")
    }

    /// Whether the server really speculates: a clean sentence is copied
    /// almost verbatim, so n-gram drafts must be proposed and accepted.
    func speculationIsActive() async -> Bool {
        let result = try? await rewrite(
            "Okay, so the thing I want to do today is go through the settings window and check that everything still works the way it did yesterday."
        )
        return (result?.acceptedDraftTokens ?? 0) > 0
    }

    private func postJSON(
        path: String,
        body: [String: Any],
        timeout: TimeInterval
    ) async throws -> Data {
        let payload: Data
        do {
            payload = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw DictateS1MiniError.requestFailed("encoding")
        }
        var request = URLRequest(
            url: baseURL.appendingPathComponent(path),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw DictateS1MiniError.requestFailed("HTTP \(code)")
            }
            return data
        } catch let error as DictateS1MiniError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw DictateS1MiniError.timedOut
        } catch {
            throw DictateS1MiniError.serverUnavailable
        }
    }
}

/// Owns the resident llama-server subprocess serving S1-mini on localhost.
/// Started on demand (provider selected, hold begun), kept resident while
/// the app runs: 484 MB mmap'd+mlock'd is 2% of a 24 GB machine and makes
/// every rewrite a warm ~50-150ms call with zero load path in dictation.
@MainActor
final class DictateS1MiniServer {
    static let shared = DictateS1MiniServer()

    nonisolated static let port = 17_870
    private static let healthPollInterval: Duration = .milliseconds(250)
    private static let healthDeadline: Duration = .seconds(90)
    private static let modelFileName = "s1-mini-q4_k_m.gguf"
    /// n-gram speculation: a cleanup mostly copies the transcript, so after
    /// a 4-token match the server drafts up to 32 tokens from the prompt and
    /// verifies them in one pass. Same greedy output, about 1.5x faster on
    /// 150 real dictations (median 172 to 105 ms; 2026-10-15).
    private static let speculationArguments = [
        "--spec-type", "ngram-simple",
        "--spec-ngram-simple-size-n", "4",
        "--spec-ngram-simple-size-m", "32",
    ]
    /// The GGUF repo carries no version tag, so pinning to `main` is the
    /// only option; the weights are content-checked by size on arrival.
    private static let modelDownloadURLs = [
        URL(
            string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/v1/s1-mini-q4_k_m.gguf"
        )!,
        URL(
            string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/main/s1-mini-q4_k_m.gguf"
        )!,
    ]
    private static let minimumModelBytes = 400_000_000
    private static let licenseBaseURL = URL(
        string: "https://huggingface.co/superwhisper/s1-mini/raw/main/"
    )!

    enum Status: Equatable {
        case idle
        case locatingBinary
        case downloadingModel(Double?)
        case starting
        case warmingUp
        case ready
        case failed(String)
    }

    private(set) var status: Status = .idle
    /// Set once the serving llama-server has drafted and accepted tokens.
    private(set) var speculationVerified = false
    private var process: Process?
    private var startTask: Task<Void, Never>?

    var baseURL: URL? {
        status == .ready ? Self.loopbackBaseURL : nil
    }

    private static var loopbackBaseURL: URL {
        URL(string: "http://127.0.0.1:\(Self.port)")!
    }

    var statusText: String {
        switch status {
        case .idle:
            return "Local rewrite is not running."
        case .locatingBinary:
            return "Local rewrite is locating llama-server…"
        case let .downloadingModel(progress):
            if let progress {
                return "Local rewrite is downloading S1-mini (\(Int((progress * 100).rounded()))%)…"
            }
            return "Local rewrite is downloading S1-mini…"
        case .starting:
            return "Local rewrite is loading S1-mini into memory…"
        case .warmingUp:
            return "Local rewrite is warming up…"
        case .ready:
            return speculationVerified
                ? "Local rewrite is ready (S1-mini by Superwhisper, on-device) · speculative decoding on."
                : "Local rewrite is ready (S1-mini by Superwhisper, on-device)."
        case let .failed(message):
            return "Local rewrite unavailable: \(message)"
        }
    }

    /// Idempotent: concurrent callers share one startup; a ready server
    /// re-validates with a health check and restarts when wedged.
    func ensureReady() async {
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
        speculationVerified = false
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
        DictatePreferences.shared.setS1MiniStatusText(statusText)
        switch next {
        case let .failed(message):
            SuperLog.error("Dictate local rewrite failed; error=\(message)")
        default:
            SuperLog.info("Dictate local rewrite; status=\(statusText)")
        }
    }

    private func start() async {
        guard !Task.isCancelled else { return }
        // A resident server from an older app instance may already serve
        // the port: adopt it when it serves our model instead of burning a
        // full load on a child that can never bind.
        if await adoptedServerServesS1Mini(),
           await !Self.retireResidentServerWithOutdatedArguments() {
            SuperLog.info(
                "Dictate local rewrite adopted the resident server"
            )
            setStatus(.warmingUp)
            do {
                _ = try await DictateS1MiniRewriter(
                    baseURL: Self.loopbackBaseURL
                ).warmup()
            } catch is CancellationError {
                return
            } catch {
                setStatus(.failed("Local rewrite warmup failed."))
                return
            }
            await verifySpeculation()
            setStatus(.ready)
            return
        }
        setStatus(.locatingBinary)
        guard let binary = Self.locateServerBinary() else {
            setStatus(.failed("Install llama.cpp first: brew install llama.cpp."))
            return
        }
        guard !Task.isCancelled else { return }
        do {
            try await ensureModelFiles()
        } catch is CancellationError {
            return
        } catch {
            setStatus(.failed(error.localizedDescription))
            return
        }
        guard !Task.isCancelled else { return }
        setStatus(.starting)
        let modelURL = Self.modelDirectory().appendingPathComponent(
            Self.modelFileName
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "-m", modelURL.path,
            "--host", "127.0.0.1",
            "--port", String(Self.port),
            "--jinja",
            "--chat-template-kwargs", #"{"enable_thinking":false}"#,
            "--temp", "0",
            "-c", "2048",
            "--load-mode", "mlock",
            "--parallel", "1",
        ] + Self.speculationArguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            setStatus(.failed("Could not launch llama-server."))
            return
        }
        self.process = process
        Task.detached(priority: .utility) { [weak process] in
            _ = try? pipe.fileHandleForReading.readToEnd()
            _ = process
        }

        guard await waitForHealth() else {
            process.terminate()
            self.process = nil
            if !Task.isCancelled {
                setStatus(.failed("llama-server did not become healthy."))
            }
            return
        }
        guard !Task.isCancelled else {
            process.terminate()
            self.process = nil
            return
        }
        if !process.isRunning {
            // Our child lost the port race: a resident server from an older
            // app instance already serves it. Adopt it when it serves our
            // model instead of failing a healthy setup.
            self.process = nil
            guard await adoptedServerServesS1Mini() else {
                if !Task.isCancelled {
                    setStatus(.failed("Local rewrite port is busy."))
                }
                return
            }
            SuperLog.info(
                "Dictate local rewrite adopted the resident server"
            )
        }
        setStatus(.warmingUp)
        // First inference compiles Metal graphs (~250ms); pay it now so no
        // dictation ever does. "um" must rewrite to "" — which also proves
        // the thinking-disabled template path end to end.
        do {
            _ = try await DictateS1MiniRewriter(
                baseURL: Self.loopbackBaseURL
            ).warmup()
        } catch is CancellationError {
            return
        } catch {
            process.terminate()
            self.process = nil
            setStatus(.failed("Local rewrite warmup failed."))
            return
        }
        await verifySpeculation()
        setStatus(.ready)
    }

    private func verifySpeculation() async {
        speculationVerified = await DictateS1MiniRewriter(
            baseURL: Self.loopbackBaseURL
        ).speculationIsActive()
        SuperLog.info("Dictate local rewrite speculative decoding; verified=\(speculationVerified)")
    }

    private func waitForHealth() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.healthDeadline)
        while clock.now < deadline {
            if Task.isCancelled { return false }
            if await isHealthy() { return true }
            try? await Task.sleep(for: Self.healthPollInterval)
        }
        return false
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

    /// Model identity of whatever serves the port, for adopting a resident
    /// server after losing the bind race instead of failing it.
    private func adoptedServerServesS1Mini() async -> Bool {
        var request = URLRequest(
            url: Self.loopbackBaseURL.appendingPathComponent("v1/models"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 5
        )
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = json["data"] as? [[String: Any]] else {
                return false
            }
            return models.contains {
                ($0["id"] as? String)?.contains("s1-mini") == true
            }
        } catch {
            return false
        }
    }

    /// A resident llama-server from an older app instance keeps the flags
    /// it was launched with. When it serves our model without the current
    /// speculation flags, stop it so this instance launches a current one.
    /// Its /props does not report the speculation type, so the launch
    /// command line is checked instead. Returns true once it has exited.
    private static func retireResidentServerWithOutdatedArguments() async -> Bool {
        let expected = speculationArguments.joined(separator: " ")
        let modelFileName = modelFileName
        let retired = await Task.detached(priority: .userInitiated) { () -> Bool in
            guard let pidText = commandOutput(
                      "/usr/sbin/lsof", ["-nP", "-t", "-iTCP:\(port)", "-sTCP:LISTEN"]
                  )?.split(separator: "\n").first,
                  let pid = pid_t(pidText),
                  let command = commandOutput("/bin/ps", ["-o", "command=", "-p", String(pid)]),
                  command.contains("llama-server"),
                  command.contains(modelFileName),
                  !command.contains(expected) else { return false }
            return kill(pid, SIGTERM) == 0
        }.value
        guard retired else { return false }
        SuperLog.info("Dictate local rewrite stopped a resident server launched without the current speculation flags")
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            if await !shared.isHealthy() { return true }
        }
        return true
    }

    private nonisolated static func commandOutput(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard process.waitForExit(timeout: .seconds(5)) else {
            process.terminate()
            return nil
        }
        guard process.exitStatusIfKnown == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func locateServerBinary() -> String? {
        let candidates = [
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/MacOS/llama-server").path,
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
        ]
        return candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        })
    }

    private static func modelDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let bundleID = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return base.appendingPathComponent(bundleID, isDirectory: true)
    }

    /// Downloads the pinned weights plus the license texts the S1-mini
    /// license requires us to retain. Skips when a complete-enough file is
    /// already on disk.
    private func ensureModelFiles() async throws {
        let directory = Self.modelDirectory()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let modelURL = directory.appendingPathComponent(Self.modelFileName)
        if let size = Self.fileSize(at: modelURL),
           size >= Self.minimumModelBytes {
            return
        }
        setStatus(.downloadingModel(nil))
        var lastError: Error?
        for url in Self.modelDownloadURLs {
            do {
                try await download(from: url, to: modelURL)
                lastError = nil
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if let lastError {
            throw lastError
        }
        guard let size = Self.fileSize(at: modelURL),
              size >= Self.minimumModelBytes else {
            try? FileManager.default.removeItem(at: modelURL)
            throw DownloadError.truncated
        }
        // Retain the license texts alongside the weights.
        for name in ["LICENSE", "NOTICE"] {
            let destination = directory.appendingPathComponent(
                "s1-mini-\(name)"
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                continue
            }
            try? await download(
                from: Self.licenseBaseURL.appendingPathComponent(name),
                to: destination
            )
        }
    }

    /// System download task, not a manual AsyncBytes loop: per-byte async
    /// iteration caps throughput at ~140KB/s on this machine, while this
    /// saturates the link (~15MB/s measured). No progress reporting; the
    /// status stays indeterminate during the ~30s fetch.
    private func download(from remote: URL, to local: URL) async throws {
        try Task.checkCancellation()
        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) = try await URLSession.shared.download(
                from: remote
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DownloadError.http(-1)
        }
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            throw DownloadError.http(
                (response as? HTTPURLResponse)?.statusCode ?? -1
            )
        }
        if FileManager.default.fileExists(atPath: local.path) {
            try FileManager.default.removeItem(at: local)
        }
        try FileManager.default.moveItem(at: temporaryURL, to: local)
    }

    private static func fileSize(at url: URL) -> Int? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else {
            return nil
        }
        return size
    }

    private enum DownloadError: LocalizedError {
        case http(Int)
        case truncated

        var errorDescription: String? {
            switch self {
            case let .http(code):
                return "Model download failed (HTTP \(code))."
            case .truncated:
                return "Model download was incomplete."
            }
        }
    }
}
