//
//  ScrollingPageCaptureService.swift
//  snap
//
//  Full-page browser capture by extending Option A:
//  1. Locate AXWebArea content bounds (BrowserContentLocator).
//  2. Focus the page, scroll to top, then scroll down in steps.
//  3. Capture the window and crop to content after each settle.
//  4. Stitch overlapping strips (VerticalImageStitcher).
//
//  Scroll injection uses CGEvent scroll-wheel events (pixel units) posted at
//  the content center — no Chrome extension or DevTools Protocol.
//

import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
enum ScrollingPageCaptureService {
    // MARK: - Tunables (v1)

    /// Scroll each step by this fraction of the content viewport height.
    private static let scrollStepFraction: CGFloat = 0.72
    /// Pause after each scroll so the browser can paint (lazy images, etc.).
    private static let settleNanoseconds: UInt64 = 320_000_000
    /// Pause after focusing / clicking the page.
    private static let focusNanoseconds: UInt64 = 180_000_000
    /// Max strips (including the first). ~50 × 0.72 viewport ≈ long articles.
    private static let maxFrames = 48
    /// Hard cap on stitched output height in pixels.
    private static let maxOutputHeightPixels = 20_000
    /// Stop after this many consecutive post-scroll frames that match the previous.
    private static let unchangedFramesToStop = 2
    /// Pixel-scroll chunk size (large single deltas are often ignored).
    private static let scrollChunkPixels: Int32 = 120
    /// Extra upward scrolls when seeking the top.
    private static let scrollToTopMaxIterations = 35

    private static var isCapturing = false
    static var isActive: Bool { isCapturing }

    struct Result {
        let image: CGImage
        /// Content rect used for the first frame (AppKit points), for delivery layout.
        let contentAppKitFrame: CGRect
        let frameCount: Int
        let appName: String?
        let windowTitle: String?
    }

    // MARK: - Entry

    /// Captures a full scrolling page of the frontmost browser window.
    /// Throws if there is no window, no AXWebArea, or capture fails.
    static func capture() async throws -> Result {
        guard !isCapturing else {
            throw CaptureError.alreadyInProgress
        }
        isCapturing = true
        defer { isCapturing = false }

        guard PermissionService.ensureAccessibility(promptIfNeeded: true) else {
            throw CaptureError.accessibilityDenied
        }

        guard let initial = try await SystemScreenshotService.resolveFrontmostWindow() else {
            throw CaptureError.noWindow
        }

        let pid = initial.window.owningApplication?.processID
            ?? FrontmostAppTracker.shared.targetPID(
                excluding: ProcessInfo.processInfo.processIdentifier
            )
        guard let pid else { throw CaptureError.noWindow }

        let bundleID = initial.window.owningApplication?.bundleIdentifier
        let appName = initial.window.owningApplication?.applicationName
        let windowTitle = initial.window.title
        let windowID = initial.window.windowID

        guard let content = BrowserContentLocator.contentBounds(
            pid: pid,
            windowAppKitFrame: initial.appKitFrame,
            windowTitle: windowTitle,
            bundleID: bundleID,
            promptIfNeeded: false
        ) else {
            throw CaptureError.noWebContent
        }

        let contentFrame = content.appKitFrame
        let savedMouse = NSEvent.mouseLocation
        defer {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                restoreMouse(savedMouse)
            }
        }

        SnapLog.info(
            .capture,
            "full page: begin content=\(SnapLog.r(contentFrame)) "
                + "title=\(windowTitle ?? "?")"
        )

        // Focus the browser page so wheel events hit the document scroller.
        try await focusPage(pid: pid, contentFrame: contentFrame)
        try Task.checkCancellation()

        // Start from the top of the document for a true full-page shot.
        try await scrollToTop(
            pid: pid,
            windowID: windowID,
            contentFrame: contentFrame,
            windowAppKitFrame: initial.appKitFrame
        )
        try Task.checkCancellation()

        var frames: [CGImage] = []
        var unchangedStreak = 0
        var lastFrame: CGImage?
        var stepPoints = contentFrame.height * scrollStepFraction

