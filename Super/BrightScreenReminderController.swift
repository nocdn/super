import Foundation
import UserNotifications

final class BrightScreenReminderController: NSObject {
    var onDisableRequested: (() -> Void)?
    var onSnoozeRequested: (() -> Void)?

    private let notificationCenter: UNUserNotificationCenter
    private let userDefaults: UserDefaults
    private var brightScreenEnabled: Bool?
    private var stateGeneration = 0
    private var scheduleGeneration = 0
    private var authorizationRequestInFlight = false
    private var initialReminderDelay: TimeInterval = 60 * 60

    private static let categoryIdentifier = "BRIGHT_SCREEN_REMINDER"
    private static let disableActionIdentifier = "DISABLE_BRIGHT_SCREEN"
    private static let snoozeActionIdentifier = "SNOOZE_BRIGHT_SCREEN"
    private static let notificationIdentifier = "bright-screen-reminder"
    private static let reminderScheduledDefaultsKey = "brightScreenReminderScheduled"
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
        guard brightScreenEnabled == true else { return }

        SuperLog.info("extra brightness reminder delay changed; delaySeconds=\(Int(delay))")
        clearReminder()
        requestAuthorizationAndScheduleInitialReminder()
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
                    SuperLog.error("could not request extra brightness reminder notification permission", error: error)
                    return
                }

                guard granted else {
                    SuperLog.warning("extra brightness reminder notification permission was not granted")
                    return
                }

                guard self.brightScreenEnabled == true, self.stateGeneration == generation else {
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
        content.title = "Extra brightness is still enabled"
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

                guard self.brightScreenEnabled == true,
                      self.stateGeneration == currentStateGeneration,
                      self.scheduleGeneration == currentScheduleGeneration else {
                    return
                }

                if let error {
                    SuperLog.error("could not schedule extra brightness reminder", error: error)
                    return
                }

                self.userDefaults.set(true, forKey: Self.reminderScheduledDefaultsKey)
                SuperLog.info("extra brightness reminder scheduled; reason=\(reason); delaySeconds=\(Int(delay))")
            }
        }
    }

    private func clearReminder() {
        scheduleGeneration += 1
        notificationCenter.removePendingNotificationRequests(withIdentifiers: [Self.notificationIdentifier])
        notificationCenter.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
        userDefaults.removeObject(forKey: Self.reminderScheduledDefaultsKey)
        SuperLog.info("extra brightness reminder cleared")
    }

    private func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        switch response.actionIdentifier {
        case Self.disableActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("extra brightness reminder requested disable")
                self?.onDisableRequested?()
            }
            return true
        case Self.snoozeActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("extra brightness reminder requested snooze")
                self?.onSnoozeRequested?()
            }
            return true
        default:
            return false
        }
    }
}
