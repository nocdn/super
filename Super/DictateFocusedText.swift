import AppKit
import Foundation

/// Main-actor-safe wrappers around SuperLog for Dictate's background code:
/// every diagnostic hops to the main actor so file writes stay serialized.
nonisolated enum DictateLog {
    static func info(_ message: String) {
        Task { @MainActor in SuperLog.info(message) }
    }

    static func warning(_ message: String) {
        Task { @MainActor in SuperLog.warning(message) }
    }

    static func error(_ message: String) {
        Task { @MainActor in SuperLog.error(message) }
    }
}

/// Reads the focused text field of another app through Accessibility, for
/// Super Cleanup's field context and dictation records.
nonisolated enum DictateFocusedText {
    /// Splits a text value around a selection range, clamping stale ranges
    /// instead of failing. Pure and unit-tested.
    static func splitTextbox(
        value: String,
        selectedRange: CFRange?
    ) -> (contents: String, before: String, selected: String, after: String) {
        guard let selectedRange else {
            return (value, value, "", "")
        }
        let scalars = Array(value.unicodeScalars)
        let location = max(0, min(selectedRange.location, scalars.count))
        let length = max(0, selectedRange.length)
        let end = max(location, min(location + length, scalars.count))
        let before = String(String.UnicodeScalarView(scalars[..<location]))
        let selected = String(String.UnicodeScalarView(scalars[location..<end]))
        let after = String(String.UnicodeScalarView(scalars[end...]))
        return (value, before, selected, after)
    }

    /// The text before the cursor in `pid`'s focused text field or area, for
    /// Super Cleanup's field context; empty for other controls, secure
    /// fields and unreachable apps. Bounded by `axMessagingTimeout` per call.
    static func textBeforeCursor(applicationPID pid: pid_t) -> String {
        guard let element = focusedTextElement(applicationPID: pid),
              let value = textValue(of: element) else { return "" }
        return splitTextbox(value: value, selectedRange: selectedCFRange(from: element)).before
    }

    /// `pid`'s focused text field, text area or combo box, never a secure field.
    static func focusedTextElement(applicationPID pid: pid_t) -> AXUIElement? {
        guard let element = focusedAXElement(applicationPID: pid),
              let role = stringAttribute(kAXRoleAttribute as CFString, from: element),
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role as String),
              stringAttribute(kAXSubroleAttribute as CFString, from: element) != kAXSecureTextFieldSubrole as String else {
            return nil
        }
        return element
    }

    /// A text element's current value; nil when empty or unreadable.
    static func textValue(of element: AXUIElement) -> String? {
        stringAttribute(kAXValueAttribute as CFString, from: element)
    }

    private static let axMessagingTimeout: Float = 0.25

    private static func focusedAXElement(applicationPID pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(application, axMessagingTimeout) == .success else {
            return nil
        }
        let element = focusedAXElement(in: application)
        if let element {
            AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        }
        return element
    }

    private static func focusedAXElement(in root: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            root,
            kAXFocusedUIElementAttribute as CFString,
            &value
        ) == .success,
            let value,
            CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func stringAttribute(
        _ attribute: CFString,
        from element: AXUIElement
    ) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let string = value as? String,
              !string.isEmpty else {
            return nil
        }
        return string
    }

    private static func selectedCFRange(from element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success,
            let value,
            CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        var range = CFRangeMake(0, 0)
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    static func windowTitle(fromApplicationPID pid: pid_t) -> String? {
        let application = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(application, axMessagingTimeout) == .success else {
            return nil
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXFocusedWindowAttribute as CFString,
            &value
        ) == .success,
            let value,
            CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        let window = unsafeBitCast(value, to: AXUIElement.self)
        guard AXUIElementSetMessagingTimeout(window, axMessagingTimeout) == .success else {
            return nil
        }
        return stringAttribute(kAXTitleAttribute as CFString, from: window)
    }
}
