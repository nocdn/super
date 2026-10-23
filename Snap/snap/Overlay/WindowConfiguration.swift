//
//  WindowConfiguration.swift
//  snap
//

import AppKit

struct OverlayWindowPolicy {
    enum Input: Equatable {
        case interactive
        case clickThrough
    }
    enum Activation: Equatable {
        case none
        case activateApplication
    }

    var input: Input
    var canJoinAllSpaces: Bool
    var ignoresCycle: Bool
    var sharingType: NSWindow.SharingType
    var floatingPanel: Bool
    var acceptsMouseMovedEvents: Bool
    var animationBehavior: NSWindow.AnimationBehavior
    var activation: Activation

    static let interactive = OverlayWindowPolicy(
        input: .interactive,
        canJoinAllSpaces: true,
        ignoresCycle: false,
        sharingType: .none,
        floatingPanel: false,
        acceptsMouseMovedEvents: true,
        animationBehavior: .none,
        activation: .none
    )
    static let passive = OverlayWindowPolicy(
        input: .clickThrough,
        canJoinAllSpaces: true,
        ignoresCycle: true,
        sharingType: .none,
        floatingPanel: true,
        acceptsMouseMovedEvents: false,
        animationBehavior: .none,
        activation: .none
    )
}

@MainActor
enum WindowConfiguration {
    static func apply(
        _ policy: OverlayWindowPolicy,
        to window: NSWindow,
        captureRole: CaptureExclusionRegistry.WindowRole? = .protected
    ) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = policy.input == .clickThrough
        window.acceptsMouseMovedEvents = policy.acceptsMouseMovedEvents
        window.level = .screenSaver
        var behavior: NSWindow.CollectionBehavior = [.fullScreenAuxiliary, .stationary]
        if policy.canJoinAllSpaces { behavior.insert(.canJoinAllSpaces) }
        if policy.ignoresCycle { behavior.insert(.ignoresCycle) }
        window.collectionBehavior = behavior
        if let panel = window as? NSPanel {
            panel.isFloatingPanel = policy.floatingPanel
            // Setting isFloatingPanel resets the level (to .floating, below
            // the menu bar), so the overlay level goes back on after it.
            panel.level = .screenSaver
        }
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = policy.animationBehavior
        CaptureExclusionRegistry.shared.applySharingType(policy.sharingType, to: window)
        if let captureRole {
            CaptureExclusionRegistry.shared.register(window, role: captureRole)
        }
        if policy.activation == .activateApplication {
            SnapApplicationActivation.activateForTransientUI()
        }
    }
}
