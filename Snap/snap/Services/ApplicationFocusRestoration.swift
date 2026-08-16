//
//  ApplicationFocusRestoration.swift
//  snap
//

import AppKit

/// Restoration lease for commands that temporarily make Snap the active app.
/// Newer leases supersede older workflows, and a user-activated app always wins.
@MainActor
final class ApplicationFocusRestoration {
    private static var latestGeneration = 0

    private let application: NSRunningApplication?
    private let generation: Int
    private var isConsumed = false

    private init(application: NSRunningApplication?, generation: Int) {
        self.application = application
        self.generation = generation
    }

    static func capture() -> ApplicationFocusRestoration {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let targetPID = FrontmostAppTracker.shared.targetPID(excluding: ownPID)
        latestGeneration &+= 1
        return ApplicationFocusRestoration(
            application: targetPID.flatMap { NSRunningApplication(processIdentifier: $0) },
            generation: latestGeneration
        )
    }

    func restore() {
        guard !isConsumed else { return }
        isConsumed = true

        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard AppSettings.shared.restorePreviousApplicationFocus,
              generation == Self.latestGeneration,
              NSApp.isActive,
              NSApp.mainWindow == nil,
              let application,
              !application.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
              FrontmostAppTracker.shared.targetPID(excluding: ownPID)
                == application.processIdentifier else { return }

        guard application.activate(options: []) else {
            let name = application.localizedName ?? "previous application"
            SnapLog.warning(.session, "could not restore focus to \(name)")
            return
        }
    }
}
