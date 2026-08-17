import Foundation
import ServiceManagement
import SuperPrivilegedShared

enum SuperPrivilegedHelperError: LocalizedError, Sendable {
    case missingHelperBinary
    case requiresApproval
    case registrationFailed(Error)
    case unsupportedSigningIdentity
    case manualInstallationFailed(String)
    case notEnabled
    case unreachable
    case unauthorizedHelper
    case timeout
    case connectionInterrupted(Error)

    var errorDescription: String? {
        switch self {
        case .missingHelperBinary:
            return "Super’s privileged helper is missing from the app bundle."
        case .requiresApproval:
            return "Allow Super Privileged Helper in the system notification or in System Settings → General → Login Items & Extensions. Super will keep checking until it is on."
        case .registrationFailed(let error):
            return "Could not install Super’s privileged helper: \(error.localizedDescription)"
        case .unsupportedSigningIdentity:
            return "Super’s signing identity cannot install the privileged helper. Use Super’s Apple Development build or an ad-hoc Debug build."
        case .manualInstallationFailed(let detail):
            return "Could not install Super’s local privileged helper: \(detail)"
        case .notEnabled:
            return "Super’s privileged helper is not enabled."
        case .unreachable:
            return "Super’s privileged helper is installed but not responding."
        case .unauthorizedHelper:
            return "The running privileged helper is not Super’s signed helper."
        case .timeout:
            return "Timed out talking to Super’s privileged helper."
        case .connectionInterrupted(let error):
            return "Lost the connection to Super’s privileged helper: \(error.localizedDescription)"
        }
    }
}

/// Installs the privileged LaunchDaemon with the signing-appropriate lifecycle, then talks to it over XPC.
final class SuperPrivilegedHelperClient: @unchecked Sendable {
    nonisolated static let shared = SuperPrivilegedHelperClient()

    nonisolated private enum Hold: Hashable, Sendable {
        case fans
        case sleep
    }

    nonisolated private enum InstallationMode: Sendable {
        case serviceManagement
        case manual
        case unsupported
    }

    private let clientQueue = DispatchQueue(label: "bartoszbak.org.Super.privileged-helper-client")
    private let stateLock = NSLock()
    nonisolated(unsafe) private var connection: NSXPCConnection?
    nonisolated(unsafe) private var activeHolds: Set<Hold> = []
    nonisolated(unsafe) private var heartbeatTimer: DispatchSourceTimer?

    nonisolated private static let cdHashDefaultsKey = "super.privileged-helper.signing-identity"
    nonisolated private static let xpcTimeout: TimeInterval = 90
    nonisolated private static let startupTimeout: TimeInterval = 15
    nonisolated private static let approvalTimeout: TimeInterval = 180
    nonisolated private static let approvalPollInterval: TimeInterval = 0.5
    nonisolated static let resetProcessArgument = "--reset-privileged-helper"
    nonisolated static let reloadProcessArgument = "--reload-privileged-helper"
    nonisolated private static let manualHelperPath =
        "/Library/PrivilegedHelperTools/\(SuperPrivilegedXPC.helperBundleIdentifier)"
    nonisolated private static let manualPlistPath =
        "/Library/LaunchDaemons/\(SuperPrivilegedXPC.plistName)"
    nonisolated private static let trustedAppRequirementEnvironment =
        "SUPER_TRUSTED_APP_REQUIREMENT_BASE64"

