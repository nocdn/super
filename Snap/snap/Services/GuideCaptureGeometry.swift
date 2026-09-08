//
//  GuideCaptureGeometry.swift
//  snap
//

import CoreGraphics

struct GuideCaptureSegment: Equatable {
    let start: CGPoint
    let end: CGPoint
}

nonisolated enum GuideCaptureGeometry {
    /// Returns the display-spanning line for a guide when it belongs to the
    /// captured display and crosses the captured region. Keeping the segment
    /// anchored to the full display preserves the live overlay's dash phase
    /// when only a selection or window is captured.
    static func segment(
        for guide: Guide,
        captureFrame: CGRect,
        displayFrame: CGRect,
        displayID: CGDirectDisplayID
    ) -> GuideCaptureSegment? {
        guard guide.displayID == displayID else { return nil }

        let displayFrame = displayFrame.standardized
        let visibleFrame = captureFrame.standardized.intersection(displayFrame)
        guard !visibleFrame.isNull, !visibleFrame.isEmpty else { return nil }

        switch guide.orientation {
        case .horizontal:
            guard guide.position >= visibleFrame.minY,
                  guide.position <= visibleFrame.maxY else { return nil }
            return GuideCaptureSegment(
                start: CGPoint(x: displayFrame.minX, y: guide.position),
                end: CGPoint(x: displayFrame.maxX, y: guide.position)
            )
        case .vertical:
            guard guide.position >= visibleFrame.minX,
                  guide.position <= visibleFrame.maxX else { return nil }
            return GuideCaptureSegment(
                start: CGPoint(x: guide.position, y: displayFrame.minY),
                end: CGPoint(x: guide.position, y: displayFrame.maxY)
            )
        }
    }
}
