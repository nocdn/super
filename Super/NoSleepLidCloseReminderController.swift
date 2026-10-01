import Foundation
import UserNotifications

final class NoSleepLidCloseReminderController: NSObject {
    var onDisableRequested: (() -> Void)?
    var onSnoozeRequested: (() -> Void)?

    private let notificationCenter: UNUserNotificationCenter
    private let userDefaults: UserDefaults
    private var noSleepEnabled: Bool?
    private var timerActive = false
    private var stateGeneration = 0
    private var scheduleGeneration = 0
    private var authorizationRequestInFlight = false
    private var initialReminderDelay: TimeInterval = 2 * 60 * 60

    private static let categoryIdentifier = "NO_SLEEP_LID_CLOSE_REMINDER"
    private static let disableActionIdentifier = "DISABLE_NO_SLEEP_LID_CLOSE"
    private static let snoozeActionIdentifier = "SNOOZE_NO_SLEEP_LID_CLOSE"
    private static let notificationIdentifier = "no-sleep-lid-close-reminder"
    private static let reminderScheduledDefaultsKey = "noSleepLidCloseReminderScheduled"
    private static let snoozeDelay: TimeInterval = 60 * 60

    init(
        notificationCenter: UNUserNotificationCenter = .current(),
        userDefaults: UserDefaults = .standard
    ) {
        self.notificationCenter = notificationCenter
        self.userDefaults = userDefaults
        super.init()

        let disableAction = UNNotificationAction(
            identifier: Self.disableActionIdentifier,
            title: "Yes, disable",
            options: [.foreground, .destructive]
        )
        let snoozeAction = UNNotificationAction(
            identifier: Self.snoozeActionIdentifier,
            title: "Snooze for 1 hr",
            options: []
        )
        let category = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [disableAction, snoozeAction],
            intentIdentifiers: [],
            options: []
        )
        SuperNotificationCenterRouter.shared.register(category: category) { [weak self] response in
            self?.handleNotificationResponse(response) ?? false
        }
    }

    func setInitialReminderDelay(_ delay: TimeInterval) {
        let delay = max(60, delay)
        guard initialReminderDelay != delay else { return }

        initialReminderDelay = delay
        guard noSleepEnabled == true, !timerActive else { return }

        SuperLog.info("no sleep lid close reminder delay changed; delaySeconds=\(Int(delay))")
        clearReminder()
        requestAuthorizationAndScheduleInitialReminder()
    }

    func setNoSleepEnabled(_ isEnabled: Bool) {
        guard noSleepEnabled != isEnabled else {
            return
        }

        noSleepEnabled = isEnabled
        stateGeneration += 1

        guard isEnabled else {
            clearReminder()
            return
        }

        guard !timerActive, !userDefaults.bool(forKey: Self.reminderScheduledDefaultsKey) else {
            return
        }

        requestAuthorizationAndScheduleInitialReminder()
    }

    /// Timed sessions end on their own, so they skip the "still enabled" reminder.
    func setTimerActive(_ isActive: Bool) {
        guard timerActive != isActive else { return }
        timerActive = isActive
        stateGeneration += 1

        if isActive {
            clearReminder()
        } else if noSleepEnabled == true {
            requestAuthorizationAndScheduleInitialReminder()
        }
    }

    func snooze() {
        guard noSleepEnabled == true else {
            clearReminder()
            return
        }

        scheduleReminder(after: Self.snoozeDelay, reason: "snooze")
    }

    private func requestAuthorizationAndScheduleInitialReminder() {
        guard !authorizationRequestInFlight else {
            return
        }

        authorizationRequestInFlight = true
        let generation = stateGeneration
        notificationCenter.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                self.authorizationRequestInFlight = false

                if let error {
                    SuperLog.error("could not request no sleep reminder notification permission", error: error)
                    return
                }

                guard granted else {
                    SuperLog.warning("no sleep reminder notification permission was not granted")
                    return
                }

                guard self.noSleepEnabled == true, self.stateGeneration == generation else {
                    return
                }

                self.scheduleReminder(after: self.initialReminderDelay, reason: "initial")
            }
        }
    }

    private func scheduleReminder(after delay: TimeInterval, reason: String) {
        scheduleGeneration += 1
        let currentStateGeneration = stateGeneration
        let currentScheduleGeneration = scheduleGeneration
        let content = UNMutableNotificationContent()
        content.title = "No sleep on lid close is still enabled"
        content.body = "It's been on for a while. Do you want to disable it?"
        content.sound = .default
        content.categoryIdentifier = Self.categoryIdentifier

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let request = UNNotificationRequest(
            identifier: Self.notificationIdentifier,
            content: content,
            trigger: trigger
        )

        notificationCenter.removePendingNotificationRequests(withIdentifiers: [Self.notificationIdentifier])
        notificationCenter.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
        userDefaults.removeObject(forKey: Self.reminderScheduledDefaultsKey)
        notificationCenter.add(request) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                guard self.noSleepEnabled == true,
                      self.stateGeneration == currentStateGeneration,
                      self.scheduleGeneration == currentScheduleGeneration else {
                    return
                }

                if let error {
                    SuperLog.error("could not schedule no sleep lid close reminder", error: error)
                    return
                }

                self.userDefaults.set(true, forKey: Self.reminderScheduledDefaultsKey)
                SuperLog.info("no sleep lid close reminder scheduled; reason=\(reason); delaySeconds=\(Int(delay))")
            }
        }
    }

    private func clearReminder() {
        scheduleGeneration += 1
        notificationCenter.removePendingNotificationRequests(withIdentifiers: [Self.notificationIdentifier])
        notificationCenter.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
        userDefaults.removeObject(forKey: Self.reminderScheduledDefaultsKey)
        SuperLog.info("no sleep lid close reminder cleared")
    }

    private func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        switch response.actionIdentifier {
        case Self.disableActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("no sleep lid close reminder requested disable")
                self?.onDisableRequested?()
            }
            return true
        case Self.snoozeActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("no sleep lid close reminder requested snooze")
                self?.onSnoozeRequested?()
            }
            return true
        default:
            return false
        }
    }
}
