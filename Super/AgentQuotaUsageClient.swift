import CryptoKit
import Foundation

/// How much of a coding agent's rate-limit window is left.
nonisolated struct AgentQuotaWindow: Equatable, Sendable {
    let usedPercent: Double
    let resetsAt: Date?

    var remainingPercent: Int {
        Int(min(100, max(0, 100 - usedPercent)).rounded())
    }
}

nonisolated struct AgentQuotaUsage: Equatable, Sendable {
    let fiveHour: AgentQuotaWindow?
    let weekly: AgentQuotaWindow?
}

nonisolated enum AgentQuotaProvider: String, CaseIterable, Identifiable, Sendable {
    case codex
    case claudeCode
    case antigravity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        case .antigravity: return "Antigravity"
        }
    }

    var shortTitle: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude"
        case .antigravity: return "Antigravity"
        }
    }
}

nonisolated enum AgentQuotaError: Error, Equatable, Sendable {
    case notInstalled
    case notLoggedIn
    case loginExpired
    case http(Int)
    /// The service asked to wait this long, when it said.
    case rateLimited(retryAfter: TimeInterval?)
    case timedOut
    case network
    case parse

    func message(for provider: AgentQuotaProvider) -> String {
        switch (self, provider) {
        case (.notInstalled, .antigravity): return "agy CLI not found."
        case (.notInstalled, _): return "CLI not found."
        case (.notLoggedIn, .codex): return "Not logged in. Run codex login."
        case (.notLoggedIn, .claudeCode): return "Not logged in. Run claude to sign in."
        case (.notLoggedIn, .antigravity): return "Not logged in. Run agy to sign in."
        case (.loginExpired, .codex): return "Login expired. Run codex login."
        case (.loginExpired, .claudeCode): return "Login expired. Press refresh to renew it."
        case (.loginExpired, .antigravity): return "Login expired. Run agy to sign in."
        case (.rateLimited, _): return "Rate limited."
        case (.http(let status), _): return "Request failed (HTTP \(status))."
        case (.timedOut, _): return "Timed out."
        case (.network, _): return "Network error."
        case (.parse, _): return "Couldn’t read the usage response."
        }
    }
}

