import AppKit

// The native editor tests don't initialize app preferences or render chrome.
enum ScreenshotFeedbackStyle {
    static let previewControlFadeDuration = 0.1
}

enum MeasurementPillLayout {
    static let labelColor = NSColor.labelColor
}

enum PillChrome {
    static func drawPreviewChrome(in bounds: CGRect) {}
}
