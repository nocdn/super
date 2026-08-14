import AppKit
import Darwin
import Foundation

/// Sets every chassis fan to the SMC firmware maximum (`F{n}Mx`) and restores
/// automatic control when turned off.
///
/// Safety matches Macs Fan Control / ThermalForge:
/// - Never write above the per-fan SMC max (Apple’s safe ceiling).
/// - Never change `F{n}Mn` / `F{n}Mx` themselves.
/// - Unlock via `Ftst` on M1–M4; M5+ uses lowercase `F{n}md` with no `Ftst`.
/// - Writes run as root through Super’s own CLI (same sudo / Touch ID path as No Sleep).
/// - Automatic control is restored on disable, sleep, and quit (`sudo -n`).
final class MaxFanSpeedController {
    static let processArgument = "--super-max-fan-speed"

    fileprivate static let modeWriteTimeout: TimeInterval = 10
    fileprivate static let maxFanCount = 8

    private let sudoPath = "/usr/bin/sudo"
    private let workQueue = DispatchQueue(label: "bartoszbak.org.Super.max-fan-speed")
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isEnabled = false
    private var isSleeping = false
    private var inFlight = false
    private let exclusiveLock = NSLock()

    init() {
        SuperLog.info("MaxFanSpeedController initialized")
    }

    deinit {
        stopSleepObservers()
    }

    static var shouldRunCLI: Bool {
        ProcessInfo.processInfo.arguments.contains(processArgument)
    }

