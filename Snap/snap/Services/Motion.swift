//
//  Motion.swift
//  snap
//

import AppKit
import Combine
import Foundation
import QuartzCore

/// Persisted debug preferences exposed by General settings.
@MainActor
final class MotionSettings: ObservableObject {
    static let shared = MotionSettings()

    static let debugSlowdownFactor: CFTimeInterval = 5
    private static let debugModeDefaultsKey = "snap.debug.enabled"
    private static let slowAnimationsDefaultsKey = "snap.debug.slowAnimations"
    private static let previewCaptureDefaultsKey = "snap.debug.show-previews-in-future-captures"
    private static let hidePreviewShadowDefaultsKey = "snap.debug.hide-preview-shadow"
    private static let meetingCapturesDefaultsKey = "snap.debug.show-app-in-meeting-captures"

    @Published var isDebugModeEnabled: Bool {
        didSet {
            defaults.set(isDebugModeEnabled, forKey: Self.debugModeDefaultsKey)
            CaptureExclusionRegistry.shared.capturePreferencesDidChange()
            ScreenshotPreviewController.shared.previewShadowPreferenceDidChange()
        }
    }

    @Published var slowAnimationsEnabled: Bool {
        didSet {
            defaults.set(slowAnimationsEnabled, forKey: Self.slowAnimationsDefaultsKey)
        }
    }

    @Published var showPreviewsInFutureCaptures: Bool {
        didSet {
            defaults.set(showPreviewsInFutureCaptures, forKey: Self.previewCaptureDefaultsKey)
            CaptureExclusionRegistry.shared.capturePreferencesDidChange()
        }
    }

    @Published var hidePreviewShadow: Bool {
        didSet {
            defaults.set(hidePreviewShadow, forKey: Self.hidePreviewShadowDefaultsKey)
            ScreenshotPreviewController.shared.previewShadowPreferenceDidChange()
        }
    }

    @Published var showAppInMeetingCaptures: Bool {
        didSet {
            defaults.set(showAppInMeetingCaptures, forKey: Self.meetingCapturesDefaultsKey)
            CaptureExclusionRegistry.shared.capturePreferencesDidChange()
        }
    }

    var capturesPreviewVisuals: Bool {
        isDebugModeEnabled && showPreviewsInFutureCaptures
    }

    /// Lets other apps' screen sharing see Snap's overlays. Snap's own
    /// captures still leave them out by window ID.
    var exposesWindowsToScreenSharing: Bool {
        isDebugModeEnabled && showAppInMeetingCaptures
    }

    var hidesPreviewShadows: Bool {
        isDebugModeEnabled && hidePreviewShadow
    }

    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let hadStoredDebugMode = defaults.object(forKey: Self.debugModeDefaultsKey) != nil
        let hadLegacyDebugMode = defaults.object(forKey: Self.slowAnimationsDefaultsKey) != nil
        let legacyDebugMode = defaults.bool(forKey: Self.slowAnimationsDefaultsKey)
        isDebugModeEnabled = hadStoredDebugMode
            ? defaults.bool(forKey: Self.debugModeDefaultsKey)
            : hadLegacyDebugMode && legacyDebugMode
        slowAnimationsEnabled = legacyDebugMode
        showPreviewsInFutureCaptures = defaults.bool(forKey: Self.previewCaptureDefaultsKey)
        hidePreviewShadow = defaults.bool(forKey: Self.hidePreviewShadowDefaultsKey)
        showAppInMeetingCaptures = defaults.bool(forKey: Self.meetingCapturesDefaultsKey)
        if !hadStoredDebugMode, hadLegacyDebugMode {
            defaults.set(isDebugModeEnabled, forKey: Self.debugModeDefaultsKey)
        }
    }
}

/// The one place where the app's animation clock is scaled.
@MainActor
enum Motion {
    static var speedMultiplier: CFTimeInterval {
        MotionSettings.shared.isDebugModeEnabled
            && MotionSettings.shared.slowAnimationsEnabled
            ? MotionSettings.debugSlowdownFactor
            : 1
    }

    static func duration(_ standardDuration: CFTimeInterval) -> CFTimeInterval {
        standardDuration * speedMultiplier
    }
}

