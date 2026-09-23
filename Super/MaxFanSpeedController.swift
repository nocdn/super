import Foundation
import SuperPrivilegedShared

/// Sets every chassis fan to the SMC firmware maximum (`F{n}Mx`) and restores
/// automatic control when turned off.
///
/// - Only request a validated per-fan firmware maximum, then verify actual RPM.
/// - Never change fan limits, duty cycle, or enable the diagnostic thermal override.
/// - Probe the mode key spelling exposed by the hardware.
/// - Writes run as root in Super’s SMAppService LaunchDaemon.
/// - The daemon owns sleep/wake recovery and expires abandoned feature holds.
final class MaxFanSpeedController: @unchecked Sendable {
    private let exclusiveLock = NSLock()
    private var inFlight = false

    init() {
        SuperLog.info("MaxFanSpeedController initialized")
    }

    nonisolated func readStatus() -> SMCFanStatus? {
        do {
            return try SMCFanHardware().status()
        } catch {
            SuperLog.error("could not read fan status", error: error)
            return nil
        }
    }

    nonisolated func applySafeMaximum() throws {
        try performExclusive(command: "maximum", expectedProfile: .maximum) {
            try SuperPrivilegedHelperClient.shared.applyMaxFans()
        }
    }

    nonisolated func applySafeLowerSpeed() throws {
        try performExclusive(command: "lower", expectedProfile: .lower) {
            try SuperPrivilegedHelperClient.shared.applyLowerFans()
        }
    }

    nonisolated func restoreAutomatic() throws {
        try performExclusive(command: "restore", expectedProfile: nil) {
            try SuperPrivilegedHelperClient.shared.restoreFans()
        }
    }

    @discardableResult
    nonisolated func tryRestoreWithoutPrompt() -> Bool {
        SuperLog.info("max fan speed non-interactive restore requested")
        let restored = SuperPrivilegedHelperClient.shared.tryRestoreFansWithoutInstall()
        if restored {
            SuperLog.info("max fan speed non-interactive restore succeeded")
        }
        return restored
    }

    nonisolated private func performExclusive(
        command: String,
        expectedProfile: SMCFanProfile?,
        _ work: () throws -> Void
    ) throws {
        exclusiveLock.lock()
        if inFlight {
            exclusiveLock.unlock()
            throw MaxFanSpeedError.busy
        }
        inFlight = true
        exclusiveLock.unlock()
        defer {
            exclusiveLock.lock()
            inFlight = false
            exclusiveLock.unlock()
        }

        SuperLog.info("max fan speed \(command) requested via privileged helper")
        try work()
        if command == "restore" {
            guard try SMCFanHardware().isAutomatic() else {
                throw MaxFanSpeedError.stateMismatch(expected: "automatic", actual: "control keys did not confirm release")
            }
            SuperLog.info("max fan speed restore succeeded; automatic control confirmed")
            return
        }
        guard let expectedProfile, let status = readStatus() else {
            _ = SuperPrivilegedHelperClient.shared.tryRestoreFansWithoutInstall()
            throw MaxFanSpeedError.readFailed("status")
        }
        guard status.isAtSafeTarget(expectedProfile) else {
            _ = SuperPrivilegedHelperClient.shared.tryRestoreFansWithoutInstall()
            throw MaxFanSpeedError.stateMismatch(expected: "safe-\(expectedProfile)", actual: status.logDescription)
        }
        SuperLog.info("max fan speed \(command) succeeded; \(status.logDescription)")
    }
}
