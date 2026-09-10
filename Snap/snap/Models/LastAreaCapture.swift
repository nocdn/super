import AppKit
import CoreGraphics
import SharedUI

nonisolated struct LastAreaCapture: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let displayLocalRect: CGRect

    static func remembered(
        globalRect: CGRect,
        displayFrame: CGRect,
        displayID: CGDirectDisplayID
    ) -> Self? {
        let rect = globalRect.standardized
        let display = displayFrame.standardized
        guard rect.isFiniteCaptureRect,
              display.isFiniteCaptureRect,
              rect.width >= 2,
              rect.height >= 2,
              display.contains(rect) else { return nil }
        return Self(
            displayID: displayID,
            displayLocalRect: rect.offsetBy(dx: -display.minX, dy: -display.minY)
        )
    }

    func globalRect(on displayFrame: CGRect) -> CGRect? {
        let display = displayFrame.standardized
        guard display.isFiniteCaptureRect,
              displayLocalRect.isFiniteCaptureRect,
              displayLocalRect.width >= 2,
              displayLocalRect.height >= 2 else { return nil }
        let localBounds = CGRect(origin: .zero, size: display.size)
        guard localBounds.contains(displayLocalRect) else { return nil }
        return displayLocalRect.offsetBy(dx: display.minX, dy: display.minY)
    }
}

extension SharedShortcut {
    /// The Area Capture shortcut plus Option repeats the most recent area.
    var areaRecaptureVariant: SharedShortcut? {
        guard !modifiers.contains(.option) else { return nil }
        return SharedShortcut(
            keyCode: keyCode,
            modifiers: modifiers.union(.option),
            keyLabel: keyLabel
        )
    }
}

private extension CGRect {
    nonisolated var isFiniteCaptureRect: Bool {
        minX.isFinite && minY.isFinite && width.isFinite && height.isFinite
            && width > 0 && height > 0
    }
}