/// Standard-duration values stay readable here; callers receive scaled values.
@MainActor
enum MotionSpec {
    static var chromeFade: CFTimeInterval { Motion.duration(0.10) }
    static var rayCapToggle: CFTimeInterval { Motion.duration(0.06) }
    static var selectionSnap: CFTimeInterval { Motion.duration(0.15) }
    static var textRecognitionSelectionFade: CFTimeInterval { Motion.duration(0.10) }
    static var ocrFadeIn: CFTimeInterval { Motion.duration(0.12) }
    static var ocrFadeOut: CFTimeInterval { Motion.duration(0.16) }
    static var ocrLoadingFadeIn: CFTimeInterval { Motion.duration(0.10) }
    static var ocrLoadingFadeOut: CFTimeInterval { Motion.duration(0.13) }
    static var ocrStatusTransition: CFTimeInterval { Motion.duration(0.18) }
    static var cursorAttachmentFollowResponse: CFTimeInterval { Motion.duration(0.075) }
    static var screenshotFlashLeadIn: CFTimeInterval { Motion.duration(0.035) }
    static var screenshotTransition: CFTimeInterval { Motion.duration(0.85) }
    static var screenshotFade: CFTimeInterval { Motion.duration(0.20) }
    static var previewFileDragMorph: CFTimeInterval { Motion.duration(0.35) }
    static var previewFileDragRestore: CFTimeInterval { Motion.duration(0.20) }
    static var previewFileDragDropFade: CFTimeInterval { Motion.duration(0.14) }
    static var previewChromeFade: CFTimeInterval { Motion.duration(0.20) }
    static var previewControlFade: CFTimeInterval { Motion.duration(0.10) }
    static var previewControlDismiss: CFTimeInterval { Motion.duration(0.10) }
    static var videoReveal: CFTimeInterval { Motion.duration(0.08) }
    static var videoPlaybackIcon: CFTimeInterval { Motion.duration(0.30) }
    /// A placed measurement's snowflake springing in as it's frozen, and
    /// out (the pill settling back with the same small bounce) as it's let go.
    static var heldFreeze: CFTimeInterval { Motion.duration(0.2) }
}

enum DisplayAnimationCurve {
    case easeIn
    case easeOut
    case easeInOut

    func transform(_ value: CGFloat) -> CGFloat {
        switch self {
        case .easeIn:
            return value * value * value
        case .easeOut:
            return 1 - pow(1 - value, 3)
        case .easeInOut:
            if value < 0.5 { return 4 * value * value * value }
            let q = -2 * value + 2
            return 1 - q * q * q / 2
        }
    }

    /// Core Animation equivalent for compositor-driven transitions. The
    /// `easeIn` and `easeOut` cases preserve the same cubic transforms as
    /// display-link animations by making Bezier x advance linearly.
    func mediaTimingFunction() -> CAMediaTimingFunction {
        switch self {
        case .easeIn:
            return CAMediaTimingFunction(
                controlPoints: 1.0 / 3.0,
                0,
                2.0 / 3.0,
                0
            )
        case .easeOut:
            return CAMediaTimingFunction(
                controlPoints: 1.0 / 3.0,
                1,
                2.0 / 3.0,
                1
            )
        case .easeInOut:
            return CAMediaTimingFunction(name: .easeInEaseOut)
        }
    }
}

struct CubicBezierDisplayCurve {
    let firstControlPoint: CGPoint
    let secondControlPoint: CGPoint

    func transform(_ value: CGFloat) -> CGFloat {
        let value = min(1, max(0, value))
        var lower: CGFloat = 0
        var upper: CGFloat = 1
        var parameter = value

        // Timing functions advance along x, so invert x(t) before sampling y(t).
        for _ in 0..<12 {
            let x = component(
                at: parameter,
                firstControl: firstControlPoint.x,
                secondControl: secondControlPoint.x
            )
            if abs(x - value) < 0.0001 { break }
            if x < value {
                lower = parameter
            } else {
                upper = parameter
            }
            parameter = (lower + upper) / 2
        }

        return component(
            at: parameter,
            firstControl: firstControlPoint.y,
            secondControl: secondControlPoint.y
        )
    }

