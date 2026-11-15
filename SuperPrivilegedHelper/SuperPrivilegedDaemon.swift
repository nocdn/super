import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
import SuperPrivilegedShared

/// Root LaunchDaemon installed by `SMAppService.daemon`. Speaks XPC to Super.
final class SuperPrivilegedDaemon: NSObject, NSXPCListenerDelegate, SuperPrivilegedHelping {
    private static let heartbeatTimeout: TimeInterval = 15
    private static let pmsetPath = "/usr/bin/pmset"
    private static let caffeinatePath = "/usr/bin/caffeinate"
    private static let trustedAppRequirementEnvironment = "SUPER_TRUSTED_APP_REQUIREMENT_BASE64"

    private let workQueue = DispatchQueue(label: "bartoszbak.org.Super.PrivilegedHelper.work")
    private let fanSafetyQueue = DispatchQueue(label: "bartoszbak.org.Super.PrivilegedHelper.fan-safety")
    private let stateLock = NSLock()
    private let fanHardwareLock = NSLock()
    private var fanLease = PrivilegedHoldLease()
    private var fanProfile: SMCFanProfile?
    private var fanProfileGeneration: UInt64 = 0
    private var sleepLease = PrivilegedHoldLease()
    /// `caffeinate` kept running alongside `disablesleep` while the sleep
    /// lease is held. Only touched on `workQueue`.
    private var caffeinate: Process?
    private var isSleeping = false
    private var powerGeneration: UInt64 = 0
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var heartbeatWatchdog: DispatchSourceTimer?
    private var fanSafetyWatchdog: DispatchSourceTimer?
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
        // The listener delegate and IOKit refcon do not own the daemon. Keep its
        // watchdog and power handlers alive even while no clients are connected.
        withExtendedLifetime((daemon, listener)) {
            RunLoop.main.run()
        }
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
                if disabled {
                    self.sleepLease.acquire(at: ProcessInfo.processInfo.systemUptime)
                } else {
                    self.sleepLease.didRestore()
                }
                self.stateLock.unlock()
                if disabled {
                    self.startCaffeinate()
                } else {
                    self.stopCaffeinate()
                }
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
        applyFans(profile: .maximum, withReply: reply)
    }

    func applyLowerFans(withReply reply: @escaping (NSError?) -> Void) {
        applyFans(profile: .lower, withReply: reply)
    }

    private func applyFans(
        profile: SMCFanProfile,
        withReply reply: @escaping (NSError?) -> Void
    ) {
        workQueue.async {
            do {
                self.stateLock.lock()
                let sleeping = self.isSleeping
                let previousProfile = self.fanProfile
                self.stateLock.unlock()
                guard !sleeping else {
                    throw MaxFanSpeedError.busy
                }
                guard self.rootPort != 0, self.notifyPort != nil else {
                    throw SuperPrivilegedXPCError.make("Fan control is unavailable because system sleep monitoring could not be started.")
                }
                if profile == .lower {
                    guard LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
                        ProcessInfo.processInfo.thermalState
                    ) else {
                        throw MaxFanSpeedError.stateMismatch(
                            expected: "nominal thermal state",
                            actual: "thermalState=\(ProcessInfo.processInfo.thermalState.rawValue)"
                        )
                    }
                }
                try self.withFanHardwareLock {
                    let hardware = try SMCFanHardware()
                    switch profile {
                    case .lower:
                        if previousProfile == .maximum {
                            try hardware.switchFromMaximumToLowerSpeed {
                                self.fanApplicationMayContinue(profile: .lower)
                            }
                        } else {
                            try hardware.applySafeLowerSpeed {
                                self.fanApplicationMayContinue(profile: .lower)
                            }
                        }
                    case .maximum:
                        try hardware.applySafeMaximum {
                            self.fanApplicationMayContinue(profile: .maximum)
                        }
                    }
                    if profile == .lower,
                       !LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
                           ProcessInfo.processInfo.thermalState
                       ) {
                        throw MaxFanSpeedError.stateMismatch(
                            expected: "nominal thermal state after fan ramp",
                            actual: "thermalState=\(ProcessInfo.processInfo.thermalState.rawValue)"
                        )
                    }
                    self.stateLock.lock()
                    let sleepingAfterRamp = self.isSleeping
                    if !sleepingAfterRamp {
                        self.setFanProfileLocked(profile)
                        self.fanLease.acquire(at: ProcessInfo.processInfo.systemUptime)
                    }
                    self.stateLock.unlock()
                    if sleepingAfterRamp {
                        try hardware.restoreAutomatic()
                        throw MaxFanSpeedError.busy
                    }
                }
                NSLog("SuperPrivilegedHelper applyFans profile=%d ok", profile.rawValue)
                reply(nil)
            } catch {
                self.stateLock.lock()
                self.setFanProfileLocked(nil)
                self.stateLock.unlock()
                self.markFansForRestore()
                do {
                    try self.restoreFansToAutomatic()
                } catch {
                    NSLog("SuperPrivilegedHelper fan rollback will be retried: %@", error.localizedDescription)
                }
                NSLog("SuperPrivilegedHelper applyFans profile=%d failed: %@", profile.rawValue, error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func restoreFans(withReply reply: @escaping (NSError?) -> Void) {
        workQueue.async {
            self.stateLock.lock()
            self.setFanProfileLocked(nil)
            self.stateLock.unlock()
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

    func heartbeat(
        fanProfile rawFanProfile: Int,
        holdSleepDisabled: Bool,
        withReply reply: @escaping (NSError?) -> Void
    ) {
        workQueue.async {
            self.stateLock.lock()
            let uptime = ProcessInfo.processInfo.systemUptime
            let requestedFanProfile = SMCFanProfile(rawValue: rawFanProfile)
            self.setFanProfileLocked(requestedFanProfile)
            self.fanLease.heartbeat(requested: requestedFanProfile != nil, at: uptime)
            // No Sleep outlives Super on purpose: a killed or restarting Super
            // picks it up again on launch, so neither a missing heartbeat nor
            // a fresh Super's first ping releases it. Only an explicit
            // `setSleepDisabled(false)` (or the helper itself stopping) does.
            _ = holdSleepDisabled
            let sleepLeaseIsHeld = self.sleepLease.isHeld
            let fanLeaseIsHeld = self.fanLease.isHeld
            let shouldReapplyFans = fanLeaseIsHeld && !self.isSleeping
            let fanProfile = self.fanProfile
            let fanProfileGeneration = self.fanProfileGeneration
            self.stateLock.unlock()
            if requestedFanProfile == .lower,
               !LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
                   ProcessInfo.processInfo.thermalState
               ) {
                self.stateLock.lock()
                self.setFanProfileLocked(nil)
                self.fanLease.requestRestore()
                self.stateLock.unlock()
                try? self.restoreFansToAutomatic()
                reply(SuperPrivilegedXPCError.make(
                    "Lower fan speed was released because macOS reported thermal pressure."
                ))
                return
            }
            self.restoreIfClientGone(reason: "client released a hold")
            if sleepLeaseIsHeld {
                // Brings caffeinate back if it exited on its own.
                self.startCaffeinate()
            }
            if requestedFanProfile != nil, !fanLeaseIsHeld {
                self.stateLock.lock()
                self.setFanProfileLocked(nil)
                self.stateLock.unlock()
                reply(SuperPrivilegedXPCError.make(
                    "The manual fan lease is no longer active; automatic control was restored."
                ))
                return
            }
            guard shouldReapplyFans, let fanProfile else {
                reply(nil)
                return
            }
            do {
                if fanProfile == .lower {
                    guard LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
                        ProcessInfo.processInfo.thermalState
                    ) else {
                        throw MaxFanSpeedError.stateMismatch(
                            expected: "nominal thermal state",
                            actual: "thermalState=\(ProcessInfo.processInfo.thermalState.rawValue)"
                        )
                    }
                }
                try self.withFanHardwareLock {
                    try self.requireActiveFanProfile(
                        fanProfile,
                        generation: fanProfileGeneration
                    )
                    let hardware = try SMCFanHardware()
                    if try !hardware.status().isAtSafeTarget(fanProfile) {
                        switch fanProfile {
                        case .lower:
                            try hardware.applySafeLowerSpeed {
                                self.fanApplicationMayContinue(profile: .lower)
                            }
                        case .maximum:
                            try hardware.applySafeMaximum {
                                self.fanApplicationMayContinue(profile: .maximum)
                            }
                        }
                        NSLog("SuperPrivilegedHelper heartbeat re-applied fan profile=%d", fanProfile.rawValue)
                    }
                    try self.requireActiveFanProfile(
                        fanProfile,
                        generation: fanProfileGeneration
                    )
                }
                reply(nil)
            } catch {
                // Failed reads and failed re-applies both end the manual hold.
                // Retain the restore request until hardware confirms recovery.
                self.stateLock.lock()
                self.setFanProfileLocked(nil)
                self.stateLock.unlock()
                self.markFansForRestore()
                try? self.restoreFansToAutomatic()
                NSLog("SuperPrivilegedHelper heartbeat fan re-apply failed: %@", error.localizedDescription)
                reply(SuperPrivilegedXPCError.wrap(error))
            }
        }
    }

    func artifactIdentifier(withReply reply: @escaping (String?, NSError?) -> Void) {
        reply(runningArtifactIdentifier, nil)
    }

    /// Caller must hold stateLock.
    private func setFanProfileLocked(_ profile: SMCFanProfile?) {
        guard fanProfile != profile else { return }
        fanProfile = profile
        fanProfileGeneration &+= 1
    }

    private func requireActiveFanProfile(
        _ profile: SMCFanProfile,
        generation: UInt64
    ) throws {
        stateLock.lock()
        let isCurrent = fanProfile == profile
            && fanProfileGeneration == generation
            && fanLease.isHeld
            && !isSleeping
        stateLock.unlock()
        guard isCurrent else {
            throw SuperPrivilegedXPCError.make(
                "The manual fan profile was revoked while hardware was changing."
            )
        }
    }

    private func fanApplicationMayContinue(profile: SMCFanProfile) -> Bool {
        stateLock.lock()
        let sleeping = isSleeping
        stateLock.unlock()
        guard !sleeping else { return false }
        return profile != .lower || LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
            ProcessInfo.processInfo.thermalState
        )
    }

    private func markFansForRestore() {
        stateLock.lock()
        fanLease.requestRestore()
        stateLock.unlock()
    }

    private func restoreFansToAutomatic() throws {
        try withFanHardwareLock {
            try SMCFanHardware().restoreAutomatic()
        }
        stateLock.lock()
        fanLease.didRestore()
        stateLock.unlock()
    }

    private func markSleepForRestore() {
        stateLock.lock()
        sleepLease.requestRestore()
        stateLock.unlock()
    }

    private func restoreSleepToDefault() throws {
        stopCaffeinate()
        try runPmset(sleepDisabled: false)
        stateLock.lock()
        sleepLease.didRestore()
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
        let completion = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completion.signal() }
        try process.run()
        guard completion.wait(timeout: .now() + 10) == .success else {
            stopAndReap(process, completion: completion)
            throw SuperPrivilegedXPCError.make("pmset timed out.")
        }

        guard process.terminationStatus == 0 else {
            let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SuperPrivilegedXPCError.make(
                detail.isEmpty ? "pmset failed (exit \(process.terminationStatus)): \(stdout)" : detail
            )
        }
    }

    /// Starts `caffeinate -dimsu` unless it is already running. `-w` ties it to
    /// this helper, so it exits with the helper even after a SIGKILL. `-u`
    /// keeps the user marked active so the screensaver and screen lock don't
    /// start. Without `-t`, `-u` expires after 5 seconds, so `-t` sets a
    /// one-year limit; turning No Sleep off still stops it right away.
    private func startCaffeinate() {
        if let caffeinate, caffeinate.isRunning { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.caffeinatePath)
        process.arguments = ["-d", "-i", "-m", "-s", "-u", "-t", "31536000", "-w", String(getpid())]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            NSLog(
                "SuperPrivilegedHelper caffeinate exited; pid=%d status=%d",
                process.processIdentifier,
                process.terminationStatus
            )
            self?.workQueue.async {
                if self?.caffeinate === process { self?.caffeinate = nil }
            }
        }
        do {
            try process.run()
            caffeinate = process
            NSLog("SuperPrivilegedHelper started caffeinate; pid=%d", process.processIdentifier)
        } catch {
            NSLog("SuperPrivilegedHelper could not start caffeinate: %@", error.localizedDescription)
        }
    }

    private func stopCaffeinate() {
        guard let process = caffeinate else { return }
        caffeinate = nil
        if process.isRunning {
            process.terminate()
            NSLog("SuperPrivilegedHelper stopped caffeinate; pid=%d", process.processIdentifier)
        }
    }

    private func isSleepDisabled() -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.pmsetPath)
        process.arguments = ["-g"]
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            let completion = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in completion.signal() }
            try process.run()
            guard completion.wait(timeout: .now() + 5) == .success else {
                stopAndReap(process, completion: completion)
                return nil
            }
        } catch {
            return nil
        }
        let output = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == "SleepDisabled" {
                return parts[1] == "1"
            }
        }
        return nil
    }

    private func stopAndReap(
        _ process: Process,
        completion: DispatchSemaphore
    ) {
        if process.isRunning { process.terminate() }
        if completion.wait(timeout: .now() + 2) == .success { return }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = completion.wait(timeout: .now() + 2)
        }
    }

    private func adoptLeftoverHardwareState() {
        if (try? withFanHardwareLock({ try SMCFanHardware().isAutomatic() })) != true {
            fanLease.requestRestore()
            NSLog("SuperPrivilegedHelper queued automatic fan restore for unconfirmed startup state")
        }
        if isSleepDisabled() != false {
            sleepLease.requestRestore()
            NSLog("SuperPrivilegedHelper found leftover or unknown SleepDisabled; queued restore")
        }
    }

    private func withFanHardwareLock<T>(_ operation: () throws -> T) rethrows -> T {
        fanHardwareLock.lock()
        defer { fanHardwareLock.unlock() }
        return try operation()
    }

    private func startHeartbeatWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.restoreIfClientGone(reason: "heartbeat timeout")
        }
        timer.resume()
        heartbeatWatchdog = timer

        let fanSafetyTimer = DispatchSource.makeTimerSource(queue: fanSafetyQueue)
        fanSafetyTimer.schedule(deadline: .now() + 1, repeating: 1)
        fanSafetyTimer.setEventHandler { [weak self] in
            self?.restoreLowerFansForThermalPressureIfNeeded()
        }
        fanSafetyTimer.resume()
        fanSafetyWatchdog = fanSafetyTimer
    }

    private func restoreLowerFansForThermalPressureIfNeeded() {
        guard !LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
            ProcessInfo.processInfo.thermalState
        ) else { return }
        stateLock.lock()
        guard fanProfile == .lower, !isSleeping else {
            stateLock.unlock()
            return
        }
        setFanProfileLocked(nil)
        fanLease.requestRestore()
        stateLock.unlock()

        do {
            try restoreFansToAutomatic()
            NSLog("SuperPrivilegedHelper restored lower fans for thermal pressure")
        } catch {
            NSLog("SuperPrivilegedHelper thermal-pressure fan restore failed: %@", error.localizedDescription)
        }
    }

    private func restoreIfClientGone(reason: String) {
        stateLock.lock()
        guard !isSleeping else {
            stateLock.unlock()
            return
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        let lowerThermalPressure = fanProfile == .lower
            && !LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(
                ProcessInfo.processInfo.thermalState
            )
        if lowerThermalPressure {
            setFanProfileLocked(nil)
            fanLease.requestRestore()
        }
        fanLease.expire(at: uptime, timeout: Self.heartbeatTimeout)
        let restoreFans = fanLease.needsRestore
        if restoreFans { setFanProfileLocked(nil) }
        let restoreSleep = sleepLease.needsRestore
        stateLock.unlock()

        if restoreFans {
            do {
                try restoreFansToAutomatic()
                NSLog(
                    "SuperPrivilegedHelper restored fans (%@)",
                    lowerThermalPressure ? "thermal pressure" : reason
                )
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
    }

    private func restoreEverything(reason: String) {
        stateLock.lock()
        let holdFans = fanLease.isHeld
        let restoreFans = fanLease.needsRestore
        let holdSleep = sleepLease.isHeld
        let restoreSleep = sleepLease.needsRestore
        setFanProfileLocked(nil)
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
        powerGeneration &+= 1
        stateLock.unlock()

        fanSafetyQueue.sync {
            self.stateLock.lock()
            let holdFans = self.fanLease.isHeld
            let restoreFans = self.fanLease.needsRestore
            self.stateLock.unlock()
            guard holdFans || restoreFans else {
                return
            }

            NSLog("SuperPrivilegedHelper restoring fans for sleep")
            do {
                try self.restoreFansToAutomatic()
            } catch {
                self.markFansForRestore()
                NSLog("SuperPrivilegedHelper sleep fan restore failed: %@", error.localizedDescription)
            }
        }
    }

    private func handleDidWake() {
        stateLock.lock()
        let generation = powerGeneration
        stateLock.unlock()
        workQueue.asyncAfter(deadline: .now() + 2) {
            self.stateLock.lock()
            guard generation == self.powerGeneration else {
                self.stateLock.unlock()
                return
            }
            self.isSleeping = false
            let uptime = ProcessInfo.processInfo.systemUptime
            self.fanLease.resumeAfterSleep(at: uptime)
            self.sleepLease.resumeAfterSleep(at: uptime)
            let holdFans = self.fanLease.isHeld
            self.stateLock.unlock()

            guard holdFans else {
                return
            }
            NSLog("SuperPrivilegedHelper woke with max-fan hold; waiting for Super heartbeat to re-apply")
        }
    }
}
