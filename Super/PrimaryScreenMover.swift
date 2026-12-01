import AppKit
import ApplicationServices

/// Moves an app's windows onto the Mac's built-in display, for the App Wheel's Primary Screen. With
/// the lid closed there's no built-in display, so they go to the one with the menu bar instead.
nonisolated enum PrimaryScreenMover {
    /// In Accessibility's coordinates: from the top left of the menu bar's screen, with y pointing
    /// down.
    nonisolated struct Screens {
        /// Where Option-Space puts a window on the target screen.
        var maximized: CGRect
        var target: CGRect
        var all: [CGRect]
        var targetIsBuiltIn: Bool
    }

    nonisolated struct Outcome {
        /// Standard windows found on any screen, whether they needed moving or not.
        var windows = 0
        var moved = 0
        var failed = 0
    }

    private nonisolated enum Placement {
        static let attempts = 2
        static let settleTime: TimeInterval = 0.15
        static let pollInterval: TimeInterval = 0.01
        static let tolerance: CGFloat = 1
    }

    @MainActor
    static func screens() -> Screens? {
        let screens = NSScreen.screens
        guard let menuBarScreen = screens.first else { return nil }
        let builtIn = screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }
        let target = builtIn ?? menuBarScreen
        guard let maximized = WindowManagementController.maximizedFrame(on: target) else { return nil }
        func accessibilityFrame(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: menuBarScreen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        return Screens(maximized: maximized,
                       target: accessibilityFrame(target.frame),
                       all: screens.map { accessibilityFrame($0.frame) },
                       targetIsBuiltIn: builtIn != nil)
    }

    /// Moves the app's standard windows that are on other screens, leaving minimized and full
    /// screen ones alone. Accessibility calls wait on the app, so this belongs off the main thread.
    static func moveWindows(of pid: pid_t, to screens: Screens) -> Outcome {
        let application = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return Outcome() }

        var outcome = Outcome()
        var moves: [(window: AXUIElement, frame: CGRect)] = []
        for window in windows {
            var subrole: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
            guard subrole as? String == kAXStandardWindowSubrole as String,
                  !isOn(kAXMinimizedAttribute, of: window),
                  !isOn("AXFullScreen", of: window),
                  let frame = frame(of: window),
                  let source = screens.all.max(by: { overlap($0, frame) < overlap($1, frame) }),
                  overlap(source, frame) > 0 else { continue }
            outcome.windows += 1
            if source != screens.target {
                moves.append((window, placement(of: frame.size, in: screens.maximized)))
            }
        }
        guard !moves.isEmpty else { return outcome }

        // Chromium animates Accessibility moves while this is on, which leaves windows short or out
        // of place, so it's off for the move.
        let enhancedUserInterface = "AXEnhancedUserInterface" as CFString
        var enhanced: CFTypeRef?
        let restoreEnhanced = AXUIElementCopyAttributeValue(application, enhancedUserInterface, &enhanced) == .success
            && enhanced as? Bool == true
            && AXUIElementSetAttributeValue(application, enhancedUserInterface, kCFBooleanFalse) == .success
        defer {
            if restoreEnhanced { AXUIElementSetAttributeValue(application, enhancedUserInterface, kCFBooleanTrue) }
        }

        for move in moves {
            if place(move.window, at: move.frame, on: screens.target) {
                outcome.moved += 1
            } else {
                outcome.failed += 1
            }
        }
        return outcome
    }

    /// A window that fits keeps its size and goes in the middle of the screen. One too wide or too
    /// tall for it goes where Option-Space would put it.
    static func placement(of window: CGSize, in maximized: CGRect) -> CGRect {
        guard window.width <= maximized.width, window.height <= maximized.height else { return maximized }
        return CGRect(x: (maximized.midX - window.width / 2).rounded(),
                      y: (maximized.midY - window.height / 2).rounded(),
                      width: window.width, height: window.height)
    }

    /// Some apps keep their own sizes, such as terminals that snap to whole characters, so a window
    /// that lands on the screen without exactly matching still counts.
    private static func place(_ window: AXUIElement, at target: CGRect, on screen: CGRect) -> Bool {
        for _ in 0..<Placement.attempts {
            write(target, to: window)
            let deadline = Date().addingTimeInterval(Placement.settleTime)
            repeat {
                if let frame = frame(of: window), matches(frame, target) { return true }
                Thread.sleep(forTimeInterval: Placement.pollInterval)
            } while Date() < deadline
        }
        guard let frame = frame(of: window) else { return false }
        return screen.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Sized first, so a window too big for the new screen isn't pushed about as it arrives, and
    /// again after, in case arriving changed it.
    private static func write(_ frame: CGRect, to window: AXUIElement) {
        var size = frame.size
        var position = frame.origin
        guard let sizeValue = AXValueCreate(.cgSize, &size),
              let positionValue = AXValueCreate(.cgPoint, &position) else { return }
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func isOn(_ attribute: String, of element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success && value as? Bool == true
    }

    private static func overlap(_ screen: CGRect, _ window: CGRect) -> CGFloat {
        let shared = screen.intersection(window)
        return shared.isNull ? 0 : shared.width * shared.height
    }

    private static func matches(_ frame: CGRect, _ target: CGRect) -> Bool {
        abs(frame.minX - target.minX) <= Placement.tolerance && abs(frame.minY - target.minY) <= Placement.tolerance
            && abs(frame.width - target.width) <= Placement.tolerance
            && abs(frame.height - target.height) <= Placement.tolerance
    }
}
