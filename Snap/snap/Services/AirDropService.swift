//
//  AirDropService.swift
//  snap
//
//  The system AirDrop picker, for Finder's AirDrop item and the editor's.
//

import AppKit
import Foundation

@MainActor
final class AirDropService: NSObject, NSSharingServiceDelegate {
    static let shared = AirDropService()

    /// Files written only to be sent (a photo with its markup drawn in, a
    /// renamed copy) are kept a day, long enough for any transfer to finish.
    private nonisolated static let stagingLifetime: TimeInterval = 24 * 60 * 60

    private struct Session {
        let service: NSSharingService
        weak var window: NSWindow?
        let focusRestoration: ApplicationFocusRestoration?
    }

    private var sessions: [ObjectIdentifier: Session] = [:]

    private override init() {
        super.init()
    }

    /// Opens AirDrop ready to send `urls`: as a sheet on `window` (the
    /// editor's), or on its own from Finder, which gets its focus back once
    /// it closes. Whether AirDrop could take them.
    @discardableResult
    func share(_ urls: [URL], from window: NSWindow? = nil) -> Bool {
        guard !urls.isEmpty else { return false }
        guard let service = NSSharingService(named: .sendViaAirDrop) else {
            SnapLog.error(.capture, "AirDrop is unavailable")
            NSSound.beep()
            return false
        }
        guard service.canPerform(withItems: urls) else {
            SnapLog.error(.capture, "AirDrop can't send \(urls.count) item(s)")
            NSSound.beep()
            return false
        }
        let focusRestoration = window == nil ? ApplicationFocusRestoration.capture() : nil
        if let window {
            window.makeKeyAndOrderFront(nil)
        }
        SnapApplicationActivation.activateForTransientUI(ignoringOtherApps: true)
        service.delegate = self
        sessions[ObjectIdentifier(service)] = Session(
            service: service,
            window: window,
            focusRestoration: focusRestoration
        )
        SnapLog.info(.capture, "AirDrop opened for \(urls.count) item(s)")
        service.perform(withItems: urls)
        return true
    }

    /// A folder of its own to write files to be sent into, clearing out
    /// ones left from earlier sends.
    nonisolated static func makeStagingFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapAirDrop", isDirectory: true)
        let cutoff = Date().addingTimeInterval(-stagingLifetime)
        if let folders = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.creationDateKey]
        ) {
            for folder in folders {
                let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                if let created, created < cutoff {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: NSSharingServiceDelegate

    nonisolated func sharingService(
        _ sharingService: NSSharingService,
        sourceWindowForShareItems items: [Any],
        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>
    ) -> NSWindow? {
        MainActor.assumeIsolated {
            sessions[ObjectIdentifier(sharingService)]?.window
        }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        MainActor.assumeIsolated {
            SnapLog.info(.capture, "AirDrop sent \(items.count) item(s)")
            finish(sharingService)
        }
    }

    nonisolated func sharingService(
        _ sharingService: NSSharingService,
        didFailToShareItems items: [Any],
        error: any Error
    ) {
        let cancelled = (error as NSError).domain == NSCocoaErrorDomain
            && (error as NSError).code == NSUserCancelledError
        let description = (error as NSError).description
        MainActor.assumeIsolated {
            if !cancelled {
                SnapLog.error(.capture, "AirDrop failed: \(description)")
            }
            finish(sharingService)
        }
    }

    private func finish(_ service: NSSharingService) {
        guard let session = sessions.removeValue(forKey: ObjectIdentifier(service)) else { return }
        // Give AppKit a moment to take the picker down before focus moves.
        DispatchQueue.main.async {
            session.focusRestoration?.restore()
        }
    }
}
