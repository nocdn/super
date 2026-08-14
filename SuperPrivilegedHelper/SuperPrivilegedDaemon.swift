import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
import SuperPrivilegedShared

/// Root LaunchDaemon installed by `SMAppService.daemon`. Speaks XPC to Super.
final class SuperPrivilegedDaemon: NSObject, NSXPCListenerDelegate, SuperPrivilegedHelping {
    private static let heartbeatTimeout: TimeInterval = 15
    private static let pmsetPath = "/usr/bin/pmset"

    private let workQueue = DispatchQueue(label: "bartoszbak.org.Super.PrivilegedHelper.work")
    private let stateLock = NSLock()
    private var heldMaxFans = false
    private var heldSleepDisabled = false
    private var lastHeartbeat: Date?
    private var isSleeping = false
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var heartbeatWatchdog: DispatchSourceTimer?
    private var signalSources: [DispatchSourceSignal] = []

    static func run() {
        if geteuid() != 0 {
            NSLog("SuperPrivilegedHelper must run as root")
            exit(1)
        }

        let daemon = SuperPrivilegedDaemon()
        daemon.installSignalHandlers()
        daemon.adoptLeftoverHardwareState()
        daemon.startHeartbeatWatchdog()
        daemon.registerForPowerNotifications()

        let listener = NSXPCListener(machServiceName: SuperPrivilegedXPC.machServiceName)
        listener.delegate = daemon
        listener.resume()

        NSLog("SuperPrivilegedHelper listening; uid=%d euid=%d", getuid(), geteuid())
        RunLoop.main.run()
    }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        // XPC drops the connection unless the caller is Super’s Team ID + bundle ID.
        newConnection.setCodeSigningRequirement(SuperPrivilegedXPC.appCodeSigningRequirement)
        newConnection.exportedInterface = NSXPCInterface(with: SuperPrivilegedHelping.self)
        newConnection.exportedObject = self
        newConnection.invalidationHandler = {
            NSLog("SuperPrivilegedHelper XPC connection invalidated")
        }
        newConnection.resume()
        return true
    }

    func setSleepDisabled(_ disabled: Bool, withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            do {
                try self.runPmset(sleepDisabled: disabled)
                self.stateLock.lock()
                self.heldSleepDisabled = disabled
                if disabled {
                    self.lastHeartbeat = Date()
                }
                self.stateLock.unlock()
                NSLog("SuperPrivilegedHelper setSleepDisabled=%d ok", disabled ? 1 : 0)
                reply(nil)
            } catch {
                NSLog("SuperPrivilegedHelper setSleepDisabled failed: %@", error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func applyMaxFans(withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            do {
                try SMCFanHardware().applySafeMaximum()
                self.stateLock.lock()
                self.heldMaxFans = true
                self.lastHeartbeat = Date()
                self.stateLock.unlock()
                NSLog("SuperPrivilegedHelper applyMaxFans ok")
                reply(nil)
            } catch {
                NSLog("SuperPrivilegedHelper applyMaxFans failed: %@", error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func restoreFans(withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            do {
                try SMCFanHardware().restoreAutomatic()
                self.stateLock.lock()
                self.heldMaxFans = false
                self.stateLock.unlock()
                NSLog("SuperPrivilegedHelper restoreFans ok")
                reply(nil)
            } catch {
                NSLog("SuperPrivilegedHelper restoreFans failed: %@", error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func heartbeat(withReply reply: @escaping (NSError?) -> Void) {
        stateLock.lock()
        lastHeartbeat = Date()
        let shouldReapplyFans = heldMaxFans && !isSleeping
        stateLock.unlock()
        reply(nil)

        guard shouldReapplyFans else {
            return
        }
        workQueue.async {
            guard let status = try? SMCFanHardware().status(), !status.isAtSafeMaximum else {
                return
            }
            do {
                try SMCFanHardware().applySafeMaximum()
                NSLog("SuperPrivilegedHelper heartbeat re-applied max fans")
            } catch {
                NSLog("SuperPrivilegedHelper heartbeat fan re-apply failed: %@", error.localizedDescription)
            }
        }
    }

    private func runPmset(sleepDisabled: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.pmsetPath)
        process.arguments = ["-a", "disablesleep", sleepDisabled ? "1" : "0"]
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SuperPrivilegedXPCError.make(
                detail.isEmpty ? "pmset failed (exit \(process.terminationStatus)): \(stdout)" : detail
            )
        }
    }

    private func isSleepDisabled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.pmsetPath)
        process.arguments = ["-g"]
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return false
        }
        let output = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == "SleepDisabled" {
                return parts[1] == "1"
            }
        }
        return false
    }

    private func adoptLeftoverHardwareState() {
        if let status = try? SMCFanHardware().status(), !status.isAutomatic {
            heldMaxFans = true
            lastHeartbeat = Date()
            NSLog("SuperPrivilegedHelper adopted leftover manual fans; %@", status.logDescription)
        }
        if isSleepDisabled() {
            heldSleepDisabled = true
            if lastHeartbeat == nil {
                lastHeartbeat = Date()
            }
            NSLog("SuperPrivilegedHelper adopted leftover SleepDisabled")
        }
    }

    private func startHeartbeatWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.restoreIfClientGone(reason: "heartbeat timeout")
        }
        timer.resume()
        heartbeatWatchdog = timer
    }

    private func restoreIfClientGone(reason: String) {
        stateLock.lock()
        let sleeping = isSleeping
        let lastBeat = lastHeartbeat
        let holdFans = heldMaxFans
        let holdSleep = heldSleepDisabled
        stateLock.unlock()

        guard !sleeping else {
            return
        }
        guard holdFans || holdSleep else {
            return
        }
        guard let lastBeat, Date().timeIntervalSince(lastBeat) > Self.heartbeatTimeout else {
            return
        }

        NSLog("SuperPrivilegedHelper %@ — restoring held privileged state", reason)
        if holdFans {
            do {
                try SMCFanHardware().restoreAutomatic()
                stateLock.lock()
                heldMaxFans = false
                stateLock.unlock()
                NSLog("SuperPrivilegedHelper watchdog restored fans")
            } catch {
                NSLog("SuperPrivilegedHelper watchdog fan restore failed: %@", error.localizedDescription)
            }
        }
        if holdSleep {
            do {
                try runPmset(sleepDisabled: false)
                stateLock.lock()
                heldSleepDisabled = false
                stateLock.unlock()
                NSLog("SuperPrivilegedHelper watchdog restored SleepDisabled")
            } catch {
                NSLog("SuperPrivilegedHelper watchdog SleepDisabled restore failed: %@", error.localizedDescription)
            }
        }
    }

    private func restoreEverything(reason: String) {
        stateLock.lock()
        let holdFans = heldMaxFans
        let holdSleep = heldSleepDisabled
        stateLock.unlock()

        if holdFans {
            do {
                try SMCFanHardware().restoreAutomatic()
                stateLock.lock()
                heldMaxFans = false
                stateLock.unlock()
                NSLog("SuperPrivilegedHelper restored fans (%@)", reason)
            } catch {
                NSLog("SuperPrivilegedHelper fan restore failed (%@): %@", reason, error.localizedDescription)
            }
        }
        if holdSleep {
            do {
                try runPmset(sleepDisabled: false)
                stateLock.lock()
                heldSleepDisabled = false
                stateLock.unlock()
                NSLog("SuperPrivilegedHelper restored SleepDisabled (%@)", reason)
            } catch {
                NSLog("SuperPrivilegedHelper SleepDisabled restore failed (%@): %@", reason, error.localizedDescription)
            }
        }
    }

    private func installSignalHandlers() {
        let signals: [Int32] = [SIGTERM, SIGINT]
        for signo in signals {
            let source = DispatchSource.makeSignalSource(signal: signo, queue: workQueue)
            source.setEventHandler { [weak self] in
                self?.restoreEverything(reason: "signal \(signo)")
                exit(0)
            }
            signal(signo, SIG_IGN)
            source.resume()
            signalSources.append(source)
        }
    }

    private func registerForPowerNotifications() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &notifyPort, { refcon, _, messageType, messageArgument in
            guard let refcon else {
                return
            }
            let daemon = Unmanaged<SuperPrivilegedDaemon>.fromOpaque(refcon).takeUnretainedValue()
            let kSystemHasPoweredOn: UInt32 = 0xe0000300
            let kSystemWillSleep: UInt32 = 0xe0000280
            let kCanSystemSleep: UInt32 = 0xe0000270

            switch messageType {
            case kSystemWillSleep:
                daemon.handleWillSleep()
                IOAllowPowerChange(daemon.rootPort, numericCast(Int(bitPattern: messageArgument)))
            case kCanSystemSleep:
                IOAllowPowerChange(daemon.rootPort, numericCast(Int(bitPattern: messageArgument)))
            case kSystemHasPoweredOn:
                daemon.handleDidWake()
            default:
                break
            }
        }, &notifier)

        guard rootPort != 0, let notifyPort else {
            NSLog("SuperPrivilegedHelper failed to register for power notifications")
            return
        }

        let source = IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        NSLog("SuperPrivilegedHelper registered for power notifications")
    }

    private func handleWillSleep() {
        stateLock.lock()
        isSleeping = true
        let holdFans = heldMaxFans
        stateLock.unlock()
        guard holdFans else {
            return
        }
        NSLog("SuperPrivilegedHelper restoring fans for sleep")
        do {
            try SMCFanHardware().restoreAutomatic()
        } catch {
            NSLog("SuperPrivilegedHelper sleep fan restore failed: %@", error.localizedDescription)
        }
    }

    private func handleDidWake() {
        workQueue.asyncAfter(deadline: .now() + 2) {
            self.stateLock.lock()
            self.isSleeping = false
            self.lastHeartbeat = Date()
            let holdFans = self.heldMaxFans
            self.stateLock.unlock()

            guard holdFans else {
                return
            }
            NSLog("SuperPrivilegedHelper woke with max-fan hold; waiting for Super heartbeat to re-apply")
        }
    }
}