    func mediaTimingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(
            controlPoints: Float(firstControlPoint.x),
            Float(firstControlPoint.y),
            Float(secondControlPoint.x),
            Float(secondControlPoint.y)
        )
    }

    private func component(
        at parameter: CGFloat,
        firstControl: CGFloat,
        secondControl: CGFloat
    ) -> CGFloat {
        let inverse = 1 - parameter
        return 3 * inverse * inverse * parameter * firstControl
            + 3 * inverse * parameter * parameter * secondControl
            + parameter * parameter * parameter
    }
}

struct ScalarDisplayAnimation {
    let source: CGFloat
    let destination: CGFloat
    let startedAt: CFTimeInterval
    let duration: CFTimeInterval
    let curve: DisplayAnimationCurve

    func sample(at timestamp: CFTimeInterval) -> (value: CGFloat, finished: Bool) {
        let raw = min(1, max(0, (timestamp - startedAt) / duration))
        let progress = curve.transform(CGFloat(raw))
        return (source + (destination - source) * progress, raw >= 1)
    }
}

/// A spring on the display clock, moving as
/// `CASpringAnimation(perceptualDuration:bounce:)` would: quick, with a
/// small overshoot for a `bounce` like the bars' 0.32.
struct SpringDisplayAnimation {
    let source: CGFloat
    let destination: CGFloat
    let startedAt: CFTimeInterval
    let perceptualDuration: CFTimeInterval
    let bounce: CGFloat

    func sample(at timestamp: CFTimeInterval) -> (value: CGFloat, finished: Bool) {
        let time = CGFloat(max(0, timestamp - startedAt))
        // Settled to well under a thousandth by then.
        guard time < CGFloat(perceptualDuration) * 1.6 else { return (destination, true) }
        let omega = 2 * .pi / CGFloat(perceptualDuration)
        let damping = min(0.999, max(0.05, 1 - bounce))
        let dampedOmega = omega * sqrt(1 - damping * damping)
        let decay = exp(-damping * omega * time)
        let progress = 1 - decay * (cos(dampedOmega * time) + damping * omega / dampedOmega * sin(dampedOmega * time))
        return (source + (destination - source) * progress, false)
    }
}

/// One transition for live and placed T-caps, including interrupted toggles.
@MainActor
enum RayCapMotion {
    static func retarget(
        _ animation: inout ScalarDisplayAnimation?,
        visibility: inout CGFloat,
        to target: CGFloat,
        at timestamp: CFTimeInterval = CACurrentMediaTime(),
        reduceMotion: Bool? = nil
    ) {
        let initial = animation?.sample(at: timestamp).value ?? visibility
        if (reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            || abs(initial - target) <= 0.001 {
            visibility = target
            animation = nil
            return
        }
        guard animation?.destination != target else { return }
        visibility = initial
        animation = ScalarDisplayAnimation(
            source: initial,
            destination: target,
            startedAt: timestamp,
            duration: MotionSpec.rayCapToggle,
            curve: target > initial ? .easeOut : .easeIn
        )
    }

    @discardableResult
    static func advance(
        _ animation: inout ScalarDisplayAnimation?,
        visibility: inout CGFloat,
        at timestamp: CFTimeInterval
    ) -> Bool {
        guard let current = animation else { return false }
        let sample = current.sample(at: timestamp)
        visibility = sample.value
        if sample.finished {
            visibility = current.destination
            animation = nil
        }
        return true
    }
}

struct RectDisplayAnimation {
    let source: CGRect
    let destination: CGRect
    let startedAt: CFTimeInterval
    let duration: CFTimeInterval

    func sample(at timestamp: CFTimeInterval) -> (rect: CGRect, finished: Bool) {
        let raw = min(1, max(0, (timestamp - startedAt) / duration))
        let progress = DisplayAnimationCurve.easeInOut.transform(CGFloat(raw))
        func interpolate(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            start + (end - start) * progress
        }
        return (
            CGRect(
                x: interpolate(source.minX, destination.minX),
                y: interpolate(source.minY, destination.minY),
                width: interpolate(source.width, destination.width),
                height: interpolate(source.height, destination.height)
            ),
            raw >= 1
        )
    }
}

@MainActor
enum DisplayLinkSetup {
    static func install(_ link: CADisplayLink) {
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
    }
}