    nonisolated static var registrationStatus: SMAppService.Status {
        switch installationMode {
        case .serviceManagement:
            return SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName).status
        case .manual:
            return manualInstallationIsCurrent ? .enabled : .notRegistered
        case .unsupported:
            return .notFound
        }
    }

    nonisolated static var statusText: String {
        switch registrationStatus {
        case .enabled:
            return "Installed"
        case .requiresApproval:
            return "Waiting for approval"
        case .notFound:
            return "Not found"
        case .notRegistered:
            return "Not installed"
        @unknown default:
            return "Unknown"
        }
    }

    nonisolated static var needsUserAction: Bool {
        registrationStatus != .enabled
    }

    nonisolated static var actionTitle: String? {
        switch registrationStatus {
        case .enabled:
            return nil
        case .requiresApproval:
            return "Open Settings"
        default:
            return "Install…"
        }
    }

    nonisolated static var installPromptDescription: String {
        switch installationMode {
        case .serviceManagement:
            return "macOS will add Super’s signed background helper. Choose Allow in the system notification to enable fan speed and lid-close sleep."
        case .manual:
            return "This local ad-hoc build needs a one-time administrator password to install its helper for fan speed and lid-close sleep."
        case .unsupported:
            return "This build does not have a supported signing identity for Super’s privileged helper."
        }
    }

    nonisolated func ensureReady() throws {
        try executeOnClientQueue {
            try self.installIfNeeded()
            try self.ping()
        }
    }

    nonisolated func setSleepDisabled(_ disabled: Bool) throws {
        if !disabled {
            updateHold(.sleep, isActive: false)
        }
        try invoke(installIfNeeded: true) { helper, reply in
            helper.setSleepDisabled(disabled, withReply: reply)
        }
        if disabled {
            updateHold(.sleep, isActive: true)
        }
    }

    nonisolated func applyMaxFans() throws {
        try invoke(installIfNeeded: true) { helper, reply in
            helper.applyMaxFans(withReply: reply)
        }
        updateHold(.fans, isActive: true)
    }

    nonisolated func restoreFans() throws {
        // An off request is final even when hardware confirmation fails. This also
        // prevents a heartbeat retained for another feature from reasserting fans.
        updateHold(.fans, isActive: false)
        try invoke(installIfNeeded: true) { helper, reply in
            helper.restoreFans(withReply: reply)
        }
    }

    @discardableResult
    nonisolated func tryRestoreFansWithoutInstall() -> Bool {
        updateHold(.fans, isActive: false)
        do {
            try invoke(installIfNeeded: false) { helper, reply in
                helper.restoreFans(withReply: reply)
            }
            return true
        } catch {
            SuperLog.warning("privileged helper fan restore without install failed; \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    nonisolated func tryRestoreSleepWithoutInstall() -> Bool {
        updateHold(.sleep, isActive: false)
        do {
            try invoke(installIfNeeded: false) { helper, reply in
                helper.setSleepDisabled(false, withReply: reply)
            }
            return true
        } catch {
            SuperLog.warning("privileged helper SleepDisabled restore without install failed; \(error.localizedDescription)")
            return false
        }
    }

    nonisolated func installOrOpenSettings() throws {
        try ensureReady()
    }

    static func runMaintenanceCommandIfRequested() -> Int32? {
        let arguments = ProcessInfo.processInfo.arguments
        let shouldReset = arguments.contains(resetProcessArgument)
        let shouldReload = arguments.contains(reloadProcessArgument)
        guard shouldReset || shouldReload else {
            return nil
        }

        do {
            if shouldReset {
                shared.invalidateConnection()
                if manualInstallationExists {
                    try uninstallManualHelper()
                }
                try unregisterServiceManagementIfNeeded()
                UserDefaults.standard.removeObject(forKey: cdHashDefaultsKey)
                SuperLog.info("privileged helper registration reset by run.sh")
                print("Privileged helper registration reset")
                return 0
            }

            switch installationMode {
            case .serviceManagement:
                if manualInstallationExists {
                    try uninstallManualHelper()
                }
                let service = SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName)
                let bundledIdentity = bundledHelperSigningIdentity()
                let storedIdentity = UserDefaults.standard.string(forKey: cdHashDefaultsKey)
                let identityChanged = bundledIdentity != storedIdentity

                if service.status == .enabled, !identityChanged {
                    do {
                        try shared.ping()
                        SuperLog.info("privileged helper reload skipped; already enabled and reachable")
                        print("Privileged helper already enabled")
                        return 0
                    } catch {
                        SuperLog.warning(
                            "privileged helper is enabled but unreachable; bouncing; \(error.localizedDescription)"
                        )
                    }
                }

                guard service.status == .enabled || identityChanged else {
                    SuperLog.info("privileged helper reload skipped; status=\(service.status.logDescription)")
                    print("Privileged helper reload skipped (\(service.status.logDescription))")
                    return 0
                }

                if service.status == .enabled {
                    do {
                        try service.unregister()
                    } catch {
                        SuperLog.warning("privileged helper unregister failed; \(error.localizedDescription)")
                    }
                }
                // register() often throws "operation not permitted" while Login
                // Items is already approved. That is not a failure — do not leave
                // a working helper unregistered.
                try shared.registerIgnoringPendingApproval(service)
                if let bundledIdentity {
                    UserDefaults.standard.set(bundledIdentity, forKey: cdHashDefaultsKey)
                }
                if service.status == .enabled {
                    try shared.waitUntilReachable()
                }
                SuperLog.info("privileged helper reloaded by run.sh; status=\(service.status.logDescription)")
                print("Privileged helper reloaded (\(service.status.logDescription))")
                return 0

            case .manual:
                if !manualInstallationExists {
                    try unregisterServiceManagementIfNeeded()
                }
                guard manualInstallationExists else {
                    SuperLog.info("manual privileged helper reload skipped; not installed")
                    print("Manual privileged helper reload skipped (not installed)")
                    return 0
                }
                if !manualInstallationIsCurrent {
                    try installManualHelper()
                }
                try shared.waitUntilReachable()
                SuperLog.info("manual privileged helper reloaded by run.sh")
                print("Manual privileged helper reloaded")
                return 0

            case .unsupported:
                SuperLog.warning("privileged helper reload skipped because the signing identity is unsupported")
                print("Privileged helper reload skipped (unsupported signing identity)")
                return 0
            }
        } catch {
            SuperLog.error("privileged helper maintenance failed", error: error)
            FileHandle.standardError.write(
                Data("Privileged helper maintenance failed: \(error.localizedDescription)\n".utf8)
            )
            return 1
        }
    }

    nonisolated var isWaitingForApproval: Bool {
        Self.registrationStatus == .requiresApproval
    }

    nonisolated private func invoke(
        installIfNeeded: Bool,
        _ body: @escaping (SuperPrivilegedHelping, @escaping (NSError?) -> Void) -> Void
    ) throws {
        try executeOnClientQueue {
            if installIfNeeded {
                try self.installIfNeeded()
            }
            try self.perform(body)
        }
    }

    nonisolated private func installIfNeeded() throws {
        guard Self.bundledHelperURL() != nil else {
            throw SuperPrivilegedHelperError.missingHelperBinary
        }

        switch Self.installationMode {
        case .serviceManagement:
            try installWithServiceManagementIfNeeded()
        case .manual:
            try installManuallyIfNeeded()
        case .unsupported:
            throw SuperPrivilegedHelperError.unsupportedSigningIdentity
        }
    }

    nonisolated private func installWithServiceManagementIfNeeded() throws {
        if Self.manualInstallationExists {
            invalidateConnection()
            try Self.uninstallManualHelper()
        }

        let service = SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName)
        let bundledIdentity = Self.bundledHelperSigningIdentity()
        let storedIdentity = UserDefaults.standard.string(forKey: Self.cdHashDefaultsKey)

        switch service.status {
        case .enabled:
            if let bundledIdentity, bundledIdentity != storedIdentity {
                SuperLog.info("privileged helper signing identity changed; re-registering")
                do {
                    try perform { helper, reply in
                        helper.restoreFans(withReply: reply)
                    }
                } catch {
                    SuperLog.warning("could not restore fans before helper re-register; \(error.localizedDescription)")
                }
                do {
                    try perform { helper, reply in
                        helper.setSleepDisabled(false, withReply: reply)
                    }
                } catch {
                    SuperLog.warning("could not restore SleepDisabled before helper re-register; \(error.localizedDescription)")
                }
                do {
                    try service.unregister()
                } catch {
                    SuperLog.warning("privileged helper unregister failed; \(error.localizedDescription)")
                }
                try registerIgnoringPendingApproval(service)
            }
        case .requiresApproval:
            SuperLog.info("privileged helper already waiting for Login Items approval")
        case .notRegistered, .notFound:
            SuperLog.info("registering privileged helper via SMAppService.daemon; status=\(service.status.logDescription)")
            try registerIgnoringPendingApproval(service)
        @unknown default:
            SuperLog.info("registering privileged helper for unknown status \(service.status.rawValue)")
            try registerIgnoringPendingApproval(service)
        }

        if service.status != .enabled {
            try waitUntilEnabled()
        }

        if let bundledIdentity {
            UserDefaults.standard.set(bundledIdentity, forKey: Self.cdHashDefaultsKey)
        }
        try waitUntilReachable()
    }

    nonisolated private func installManuallyIfNeeded() throws {
        // SMAppService sees a manual job with the same label as enabled, but cannot manage it.
        if !Self.manualInstallationExists {
            try Self.unregisterServiceManagementIfNeeded()
        }
        if !Self.manualInstallationIsCurrent {
            invalidateConnection()
            try Self.installManualHelper()
        }
        guard Self.manualInstallationIsCurrent else {
            throw SuperPrivilegedHelperError.notEnabled
        }
        try waitUntilReachable()
    }

    /// `register()` often throws as soon as macOS posts the Login Items prompt.
    /// That is not a failure — wait for the user to allow the helper.
    nonisolated private func registerIgnoringPendingApproval(_ service: SMAppService) throws {
        do {
            try service.register()
        } catch {
            SuperLog.warning(
                "SMAppService.register returned an error while the system prompt may still be up; status=\(service.status.logDescription); \(error.localizedDescription)"
            )
        }
        if service.status == .notFound {
            throw SuperPrivilegedHelperError.notEnabled
        }
    }

    nonisolated private func waitUntilEnabled() throws {
        let service = SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName)
        if service.status == .enabled {
            return
        }

        SuperLog.info("waiting for privileged helper approval; status=\(service.status.logDescription)")
        SMAppService.openSystemSettingsLoginItems()
        let deadline = Date().addingTimeInterval(Self.approvalTimeout)
        while Date() < deadline {
            if service.status == .enabled {
                SuperLog.info("privileged helper is now enabled")
                return
            }
            Thread.sleep(forTimeInterval: Self.approvalPollInterval)
        }
        SuperLog.warning("privileged helper still not approved; status=\(service.status.logDescription)")
        if service.status == .requiresApproval {
            throw SuperPrivilegedHelperError.requiresApproval
        }
        throw SuperPrivilegedHelperError.notEnabled
    }

    nonisolated private func waitUntilReachable() throws {
        let deadline = Date().addingTimeInterval(Self.startupTimeout)
        var lastError: Error = SuperPrivilegedHelperError.unreachable
        while Date() < deadline {
            invalidateConnection()
            do {
                try ping()
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        throw lastError
    }

    nonisolated private func ping() throws {
        try perform { helper, reply in
            helper.heartbeat(withReply: reply)
        }
    }

    nonisolated private func perform(
        _ body: @escaping (SuperPrivilegedHelping, @escaping (NSError?) -> Void) -> Void
    ) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var result: Result<Void, Error>?

        let finish: (Error?) -> Void = { error in
            resultLock.lock()
            guard result == nil else {
                resultLock.unlock()
                return
            }
            result = error.map(Result.failure) ?? .success(())
            resultLock.unlock()
            semaphore.signal()
        }

        let helper = try remoteProxy(errorHandler: finish)

        body(helper) { error in
            finish(error)
        }

        if semaphore.wait(timeout: .now() + Self.xpcTimeout) == .timedOut {
            invalidateConnection()
            throw SuperPrivilegedHelperError.timeout
        }
        resultLock.lock()
        let snapshot = result
        resultLock.unlock()
        try (snapshot ?? .failure(SuperPrivilegedHelperError.timeout)).get()
    }

    nonisolated private func remoteProxy(
        errorHandler: @escaping (Error) -> Void
    ) throws -> SuperPrivilegedHelping {
        let connection = try liveConnection()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            self.invalidateConnection()
            errorHandler(SuperPrivilegedHelperError.connectionInterrupted(error))
        }
        guard let helper = proxy as? SuperPrivilegedHelping else {
            invalidateConnection()
            throw SuperPrivilegedHelperError.unreachable
        }
        return helper
    }

    nonisolated private func liveConnection() throws -> NSXPCConnection {
        if let connection {
            return connection
        }

        let connection = NSXPCConnection(
            machServiceName: SuperPrivilegedXPC.machServiceName,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: SuperPrivilegedHelping.self)
        guard let helperURL = Self.bundledHelperURL(),
              let requirement = SuperPrivilegedCodeSigning.peerRequirement(
                executableURL: helperURL,
                expectedIdentifier: SuperPrivilegedXPC.helperBundleIdentifier
              ) else {
            throw SuperPrivilegedHelperError.unauthorizedHelper
        }
        connection.setCodeSigningRequirement(requirement)
        connection.invalidationHandler = { [weak self] in
            self?.clientQueue.async {
                self?.connection = nil
            }
        }
        connection.interruptionHandler = { [weak self] in
            SuperLog.warning("privileged helper XPC connection interrupted")
            self?.clientQueue.async {
                self?.invalidateConnection()
            }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    nonisolated private func invalidateConnection() {
        connection?.invalidate()
        connection = nil
    }

    nonisolated private func updateHold(_ hold: Hold, isActive: Bool) {
        stateLock.lock()
        if isActive {
            activeHolds.insert(hold)
        } else {
            activeHolds.remove(hold)
        }
        let shouldHeartbeat = !activeHolds.isEmpty
        stateLock.unlock()

        clientQueue.async {
            self.setHeartbeatTimerEnabled(shouldHeartbeat)
        }
    }

    nonisolated private func setHeartbeatTimerEnabled(_ enabled: Bool) {
        if !enabled {
            heartbeatTimer?.cancel()
            heartbeatTimer = nil
            return
        }
        if heartbeatTimer != nil {
            return
        }

        let timer = DispatchSource.makeTimerSource(queue: clientQueue)
        timer.schedule(deadline: .now(), repeating: 5)
        timer.setEventHandler { [weak self] in
            do {
                try self?.ping()
            } catch {
                SuperLog.warning("privileged helper heartbeat failed; \(error.localizedDescription)")
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    nonisolated private static var installationMode: InstallationMode {
        guard let appURL = Bundle.main.executableURL,
              SuperPrivilegedCodeSigning.identity(
                executableURL: appURL,
                expectedIdentifier: SuperPrivilegedXPC.appBundleIdentifier
              ) != nil else {
            return .unsupported
        }

        let teamID = SuperPrivilegedCodeSigning.teamIdentifier(
            executableURL: appURL,
            expectedIdentifier: SuperPrivilegedXPC.appBundleIdentifier
        )
        if teamID == SuperPrivilegedXPC.teamID {
            return .serviceManagement
        }

        #if DEBUG
        if teamID == nil {
            return .manual
        }
        #endif

        return .unsupported
    }

    nonisolated private static var manualInstallationExists: Bool {
        FileManager.default.fileExists(atPath: manualHelperPath)
            || FileManager.default.fileExists(atPath: manualPlistPath)
    }

    nonisolated private static var manualInstallationIsCurrent: Bool {
        guard let requirement = currentAppPeerRequirement(),
              let bundledIdentity = bundledHelperSigningIdentity(),
              rootOwnsProtectedFile(atPath: manualHelperPath),
              rootOwnsProtectedFile(atPath: manualPlistPath),
              let installedIdentity = SuperPrivilegedCodeSigning.identity(
                executableURL: URL(fileURLWithPath: manualHelperPath),
                expectedIdentifier: SuperPrivilegedXPC.helperBundleIdentifier
              ),
              installedIdentity == bundledIdentity,
              let plist = NSDictionary(contentsOfFile: manualPlistPath) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String],
              arguments.first == manualHelperPath,
              let environment = plist["EnvironmentVariables"] as? [String: String],
              let encodedRequirement = environment[trustedAppRequirementEnvironment],
              Data(requirement.utf8).base64EncodedString() == encodedRequirement else {
            return false
        }
        return true
    }

    nonisolated private static func currentAppPeerRequirement() -> String? {
        guard let appURL = Bundle.main.executableURL else {
            return nil
        }
        return SuperPrivilegedCodeSigning.peerRequirement(
            executableURL: appURL,
            expectedIdentifier: SuperPrivilegedXPC.appBundleIdentifier
        )
    }

    nonisolated private static func rootOwnsProtectedFile(atPath path: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let ownerID = attributes[.ownerAccountID] as? NSNumber,
              ownerID.intValue == 0,
              let permissions = attributes[.posixPermissions] as? NSNumber else {
            return false
        }
        return permissions.intValue & 0o022 == 0
    }

    nonisolated private static func installManualHelper() throws {
        guard let helperURL = bundledHelperURL(),
              let appRequirement = currentAppPeerRequirement() else {
            throw SuperPrivilegedHelperError.missingHelperBinary
        }

        let encodedRequirement = Data(appRequirement.utf8).base64EncodedString()
        try runAdministratorScript(
            manualInstallScript,
            arguments: [helperURL.path, encodedRequirement]
        )
        shared.invalidateConnection()
        guard manualInstallationIsCurrent else {
            throw SuperPrivilegedHelperError.notEnabled
        }
        if let identity = bundledHelperSigningIdentity() {
            UserDefaults.standard.set(identity, forKey: cdHashDefaultsKey)
        }
    }

    nonisolated private static func uninstallManualHelper() throws {
        try runAdministratorScript(manualUninstallScript, arguments: [])
        shared.invalidateConnection()
        UserDefaults.standard.removeObject(forKey: cdHashDefaultsKey)
    }

    nonisolated private static func unregisterServiceManagementIfNeeded() throws {
        let service = SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName)
        if service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
        }
    }

    nonisolated private static func runAdministratorScript(
        _ script: String,
        arguments: [String]
    ) throws {
        let encodedScript = Data(script.utf8).base64EncodedString()
        let shellArguments = arguments.map(shellQuoted).joined(separator: " ")
        let command = [
            "/bin/echo \(shellQuoted(encodedScript)) | /usr/bin/base64 -D | /bin/sh -s --",
            shellArguments,
        ]
        .filter { !$0.isEmpty }
        .joined(separator: " ")

        let process = Process()
        let output = Pipe()
        let errorOutput = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "do shell script \(appleScriptQuoted(command)) with administrator privileges",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errorOutput

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw SuperPrivilegedHelperError.manualInstallationFailed(error.localizedDescription)
        }

        guard process.terminationStatus == 0 else {
            let errorText = String(
                data: errorOutput.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines)
            let outputText = String(
                data: output.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = [errorText, outputText]
                .compactMap { $0 }
                .first { !$0.isEmpty }
                ?? "Administrator authorization was cancelled or failed."
            throw SuperPrivilegedHelperError.manualInstallationFailed(detail)
        }
    }

    nonisolated private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    nonisolated private static func appleScriptQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    nonisolated private static let manualInstallScript = """
    set -eu
    umask 022

    source_helper="$1"
    trusted_requirement="$2"
    label="bartoszbak.org.Super.PrivilegedHelper"
    helper_dir="/Library/PrivilegedHelperTools"
    helper_path="${helper_dir}/${label}"
    plist_path="/Library/LaunchDaemons/${label}.plist"
    helper_new="${helper_path}.new"
    plist_new="${plist_path}.new"

    test -x "${source_helper}"
    /usr/bin/codesign --verify --strict "${source_helper}"
    /bin/launchctl bootout "system/${label}" >/dev/null 2>&1 || true
    /bin/mkdir -p "${helper_dir}"
    /usr/sbin/chown root:wheel "${helper_dir}"
    /bin/chmod 0755 "${helper_dir}"
    /bin/rm -f "${helper_new}" "${plist_new}"
    /usr/bin/install -o root -g wheel -m 0755 "${source_helper}" "${helper_new}"
    /bin/mv -f "${helper_new}" "${helper_path}"

    /usr/bin/plutil -create xml1 "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :Label string ${label}" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments array" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string ${helper_path}" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :MachServices dict" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :MachServices:${label} bool true" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :RunAtLoad bool true" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :KeepAlive bool true" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables dict" "${plist_new}"
    /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables:SUPER_TRUSTED_APP_REQUIREMENT_BASE64 string ${trusted_requirement}" "${plist_new}"
    /usr/bin/plutil -lint "${plist_new}" >/dev/null
    /usr/sbin/chown root:wheel "${plist_new}"
    /bin/chmod 0644 "${plist_new}"
    /bin/mv -f "${plist_new}" "${plist_path}"

    /bin/launchctl bootstrap system "${plist_path}"
    /bin/launchctl enable "system/${label}"
    /bin/launchctl kickstart -k "system/${label}"
    """

    nonisolated private static let manualUninstallScript = """
    set -eu
    label="bartoszbak.org.Super.PrivilegedHelper"
    /bin/launchctl bootout "system/${label}" >/dev/null 2>&1 || true
    /bin/rm -f \
        "/Library/LaunchDaemons/${label}.plist" \
        "/Library/LaunchDaemons/${label}.plist.new" \
        "/Library/PrivilegedHelperTools/${label}" \
        "/Library/PrivilegedHelperTools/${label}.new"
    """

    nonisolated private static func bundledHelperURL() -> URL? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/\(SuperPrivilegedXPC.helperExecutableName)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    nonisolated private static func bundledHelperSigningIdentity() -> String? {
        guard let url = bundledHelperURL() else {
            return nil
        }
        return SuperPrivilegedCodeSigning.identity(
            executableURL: url,
            expectedIdentifier: SuperPrivilegedXPC.helperBundleIdentifier
        )
    }

    nonisolated private func executeOnClientQueue(_ body: @escaping () throws -> Void) throws {
        let resultLock = NSLock()
        var result: Result<Void, Error>?
        if Thread.isMainThread {
            clientQueue.async {
                let value = Result { try body() }
                resultLock.lock()
                result = value
                resultLock.unlock()
            }
            let deadline = Date().addingTimeInterval(Self.approvalTimeout + Self.xpcTimeout + Self.startupTimeout + 5)
            while Date() < deadline {
                resultLock.lock()
                let snapshot = result
                resultLock.unlock()
                if let snapshot {
                    try snapshot.get()
                    return
                }
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            throw SuperPrivilegedHelperError.timeout
        }

        let semaphore = DispatchSemaphore(value: 0)
        clientQueue.async {
            let value = Result { try body() }
            resultLock.lock()
            result = value
            resultLock.unlock()
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + Self.approvalTimeout + Self.xpcTimeout + Self.startupTimeout + 5) == .timedOut {
            throw SuperPrivilegedHelperError.timeout
        }
        resultLock.lock()
        let snapshot = result
        resultLock.unlock()
        guard let snapshot else {
            throw SuperPrivilegedHelperError.timeout
        }
        try snapshot.get()
    }
}

extension SMAppService.Status {
    nonisolated var privilegedHelperLogDescription: String {
        switch self {
        case .notRegistered:
            return "notRegistered"
        case .enabled:
            return "enabled"
        case .requiresApproval:
            return "requiresApproval"
        case .notFound:
            return "notFound"
        @unknown default:
            return "unknown(\(rawValue))"
        }
    }
}

private extension SMAppService.Status {
    nonisolated var logDescription: String {
        privilegedHelperLogDescription
    }
}
