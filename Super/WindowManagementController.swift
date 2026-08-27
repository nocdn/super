import AppKit
import ApplicationServices
import SharedUI
import Carbon

final class WindowManagementController {
    fileprivate static let padding: CGFloat = 8
    fileprivate static let topPadding: CGFloat = 3.5
    fileprivate static let bottomPadding: CGFloat = 2
    fileprivate static let sidePadding: CGFloat = 2.5

    fileprivate static let normalFloatingWidthRatio: CGFloat = 0.65
    fileprivate static let normalFloatingHeightRatio: CGFloat = 0.7
    fileprivate static let floatingTopLeftOffsetX: CGFloat = 130
    fileprivate static let floatingTopLeftOffsetY: CGFloat = 100

    private var eventHandler: EventHandlerRef?
    private var hotKeys: [WindowManagementAction: EventHotKeyRef] = [:]
    private var isEnabled = false
    private var isShortcutRecording = false

    init() {
        SuperLog.info("WindowManagementController initialized")
    }

    deinit {
        stop()
    }

    func setEnabled(_ enabled: Bool) {
        SuperLog.info("WindowManagementController.setEnabled(\(enabled))")
        isEnabled = enabled

        if enabled, !isShortcutRecording {
            start()
        } else {
            stop()
        }
    }

    func setShortcutRecordingActive(_ active: Bool) {
        guard isShortcutRecording != active else { return }
        isShortcutRecording = active

        if active {
            stop()
        } else if isEnabled {
            start()
        }
    }

    static func reservedShortcutDescription(for shortcut: SuperShortcut) -> String? {
        guard shortcut.modifiers == .option,
              let action = WindowManagementAction.allCases.first(where: {
                  $0.keyCode == shortcut.keyCode
              }) else {
            return nil
        }

        return action.shortcutDescription
    }

    private func start() {
        guard hotKeys.isEmpty else {
            SuperLog.info("window management start ignored because hotkeys are already registered")
            return
        }

        guard AXIsProcessTrusted() else {
            SuperLog.error("window management cannot start until Accessibility permission is granted")
            return
        }

        installEventHandlerIfNeeded()

        for action in WindowManagementAction.allCases {
            registerHotKey(for: action)
        }
    }

    private func stop() {
        for hotKey in hotKeys.values {
            UnregisterEventHotKey(hotKey)
        }
        hotKeys.removeAll()

        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func registerHotKey(for action: WindowManagementAction) {
        var registeredHotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(
            signature: WindowManagementAction.signature,
            id: action.rawValue
        )

        let status = RegisterEventHotKey(
            action.keyCode,
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &registeredHotKey
        )

        guard status == noErr, let registeredHotKey else {
            SuperLog.error("could not register window management shortcut; shortcut=\(action.shortcutDescription); status=\(status)")
            return
        }

        hotKeys[action] = registeredHotKey
        SuperLog.info("registered window management shortcut \(action.shortcutDescription)")
    }

    fileprivate func handleHotKeyEvent(_ event: EventRef?) -> OSStatus {
        guard let event else {
            return noErr
        }

        var eventHotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &eventHotKeyID
        )

        guard status == noErr else {
            return status
        }

        guard eventHotKeyID.signature == WindowManagementAction.signature,
              let action = WindowManagementAction(rawValue: eventHotKeyID.id)
        else {
            // Let other Super hotkey handlers (Extra brightness, Mini browser) receive this event.
            return OSStatus(eventNotHandledErr) // eventNotHandledErr is Int in Swift Carbon headers
        }

        DispatchQueue.main.async { [weak self] in
            self?.perform(action)
        }

        return noErr
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else {
            return
        }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var installedHandler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            windowManagementHotKeyEventHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &installedHandler
        )

        guard status == noErr, let installedHandler else {
            SuperLog.error("could not install window management shortcut event handler; status=\(status)")
            return
        }

