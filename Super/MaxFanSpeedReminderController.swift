import Foundation
import UserNotifications

final class MaxFanSpeedReminderController: NSObject {
    var onDisableRequested: (() -> Void)?
    var onSnoozeRequested: (() -> Void)?

    private let notificationCenter: UNUserNotificationCenter
    private let userDefaults: UserDefaults
    private var maxFanSpeedEnabled: Bool?
    private var stateGeneration = 0
    private var scheduleGeneration = 0
    private var authorizationRequestInFlight = false
    private var initialReminderDelay: TimeInterval = 15 * 60

    private static let categoryIdentifier = "MAX_FAN_SPEED_REMINDER"
    private static let disableActionIdentifier = "DISABLE_MAX_FAN_SPEED"
    private static let snoozeActionIdentifier = "SNOOZE_MAX_FAN_SPEED"
    private static let notificationIdentifier = "max-fan-speed-reminder"
    private static let reminderScheduledDefaultsKey = "maxFanSpeedReminderScheduled"
    private static let snoozeDelay: TimeInterval = 10 * 60

    init(
        notificationCenter: UNUserNotificationCenter = .current(),
        userDefaults: UserDefaults = .standard
    ) {
        self.notificationCenter = notificationCenter
        self.userDefaults = userDefaults
        super.init()

        let disableAction = UNNotificationAction(
            identifier: Self.disableActionIdentifier,
            title: "Restore automatic fans",
            options: [.foreground, .destructive]
        )
        let snoozeAction = UNNotificationAction(
            identifier: Self.snoozeActionIdentifier,
            title: "Snooze for 10 min",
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
        guard maxFanSpeedEnabled == true else { return }

        SuperLog.info("max fan speed reminder delay changed; delaySeconds=\(Int(delay))")
        clearReminder()
        requestAuthorizationAndScheduleInitialReminder()
    }

    func setMaxFanSpeedEnabled(_ isEnabled: Bool) {
        guard maxFanSpeedEnabled != isEnabled else {
            return
        }

        maxFanSpeedEnabled = isEnabled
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
        guard maxFanSpeedEnabled == true else {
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
                    SuperLog.error("could not request max fan speed reminder notification permission", error: error)
                    return
                }

                guard granted else {
                    SuperLog.warning("max fan speed reminder notification permission was not granted")
                    return
                }

                guard self.maxFanSpeedEnabled == true, self.stateGeneration == generation else {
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
        content.title = "Manual fan speed is still enabled"
        content.body = "It's been on for a while. Do you want to restore automatic control?"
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

                guard self.maxFanSpeedEnabled == true,
                      self.stateGeneration == currentStateGeneration,
                      self.scheduleGeneration == currentScheduleGeneration else {
                    return
                }

                if let error {
                    SuperLog.error("could not schedule max fan speed reminder", error: error)
                    return
                }

                self.userDefaults.set(true, forKey: Self.reminderScheduledDefaultsKey)
                SuperLog.info("max fan speed reminder scheduled; reason=\(reason); delaySeconds=\(Int(delay))")
            }
        }
    }

    private func clearReminder() {
        scheduleGeneration += 1
        notificationCenter.removePendingNotificationRequests(withIdentifiers: [Self.notificationIdentifier])
        notificationCenter.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
        userDefaults.removeObject(forKey: Self.reminderScheduledDefaultsKey)
        SuperLog.info("max fan speed reminder cleared")
    }

    private func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        switch response.actionIdentifier {
        case Self.disableActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("max fan speed reminder requested disable")
                self?.onDisableRequested?()
            }
            return true
        case Self.snoozeActionIdentifier:
            DispatchQueue.main.async { [weak self] in
                SuperLog.info("max fan speed reminder requested snooze")
                self?.onSnoozeRequested?()
            }
            return true
        default:
            return false
        }
    }
}
