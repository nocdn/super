import AppKit
import Foundation

/// Receives AirDrop requests from the Finder Sync extension and presents the
/// system AirDrop share sheet from Super’s full app process.
@MainActor
final class ContextMenuAirDropService {
    static let shared = ContextMenuAirDropService()

    private var observer: NSObjectProtocol?

    private init() {}

    func start() {
        guard observer == nil else { return }

        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(ContextMenuPreferences.airDropRequestNotification),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.handlePendingRequest()
        }

        SuperLog.info("Context menu AirDrop service started")

        // Drain a request that may have been queued while Super was not running.
        handlePendingRequest()
    }

    func stop() {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
            self.observer = nil
        }
    }

    private func handlePendingRequest() {
        let paths = ContextMenuPreferences.consumeAirDropRequestPaths()
        guard !paths.isEmpty else {
            SuperLog.info("AirDrop request received with no paths")
            return
        }

        let urls = paths.map { URL(fileURLWithPath: $0) }
        SuperLog.info("AirDrop request for \(urls.count) item(s)")

        guard let service = NSSharingService(named: .sendViaAirDrop) else {
            SuperLog.error("NSSharingService AirDrop is unavailable")
            NSSound.beep()
            return
        }

        guard service.canPerform(withItems: urls) else {
            SuperLog.error("NSSharingService AirDrop cannot perform with the requested items")
            NSSound.beep()
            return
        }

        // Activate Super briefly so the AirDrop sheet can attach to an app context.
        NSApp.activate(ignoringOtherApps: true)
        service.perform(withItems: urls)
    }
}
