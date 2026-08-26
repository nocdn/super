import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
import SuperPrivilegedShared

/// Root LaunchDaemon installed by `SMAppService.daemon`. Speaks XPC to Super.
final class SuperPrivilegedDaemon: NSObject, NSXPCListenerDelegate, SuperPrivilegedHelping {
    private static let heartbeatTimeout: TimeInterval = 15
    private static let pmsetPath = "/usr/bin/pmset"
    private static let trustedAppRequirementEnvironment = "SUPER_TRUSTED_APP_REQUIREMENT_BASE64"

    private let workQueue = DispatchQueue(label: "bartoszbak.org.Super.PrivilegedHelper.work")
    private let stateLock = NSLock()
    private var heldMaxFans = false
    private var fansNeedRestore = false
    private var heldSleepDisabled = false
    private var sleepNeedsRestore = false
    private var lastHeartbeat: Date?
    private var isSleeping = false
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var heartbeatWatchdog: DispatchSourceTimer?
    private var signalSources: [DispatchSourceSignal] = []
    private let runningArtifactIdentifier: String

    private init(runningArtifactIdentifier: String) {
        self.runningArtifactIdentifier = runningArtifactIdentifier
        super.init()
    }

    static func run() {
        if geteuid() != 0 {
            NSLog("SuperPrivilegedHelper must run as root")
            exit(1)
        }

        guard let artifactIdentifier = SuperPrivilegedCodeSigning.currentProcessArtifactIdentifier(
            expectedIdentifier: SuperPrivilegedXPC.helperBundleIdentifier
        ) else {
            NSLog("SuperPrivilegedHelper could not capture its launch-time code identity")
            exit(EX_CONFIG)
        }

        let daemon = SuperPrivilegedDaemon(runningArtifactIdentifier: artifactIdentifier)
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
        guard let requirement = trustedAppRequirement() else {
            NSLog("SuperPrivilegedHelper rejected XPC connection because Super's signing requirement could not be resolved")
            return false
        }

        NSLog("SuperPrivilegedHelper accepting XPC with requirement: %@", requirement)
        newConnection.setCodeSigningRequirement(requirement)
        newConnection.exportedInterface = NSXPCInterface(with: SuperPrivilegedHelping.self)
        newConnection.exportedObject = self
        newConnection.invalidationHandler = {
            NSLog("SuperPrivilegedHelper XPC connection invalidated")
        }
        newConnection.resume()
        return true
    }

    private func trustedAppRequirement() -> String? {
        if let encoded = ProcessInfo.processInfo.environment[Self.trustedAppRequirementEnvironment],
           let data = Data(base64Encoded: encoded),
           let requirement = String(data: data, encoding: .utf8),
           SuperPrivilegedCodeSigning.isValidRequirement(requirement) {
            return requirement
        }

        if let appURL = enclosingAppExecutableURL(),
           let requirement = SuperPrivilegedCodeSigning.peerRequirement(
                executableURL: appURL,
                expectedIdentifier: SuperPrivilegedXPC.appBundleIdentifier
           ) {
            return requirement
        }

        // SMAppService launches with a relative BundleProgram, so Bundle.main
        // often cannot see Super.app. A Team-ID helper still only accepts Super
        // signed with the same team.
        if let helperURL = helperExecutableURL(),
           SuperPrivilegedCodeSigning.teamIdentifier(
                executableURL: helperURL,
                expectedIdentifier: SuperPrivilegedXPC.helperBundleIdentifier
           ) == SuperPrivilegedXPC.teamID {
            return SuperPrivilegedXPC.appCodeSigningRequirement
        }

        return nil
    }

    private func helperExecutableURL() -> URL? {
        let candidates = [
            Bundle.main.executableURL,
            URL(fileURLWithPath: CommandLine.arguments[0]),
            URL(
                fileURLWithPath: CommandLine.arguments[0],
                relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            ),
        ].compactMap { $0?.resolvingSymlinksInPath() }

        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func enclosingAppExecutableURL() -> URL? {
        var starts: [URL] = []
        if let helperURL = helperExecutableURL() {
            starts.append(helperURL)
        }
        starts.append(Bundle.main.bundleURL)
        starts.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))

