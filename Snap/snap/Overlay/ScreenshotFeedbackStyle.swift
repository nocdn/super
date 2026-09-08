//
//  ScreenshotFeedbackStyle.swift
//  snap
//
//  Shared visual and timing configuration for screenshot feedback.
//

import AppKit
import Foundation
import QuartzCore

@MainActor
struct ScreenshotFeedbackTransition {
    let sourceFrame: CGRect
    let destinationFrame: CGRect
    let screen: NSScreen

    var duration: CFTimeInterval { ScreenshotFeedbackStyle.animationDuration }
}

@MainActor
final class ScreenshotFeedbackTrace {
    enum Event: String, Hashable {
        case mouseUp = "mouse_up"
        case flashDraw = "flash_draw"
        case cornerAnimationStart = "corner_animation_start"
    }

    let id: Int
    private let mouseUpTimestamp: TimeInterval
    private var loggedEvents: Set<Event> = []

    init(id: Int, mouseUpTimestamp: TimeInterval) {
        self.id = id
        self.mouseUpTimestamp = mouseUpTimestamp
    }

    func mark(
        _ event: Event,
        at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard loggedEvents.insert(event).inserted else { return }
        let uptime = String(format: "%.6f", timestamp)
        let elapsed = String(format: "%.3f", (timestamp - mouseUpTimestamp) * 1_000)
        SnapLog.info(
            .capture,
            "screenshot timing id=\(id) event=\(event.rawValue) "
                + "uptime_s=\(uptime) elapsed_ms=\(elapsed)"
        )
    }
}

enum ScreenshotFeedbackStyle {
    static let animationCurve = CubicBezierDisplayCurve(
        firstControlPoint: CGPoint(x: 0.19, y: 1),
        secondControlPoint: CGPoint(x: 0.22, y: 1)
    )

    // Selection and flash
    // These drag colors reproduce the native macOS area selector samples:
    // approximately #E2E3E2 over white and #2A2A2A over black.
    static let selectionDragFillColor = NSColor(
        srgbRed: 151 / 255,
        green: 153 / 255,
        blue: 151 / 255,
        alpha: 1
    )
    static let selectionDragOpacity: CGFloat = 70.5 / 255
    static let selectionBorderColor = NSColor(
        srgbRed: 253 / 255,
        green: 254 / 255,
        blue: 254 / 255,
        alpha: 1
    )
    static let selectionBorderOpacity: CGFloat = 1
    static let selectionFlashBorderOpacity: CGFloat = 1
    static let flashOpacity: Float = 0.64
    @MainActor
    static var flashLeadInDuration: CFTimeInterval { MotionSpec.screenshotFlashLeadIn }

    // Shared move / fade transition
    @MainActor
    static var animationDuration: CFTimeInterval { MotionSpec.screenshotTransition }

    static func animationTimingFunction() -> CAMediaTimingFunction {
        animationCurve.mediaTimingFunction()
    }

    @MainActor
    static func transition(
        from sourceFrame: CGRect,
        aspectRatio: CGFloat,
        on preferredScreen: NSScreen? = nil
    ) -> ScreenshotFeedbackTransition? {
        let sourceFrame = sourceFrame.standardized
        guard sourceFrame.width >= 1, sourceFrame.height >= 1 else { return nil }
        let screen = ScreenGeometry.screen(for: sourceFrame, preferred: preferredScreen)
        guard let screen else { return nil }
        return ScreenshotFeedbackTransition(
            sourceFrame: sourceFrame,
            destinationFrame: ScreenGeometry.previewFrame(
                aspectRatio: aspectRatio,
                on: screen
            ),
            screen: screen
        )
    }

    // Settled thumbnail
    static let shadowOpacity: Float = 0.36
    static let shadowRadius: CGFloat = 18
    static let shadowOffset = CGSize(width: 0, height: -6)
    static let cornerRadius: CGFloat = 14

    static func cornerRadius(for size: CGSize) -> CGFloat {
        min(cornerRadius, min(size.width, size.height) * 0.18)
    }
    static let thumbnailBorderOpacity: CGFloat = 0.24
    static let edgeInset: CGFloat = 24
    static let minimumWidth: CGFloat = 240
    static let maximumWidth: CGFloat = 320
    static let relativeWidth: CGFloat = 0.18
    static let maximumHeight: CGFloat = 240
    static let maximumRelativeHeight: CGFloat = 0.32
    static let previewHoldDuration: UInt64 = 4_000_000_000
    @MainActor
    static var fadeDuration: CFTimeInterval { MotionSpec.screenshotFade }

    // Trackpad preview movement
    @MainActor
    static var previewDragResponseTime: CFTimeInterval { Motion.duration(0.025) }
    static let previewVelocityResponseTime: CFTimeInterval = 0.045
    static let previewFlickProjectionTime: CFTimeInterval = 0.22
    static let previewMaximumFlickVelocity: CGFloat = 5_000
    static let previewDismissalMinimumVelocity: CGFloat = 900
    static let previewDismissalSpringStiffness: CGFloat = 280
    static let previewRubberBandLength: CGFloat = 34
    static let previewSpringStiffness: CGFloat = 340
    static let previewSpringDampingRatio: CGFloat = 0.90
    static let previewReducedMotionSpringStiffness: CGFloat = 700
    static let previewSettlePositionTolerance: CGFloat = 0.45
    static let previewSettleVelocityTolerance: CGFloat = 7
    static let previewStackGap: CGFloat = 10
    static let previewStackMaximumWidthRatio: CGFloat = 0.64
    static let previewStackTargetAspectRatio: CGFloat = 1.12
    static let previewStackCollapseDelay: UInt64 = 140_000_000
    static let previewStackSpringStiffness: CGFloat = 420
    static let previewFileDragMaximumSide: CGFloat = 96
    static let previewFileDragThreshold: CGFloat = 1
    static let previewFileDragShadowOpacity: Float = 0.14
    static let previewFileDragShadowRadius: CGFloat = 6
    static let previewFileDragShadowOffset = CGSize(width: 0, height: -2)

    // Preview chrome (shown only after the thumbnail settles)
    static let durationPillInset: CGFloat = 8
    @MainActor
    static var previewChromeFadeDuration: CFTimeInterval { MotionSpec.previewChromeFade }
    @MainActor
    static var previewControlFadeDuration: CFTimeInterval { MotionSpec.previewControlFade }
    static let previewHoverTintOpacity: Float = 0.12
    @MainActor
    static var previewControlDismissDuration: CFTimeInterval { MotionSpec.previewControlDismiss }
    static let previewControlSize: CGFloat = 22
    /// Hide preview chrome (duration pill + hover controls) when either side
    /// is smaller than this. Roughly two control buttons with edge insets and
    /// a modest gap between them.
    static let minimumPreviewSideForControls: CGFloat =
        2 * previewControlSize + 3 * durationPillInset
    static let chromeShadowOpacity: Float = 0.10
    static let chromeShadowRadius: CGFloat = 2
    static let chromeShadowOffset = CGSize.zero

    static func previewControlDismissTimingFunction() -> CAMediaTimingFunction {
        // Matches the cubic ease-out used by persistent chrome on Escape.
        CAMediaTimingFunction(controlPoints: 1.0 / 3.0, 1, 2.0 / 3.0, 1)
    }
}