/// Reads the Codex, Claude Code, and Antigravity logins already on this Mac
/// and asks each service how much quota is left.
nonisolated enum AgentQuotaUsageClient {
    private static let requestTimeout: TimeInterval = 10
    private static let keychainTimeout: TimeInterval = 5
    private static let loginRenewalTimeout: TimeInterval = 60
    private static let agyTimeout: TimeInterval = 15
    private static let agyKillGracePeriod: TimeInterval = 2
    private static let agyMaxStdoutBytes = 1_048_576
    private static let agyMaxStderrBytes = 16_384

    static func fetch(_ provider: AgentQuotaProvider) async throws -> AgentQuotaUsage {
        switch provider {
        case .codex: return try await fetchCodex()
        case .claudeCode: return try await fetchClaudeCode()
        case .antigravity: return try await fetchAntigravity()
        }
    }

    // MARK: Codex

    private static let codexUsageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    /// Above a day is the weekly window (604800s); below it the 5-hour one (18000s).
    private static let windowKindSplitSeconds: Double = 24 * 60 * 60

    private static func fetchCodex() async throws -> AgentQuotaUsage {
        guard let token = readCodexAccessToken() else {
            throw AgentQuotaError.notLoggedIn
        }

        var request = URLRequest(url: codexUsageURL, timeoutInterval: requestTimeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue(bearer(token), forHTTPHeaderField: "Authorization")

        let (data, status, retryAfter) = try await send(request)
        if status == 429 {
            throw AgentQuotaError.rateLimited(retryAfter: retryAfter)
        }
        if status == 401 {
            throw AgentQuotaError.loginExpired
        }
        guard (200..<300).contains(status) else {
            throw AgentQuotaError.http(status)
        }
        return try parseCodexUsage(data)
    }

    private static func readCodexAccessToken() -> String? {
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
        let authURL = URL(fileURLWithPath: codexHome).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: authURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let token = (tokens["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    static func parseCodexUsage(_ data: Data) throws -> AgentQuotaUsage {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentQuotaError.parse
        }
        let rateLimit = json["rate_limit"] as? [String: Any]
        var fiveHour: AgentQuotaWindow?
        var weekly: AgentQuotaWindow?
        let slots: [(raw: [String: Any]?, fallbackIsWeekly: Bool)] = [
            (rateLimit?["primary_window"] as? [String: Any], false),
            (rateLimit?["secondary_window"] as? [String: Any], true),
        ]

        for slot in slots {
            guard let raw = slot.raw,
                  let used = number(raw["used_percent"]),
                  let resetAt = number(raw["reset_at"]), resetAt > 0 else {
                continue
            }
            // The API reports at least 1% used even on an untouched window.
            let window = AgentQuotaWindow(
                usedPercent: used == 1 ? 0 : used,
                resetsAt: Date(timeIntervalSince1970: resetAt)
            )
            // Slot order is only a fallback: some plans report the weekly cap as primary_window.
            let isWeekly = number(raw["limit_window_seconds"]).map { $0 >= windowKindSplitSeconds }
                ?? slot.fallbackIsWeekly
            if isWeekly, weekly == nil {
                weekly = window
            } else if !isWeekly, fiveHour == nil {
                fiveHour = window
            }
        }

        guard fiveHour != nil || weekly != nil else {
            throw AgentQuotaError.parse
        }
        return AgentQuotaUsage(fiveHour: fiveHour, weekly: weekly)
    }

    // MARK: Claude Code

    private static let claudeUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    private struct ClaudeCredentials {
        let accessToken: String
        let expiresAt: Date?
    }

    private static func fetchClaudeCode() async throws -> AgentQuotaUsage {
        guard let credentials = await readClaudeCredentials() else {
            throw AgentQuotaError.notLoggedIn
        }
        if let expiresAt = credentials.expiresAt, expiresAt <= Date() {
            throw AgentQuotaError.loginExpired
        }

        var request = URLRequest(url: claudeUsageURL, timeoutInterval: requestTimeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        // The claude-code/ prefix is what puts this call in Claude Code's rate-limit bucket.
        request.setValue("claude-code/2.1.283", forHTTPHeaderField: "User-Agent")
        request.setValue(bearer(credentials.accessToken), forHTTPHeaderField: "Authorization")

        let (data, status, retryAfter) = try await send(request)
        if status == 429 {
            throw AgentQuotaError.rateLimited(retryAfter: retryAfter)
        }
        if status == 401 || status == 403 {
            throw AgentQuotaError.loginExpired
        }
        guard (200..<300).contains(status) else {
            throw AgentQuotaError.http(status)
        }
        return try parseClaudeUsage(data)
    }

    private static func readClaudeCredentials() async -> ClaudeCredentials? {
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["CLAUDE_CODE_OAUTH_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return ClaudeCredentials(accessToken: token, expiresAt: nil)
        }
        if let raw = await readClaudeKeychainItem(), let credentials = parseClaudeCredentials(raw) {
            return credentials
        }
        let fileURL = URL(fileURLWithPath: claudeConfigDirectory()).appendingPathComponent(".credentials.json")
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        return parseClaudeCredentials(data)
    }

    /// Goes through /usr/bin/security, like Claude Code and the Raycast
    /// extension, so the keychain item's existing access list applies and Super
    /// does not get its own keychain prompt.
    private static func readClaudeKeychainItem() async -> Data? {
        let arguments = [
            "find-generic-password",
            "-a", claudeKeychainAccount(),
            "-w",
            "-s", claudeKeychainService(),
        ]
        return await Task.detached(priority: .utility) { () -> Data? in
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            let timeout = DispatchWorkItem { [process] in
                if process.isRunning {
                    process.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + keychainTimeout, execute: timeout)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            return process.terminationStatus == 0 ? data : nil
        }.value
    }

    /// Claude Code renews its own expired login before any request, so a
    /// one-word headless prompt (Haiku, no tools, no saved session, and safe
    /// mode so no hooks, MCP servers, plugins or CLAUDE.md load) refreshes the
    /// stored token for a sliver of quota. Returns `nil` when the run
    /// succeeded, otherwise why it did not, for the log.
    static func renewClaudeLogin() async -> String? {
        guard let executable = claudeExecutableURL() else {
            return "claude executable not found"
        }
        return await Task.detached(priority: .utility) { () -> String? in
            // stderr goes to a file, not a pipe, so a grandchild that keeps
            // the descriptor open cannot block us after the timeout.
            let stderrURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("super-claude-renewal-\(UUID().uuidString).log")
            FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: stderrURL) }
            let stderrHandle = try? FileHandle(forWritingTo: stderrURL)
            defer { try? stderrHandle?.close() }

            let process = Process()
            process.executableURL = executable
            process.arguments = [
                "-p", "Reply with just: ok",
                "--model", "haiku",
                "--tools", "",
                "--no-session-persistence",
                "--safe-mode",
                "--max-budget-usd", "0.01",
            ]
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrHandle ?? FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return "could not launch claude: \(error.localizedDescription)"
            }
            let startedAt = Date()
            let timeout = DispatchWorkItem { [process] in
                if process.isRunning {
                    process.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + loginRenewalTimeout, execute: timeout)
            process.waitUntilExit()
            timeout.cancel()
            if process.terminationReason == .exit && process.terminationStatus == 0 {
                return nil
            }
            let elapsed = Int(Date().timeIntervalSince(startedAt).rounded())
            let outcome = process.terminationReason == .uncaughtSignal
                ? "killed by signal \(process.terminationStatus) after \(elapsed)s"
                : "exit \(process.terminationStatus) after \(elapsed)s"
            let stderrTail = (try? Data(contentsOf: stderrURL))
                .flatMap { String(data: $0.suffix(400), encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " | ")
            guard let stderrTail, !stderrTail.isEmpty else { return outcome }
            return "\(outcome); stderr=\(stderrTail)"
        }.value
    }

    /// Super starts without the shell's PATH, so look where the installers put it.
    private static func claudeExecutableURL() -> URL? {
        let home = NSHomeDirectory() as NSString
        let candidates = [
            home.appendingPathComponent(".local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    private static func parseClaudeCredentials(_ data: Data) -> ClaudeCredentials? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = (oauth["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        let expiresAt = number(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        return ClaudeCredentials(accessToken: token, expiresAt: expiresAt)
    }

    private static func claudeConfigDirectory() -> String {
        let environment = ProcessInfo.processInfo.environment
        let defaultDirectory = (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
        if let secureDirectory = environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] {
            return (secureDirectory.isEmpty ? defaultDirectory : secureDirectory).precomposedStringWithCanonicalMapping
        }
        return (environment["CLAUDE_CONFIG_DIR"] ?? defaultDirectory).precomposedStringWithCanonicalMapping
    }

    /// Claude Code suffixes the service with a hash of a custom config
    /// directory; the default store has no suffix.
    private static func claudeKeychainService() -> String {
        let environment = ProcessInfo.processInfo.environment
        let secureDirectory = environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
        let usesDefaultStore = secureDirectory.map(\.isEmpty) ?? (environment["CLAUDE_CONFIG_DIR"] == nil)
        guard !usesDefaultStore else {
            return "Claude Code-credentials"
        }
        let hashedPath = secureDirectory?.precomposedStringWithCanonicalMapping ?? claudeConfigDirectory()
        let digest = SHA256.hash(data: Data(hashedPath.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-\(hex.prefix(8))"
    }

    private static func claudeKeychainAccount() -> String {
        let name = ProcessInfo.processInfo.environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let isValid = !name.isEmpty && name.unicodeScalars.allSatisfy { allowed.contains($0) }
        return isValid ? name : "claude-code-user"
    }

    static func parseClaudeUsage(_ data: Data) throws -> AgentQuotaUsage {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentQuotaError.parse
        }
        let fiveHour = claudeWindow(json["five_hour"])
        let weekly = claudeWindow(json["seven_day"])
        guard fiveHour != nil || weekly != nil else {
            throw AgentQuotaError.parse
        }
        return AgentQuotaUsage(fiveHour: fiveHour, weekly: weekly)
    }

    private static func claudeWindow(_ value: Any?) -> AgentQuotaWindow? {
        guard let raw = value as? [String: Any], let used = number(raw["utilization"]) else {
            return nil
        }
        return AgentQuotaWindow(usedPercent: used, resetsAt: (raw["resets_at"] as? String).flatMap(parseDate))
    }

    private static func parseDate(_ value: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: value) {
            return date
        }
        return ISO8601DateFormatter().date(from: value)
    }

    // MARK: Antigravity

    private struct AgyCommandResult: Sendable {
        let stdout: Data
        let stderr: Data
        let terminationReason: Process.TerminationReason
        let terminationStatus: Int32
        let timedOut: Bool
    }

    private enum AntigravityWindowKind {
        case fiveHour
        case weekly
    }

    /// Guards the child process across the worker queue, timeout timer, and
    /// Swift task cancellation so a stop signal never races launch or reap.
    private final class AgyProcessState: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var finished = false
        private var timedOut = false
        private var cancelled = false

        func launch(_ process: Process) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return false }
            try process.run()
            self.process = process
            return true
        }

        func markFinished() -> (timedOut: Bool, cancelled: Bool) {
            lock.lock()
            defer { lock.unlock() }
            finished = true
            process = nil
            return (timedOut, cancelled)
        }

        func terminate(asTimeout: Bool) {
            lock.lock()
            if asTimeout {
                timedOut = true
            } else {
                cancelled = true
            }
            guard !finished, let process else {
                lock.unlock()
                return
            }
            let pid = process.processIdentifier
            let running = process.isRunning
            lock.unlock()

            guard running else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + AgentQuotaUsageClient.agyKillGracePeriod) { [self] in
                lock.lock()
                defer { lock.unlock() }
                if !finished, self.process?.isRunning == true, pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private static func fetchAntigravity() async throws -> AgentQuotaUsage {
        try Task.checkCancellation()
        guard let executable = agyExecutableURL() else {
            throw AgentQuotaError.notInstalled
        }
        let result = try await runAgyUsage(executable: executable)
        if result.timedOut {
            throw AgentQuotaError.timedOut
        }
        guard result.terminationReason == .exit && result.terminationStatus == 0 else {
            throw classifyAgyFailure(stdout: result.stdout, stderr: result.stderr)
        }
        return try parseAntigravityUsage(result.stdout)
    }

    /// Runs `agy --log-file /dev/null usage --json` directly without a shell,
    /// from the temporary directory, with stdin closed and stdout/stderr routed
    /// to private temporary files so a lingering child or large output cannot
    /// block us or leak log files.
    private static func runAgyUsage(executable: URL) async throws -> AgyCommandResult {
        try Task.checkCancellation()
        let state = AgyProcessState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let tempDir = FileManager.default.temporaryDirectory
                    let token = UUID().uuidString
                    let stdoutURL = tempDir.appendingPathComponent("super-agy-usage-\(token).out")
                    let stderrURL = tempDir.appendingPathComponent("super-agy-usage-\(token).err")
                    let privateAttributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
                    guard FileManager.default.createFile(atPath: stdoutURL.path, contents: nil, attributes: privateAttributes),
                          FileManager.default.createFile(atPath: stderrURL.path, contents: nil, attributes: privateAttributes) else {
                        try? FileManager.default.removeItem(at: stdoutURL)
                        try? FileManager.default.removeItem(at: stderrURL)
                        continuation.resume(throwing: AgentQuotaError.network)
                        return
                    }
                    defer {
                        try? FileManager.default.removeItem(at: stdoutURL)
                        try? FileManager.default.removeItem(at: stderrURL)
                    }

                    let stdoutHandle: FileHandle
                    let stderrHandle: FileHandle
                    do {
                        stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
                        stderrHandle = try FileHandle(forWritingTo: stderrURL)
                    } catch {
                        continuation.resume(throwing: AgentQuotaError.network)
                        return
                    }
                    var handlesClosed = false
                    defer {
                        if !handlesClosed {
                            try? stdoutHandle.close()
                            try? stderrHandle.close()
                        }
                    }

                    let process = Process()
                    process.executableURL = executable
                    process.arguments = ["--log-file", "/dev/null", "usage", "--json"]
                    process.currentDirectoryURL = tempDir
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = stdoutHandle
                    process.standardError = stderrHandle

                    do {
                        let launched = try state.launch(process)
                        guard launched else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                    } catch {
                        continuation.resume(throwing: AgentQuotaError.network)
                        return
                    }

                    let timeout = DispatchWorkItem {
                        state.terminate(asTimeout: true)
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + agyTimeout, execute: timeout)
                    process.waitUntilExit()
                    timeout.cancel()

                    let outcome = state.markFinished()
                    try? stdoutHandle.close()
                    try? stderrHandle.close()
                    handlesClosed = true

                    if outcome.cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    let stdout = readCappedData(from: stdoutURL, maxBytes: agyMaxStdoutBytes)
                    let stderr = readCappedData(from: stderrURL, maxBytes: agyMaxStderrBytes)
                    continuation.resume(returning: AgyCommandResult(
                        stdout: stdout,
                        stderr: stderr,
                        terminationReason: process.terminationReason,
                        terminationStatus: process.terminationStatus,
                        timedOut: outcome.timedOut
                    ))
                }
            }
        } onCancel: {
            state.terminate(asTimeout: false)
        }
    }

    /// Super starts without the shell's PATH, so look where the installer puts
    /// `agy`, plus any absolute directories on PATH.
    private static func agyExecutableURL() -> URL? {
        let home = NSHomeDirectory() as NSString
        var candidates = [
            home.appendingPathComponent(".local/bin/agy"),
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            home.appendingPathComponent(".gemini/antigravity-cli/bin/agy"),
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for entry in pathEnv.split(separator: ":") {
                let directory = String(entry)
                guard directory.hasPrefix("/") else { continue }
                let candidate = (directory as NSString).appendingPathComponent("agy")
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates
            .first { isRegularExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    private static func isRegularExecutableFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    private static func readCappedData(from url: URL, maxBytes: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Data()
        }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maxBytes)) ?? Data()
    }

    static func parseAntigravityUsage(_ data: Data) throws -> AgentQuotaUsage {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentQuotaError.parse
        }
        if let status = json["status"] as? String, status.uppercased() != "SUCCESS" {
            let message = [json["error"] as? String, json["response"] as? String]
                .compactMap { $0 }
                .joined(separator: " ")
            if let classified = classifyAgyErrorMessage(message) {
                throw classified
            }
            throw AgentQuotaError.parse
        }

        let command = json["command"] as? [String: Any]
        let commandData = (command?["data"] as? [String: Any]) ?? (json["data"] as? [String: Any])
        guard let groups = (commandData?["groups"] as? [[String: Any]]) ?? (json["groups"] as? [[String: Any]]),
              let geminiGroup = antigravityGeminiGroup(in: groups),
              let buckets = geminiGroup["buckets"] as? [[String: Any]] else {
            throw AgentQuotaError.parse
        }

        var fiveHour: AgentQuotaWindow?
        var weekly: AgentQuotaWindow?
        for bucket in buckets {
            guard let remainingFraction = number(bucket["remaining_fraction"]) else {
                continue
            }
            let clampedRemaining = min(1, max(0, remainingFraction))
            // Untouched windows report Unix epoch zero as their reset time.
            let resetsAt = (bucket["reset_time"] as? String)
                .flatMap(parseDate)
                .flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
            let window = AgentQuotaWindow(
                usedPercent: (1 - clampedRemaining) * 100,
                resetsAt: resetsAt
            )
            switch antigravityBucketKind(bucket) {
            case .fiveHour where fiveHour == nil:
                fiveHour = window
            case .weekly where weekly == nil:
                weekly = window
            default:
                break
            }
        }

        guard fiveHour != nil || weekly != nil else {
            throw AgentQuotaError.parse
        }
        return AgentQuotaUsage(fiveHour: fiveHour, weekly: weekly)
    }

    private static func antigravityGeminiGroup(in groups: [[String: Any]]) -> [String: Any]? {
        if let byBucketID = groups.first(where: { group in
            guard let buckets = group["buckets"] as? [[String: Any]] else { return false }
            return buckets.contains { ($0["id"] as? String)?.lowercased().hasPrefix("gemini-") == true }
        }) {
            return byBucketID
        }
        return groups.first { ($0["name"] as? String)?.localizedCaseInsensitiveContains("gemini") == true }
    }

    private static func antigravityBucketKind(_ bucket: [String: Any]) -> AntigravityWindowKind? {
        if let window = (bucket["window"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch window {
            case "5h", "5hr", "five_hour", "5-hour": return .fiveHour
            case "weekly", "7d", "week", "seven_day": return .weekly
            default: break
            }
        }
        let id = (bucket["id"] as? String)?.lowercased() ?? ""
        let name = (bucket["name"] as? String)?.lowercased() ?? ""
        if id.contains("5h") || name.contains("five hour") || name.contains("5-hour") {
            return .fiveHour
        }
        if id.contains("weekly") || name.contains("weekly") {
            return .weekly
        }
        return nil
    }

    static func classifyAgyFailure(stdout: Data, stderr: Data) -> AgentQuotaError {
        var parts: [String] = []
        if let stderrText = String(data: stderr, encoding: .utf8), !stderrText.isEmpty {
            parts.append(stderrText)
        }
        if let json = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] {
            if let error = json["error"] as? String, !error.isEmpty {
                parts.append(error)
            }
            if let response = json["response"] as? String, !response.isEmpty {
                parts.append(response)
            }
        } else if let stdoutText = String(data: stdout.prefix(1024), encoding: .utf8), !stdoutText.isEmpty {
            parts.append(stdoutText)
        }
        return classifyAgyErrorMessage(parts.joined(separator: " ")) ?? .network
    }

    private static func classifyAgyErrorMessage(_ message: String) -> AgentQuotaError? {
        let lower = message.lowercased()
        guard !lower.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if lower.contains("token expired") || lower.contains("session expired") || lower.contains("login expired")
            || lower.contains("re-authenticate") || lower.contains("reauthenticate")
            || lower.contains("unauthorized") || lower.contains("http 401") || lower.contains("status 401")
            || lower.contains("http 403") || lower.contains("status 403") {
            return .loginExpired
        }
        if lower.contains("sign in") || lower.contains("not logged in") || lower.contains("not signed in")
            || lower.contains("please log in") || lower.contains("unauthenticated") {
            return .notLoggedIn
        }
        if lower.contains("rate limit") || lower.contains("resource_exhausted")
            || lower.contains("too many requests") || lower.contains("http 429") || lower.contains("status 429") {
            return .rateLimited(retryAfter: nil)
        }
        if lower.contains("timed out") || lower.contains("deadline exceeded") {
            return .timedOut
        }
        return nil
    }

    // MARK: Shared

    private static func send(_ request: URLRequest) async throws -> (Data, Int, TimeInterval?) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            return (data, http?.statusCode ?? 0, retryAfter)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw AgentQuotaError.timedOut
        } catch {
            throw AgentQuotaError.network
        }
    }

    private static func bearer(_ token: String) -> String {
        token.hasPrefix("Bearer ") ? token : "Bearer \(token)"
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }
}
