import Foundation

/// Controls lid-close sleep via the kernel `SleepDisabled` flag (`pmset disablesleep`).
///
/// Reads stay unprivileged (`pmset -g`). Writes go through Super’s SMAppService
/// LaunchDaemon so administrator approval happens once at helper install.
final class NoSleepLidCloseController {
    private let pmsetPath = "/usr/bin/pmset"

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

    /// Enables or disables lid-close sleep. Installs the privileged helper on first use.
    func setSleepDisabled(_ sleepDisabled: Bool) throws {
        SuperLog.info("setting SleepDisabled via privileged helper; value=\(sleepDisabled ? 1 : 0)")
        try SuperPrivilegedHelperClient.shared.setSleepDisabled(sleepDisabled)

        let actual = isSleepDisabled()
        guard actual == sleepDisabled else {
            if sleepDisabled {
                _ = SuperPrivilegedHelperClient.shared.tryRestoreSleepWithoutInstall()
            }
            throw NoSleepLidCloseError.stateMismatch(expected: sleepDisabled, actual: actual)
        }
    }

    /// Best-effort restore of normal lid sleep without showing an install prompt.
    @discardableResult
    func tryRestoreSleepWithoutPrompt() -> Bool {
        guard isSleepDisabled() else {
            return true
        }

        SuperLog.info("attempting non-interactive SleepDisabled restore via privileged helper")
        let restored = SuperPrivilegedHelperClient.shared.tryRestoreSleepWithoutInstall() && !isSleepDisabled()
        SuperLog.info("non-interactive SleepDisabled restore finished; restored=\(restored)")
        return restored
    }

    private func runUnprivileged(executable: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            throw NoSleepLidCloseError.commandFailed(
                executable: executable,
                exitCode: process.terminationStatus,
                stderr: stderr
            )
        }
        return stdout
    }

    /// Parses `SleepDisabled` from `pmset -g` output. Missing key means sleep is allowed.
    static func parseSleepDisabled(from output: String) -> Bool {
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

enum NoSleepLidCloseError: LocalizedError {
    case commandFailed(executable: String, exitCode: Int32, stderr: String)
    case stateMismatch(expected: Bool, actual: Bool)

    var errorDescription: String? {
        switch self {
        case let .commandFailed(executable, exitCode, stderr):
            return "\(executable) failed (exit \(exitCode)): \(stderr)"
        case let .stateMismatch(expected, actual):
            return "SleepDisabled state mismatch after change (expected \(expected), actual \(actual))"
        }
    }
}
