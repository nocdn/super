import Foundation
import UserNotifications

/// Single `UNUserNotificationCenter` owner so multiple Super features can register
/// notification categories and receive action responses without clobbering each other.
final class SuperNotificationCenterRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SuperNotificationCenterRouter()

    private let notificationCenter: UNUserNotificationCenter
    private var categoriesByIdentifier: [String: UNNotificationCategory] = [:]
    private var responseHandlersByCategory: [String: (UNNotificationResponse) -> Bool] = [:]

    private init(notificationCenter: UNUserNotificationCenter = .current()) {
        self.notificationCenter = notificationCenter
        super.init()
        notificationCenter.delegate = self
    }

    /// Registers (or replaces) a category and the handler for its action responses.
    /// Handlers should return `true` when they consumed the response.
    func register(
        category: UNNotificationCategory,
        responseHandler: @escaping (UNNotificationResponse) -> Bool
    ) {
        categoriesByIdentifier[category.identifier] = category
        responseHandlersByCategory[category.identifier] = responseHandler
        notificationCenter.setNotificationCategories(Set(categoriesByIdentifier.values))
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let categoryIdentifier = response.notification.request.content.categoryIdentifier
        if let handler = responseHandlersByCategory[categoryIdentifier], handler(response) {
            completionHandler()
            return
        }
        completionHandler()
    }
}
