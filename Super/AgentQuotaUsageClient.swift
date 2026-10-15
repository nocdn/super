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

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        }
    }

    var shortTitle: String {
        switch self {
        case .codex: return "Codex"
        case .claudeCode: return "Claude"
        }
    }
}

nonisolated enum AgentQuotaError: Error, Equatable, Sendable {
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
        case (.notLoggedIn, .codex): return "Not logged in. Run codex login."
        case (.notLoggedIn, .claudeCode): return "Not logged in. Run claude to sign in."
        case (.loginExpired, .codex): return "Login expired. Run codex login."
        case (.loginExpired, .claudeCode): return "Login expired. Open Claude Code to renew it."
        case (.rateLimited, _): return "Rate limited."
        case (.http(let status), _): return "Request failed (HTTP \(status))."
        case (.timedOut, _): return "Timed out."
        case (.network, _): return "Network error."
        case (.parse, _): return "Couldn’t read the usage response."
        }
    }
}

/// Reads the Codex and Claude Code logins already on this Mac and asks each
/// service how much quota is left, the same way the Quota Usage Raycast
/// extension does.
nonisolated enum AgentQuotaUsageClient {
    private static let requestTimeout: TimeInterval = 10
    private static let keychainTimeout: TimeInterval = 5
    private static let loginRenewalTimeout: TimeInterval = 60

    static func fetch(_ provider: AgentQuotaProvider) async throws -> AgentQuotaUsage {
        switch provider {
        case .codex: return try await fetchCodex()
        case .claudeCode: return try await fetchClaudeCode()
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
    /// stored token for a sliver of quota. Returns whether the run succeeded.
    static func renewClaudeLogin() async -> Bool {
        guard let executable = claudeExecutableURL() else {
            return false
        }
        return await Task.detached(priority: .utility) { () -> Bool in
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
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return false
            }
            let timeout = DispatchWorkItem { [process] in
                if process.isRunning {
                    process.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + loginRenewalTimeout, execute: timeout)
            process.waitUntilExit()
            timeout.cancel()
            return process.terminationReason == .exit && process.terminationStatus == 0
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
