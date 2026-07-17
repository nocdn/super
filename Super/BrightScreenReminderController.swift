import Foundation
import UserNotifications

final class BrightScreenReminderController: NSObject {
    var onDisableRequested: (() -> Void)?
    var onSnoozeRequested: (() -> Void)?

    private let notificationCenter: UNUserNotificationCenter
    private let userDefaults: UserDefaults
    private var brightScreenEnabled: Bool?
    private var stateGeneration = 0
    private var authorizationRequestInFlight = false

    private static let categoryIdentifier = "BRIGHT_SCREEN_REMINDER"
    private static let disableActionIdentifier = "DISABLE_BRIGHT_SCREEN"
    private static let snoozeActionIdentifier = "SNOOZE_BRIGHT_SCREEN"
    private static let notificationIdentifier = "bright-screen-reminder"
    private static let reminderScheduledDefaultsKey = "brightScreenReminderScheduled"
    /// First reminder after Bright Screen has been on continuously for one hour.
    private static let initialReminderDelay: TimeInterval = 60 * 60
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

    func setBrightScreenEnabled(_ isEnabled: Bool) {
        guard brightScreenEnabled != isEnabled else {
            return
        }

        brightScreenEnabled = isEnabled
        stateGeneration += 1

        guard isEnabled else {
            clearReminder()
            return
        }

        guard !userDefaults.bool(forKey: Self.reminderScheduledDefaultsKey) else {
            return
        }

        requestAuthorizationAndScheduleInitialReminder()
    }

    func snooze() {
        guard brightScreenEnabled == true else {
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
                    SuperLog.error("could not request bright screen reminder notification permission", error: error)
                    return
                }

                guard granted else {
                    SuperLog.warning("bright screen reminder notification permission was not granted")
                    return
                }

                guard self.brightScreenEnabled == true, self.stateGeneration == generation else {
                    return
                }

                self.scheduleReminder(after: Self.initialReminderDelay, reason: "initial")
            }
        }
    }

    private func scheduleReminder(after delay: TimeInterval, reason: String) {
        let generation = stateGeneration
        let content = UNMutableNotificationContent()
        content.title = "Bright Screen is still enabled"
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
        notificationCenter.add(request) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }

                guard self.brightScreenEnabled == true, self.stateGeneration == generation else {
                    self.notificationCenter.removePendingNotificationRequests(
                        withIdentifiers: [Self.notificationIdentifier]
                    )
                    return
                }

                if let error {
                    SuperLog.error("could not schedule bright screen reminder", error: error)
                    return
                }

                self.userDefaults.set(true, forKey: Self.reminderScheduledDefaultsKey)
                SuperLog.info("bright screen reminder scheduled; reason=\(reason); delaySeconds=\(Int(delay))")
            }
        }
    }

    private func clearReminder() {
        notificationCenter.removePendingNotificationRequests(withIdentifiers: [Self.notificationIdentifier])
        notificationCenter.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
        userDefaults.removeObject(forKey: Self.reminderScheduledDefaultsKey)
        SuperLog.info("bright screen reminder cleared")
    }

    private func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        switch response.actionIdentifier {
        case Self.disableActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("bright screen reminder requested disable")
                self?.onDisableRequested?()
            }
            return true
        case Self.snoozeActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("bright screen reminder requested snooze")
                self?.onSnoozeRequested?()
            }
            return true
        default:
            return false
        }
    }
}
