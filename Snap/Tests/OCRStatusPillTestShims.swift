import AppKit

enum OverlayWindowPolicy {
    case passive
}

@MainActor
enum WindowConfiguration {
    static func apply(_ policy: OverlayWindowPolicy, to window: NSWindow) {
        _ = (policy, window)
    }
}

@MainActor
final class CaptureExclusionRegistry {
    static let shared = CaptureExclusionRegistry()
    func capturePreferencesDidChange() {}
}

@MainActor
final class ScreenshotPreviewController {
    static let shared = ScreenshotPreviewController()
    func previewShadowPreferenceDidChange() {}
}

enum ScreenshotFeedbackStyle {
    static let chromeShadowOpacity: Float = 0.10
    static let chromeShadowRadius: CGFloat = 2
    static let chromeShadowOffset = CGSize.zero
}
