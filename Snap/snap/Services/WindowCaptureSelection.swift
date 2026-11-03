//
//  WindowCaptureSelection.swift
//  snap
//

import CoreGraphics
import Foundation

struct WindowCaptureCandidate: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let cgLayer: Int
    let shareableOwnerPID: pid_t?
    let shareableLayer: Int
    let alpha: CGFloat
    let cgFrame: CGRect
    let shareableFrame: CGRect
    let isOnScreen: Bool
    let isActive: Bool
    let hasTitle: Bool
    let zOrder: Int
}

enum WindowCaptureSelection {
    static func select(
        targetPID: pid_t,
        candidates: [WindowCaptureCandidate],
        focusedWindowFrame: CGRect?,
        displayFrames: [CGRect]
    ) -> WindowCaptureCandidate? {
        candidates
            .filter {
                isEligible($0, targetPID: targetPID, displayFrames: displayFrames)
            }
            .min {
                isPreferred($0, over: $1, focusedWindowFrame: focusedWindowFrame)
            }
    }

    private static func isEligible(
        _ candidate: WindowCaptureCandidate,
        targetPID: pid_t,
        displayFrames: [CGRect]
    ) -> Bool {
        guard candidate.ownerPID == targetPID,
              candidate.shareableOwnerPID == targetPID,
              candidate.cgLayer == 0,
              candidate.shareableLayer == 0,
              candidate.alpha > 0.01,
              candidate.isOnScreen,
              isValidWindowFrame(candidate.cgFrame),
              isValidWindowFrame(candidate.shareableFrame),
              framesRoughlyMatch(candidate.cgFrame, candidate.shareableFrame),
              displayFrames.contains(where: { $0.intersects(candidate.shareableFrame) }) else {
            return false
        }

        let desktopBounds = displayFrames.reduce(CGRect.null) { $0.union($1) }
        guard !desktopBounds.isNull else { return false }

        // Real windows can sit partly off-screen, but a surface larger than two
        // complete desktops is almost certainly browser or compositor chrome.
        return candidate.shareableFrame.width <= desktopBounds.width * 2
            && candidate.shareableFrame.height <= desktopBounds.height * 2
    }

    private static func isPreferred(
        _ lhs: WindowCaptureCandidate,
        over rhs: WindowCaptureCandidate,
        focusedWindowFrame: CGRect?
    ) -> Bool {
        let lhsIsFocused = focusedWindowFrame.map {
            framesRoughlyMatch(lhs.shareableFrame, $0)
        } ?? false
        let rhsIsFocused = focusedWindowFrame.map {
            framesRoughlyMatch(rhs.shareableFrame, $0)
        } ?? false
        if lhsIsFocused != rhsIsFocused { return lhsIsFocused }
        if lhs.zOrder != rhs.zOrder { return lhs.zOrder < rhs.zOrder }
        if lhs.isActive != rhs.isActive { return lhs.isActive }
        if lhs.hasTitle != rhs.hasTitle { return lhs.hasTitle }
        return lhs.windowID < rhs.windowID
    }

    private static func isValidWindowFrame(_ frame: CGRect) -> Bool {
        frame.minX.isFinite
            && frame.minY.isFinite
            && frame.width.isFinite
            && frame.height.isFinite
            && frame.width >= 40
            && frame.height >= 40
    }

    private static func framesRoughlyMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        let originTolerance = max(24, max(lhs.width, rhs.width) * 0.02)
        let widthTolerance = max(48, max(lhs.width, rhs.width) * 0.05)
        let heightTolerance = max(48, max(lhs.height, rhs.height) * 0.05)
        return abs(lhs.minX - rhs.minX) <= originTolerance
            && abs(lhs.minY - rhs.minY) <= originTolerance
            && abs(lhs.width - rhs.width) <= widthTolerance
            && abs(lhs.height - rhs.height) <= heightTolerance
    }
}

enum WindowCaptureGeometry {
    /// A window filter can retain a Retina scale on a non-Retina DisplayLink
    /// display. Size the image for the display actually hosting the window.
    static func outputScale(displayScale: CGFloat?, filterScale: CGFloat) -> CGFloat {
        max(1, displayScale ?? filterScale)
    }

    static func hasExpectedImageSize(
        actualWidth: Int,
        actualHeight: Int,
        expectedWidth: Int,
        expectedHeight: Int
    ) -> Bool {
        abs(actualWidth - expectedWidth) <= 2
            && abs(actualHeight - expectedHeight) <= 2
    }
}
