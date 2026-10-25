import AppKit

/// The small part of NSRunningApplication needed here also lets tests exercise
/// launch races without opening or terminating any real apps.
@MainActor
protocol MusicLaunchBlockerApplication: AnyObject {
    var bundleIdentifier: String? { get }
    var processIdentifier: pid_t { get }
    var isTerminated: Bool { get }
    @discardableResult func hide() -> Bool
    @discardableResult func forceTerminate() -> Bool
}

extension NSRunningApplication: MusicLaunchBlockerApplication {}

/// Uses the same public workspace mechanism as noTunes, without intercepting
/// media keys or changing rcd, Launch Services, or Music's bundle identifier.
@MainActor
final class MusicLaunchBlockerController: NSObject {
    private let notificationCenter: NotificationCenter
    private let runningApplications: () -> [any MusicLaunchBlockerApplication]
    private let retryDelays: [Duration]
    private var isEnabled = false
    private var generation = 0
    private var pendingChecks: [pid_t: Task<Void, Never>] = [:]

    init(
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        runningApplications: @escaping () -> [any MusicLaunchBlockerApplication] = {
            NSWorkspace.shared.runningApplications
        },
        retryDelays: [Duration] = [.milliseconds(50), .milliseconds(150), .milliseconds(400), .seconds(1)]
    ) {
        self.notificationCenter = notificationCenter
        self.runningApplications = runningApplications
        self.retryDelays = retryDelays
        super.init()
    }

    deinit {
        notificationCenter.removeObserver(self)
        for task in pendingChecks.values {
            task.cancel()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        generation += 1

        if enabled {
            // Register before scanning so a launch between the two cannot escape.
            for name in [
                NSWorkspace.willLaunchApplicationNotification,
                NSWorkspace.didLaunchApplicationNotification,
                NSWorkspace.didActivateApplicationNotification,
            ] {
                notificationCenter.addObserver(
                    self,
                    selector: #selector(applicationLaunched(_:)),
                    name: name,
                    object: nil
                )
            }
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
                notificationCenter.addObserver(
                    self,
                    selector: #selector(sessionResumed(_:)),
                    name: name,
                    object: nil
                )
            }
            blockRunningMusic(reason: "enabled")
        } else {
            notificationCenter.removeObserver(self)
            for task in pendingChecks.values {
                task.cancel()
            }
            pendingChecks.removeAll()
        }

        SuperLog.info("Apple Music launch blocker \(enabled ? "enabled" : "disabled")")
    }

    @objc private func applicationLaunched(_ notification: Notification) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
            as? any MusicLaunchBlockerApplication else { return }
        block(application, reason: notification.name.rawValue)
    }

    @objc private func sessionResumed(_ notification: Notification) {
        blockRunningMusic(reason: notification.name.rawValue)
    }

    private func blockRunningMusic(reason: String) {
        for application in runningApplications() {
            block(application, reason: reason)
        }
    }

    private func block(_ application: any MusicLaunchBlockerApplication, reason: String) {
        guard isEnabled,
              application.bundleIdentifier == "com.apple.Music",
              !application.isTerminated else { return }

        // Hide first to minimize any window flash if Music has already activated.
        application.hide()
        let accepted = application.forceTerminate()
        let pid = application.processIdentifier
        guard pendingChecks[pid] == nil else { return }
        SuperLog.info("blocked Apple Music launch; pid=\(pid); reason=\(reason); terminationRequested=\(accepted)")

        // An early launch notification can arrive before termination succeeds.
        // Keep the original application object (never look up a potentially reused
        // PID), retry briefly, and do no polling at all while the feature is idle.
        let currentGeneration = generation
        pendingChecks[pid] = Task { @MainActor [weak self, retryDelays] in
            for (index, delay) in retryDelays.enumerated() {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self,
                      self.isEnabled, self.generation == currentGeneration else { return }
                guard !application.isTerminated else {
                    self.pendingChecks[pid] = nil
                    return
                }
                if index == retryDelays.count - 1 {
                    SuperLog.warning("Apple Music is still running after bounded launch-blocker retries; pid=\(pid)")
                } else {
                    application.hide()
                    application.forceTerminate()
                }
            }
            self?.pendingChecks[pid] = nil
        }
    }
}