        for frameIndex in 0..<maxFrames {
            try Task.checkCancellation()
            try requireFrontmostApplication(pid: pid)

            // Re-resolve window + content each frame (resize / layout shifts).
            guard let target = try await SystemScreenshotService.window(
                id: windowID,
                preferredPID: pid
            ) else {
                SnapLog.warning(.capture, "full page: window disappeared at frame \(frameIndex)")
                break
            }

            let bounds = BrowserContentLocator.contentBounds(
                pid: pid,
                windowAppKitFrame: target.appKitFrame,
                windowTitle: target.window.title,
                bundleID: bundleID,
                promptIfNeeded: false
            )?.appKitFrame ?? contentFrame

            stepPoints = bounds.height * scrollStepFraction

            guard let strip = try await SystemScreenshotService.capturePageContentStrip(
                window: target.window,
                windowAppKitFrame: target.appKitFrame,
                contentAppKitFrame: bounds,
                // When enabled, include the pointer only in the first strip.
                showsCursor: AppSettings.shared.captureOptions.pictureIncludesCursor && frames.isEmpty
            ) else {
                SnapLog.warning(.capture, "full page: strip capture failed at \(frameIndex)")
                break
            }

            if let lastFrame, await VerticalImageStitcher.nearlyIdenticalInBackground(lastFrame, strip) {
                unchangedStreak += 1
                SnapLog.debug(
                    .capture,
                    "full page: unchanged frame \(frameIndex) streak=\(unchangedStreak)"
                )
                if unchangedStreak >= unchangedFramesToStop {
                    // Already have the bottom; don't append a duplicate.
                    break
                }
            } else {
                unchangedStreak = 0
                // The page sits at scroll-top for the first frame, so persistent
                // guides and measurements burn into it at their on-screen positions.
                // Later strips are scrolled views where screen-space
                // annotations no longer map to page content.
                if frames.isEmpty {
                    let screen = ScreenGeometry.screen(for: bounds)
                    frames.append(
                        HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
                            strip,
                            captureFrame: bounds,
                            displayFrame: screen?.frame ?? bounds,
                            displayID: screen?.displayID ?? CGMainDisplayID()
                        )
                    )
                } else {
                    frames.append(strip)
                }
                lastFrame = strip
                SnapLog.debug(
                    .capture,
                    "full page: captured frame \(frames.count) "
                        + "\(strip.width)×\(strip.height)"
                )

                let projected = frames.reduce(0) { partial, image in
                    // Rough height estimate before stitch.
                    partial + image.height
                }
                if projected >= maxOutputHeightPixels {
                    SnapLog.info(.capture, "full page: hit max output height budget")
                    break
                }
            }

            // Last allowed frame: no need to scroll further.
            if frameIndex == maxFrames - 1 { break }

