//
//  ScreenGeometry.swift
//  snap
//

import AppKit
import CoreGraphics

struct DisplayCaptureTarget: Equatable, Sendable {
    let frame: CGRect
    let scale: CGFloat
    let displayID: CGDirectDisplayID

    @MainActor
    static func containing(_ point: CGPoint) -> DisplayCaptureTarget? {
        ScreenGeometry.screen(containing: point).map {
            DisplayCaptureTarget(frame: $0.frame, scale: $0.backingScaleFactor, displayID: $0.displayID)
        }
    }

    @MainActor
    static func exactlyContaining(_ point: CGPoint) -> DisplayCaptureTarget? {
        ScreenGeometry.screenExactly(containing: point).map {
            DisplayCaptureTarget(
                frame: $0.frame,
                scale: $0.backingScaleFactor,
                displayID: $0.displayID
            )
        }
    }
}

@MainActor
enum ScreenGeometry {
    static func screenExactly(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) })
    }

    static func screen(containing point: CGPoint) -> NSScreen? {
        screenExactly(containing: point) ?? NSScreen.main
    }

    static func screen(for rect: CGRect, preferred: NSScreen? = nil) -> NSScreen? {
        if let preferred { return preferred }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        return NSScreen.screens.max {
            intersectionArea($0.frame, rect) < intersectionArea($1.frame, rect)
        } ?? NSScreen.main
    }

    static func screen(displayID: CGDirectDisplayID, intersecting rect: CGRect? = nil) -> NSScreen? {
        NSScreen.screens.first(where: { $0.displayID == displayID })
            ?? rect.flatMap { screen(for: $0) }
            ?? NSScreen.main
    }

    static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        return intersection.width * intersection.height
    }

    static func quartzSourceRect(for appKitRect: CGRect, on screen: NSScreen) -> CGRect {
        CGRect(
            x: appKitRect.minX - screen.frame.minX,
            y: screen.frame.maxY - appKitRect.maxY,
            width: appKitRect.width,
            height: appKitRect.height
        ).integral
    }

    static func appKitRect(fromQuartz rect: CGRect) -> CGRect {
        let primaryScreenTop = NSScreen.screens.first?.frame.maxY
            ?? NSScreen.main?.frame.maxY
            ?? 0
        return CGRect(x: rect.minX, y: primaryScreenTop - rect.maxY, width: rect.width, height: rect.height)
    }

    static func previewFrame(aspectRatio: CGFloat, on screen: NSScreen) -> CGRect {
        let availableFrame = screen.visibleFrame
        let width = min(
            ScreenshotFeedbackStyle.maximumWidth,
            max(ScreenshotFeedbackStyle.minimumWidth, screen.frame.width * ScreenshotFeedbackStyle.relativeWidth)
        )
        let maximumHeight = min(
            ScreenshotFeedbackStyle.maximumHeight,
            availableFrame.height * ScreenshotFeedbackStyle.maximumRelativeHeight
        )
        let ratio = max(0.001, aspectRatio)
        var previewWidth = width
        var previewHeight = width / ratio
        if previewHeight > maximumHeight {
            previewHeight = maximumHeight
            previewWidth = previewHeight * ratio
        }
        return CGRect(
            x: availableFrame.maxX - previewWidth - ScreenshotFeedbackStyle.edgeInset,
            y: availableFrame.minY + ScreenshotFeedbackStyle.edgeInset,
            width: previewWidth,
            height: previewHeight
        ).integral
    }

    /// The range of legal preview origins on a display. The rectangle's
    /// minimum and maximum coordinates are origin values, rather than the
    /// bounds of the preview itself.
    static func previewOriginBounds(for size: CGSize, on screen: NSScreen) -> CGRect {
        let availableFrame = screen.visibleFrame.insetBy(
            dx: ScreenshotFeedbackStyle.edgeInset,
            dy: ScreenshotFeedbackStyle.edgeInset
        )
        let maximumX = max(availableFrame.minX, availableFrame.maxX - size.width)
        let maximumY = max(availableFrame.minY, availableFrame.maxY - size.height)
        return CGRect(
            x: availableFrame.minX,
            y: availableFrame.minY,
            width: maximumX - availableFrame.minX,
            height: maximumY - availableFrame.minY
        )
    }

    static func previewCornerFrames(for size: CGSize, on screen: NSScreen) -> [CGRect] {
        let origins = previewOriginBounds(for: size, on: screen)
        return [
            CGPoint(x: origins.minX, y: origins.minY),
            CGPoint(x: origins.maxX, y: origins.minY),
            CGPoint(x: origins.minX, y: origins.maxY),
            CGPoint(x: origins.maxX, y: origins.maxY),
        ].map { CGRect(origin: $0, size: size) }
    }

    static func previewCornerFrame(
        for size: CGSize,
        projectedCenter: CGPoint,
        on screen: NSScreen
    ) -> CGRect {
        previewCornerFrames(for: size, on: screen).min { lhs, rhs in
            let lhsDistance = hypot(lhs.midX - projectedCenter.x, lhs.midY - projectedCenter.y)
            let rhsDistance = hypot(rhs.midX - projectedCenter.x, rhs.midY - projectedCenter.y)
            return lhsDistance < rhsDistance
        } ?? previewFrame(aspectRatio: size.width / max(1, size.height), on: screen)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? CGMainDisplayID()
    }
}