        eventHandler = installedHandler
    }

    private func perform(_ action: WindowManagementAction) {
        guard isEnabled else {
            return
        }

        guard AXIsProcessTrusted() else {
            SuperLog.error("window management shortcut ignored because Accessibility permission is not granted; shortcut=\(action.shortcutDescription)")
            return
        }

        guard let target = focusedWindowTarget() else {
            SuperLog.info("window management shortcut ignored because no focused window was found; shortcut=\(action.shortcutDescription)")
            return
        }

        guard !isMinimized(target.window) else {
            SuperLog.info("window management shortcut ignored because focused window is minimized; shortcut=\(action.shortcutDescription); app=\(target.appName)")
            return
        }

        guard isAttributeSettable(target.window, kAXPositionAttribute as CFString),
              isAttributeSettable(target.window, kAXSizeAttribute as CFString)
        else {
            SuperLog.error("window management shortcut ignored because focused window does not allow AX position/size changes; shortcut=\(action.shortcutDescription); app=\(target.appName)")
            return
        }

        guard let currentFrame = frame(of: target.window) else {
            SuperLog.error("window management shortcut ignored because focused window frame could not be read; shortcut=\(action.shortcutDescription); app=\(target.appName)")
            return
        }

        let screenFrame = screenFrameIgnoringDock(containing: currentFrame)
        let targetFrame = action.frame(in: screenFrame, appName: target.appName)

        SuperLog.info("window management shortcut handling; shortcut=\(action.shortcutDescription); app=\(target.appName); currentFrame=\(Self.describe(currentFrame)); targetFrame=\(Self.describe(targetFrame)); screenFrameIgnoringDock=\(Self.describe(screenFrame))")

        _ = setFrame(targetFrame, for: target.window, reason: action.logName, appName: target.appName)
    }

    private func focusedWindowTarget() -> FocusedWindowTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            SuperLog.info("window management focused app is Super; using system-wide focused application fallback")
            return systemWideFocusedWindowTarget()
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = copyElementAttribute(appElement, kAXFocusedWindowAttribute as CFString) else {
            return systemWideFocusedWindowTarget()
        }

        return FocusedWindowTarget(
            window: window,
            appName: app.localizedName ?? "unknown"
        )
    }

    private func systemWideFocusedWindowTarget() -> FocusedWindowTarget? {
        let systemWideElement = AXUIElementCreateSystemWide()
        guard let appElement = copyElementAttribute(systemWideElement, kAXFocusedApplicationAttribute as CFString),
              let window = copyElementAttribute(appElement, kAXFocusedWindowAttribute as CFString)
        else {
            return nil
        }

        var pid: pid_t = 0
        let pidError = AXUIElementGetPid(appElement, &pid)
        guard pidError == .success else {
            SuperLog.error("window management could not read pid for system-wide focused app; error=\(pidError.rawValue)")
            return nil
        }

        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "unknown"
        return FocusedWindowTarget(window: window, appName: appName)
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &value)

        guard error == .success, let value else {
            return nil
        }

        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            SuperLog.error("window management expected AXUIElement attribute value; attribute=\(attribute); actualTypeID=\(CFGetTypeID(value))")
            return nil
        }

        return (value as! AXUIElement)
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        guard let position = cgPointAttribute(window, kAXPositionAttribute as CFString),
              let size = cgSizeAttribute(window, kAXSizeAttribute as CFString)
        else {
            return nil
        }

        return CGRect(origin: position, size: size)
    }

    private func cgPointAttribute(_ element: AXUIElement, _ attribute: CFString) -> CGPoint? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &value)

        guard error == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID()
        else {
            return nil
        }

        let axValue = (value as! AXValue)
        guard AXValueGetType(axValue) == .cgPoint else {
            return nil
        }

        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else {
            return nil
        }

        return point
    }

    private func cgSizeAttribute(_ element: AXUIElement, _ attribute: CFString) -> CGSize? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &value)

        guard error == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID()
        else {
            return nil
        }

        let axValue = (value as! AXValue)
        guard AXValueGetType(axValue) == .cgSize else {
            return nil
        }

        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else {
            return nil
        }

        return size
    }

    private func isMinimized(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value)

        guard error == .success, let value else {
            return false
        }

        return (value as? Bool) ?? false
    }

    private func isAttributeSettable(_ element: AXUIElement, _ attribute: CFString) -> Bool {
        var settable = DarwinBoolean(false)
        let error = AXUIElementIsAttributeSettable(element, attribute, &settable)

        guard error == .success else {
            SuperLog.error("window management could not check whether attribute is settable; attribute=\(attribute); error=\(error.rawValue)")
            return false
        }

        return settable.boolValue
    }

    private func setFrame(_ frame: CGRect, for window: AXUIElement, reason: String, appName: String) -> Bool {
        var size = frame.size
        var position = frame.origin

        guard let sizeValue = AXValueCreate(.cgSize, &size),
              let positionValue = AXValueCreate(.cgPoint, &position)
        else {
            SuperLog.error("window management could not create AX frame values; reason=\(reason); app=\(appName); frame=\(Self.describe(frame))")
            return false
        }

        let initialSizeError = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        let positionError = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        // macOS constrains a size write to the window's current screen position.
        // Reapply it after moving so the complete target frame fits on the first action.
        let finalSizeError = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)

        guard initialSizeError == .success,
              positionError == .success,
              finalSizeError == .success
        else {
            SuperLog.error("window management could not set focused window frame; reason=\(reason); app=\(appName); targetFrame=\(Self.describe(frame)); initialSizeError=\(initialSizeError.rawValue); positionError=\(positionError.rawValue); finalSizeError=\(finalSizeError.rawValue)")
            return false
        }

        let resultingFrame = self.frame(of: window)
        let resultingFrameDescription: String
        if let resultingFrame {
            resultingFrameDescription = Self.describe(resultingFrame)
        } else {
            resultingFrameDescription = "unreadable"
        }

        SuperLog.info("window management applied frame; reason=\(reason); app=\(appName); requestedFrame=\(Self.describe(frame)); resultingFrame=\(resultingFrameDescription)")
        return true
    }

    private func screenFrameIgnoringDock(containing frame: CGRect) -> CGRect {
        let screens = screenLayouts()
        let center = CGPoint(x: frame.midX, y: frame.midY)

        if let containingScreen = screens.first(where: { $0.frame.contains(center) }) {
            return containingScreen.frameIgnoringDock
        }

        return screens.max { lhs, rhs in
            lhs.frame.intersection(frame).area < rhs.frame.intersection(frame).area
        }?.frameIgnoringDock ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func screenLayouts() -> [ScreenLayout] {
        let screens = NSScreen.screens
        let referenceMaxY = screens.first(where: { $0.frame.origin == .zero })?.frame.maxY
            ?? screens.first?.frame.maxY
            ?? 0

        return screens.map { screen in
            let frame = Self.convertToAccessibilityCoordinates(screen.frame, referenceMaxY: referenceMaxY)
            let visibleFrame = Self.convertToAccessibilityCoordinates(screen.visibleFrame, referenceMaxY: referenceMaxY)
            let menuBarInset = max(0, visibleFrame.minY - frame.minY)
            let frameIgnoringDock = CGRect(
                x: frame.minX,
                y: frame.minY + menuBarInset,
                width: frame.width,
                height: max(1, frame.height - menuBarInset)
            )

            return ScreenLayout(frame: frame, frameIgnoringDock: frameIgnoringDock)
        }
    }

    private static func convertToAccessibilityCoordinates(_ rect: NSRect, referenceMaxY: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: referenceMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    fileprivate static func clamp(_ value: CGFloat, minValue: CGFloat, maxValue: CGFloat) -> CGFloat {
        max(minValue, min(value, maxValue))
    }

    private static func describe(_ frame: CGRect) -> String {
        String(
            format: "x=%.1f,y=%.1f,w=%.1f,h=%.1f",
            frame.minX,
            frame.minY,
            frame.width,
            frame.height
        )
    }

    fileprivate static func fourCharCode(_ value: String) -> OSType {
        value.utf8.reduce(0) { result, byte in
            (result << 8) + OSType(byte)
        }
    }
}

private struct FocusedWindowTarget {
    let window: AXUIElement
    let appName: String
}

private struct ScreenLayout {
    let frame: CGRect
    let frameIgnoringDock: CGRect
}

private enum WindowManagementAction: UInt32, CaseIterable {
    static let signature = WindowManagementController.fourCharCode("SWMG")

    case leftHalf = 1
    case rightHalf
    case topHalf
    case bottomHalf
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case maximize
    case floating

    var keyCode: UInt32 {
        switch self {
        case .leftHalf:
            return UInt32(kVK_ANSI_H)
        case .rightHalf:
            return UInt32(kVK_ANSI_L)
        case .topHalf:
            return UInt32(kVK_ANSI_K)
        case .bottomHalf:
            return UInt32(kVK_ANSI_J)
        case .topLeft:
            return UInt32(kVK_ANSI_U)
        case .topRight:
            return UInt32(kVK_ANSI_O)
        case .bottomLeft:
            return UInt32(kVK_ANSI_N)
        case .bottomRight:
            return UInt32(kVK_ANSI_Comma)
        case .maximize:
            return UInt32(kVK_Space)
        case .floating:
            return UInt32(kVK_ANSI_G)
        }
    }

    var shortcutDescription: String {
        switch self {
        case .leftHalf:
            return "Option-H"
        case .rightHalf:
            return "Option-L"
        case .topHalf:
            return "Option-K"
        case .bottomHalf:
            return "Option-J"
        case .topLeft:
            return "Option-U"
        case .topRight:
            return "Option-O"
        case .bottomLeft:
            return "Option-N"
        case .bottomRight:
            return "Option-Comma"
        case .maximize:
            return "Option-Space"
        case .floating:
            return "Option-G"
        }
    }

    var logName: String {
        switch self {
        case .leftHalf:
            return "left half"
        case .rightHalf:
            return "right half"
        case .topHalf:
            return "top half"
        case .bottomHalf:
            return "bottom half"
        case .topLeft:
            return "top left"
        case .topRight:
            return "top right"
        case .bottomLeft:
            return "bottom left"
        case .bottomRight:
            return "bottom right"
        case .maximize:
            return "maximize"
        case .floating:
            return "floating"
        }
    }

    func frame(in screenFrame: CGRect, appName: String) -> CGRect {
        switch self {
        case .leftHalf:
            return moveFrame(
                in: screenFrame,
                xRatio: 0,
                yRatio: 0,
                widthRatio: 0.5,
                heightRatio: 1
            )
        case .rightHalf:
            return moveFrame(
                in: screenFrame,
                xRatio: 0.5,
                yRatio: 0,
                widthRatio: 0.5,
                heightRatio: 1
            )
        case .topHalf:
            return moveFrame(
                in: screenFrame,
                xRatio: 0,
                yRatio: 0,
                widthRatio: 1,
                heightRatio: 0.5
            )
        case .bottomHalf:
            return moveFrame(
                in: screenFrame,
                xRatio: 0,
                yRatio: 0.5,
                widthRatio: 1,
                heightRatio: 0.5
            )
        case .topLeft:
            return moveFrame(
                in: screenFrame,
                xRatio: 0,
                yRatio: 0,
                widthRatio: 0.5,
                heightRatio: 0.5
            )
        case .topRight:
            return moveFrame(
                in: screenFrame,
                xRatio: 0.5,
                yRatio: 0,
                widthRatio: 0.5,
                heightRatio: 0.5
            )
        case .bottomLeft:
            return moveFrame(
                in: screenFrame,
                xRatio: 0,
                yRatio: 0.5,
                widthRatio: 0.5,
                heightRatio: 0.5
            )
        case .bottomRight:
            return moveFrame(
                in: screenFrame,
                xRatio: 0.5,
                yRatio: 0.5,
                widthRatio: 0.5,
                heightRatio: 0.5
            )
        case .maximize:
            return maximizeFrame(in: screenFrame)
        case .floating:
            return floatingFrame(in: screenFrame, appName: appName)
        }
    }

    private func moveFrame(
        in max: CGRect,
        xRatio: CGFloat,
        yRatio: CGFloat,
        widthRatio: CGFloat,
        heightRatio: CGFloat
    ) -> CGRect {
        var frame = CGRect(
            x: max.minX + (max.width * xRatio),
            y: max.minY + (max.height * yRatio),
            width: max.width * widthRatio,
            height: max.height * heightRatio
        )

        if xRatio == 0 {
            frame.origin.x += WindowManagementController.padding
            frame.size.width -= WindowManagementController.padding + WindowManagementController.sidePadding
        } else if xRatio == 0.5 {
            frame.origin.x += WindowManagementController.sidePadding
            frame.size.width -= WindowManagementController.padding + WindowManagementController.sidePadding
        }

        if yRatio == 0 {
            frame.origin.y += WindowManagementController.topPadding
            frame.size.height -= WindowManagementController.topPadding + WindowManagementController.bottomPadding
        } else if yRatio == 0.5 {
            frame.size.height -= WindowManagementController.bottomPadding
        }

        return frame
    }

    private func maximizeFrame(in max: CGRect) -> CGRect {
        CGRect(
            x: max.minX + WindowManagementController.padding,
            y: max.minY + WindowManagementController.topPadding,
            width: max.width - WindowManagementController.padding * 2,
            height: max.height - WindowManagementController.topPadding - WindowManagementController.bottomPadding
        )
    }

    private func floatingFrame(in max: CGRect, appName: String) -> CGRect {
        let ratios = floatingRatios(appName: appName)
        let width = max.width * ratios.widthRatio
        let height = max.height * ratios.heightRatio
        let normalWidth = max.width * WindowManagementController.normalFloatingWidthRatio
        let normalHeight = max.height * WindowManagementController.normalFloatingHeightRatio
        let extraOffsetX = (normalWidth - width) / 0.25
        let extraOffsetY = (normalHeight - height) / 0.67
        let x = WindowManagementController.clamp(
            max.minX + WindowManagementController.floatingTopLeftOffsetX + extraOffsetX,
            minValue: max.minX + WindowManagementController.padding,
            maxValue: max.maxX - width - WindowManagementController.padding
        )
        let y = WindowManagementController.clamp(
            max.minY + WindowManagementController.floatingTopLeftOffsetY + extraOffsetY,
            minValue: max.minY + WindowManagementController.topPadding,
            maxValue: max.maxY - height - WindowManagementController.bottomPadding
        )

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func floatingRatios(appName: String) -> (widthRatio: CGFloat, heightRatio: CGFloat) {
        if appName == "Finder" {
            return (widthRatio: 0.6, heightRatio: 0.55)
        }

        return (
            widthRatio: WindowManagementController.normalFloatingWidthRatio,
            heightRatio: WindowManagementController.normalFloatingHeightRatio
        )
    }
}

private extension CGRect {
    var area: CGFloat {
        guard !isNull, !isEmpty else {
            return 0
        }

        return width * height
    }
}

private let windowManagementHotKeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let userData else {
        return noErr
    }

    let controller = Unmanaged<WindowManagementController>
        .fromOpaque(userData)
        .takeUnretainedValue()

    return controller.handleHotKeyEvent(event)
}