            // Scroll down for the next strip.
            try requireFrontmostApplication(pid: pid)
            scrollDown(
                contentFrame: bounds,
                stepPoints: stepPoints,
                backingScale: scaleForContent(bounds)
            )
            try await Task.sleep(nanoseconds: settleNanoseconds)
        }

        guard let stitched = await VerticalImageStitcher.stitchInBackground(
            frames,
            maxHeight: maxOutputHeightPixels
        ) else {
            throw CaptureError.stitchFailed
        }

        SnapLog.info(
            .capture,
            "full page: stitched \(frames.count) frames → "
                + "\(stitched.width)×\(stitched.height)"
        )

        return Result(
            image: stitched,
            contentAppKitFrame: contentFrame,
            frameCount: frames.count,
            appName: appName,
            windowTitle: windowTitle
        )
    }

    // MARK: - Focus / scroll

    private static func focusPage(pid: pid_t, contentFrame: CGRect) async throws {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontmostPID != pid {
            guard frontmostPID == ownPID,
                  FrontmostAppTracker.shared.targetPID(excluding: ownPID) == pid,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activate(options: []) else {
                throw CaptureError.focusChanged
            }
        }
        try await Task.sleep(nanoseconds: focusNanoseconds)
        try requireFrontmostApplication(pid: pid)

        let center = CGPoint(x: contentFrame.midX, y: contentFrame.midY)
        moveMouse(toAppKit: center)
        click(atAppKit: center)
        try await Task.sleep(nanoseconds: focusNanoseconds)
        try requireFrontmostApplication(pid: pid)
    }

    private static func scrollToTop(
        pid: pid_t,
        windowID: CGWindowID,
        contentFrame: CGRect,
        windowAppKitFrame: CGRect
    ) async throws {
        try requireFrontmostApplication(pid: pid)
        moveMouse(toAppKit: CGPoint(x: contentFrame.midX, y: contentFrame.midY))

        var previous: CGImage?
        var stable = 0
        let scale = scaleForContent(contentFrame)
        let step = contentFrame.height * 0.9

        for _ in 0..<scrollToTopMaxIterations {
            try Task.checkCancellation()
            try requireFrontmostApplication(pid: pid)
            scrollVertically(
                contentFrame: contentFrame,
                deltaPoints: step,
                backingScale: scale,
                direction: .up
            )
            try await Task.sleep(nanoseconds: settleNanoseconds)

            guard let target = try? await SystemScreenshotService.window(
                id: windowID,
                preferredPID: pid
            ),
            let strip = try? await SystemScreenshotService.capturePageContentStrip(
                window: target.window,
                windowAppKitFrame: target.appKitFrame,
                contentAppKitFrame: contentFrame,
                showsCursor: false
            ) else {
                continue
            }

            if let previous, await VerticalImageStitcher.nearlyIdenticalInBackground(previous, strip) {
                stable += 1
                if stable >= 2 { break }
            } else {
                stable = 0
            }
            previous = strip
        }

        SnapLog.debug(.capture, "full page: scroll-to-top finished")
    }

    private static func requireFrontmostApplication(pid: pid_t) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw CaptureError.focusChanged
        }
    }

    private enum ScrollDirection {
        case up
        case down
    }

    private static func scrollDown(
        contentFrame: CGRect,
        stepPoints: CGFloat,
        backingScale: CGFloat
    ) {
        scrollVertically(
            contentFrame: contentFrame,
            deltaPoints: stepPoints,
            backingScale: backingScale,
            direction: .down
        )
    }

    /// Posts pixel-unit scroll wheel events at the content center.
    /// Positive `deltaPoints` is the magnitude of travel in AppKit points.
    private static func scrollVertically(
        contentFrame: CGRect,
        deltaPoints: CGFloat,
        backingScale: CGFloat,
        direction: ScrollDirection
    ) {
        let center = CGPoint(x: contentFrame.midX, y: contentFrame.midY)
        moveMouse(toAppKit: center)

        // Wheel: positive line/pixel values scroll "up" (reveal content above);
        // negative scroll "down" (reveal content below). Confirmed by CGEvent usage.
        let pixelMagnitude = max(
            1,
            Int32((deltaPoints * backingScale).rounded())
        )
        let sign: Int32 = (direction == .up) ? 1 : -1
        var remaining = pixelMagnitude

        while remaining > 0 {
            let chunk = min(scrollChunkPixels, remaining)
            let wheel = sign * chunk
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: wheel,
                wheel2: 0,
                wheel3: 0
            ) else {
                break
            }
            let quartz = quartzPoint(fromAppKit: center)
            event.setLocationIfNeeded(quartz)
            event.post(tap: .cghidEventTap)
            remaining -= chunk
        }
    }

    // MARK: - Mouse helpers

    private static func moveMouse(toAppKit point: CGPoint) {
        let quartz = quartzPoint(fromAppKit: point)
        if let move = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: quartz,
            mouseButton: .left
        ) {
            move.post(tap: .cghidEventTap)
        }
    }

    private static func click(atAppKit point: CGPoint) {
        let quartz = quartzPoint(fromAppKit: point)
        if let down = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: quartz,
            mouseButton: .left
        ) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseUp,
            mouseCursorPosition: quartz,
            mouseButton: .left
        ) {
            up.post(tap: .cghidEventTap)
        }
    }

    private static func restoreMouse(_ appKitPoint: CGPoint) {
        moveMouse(toAppKit: appKitPoint)
    }

    private static func quartzPoint(fromAppKit point: CGPoint) -> CGPoint {
        let primaryTop = NSScreen.screens.first?.frame.maxY
            ?? NSScreen.main?.frame.maxY
            ?? 0
        return CGPoint(x: point.x, y: primaryTop - point.y)
    }

    private static func scaleForContent(_ frame: CGRect) -> CGFloat {
        ScreenGeometry.screen(for: frame)?.backingScaleFactor ?? 2
    }

    // MARK: - Errors

    enum CaptureError: LocalizedError {
        case alreadyInProgress
        case accessibilityDenied
        case noWindow
        case noWebContent
        case focusChanged
        case stitchFailed

        var errorDescription: String? {
            switch self {
            case .alreadyInProgress:
                return "A full-page capture is already in progress"
            case .accessibilityDenied:
                return "Accessibility permission is required for full-page capture"
            case .noWindow:
                return "No window available to capture"
            case .noWebContent:
                return "Could not find webpage content (AXWebArea) in the frontmost window"
            case .focusChanged:
                return "Full-page capture stopped because focus moved to another app"
            case .stitchFailed:
                return "Failed to stitch page screenshots"
            }
        }
    }
}

// MARK: - CGEvent location

private extension CGEvent {
    /// Scroll events inherit the current pointer location; set it explicitly when needed.
    func setLocationIfNeeded(_ point: CGPoint) {
        location = point
    }
}