    static func runCLI() -> Int32 {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flagIndex = arguments.firstIndex(of: processArgument),
              flagIndex + 1 < arguments.count else {
            fputs("usage: Super \(processArgument) apply|restore|status\n", stderr)
            return 2
        }

        let command = arguments[flagIndex + 1]
        do {
            switch command {
            case "apply":
                let hardware = try SMCFanHardware()
                do {
                    try hardware.applySafeMaximum()
                } catch {
                    try? hardware.restoreAutomatic()
                    throw error
                }
                fputs("max-fan-speed apply ok\n", stdout)
                return 0
            case "restore":
                try SMCFanHardware().restoreAutomatic()
                fputs("max-fan-speed restore ok\n", stdout)
                return 0
            case "status":
                let status = try SMCFanHardware().status()
                fputs(status.logDescription + "\n", stdout)
                return 0
            default:
                fputs("unknown max-fan-speed command: \(command)\n", stderr)
                return 2
            }
        } catch {
            fputs("max-fan-speed \(command) failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    func readStatus() -> SMCFanStatus? {
        do {
            return try SMCFanHardware().status()
        } catch {
            SuperLog.error("could not read fan status", error: error)
            return nil
        }
    }

    func applySafeMaximum() throws {
        try performExclusive(command: "apply", nonInteractive: false)
    }

    func restoreAutomatic() throws {
        try performExclusive(command: "restore", nonInteractive: false)
    }

    @discardableResult
    func tryRestoreWithoutPrompt() -> Bool {
        SuperLog.info("max fan speed non-interactive restore requested")
        do {
            try performExclusive(command: "restore", nonInteractive: true)
            return true
        } catch {
            SuperLog.warning("max fan speed non-interactive restore failed; \(error.localizedDescription)")
            return readStatus()?.isAutomatic ?? false
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            startSleepObservers()
        } else {
            isSleeping = false
            stopSleepObservers()
        }
    }

    private func startSleepObservers() {
        stopSleepObservers()
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            workspace.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleWillSleep()
            },
            workspace.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleDidWake()
            },
        ]
        SuperLog.info("max fan speed sleep observers started")
    }

    private func stopSleepObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspace.removeObserver(observer)
        }
        workspaceObservers = []
    }

    private func handleWillSleep() {
        guard isEnabled else {
            return
        }
        isSleeping = true
        SuperLog.info("max fan speed restoring automatic control for sleep")
        workQueue.async { [weak self] in
            _ = self?.tryRestoreWithoutPrompt()
        }
    }

    private func handleDidWake() {
        isSleeping = false
        guard isEnabled else {
            return
        }
        SuperLog.info("max fan speed re-applying after wake")
        workQueue.async { [weak self] in
            do {
                try self?.performExclusive(command: "apply", nonInteractive: true)
            } catch {
                SuperLog.warning("max fan speed non-interactive apply after wake failed; \(error.localizedDescription)")
            }
        }
    }

    private func performExclusive(command: String, nonInteractive: Bool) throws {
        exclusiveLock.lock()
        defer { exclusiveLock.unlock() }

        if inFlight {
            throw MaxFanSpeedError.busy
        }
        if command == "apply", isSleeping {
            throw MaxFanSpeedError.busy
        }
        inFlight = true
        defer { inFlight = false }

        SuperLog.info("max fan speed \(command) requested; nonInteractive=\(nonInteractive)")
        try runPrivileged(command: command, nonInteractive: nonInteractive)
        guard let status = readStatus() else {
            throw MaxFanSpeedError.readFailed("status")
        }
        if command == "apply" {
            guard status.isAtSafeMaximum else {
                throw MaxFanSpeedError.stateMismatch(expected: "safe-maximum", actual: status.logDescription)
            }
        } else {
            guard status.isAutomatic else {
                throw MaxFanSpeedError.stateMismatch(expected: "automatic", actual: status.logDescription)
            }
        }
        SuperLog.info("max fan speed \(command) succeeded; \(status.logDescription)")
    }

    private func runPrivileged(command: String, nonInteractive: Bool) throws {
        guard let executable = Bundle.main.executablePath else {
            throw MaxFanSpeedError.missingExecutable
        }

        var arguments: [String] = []
        if nonInteractive {
            arguments.append("-n")
        }
        arguments.append(contentsOf: [executable, Self.processArgument, command])

        let result = try runProcess(executable: sudoPath, arguments: arguments)
        guard result.exitCode == 0 else {
            SuperLog.error(
                "privileged max fan speed failed; command=\(command); exitCode=\(result.exitCode); stderr=\(result.stderr); stdout=\(result.stdout)"
            )
            throw MaxFanSpeedError.privilegedCommandFailed(
                exitCode: result.exitCode,
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr
            )
        }
    }

    private func runProcess(executable: String, arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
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
        return (
            process.terminationStatus,
            String(data: stdoutData, encoding: .utf8) ?? "",
            String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
}

// MARK: - Hardware

struct SMCFanSnapshot {
    let index: Int
    let actualRPM: Float
    let targetRPM: Float
    let minRPM: Float
    let maxRPM: Float
    let dutyCycle: Float?
    let mode: UInt8
}

struct SMCFanStatus {
    let fans: [SMCFanSnapshot]

    var isAutomatic: Bool {
        // 0 = auto command, 3 = system/thermalmonitord. Only 1 is manual.
        fans.allSatisfy { $0.mode != 1 }
    }

    var isAtSafeMaximum: Bool {
        fans.allSatisfy(\.isAtSafeMaximum)
    }

    var logDescription: String {
        let parts = fans.map { fan in
            var line = "fan\(fan.index) actual=\(Int(fan.actualRPM)) target=\(Int(fan.targetRPM)) min=\(Int(fan.minRPM)) max=\(Int(fan.maxRPM)) mode=\(fan.mode)"
            if let duty = fan.dutyCycle {
                line += " duty=\(String(format: "%.3f", duty))"
            }
            return line
        }
        return parts.joined(separator: "; ")
    }
}

extension SMCFanSnapshot {
    var isAtSafeMaximum: Bool {
        guard maxRPM > 0, mode == 1 else {
            return false
        }
        if abs(targetRPM - maxRPM) < 5 {
            return true
        }
        // M5 may ignore F{n}Tg and honor duty cycle instead (0...1).
        if let dutyCycle, dutyCycle >= 0.98 {
            return true
        }
        return false
    }
}

/// Direct SMC fan operations. Writes must run as root.
struct SMCFanHardware {
    private static let countKey = "FNum"
    private static let forceTestKey = "Ftst"
    private static let modeUpper = "F%dMd"
    private static let modeLower = "F%dmd"
    private static let actual = "F%dAc"
    private static let target = "F%dTg"
    private static let minimum = "F%dMn"
    private static let maximum = "F%dMx"
    private static let dutyCycle = "F%dDc"

    private let smc: SMCConnection
    private let hasForceTest: Bool

    init() throws {
        guard let connection = SMCConnection() else {
            throw MaxFanSpeedError.smcUnavailable
        }
        smc = connection
        hasForceTest = connection.keyExists(Self.forceTestKey)
    }

    func status() throws -> SMCFanStatus {
        let count = try fanCount()
        let fans = try (0..<count).map { try fanSnapshot($0) }
        return SMCFanStatus(fans: fans)
    }

    func applySafeMaximum() throws {
        guard geteuid() == 0 else {
            throw MaxFanSpeedError.notRoot
        }

        let count = try fanCount()
        try unlockFans(count: count)
        Thread.sleep(forTimeInterval: 0.25)

        for index in 0..<count {
            try writeSafeMaximum(for: index)
        }

        let after = try status()
        guard after.isAtSafeMaximum else {
            throw MaxFanSpeedError.stateMismatch(expected: "safe-maximum", actual: after.logDescription)
        }
    }

    func restoreAutomatic() throws {
        guard geteuid() == 0 else {
            throw MaxFanSpeedError.notRoot
        }

        let count = try fanCount()
        for index in 0..<count {
            let modeKey = modeKey(for: index)
            guard smc.writeUInt8(modeKey, 0) else {
                throw MaxFanSpeedError.writeFailed(modeKey)
            }
        }
        if hasForceTest {
            guard smc.writeUInt8(Self.forceTestKey, 0) else {
                throw MaxFanSpeedError.writeFailed(Self.forceTestKey)
            }
        }

        let after = try status()
        guard after.isAutomatic else {
            throw MaxFanSpeedError.stateMismatch(expected: "automatic", actual: after.logDescription)
        }
    }

    private func fanCount() throws -> Int {
        guard let count = smc.readUInt8(Self.countKey).map(Int.init),
              count > 0, count <= MaxFanSpeedController.maxFanCount else {
            throw MaxFanSpeedError.noFans
        }
        return count
    }

    private func fanSnapshot(_ index: Int) throws -> SMCFanSnapshot {
        guard let maxRPM = smc.readFloat(Self.key(Self.maximum, fan: index)) else {
            throw MaxFanSpeedError.readFailed(Self.key(Self.maximum, fan: index))
        }
        return SMCFanSnapshot(
            index: index,
            actualRPM: smc.readFloat(Self.key(Self.actual, fan: index)) ?? 0,
            targetRPM: smc.readFloat(Self.key(Self.target, fan: index)) ?? 0,
            minRPM: smc.readFloat(Self.key(Self.minimum, fan: index)) ?? 0,
            maxRPM: maxRPM,
            dutyCycle: smc.readFloat(Self.key(Self.dutyCycle, fan: index)),
            mode: try readMode(index)
        )
    }

    private func writeSafeMaximum(for index: Int) throws {
        let fan = try fanSnapshot(index)
        guard fan.maxRPM > 0 else {
            throw MaxFanSpeedError.missingSafeMaximum(fan: index)
        }
        guard fan.maxRPM >= fan.minRPM else {
            throw MaxFanSpeedError.invalidLimits(fan: index, min: fan.minRPM, max: fan.maxRPM)
        }

        let maxKey = Self.key(Self.maximum, fan: index)
        let targetKey = Self.key(Self.target, fan: index)
        let dutyKey = Self.key(Self.dutyCycle, fan: index)
        let maxBytes = smc.readKey(maxKey)

        var accepted = false
        for _ in 0..<30 {
            if maxBytes.success {
                _ = smc.writeKey(targetKey, bytes: maxBytes.bytes)
            } else {
                _ = smc.writeFloat(targetKey, fan.maxRPM)
            }
            if smc.keyExists(dutyKey) {
                _ = smc.writeFloat(dutyKey, 1.0)
            }
            Thread.sleep(forTimeInterval: 0.08)
            if try fanSnapshot(index).isAtSafeMaximum {
                accepted = true
                break
            }
        }

        if !accepted {
            throw MaxFanSpeedError.stateMismatch(
                expected: "safe-maximum",
                actual: (try? fanSnapshot(index)).map {
                    "fan\($0.index) target=\(Int($0.targetRPM)) max=\(Int($0.maxRPM)) duty=\($0.dutyCycle.map { String(format: "%.3f", $0) } ?? "none") mode=\($0.mode)"
                } ?? "unread"
            )
        }
    }

    private func modeKey(for index: Int) -> String {
        let lower = Self.key(Self.modeLower, fan: index)
        if smc.keyExists(lower) {
            return lower
        }
        return Self.key(Self.modeUpper, fan: index)
    }

    private func readMode(_ index: Int) throws -> UInt8 {
        let key = modeKey(for: index)
        guard let mode = smc.readUInt8(key) else {
            throw MaxFanSpeedError.readFailed(key)
        }
        return mode
    }

    private func unlockFans(count: Int) throws {
        if hasForceTest {
            guard smc.writeUInt8(Self.forceTestKey, 1) else {
                throw MaxFanSpeedError.writeFailed(Self.forceTestKey)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }

        for index in 0..<count {
            let modeKey = modeKey(for: index)
            let deadline = Date().addingTimeInterval(MaxFanSpeedController.modeWriteTimeout)
            var wrote = false
            while Date() < deadline {
                if smc.writeUInt8(modeKey, 1) {
                    wrote = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            if !wrote {
                throw MaxFanSpeedError.writeFailed(modeKey)
            }
        }
    }

    private static func key(_ template: String, fan: Int) -> String {
        String(format: template, fan)
    }
}

enum MaxFanSpeedError: LocalizedError {
    case smcUnavailable
    case noFans
    case notRoot
    case missingExecutable
    case missingSafeMaximum(fan: Int)
    case invalidLimits(fan: Int, min: Float, max: Float)
    case readFailed(String)
    case writeFailed(String)
    case privilegedCommandFailed(exitCode: Int32, stderr: String)
    case stateMismatch(expected: String, actual: String)
    case busy

    var errorDescription: String? {
        switch self {
        case .smcUnavailable:
            return "Could not open AppleSMC."
        case .noFans:
            return "This Mac did not report any fans."
        case .notRoot:
            return "Fan speed writes require administrator access."
        case .missingExecutable:
            return "Could not locate the Super executable."
        case .missingSafeMaximum(let fan):
            return "Fan \(fan) has no SMC maximum RPM."
        case .invalidLimits(let fan, let min, let max):
            return "Fan \(fan) has invalid SMC limits (min \(Int(min)), max \(Int(max)))."
        case .readFailed(let key):
            return "Could not read SMC key \(key)."
        case .writeFailed(let key):
            return "Could not write SMC key \(key)."
        case .privilegedCommandFailed(let exitCode, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "Could not change fan speed (exit \(exitCode)). Authenticate with Touch ID or your password when prompted."
            }
            return "Could not change fan speed: \(detail)"
        case .stateMismatch(let expected, let actual):
            return "Fan state mismatch after change (expected \(expected); \(actual))."
        case .busy:
            return "A fan speed change is already in progress."
        }
    }
}