        for start in starts {
            var url = start.resolvingSymlinksInPath()
            for _ in 0..<8 {
                if url.pathExtension == "app",
                   let appBundle = Bundle(url: url),
                   appBundle.bundleIdentifier == SuperPrivilegedXPC.appBundleIdentifier {
                    return appBundle.executableURL?.resolvingSymlinksInPath()
                }
                let parent = url.deletingLastPathComponent()
                if parent.path == url.path {
                    break
                }
                url = parent
            }
        }
        return nil
    }

    func setSleepDisabled(_ disabled: Bool, withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            if !disabled {
                self.markSleepForRestore()
            }
            do {
                try self.runPmset(sleepDisabled: disabled)
                self.stateLock.lock()
                self.heldSleepDisabled = disabled
                self.sleepNeedsRestore = false
                if disabled {
                    self.lastHeartbeat = Date()
                }
                self.stateLock.unlock()
                NSLog("SuperPrivilegedHelper setSleepDisabled=%d ok", disabled ? 1 : 0)
                reply(nil)
            } catch {
                if disabled {
                    self.markSleepForRestore()
                    try? self.restoreSleepToDefault()
                }
                NSLog("SuperPrivilegedHelper setSleepDisabled failed: %@", error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func applyMaxFans(withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            do {
                self.stateLock.lock()
                let sleeping = self.isSleeping
                self.stateLock.unlock()
                guard !sleeping else {
                    throw MaxFanSpeedError.busy
                }
                try SMCFanHardware().applySafeMaximum()
                self.stateLock.lock()
                self.heldMaxFans = true
                self.fansNeedRestore = false
                self.lastHeartbeat = Date()
                self.stateLock.unlock()
                NSLog("SuperPrivilegedHelper applyMaxFans ok")
                reply(nil)
            } catch {
                let isAutomatic = (try? SMCFanHardware().status().isAutomatic) == true
                self.stateLock.lock()
                self.heldMaxFans = false
                self.fansNeedRestore = !isAutomatic
                self.stateLock.unlock()
                NSLog("SuperPrivilegedHelper applyMaxFans failed: %@", error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func restoreFans(withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            self.markFansForRestore()
            do {
                try self.restoreFansToAutomatic()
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
            self.stateLock.lock()
            let stillHeld = self.heldMaxFans && !self.isSleeping
            self.stateLock.unlock()
            guard stillHeld else {
                return
            }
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

    func artifactIdentifier(withReply reply: @escaping (String?, NSError?) -> Void) {
        reply(runningArtifactIdentifier, nil)
    }

    private func markFansForRestore() {
        stateLock.lock()
        heldMaxFans = false
        fansNeedRestore = true
        stateLock.unlock()
    }

    private func restoreFansToAutomatic() throws {
        try SMCFanHardware().restoreAutomatic()
        stateLock.lock()
        fansNeedRestore = false
        stateLock.unlock()
    }

    private func markSleepForRestore() {
        stateLock.lock()
        heldSleepDisabled = false
        sleepNeedsRestore = true
        stateLock.unlock()
    }

    private func restoreSleepToDefault() throws {
        try runPmset(sleepDisabled: false)
        stateLock.lock()
        sleepNeedsRestore = false
        stateLock.unlock()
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
            fansNeedRestore = true
            NSLog("SuperPrivilegedHelper found leftover manual fans; queued automatic restore; %@", status.logDescription)
        }
        if isSleepDisabled() {
            sleepNeedsRestore = true
            NSLog("SuperPrivilegedHelper found leftover SleepDisabled; queued restore")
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
        let restoreFans = fansNeedRestore
        let holdSleep = heldSleepDisabled
        let restoreSleep = sleepNeedsRestore
        stateLock.unlock()

        guard !sleeping else {
            return
        }
        if restoreFans {
            do {
                try restoreFansToAutomatic()
                NSLog("SuperPrivilegedHelper retry restored fans")
            } catch {
                NSLog("SuperPrivilegedHelper retry fan restore failed: %@", error.localizedDescription)
            }
        }
        if restoreSleep {
            do {
                try restoreSleepToDefault()
                NSLog("SuperPrivilegedHelper retry restored SleepDisabled")
            } catch {
                NSLog("SuperPrivilegedHelper retry SleepDisabled restore failed: %@", error.localizedDescription)
            }
        }
        guard holdFans || holdSleep else {
            return
        }
        guard let lastBeat, Date().timeIntervalSince(lastBeat) > Self.heartbeatTimeout else {
            return
        }

        NSLog("SuperPrivilegedHelper %@ — restoring held privileged state", reason)
        if holdFans {
            markFansForRestore()
            do {
                try restoreFansToAutomatic()
                NSLog("SuperPrivilegedHelper watchdog restored fans")
            } catch {
                NSLog("SuperPrivilegedHelper watchdog fan restore failed: %@", error.localizedDescription)
            }
        }
        if holdSleep {
            markSleepForRestore()
            do {
                try restoreSleepToDefault()
                NSLog("SuperPrivilegedHelper watchdog restored SleepDisabled")
            } catch {
                NSLog("SuperPrivilegedHelper watchdog SleepDisabled restore failed: %@", error.localizedDescription)
            }
        }
    }

    private func restoreEverything(reason: String) {
        stateLock.lock()
        let holdFans = heldMaxFans
        let restoreFans = fansNeedRestore
        let holdSleep = heldSleepDisabled
        let restoreSleep = sleepNeedsRestore
        stateLock.unlock()

        if holdFans || restoreFans {
            markFansForRestore()
            do {
                try restoreFansToAutomatic()
                NSLog("SuperPrivilegedHelper restored fans (%@)", reason)
            } catch {
                NSLog("SuperPrivilegedHelper fan restore failed (%@): %@", reason, error.localizedDescription)
            }
        }
        if holdSleep || restoreSleep {
            markSleepForRestore()
            do {
                try restoreSleepToDefault()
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
        stateLock.unlock()

        workQueue.sync {
            self.stateLock.lock()
            let holdFans = self.heldMaxFans
            let restoreFans = self.fansNeedRestore
            self.stateLock.unlock()
            guard holdFans || restoreFans else {
                return
            }

            NSLog("SuperPrivilegedHelper restoring fans for sleep")
            do {
                if holdFans {
                    try SMCFanHardware().restoreAutomatic()
                } else {
                    try self.restoreFansToAutomatic()
                }
            } catch {
                NSLog("SuperPrivilegedHelper sleep fan restore failed: %@", error.localizedDescription)
            }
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
