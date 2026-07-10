import Foundation

/// Controls lid-close sleep via the kernel `SleepDisabled` flag (`pmset disablesleep`).
///
/// This matches the approach used by the Raycast No Sleep extension:
/// - Read state with unprivileged `/usr/bin/pmset -g` (`SleepDisabled 0|1`)
/// - Change state with `/usr/bin/sudo /usr/bin/pmset -a disablesleep 0|1`
///
/// Running `sudo` directly (no Terminal, no AppleScript) lets macOS PAM offer
/// Touch ID when `pam_tid.so` is enabled in `/etc/pam.d/sudo_local`.
final class NoSleepLidCloseController {
    private let pmsetPath = "/usr/bin/pmset"
    private let sudoPath = "/usr/bin/sudo"

    /// Whether the system will stay awake when the lid closes (`SleepDisabled == 1`).
    func isSleepDisabled() -> Bool {
        do {
            let output = try runUnprivileged(executable: pmsetPath, arguments: ["-g"])
            return Self.parseSleepDisabled(from: output)
        } catch {
            SuperLog.error("could not read pmset SleepDisabled state", error: error)
            return false
        }
    }

    /// Enables or disables lid-close sleep. Requires admin auth (Touch ID / password).
    /// - Parameter sleepDisabled: `true` → no sleep on lid close; `false` → normal sleep.
    func setSleepDisabled(_ sleepDisabled: Bool) throws {
        let value = sleepDisabled ? "1" : "0"
        SuperLog.info("setting SleepDisabled via sudo pmset; value=\(value)")
        try runPrivilegedPmset(disablesleepValue: value, nonInteractive: false)

        let actual = isSleepDisabled()
        guard actual == sleepDisabled else {
            throw NoSleepLidCloseError.stateMismatch(expected: sleepDisabled, actual: actual)
        }
    }

    /// Best-effort restore of normal lid sleep without prompting for auth.
    /// Uses `sudo -n` so it only succeeds when credentials are already cached.
    @discardableResult
    func tryRestoreSleepWithoutPrompt() -> Bool {
        guard isSleepDisabled() else {
            return true
        }

        SuperLog.info("attempting non-interactive SleepDisabled restore via sudo -n")
        do {
            try runPrivilegedPmset(disablesleepValue: "0", nonInteractive: true)
            let restored = !isSleepDisabled()
            SuperLog.info("non-interactive SleepDisabled restore finished; restored=\(restored)")
            return restored
        } catch {
            SuperLog.warning("non-interactive SleepDisabled restore failed; \(error.localizedDescription)")
            return !isSleepDisabled()
        }
    }

    // MARK: - Process helpers

    private func runPrivilegedPmset(disablesleepValue: String, nonInteractive: Bool) throws {
        var arguments: [String] = []
        if nonInteractive {
            arguments.append("-n")
        }
        // Prefer a non-interactive TTY-less invocation so sudo never opens Terminal.
        // With pam_tid.so configured, macOS shows the system Touch ID / password sheet.
        arguments.append(contentsOf: [pmsetPath, "-a", "disablesleep", disablesleepValue])

        let result = try runProcess(executable: sudoPath, arguments: arguments)
        guard result.exitCode == 0 else {
            SuperLog.error(
                "privileged pmset failed; exitCode=\(result.exitCode); stderr=\(result.stderr); stdout=\(result.stdout)"
            )
            throw NoSleepLidCloseError.privilegedCommandFailed(
                exitCode: result.exitCode,
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr
            )
        }

        SuperLog.info("privileged pmset succeeded; disablesleep=\(disablesleepValue)")
    }

    private func runUnprivileged(executable: String, arguments: [String]) throws -> String {
        let result = try runProcess(executable: executable, arguments: arguments)
        guard result.exitCode == 0 else {
            throw NoSleepLidCloseError.commandFailed(
                executable: executable,
                exitCode: result.exitCode,
                stderr: result.stderr
            )
        }
        return result.stdout
    }

    private func runProcess(executable: String, arguments: [String]) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Inherit the user environment so sudo/PAM behave like a normal interactive session.
        process.environment = ProcessInfo.processInfo.environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // No stdin: prevents sudo from trying to read a password from a TTY attached to Terminal.
        process.standardInput = FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        return ProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }

    /// Parses `SleepDisabled` from `pmset -g` output. Missing key means sleep is allowed.
    static func parseSleepDisabled(from output: String) -> Bool {
        // Examples:
        //   SleepDisabled		0
        //   SleepDisabled             1
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0] == "SleepDisabled" else {
                continue
            }
            return parts[1] == "1"
        }
        return false
    }
}

// MARK: - Errors

enum NoSleepLidCloseError: LocalizedError {
    case commandFailed(executable: String, exitCode: Int32, stderr: String)
    case privilegedCommandFailed(exitCode: Int32, stderr: String)
    case stateMismatch(expected: Bool, actual: Bool)

    var errorDescription: String? {
        switch self {
        case let .commandFailed(executable, exitCode, stderr):
            return "\(executable) failed (exit \(exitCode)): \(stderr)"
        case let .privilegedCommandFailed(exitCode, stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "Could not change sleep setting (exit \(exitCode)). Authenticate with Touch ID or your password when prompted."
            }
            return "Could not change sleep setting: \(detail)"
        case let .stateMismatch(expected, actual):
            return "SleepDisabled state mismatch after change (expected \(expected), actual \(actual))"
        }
    }
}

private struct ProcessResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}
