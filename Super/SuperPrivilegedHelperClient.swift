import Foundation
import Security
import ServiceManagement
import SuperPrivilegedShared

enum SuperPrivilegedHelperError: LocalizedError, Sendable {
    case missingHelperBinary
    case requiresApproval
    case registrationFailed(Error)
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
            return "Turn on Super Privileged Helper in System Settings → General → Login Items & Extensions, then try again."
        case .registrationFailed(let error):
            return "Could not install Super’s privileged helper: \(error.localizedDescription)"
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

/// Installs the SMAppService LaunchDaemon once, then talks to it over privileged XPC.
final class SuperPrivilegedHelperClient: @unchecked Sendable {
    nonisolated static let shared = SuperPrivilegedHelperClient()

    private enum Hold: Hashable {
        case fans
        case sleep
    }

    private let clientQueue = DispatchQueue(label: "bartoszbak.org.Super.privileged-helper-client")
    private let stateLock = NSLock()
    nonisolated(unsafe) private var connection: NSXPCConnection?
    nonisolated(unsafe) private var activeHolds: Set<Hold> = []
    nonisolated(unsafe) private var heartbeatTimer: DispatchSourceTimer?

    private static let cdHashDefaultsKey = "super.privileged-helper.signing-identity"
    private static let xpcTimeout: TimeInterval = 90
    private static let startupTimeout: TimeInterval = 10

    nonisolated static var registrationStatus: SMAppService.Status {
        SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName).status
    }

    nonisolated static var statusText: String {
        switch registrationStatus {
        case .enabled:
            return "Installed"
        case .requiresApproval:
            return "Needs approval"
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

    nonisolated func ensureReady() throws {
        try executeOnClientQueue {
            try self.installIfNeeded()
            try self.ping()
        }
    }

    nonisolated func setSleepDisabled(_ disabled: Bool) throws {
        try invoke(installIfNeeded: true) { helper, reply in
            helper.setSleepDisabled(disabled, withReply: reply)
        }
        updateHold(.sleep, isActive: disabled)
    }

    nonisolated func applyMaxFans() throws {
        try invoke(installIfNeeded: true) { helper, reply in
            helper.applyMaxFans(withReply: reply)
        }
        updateHold(.fans, isActive: true)
    }

    nonisolated func restoreFans() throws {
        try invoke(installIfNeeded: true) { helper, reply in
            helper.restoreFans(withReply: reply)
        }
        updateHold(.fans, isActive: false)
    }

    @discardableResult
    nonisolated func tryRestoreFansWithoutInstall() -> Bool {
        do {
            try invoke(installIfNeeded: false) { helper, reply in
                helper.restoreFans(withReply: reply)
            }
            updateHold(.fans, isActive: false)
            return true
        } catch {
            SuperLog.warning("privileged helper fan restore without install failed; \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    nonisolated func tryRestoreSleepWithoutInstall() -> Bool {
        do {
            try invoke(installIfNeeded: false) { helper, reply in
                helper.setSleepDisabled(false, withReply: reply)
            }
            updateHold(.sleep, isActive: false)
            return true
        } catch {
            SuperLog.warning("privileged helper SleepDisabled restore without install failed; \(error.localizedDescription)")
            return false
        }
    }

    nonisolated func installOrOpenSettings() throws {
        if Self.registrationStatus == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            throw SuperPrivilegedHelperError.requiresApproval
        }
        try ensureReady()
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
        guard bundledHelperURL() != nil else {
            throw SuperPrivilegedHelperError.missingHelperBinary
        }

        let service = SMAppService.daemon(plistName: SuperPrivilegedXPC.plistName)
        let bundledIdentity = bundledHelperSigningIdentity()
        let storedIdentity = UserDefaults.standard.string(forKey: Self.cdHashDefaultsKey)

        switch service.status {
        case .enabled:
            if let bundledIdentity, let storedIdentity, bundledIdentity != storedIdentity {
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
                do {
                    try service.register()
                } catch {
                    throw SuperPrivilegedHelperError.registrationFailed(error)
                }
            }
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
            throw SuperPrivilegedHelperError.requiresApproval
        case .notRegistered, .notFound:
            SuperLog.info("registering privileged helper via SMAppService.daemon; status=\(service.status.logDescription)")
            do {
                try service.register()
            } catch {
                throw SuperPrivilegedHelperError.registrationFailed(error)
            }
        @unknown default:
            SuperLog.info("registering privileged helper for unknown status \(service.status.rawValue)")
            do {
                try service.register()
            } catch {
                throw SuperPrivilegedHelperError.registrationFailed(error)
            }
        }

        switch service.status {
        case .enabled:
            break
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
            throw SuperPrivilegedHelperError.requiresApproval
        default:
            throw SuperPrivilegedHelperError.notEnabled
        }

        if let bundledIdentity {
            UserDefaults.standard.set(bundledIdentity, forKey: Self.cdHashDefaultsKey)
        }
        try waitUntilReachable()
    }

    nonisolated private func waitUntilReachable() throws {
        let deadline = Date().addingTimeInterval(Self.startupTimeout)
        var lastError: Error = SuperPrivilegedHelperError.unreachable
        while Date() < deadline {
            do {
                try ping()
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.2)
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
        let helper = try remoteProxy()
        let semaphore = DispatchSemaphore(value: 0)
        var replyError: Error?
        var finished = false

        body(helper) { error in
            replyError = error
            finished = true
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + Self.xpcTimeout) == .timedOut {
            invalidateConnection()
            throw SuperPrivilegedHelperError.timeout
        }
        if !finished {
            throw SuperPrivilegedHelperError.timeout
        }
        if let replyError {
            throw replyError
        }
    }

    nonisolated private func remoteProxy() throws -> SuperPrivilegedHelping {
        let connection = try liveConnection()
        var proxyError: Error?
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            proxyError = SuperPrivilegedHelperError.connectionInterrupted(error)
        }
        if let proxyError {
            invalidateConnection()
            throw proxyError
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
        // XPC enforces this without Super needing to inspect the root helper
        // (hardened runtime blocks SecCodeCopyGuestWithAttributes on that process).
        connection.setCodeSigningRequirement(SuperPrivilegedXPC.helperCodeSigningRequirement)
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

    nonisolated private func bundledHelperURL() -> URL? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/\(SuperPrivilegedXPC.helperExecutableName)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    nonisolated private func bundledHelperSigningIdentity() -> String? {
        guard let url = bundledHelperURL() else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
              let information = information as? [String: Any] else {
            return nil
        }
        let identifier = information[kSecCodeInfoIdentifier as String] as? String ?? ""
        let team = information[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
        guard !identifier.isEmpty, !team.isEmpty else {
            return nil
        }
        return "\(team).\(identifier)"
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
            let deadline = Date().addingTimeInterval(Self.xpcTimeout + Self.startupTimeout + 5)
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
        if semaphore.wait(timeout: .now() + Self.xpcTimeout + Self.startupTimeout + 5) == .timedOut {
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
    var logDescription: String {
        privilegedHelperLogDescription
    }
}
