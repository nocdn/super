import AppKit
import Foundation
import SuperPrivilegedShared

/// Sets every chassis fan to the SMC firmware maximum (`F{n}Mx`) and restores
/// automatic control when turned off.
///
/// Safety matches Macs Fan Control / ThermalForge:
/// - Never write above the per-fan SMC max (Apple’s safe ceiling).
/// - Never change `F{n}Mn` / `F{n}Mx` themselves.
/// - Use lowercase `F{n}md` when exposed by newer Macs and release `Ftst` when present.
/// - Writes run as root in Super’s SMAppService LaunchDaemon.
/// - The daemon restores automatic control if Super is killed or the Mac sleeps.
final class MaxFanSpeedController: @unchecked Sendable {
    private let exclusiveLock = NSLock()
    private var inFlight = false
    private var isEnabled = false
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        SuperLog.info("MaxFanSpeedController initialized")
    }

    deinit {
        stopSleepObservers()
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
        try performExclusive(command: "apply") {
            try SuperPrivilegedHelperClient.shared.applyMaxFans()
        }
    }

    nonisolated func restoreAutomatic() throws {
        try performExclusive(command: "restore") {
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

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            startSleepObservers()
        } else {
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
                SuperLog.info("max fan speed restoring automatic control for sleep")
                _ = self?.tryRestoreWithoutPrompt()
            },
            workspace.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard self?.isEnabled == true else {
                    return
                }
                SuperLog.info("max fan speed re-applying after wake")
                do {
                    try self?.applySafeMaximum()
                } catch {
                    SuperLog.warning("max fan speed apply after wake failed; \(error.localizedDescription)")
                }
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

    nonisolated private func performExclusive(command: String, _ work: () throws -> Void) throws {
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
        guard let status = readStatus() else {
            if command == "apply" {
                _ = SuperPrivilegedHelperClient.shared.tryRestoreFansWithoutInstall()
            }
            throw MaxFanSpeedError.readFailed("status")
        }
        if command == "apply" {
            guard status.isAtSafeMaximum else {
                _ = SuperPrivilegedHelperClient.shared.tryRestoreFansWithoutInstall()
                throw MaxFanSpeedError.stateMismatch(expected: "safe-maximum", actual: status.logDescription)
            }
        } else {
            guard status.isAutomatic else {
                throw MaxFanSpeedError.stateMismatch(expected: "automatic", actual: status.logDescription)
            }
        }
        SuperLog.info("max fan speed \(command) succeeded; \(status.logDescription)")
    }
}
