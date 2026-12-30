import Foundation

/// Controls lid-close sleep via the kernel `SleepDisabled` flag (`pmset disablesleep`).
///
/// Reads stay unprivileged (`pmset -g`). Writes go through Super’s SMAppService
/// LaunchDaemon so administrator approval happens once at helper install.
nonisolated final class NoSleepLidCloseController: @unchecked Sendable {
    private let pmsetPath = "/usr/bin/pmset"

    /// Whether the system will stay awake when the lid closes (`SleepDisabled == 1`).
    func isSleepDisabled() -> Bool {
        do {
            return try sleepDisabledState()
        } catch {
            NSLog("Super could not read pmset SleepDisabled state: %@", error.localizedDescription)
            return false
        }
    }

    /// Throwing variant used when a failed read must not be mistaken for normal sleep.
    func sleepDisabledState() throws -> Bool {
        let output = try runUnprivileged(executable: pmsetPath, arguments: ["-g"])
        guard let state = Self.parseSleepDisabled(from: output) else {
            throw NoSleepLidCloseError.unexpectedOutput(
                executable: pmsetPath,
                output: output
            )
        }
        return state
    }

    /// Enables or disables lid-close sleep. Installs the privileged helper on first use.
    /// The helper checks pmset's exit status and Super's periodic state refresh
    /// catches drift, so no extra verification round trip runs here.
    func setSleepDisabled(_ sleepDisabled: Bool) throws {
        try SuperPrivilegedHelperClient.shared.setSleepDisabled(sleepDisabled)
    }

    /// Reads the current state and changes it when it differs from the request.
    /// `fallbackState` is reported only when neither the change nor a read succeeds.
    func applySleepDisabled(_ requested: Bool, fallbackState: Bool) -> NoSleepLidCloseChange {
        let stateBefore: Bool?
        let readFailure: Error?
        do {
            stateBefore = try sleepDisabledState()
            readFailure = nil
        } catch {
            stateBefore = nil
            readFailure = error
        }
        guard stateBefore != requested else {
            return NoSleepLidCloseChange(stateBefore: stateBefore, state: requested, readFailure: nil, failure: nil)
        }

        do {
            try setSleepDisabled(requested)
            return NoSleepLidCloseChange(
                stateBefore: stateBefore,
                state: requested,
                readFailure: readFailure,
                failure: nil
            )
        } catch {
            // A failed reply can follow an applied write (e.g. an interrupted
            // connection), so read again before reporting the state.
            return NoSleepLidCloseChange(
                stateBefore: stateBefore,
                state: (try? sleepDisabledState()) ?? stateBefore ?? fallbackState,
                readFailure: readFailure,
                failure: error
            )
        }
    }

    /// Best-effort restore of normal lid sleep without showing an install prompt.
    @discardableResult
    func tryRestoreSleepWithoutPrompt() -> Bool {
        let initialState: Bool?
        do {
            initialState = try sleepDisabledState()
        } catch {
            initialState = nil
            NSLog("Super could not read SleepDisabled before restore: %@", error.localizedDescription)
        }
        guard initialState != false else {
            return true
        }

        guard SuperPrivilegedHelperClient.shared.tryRestoreSleepWithoutInstall() else {
            return false
        }

        do {
            return try !sleepDisabledState()
        } catch {
            NSLog("Super could not verify SleepDisabled restore: %@", error.localizedDescription)
            return false
        }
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

    /// Parses only an explicit `SleepDisabled 0` or `SleepDisabled 1` result.
    static func parseSleepDisabled(from output: String) -> Bool? {
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0] == "SleepDisabled" else {
                continue
            }
            switch parts[1] {
            case "0": return false
            case "1": return true
            default: return nil
            }
        }
        return nil
    }
}

/// What one `applySleepDisabled` call found and left behind.
nonisolated struct NoSleepLidCloseChange: Sendable {
    /// Nil when the state could not be read before the change.
    let stateBefore: Bool?
    let state: Bool
    let readFailure: Error?
    let failure: Error?

    var wasAlreadyApplied: Bool { failure == nil && stateBefore == state }
}

nonisolated enum NoSleepLidCloseError: LocalizedError {
    case commandFailed(executable: String, exitCode: Int32, stderr: String)
    case unexpectedOutput(executable: String, output: String)

    var errorDescription: String? {
        switch self {
        case let .commandFailed(executable, exitCode, stderr):
            return "\(executable) failed (exit \(exitCode)): \(stderr)"
        case let .unexpectedOutput(executable, output):
            return "\(executable) did not report an explicit SleepDisabled state: \(output)"
        }
    }
}
