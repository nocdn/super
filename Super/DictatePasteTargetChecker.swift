import AppKit
import ApplicationServices
import Darwin
import Foundation

nonisolated enum DictatePasteAcceptance: Equatable, Sendable {
    case accepted
    case rejected
    case unknown
}

nonisolated enum DictatePasteTargetDecision {
    private static let textEntryRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
    ]
    private static let textEntrySubroles: Set<String> = [
        "AXSearchField",
        "AXSecureTextField",
    ]

    static func isViable(
        accessibilityTrusted: Bool,
        role: String?,
        subrole: String?,
        selectedTextIsSettable: Bool,
        valueIsSettable: Bool
    ) -> Bool {
        guard accessibilityTrusted else { return false }
        return selectedTextIsSettable
            || valueIsSettable
            || role.map({ textEntryRoles.contains($0) }) == true
            || subrole.map({ textEntrySubroles.contains($0) }) == true
    }
}

nonisolated enum DictatePasteEvidenceDecision {
    static func acceptance(
        targetMatches: Bool,
        pastedText: String,
        previousValue: String?,
        currentValue: String?,
        previousSelectedRange: CFRange?,
        currentSelectedRange: CFRange?
    ) -> DictatePasteAcceptance {
        guard targetMatches else { return .unknown }

        let validPreviousRange = previousSelectedRange.flatMap { range -> CFRange? in
            guard range.location >= 0, range.length >= 0 else { return nil }
            if let previousValue {
                let valueLength = (previousValue as NSString).length
                guard range.location <= valueLength,
                      range.length <= valueLength - range.location else {
                    return nil
                }
            }
            return range
        }
        let expectedCursorLocation = validPreviousRange.flatMap { range -> Int? in
            let (location, overflow) = range.location.addingReportingOverflow(
                (pastedText as NSString).length
            )
            return overflow ? nil : location
        }
        let cursorMatches = expectedCursorLocation.map { expectedLocation in
            currentSelectedRange?.location == expectedLocation
                && currentSelectedRange?.length == 0
        } == true

        if let previousValue,
           let currentValue,
           let range = validPreviousRange {
            let expectedValue = (previousValue as NSString).replacingCharacters(
                in: NSRange(location: range.location, length: range.length),
                with: pastedText
            )
            if currentValue == expectedValue,
               expectedValue != previousValue || cursorMatches {
                return .accepted
            }
        } else if cursorMatches {
            return .accepted
        }

        if let previousValue, let currentValue, currentValue == previousValue {
            if let previousSelectedRange, let currentSelectedRange {
                return rangesEqual(previousSelectedRange, currentSelectedRange)
                    ? .rejected
                    : .unknown
            }
            return .rejected
        }
        if previousValue == nil,
           currentValue == nil,
           let previousSelectedRange,
           let currentSelectedRange,
           rangesEqual(previousSelectedRange, currentSelectedRange) {
            return .rejected
        }
        return .unknown
    }

    private static func rangesEqual(_ lhs: CFRange, _ rhs: CFRange) -> Bool {
        lhs.location == rhs.location && lhs.length == rhs.length
    }
}

nonisolated enum DictateAXElementResolver {
    private static let messagingTimeout: Float = 0.25

    /// Electron does not always expose its text fields until an accessibility
    /// client opts in. Unsupported/native applications are left unchanged.
    static func enableManualAccessibility(
        for processID: pid_t,
        readEnabled: (AXUIElement) -> Bool? = { application in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                application, "AXManualAccessibility" as CFString, &value
            ) == .success else { return nil }
            return value as? Bool
        },
        enable: (AXUIElement) -> AXError = { application in
            AXUIElementSetAttributeValue(
                application, "AXManualAccessibility" as CFString, kCFBooleanTrue
            )
        }
    ) -> Bool {
        guard processID > 0 else { return false }
        let application = AXUIElementCreateApplication(processID)
        guard AXUIElementSetMessagingTimeout(application, messagingTimeout) == .success,
              readEnabled(application) == false else { return false }
        return enable(application) == .success
    }

    static func checkedElement(from value: CFTypeRef?) -> AXUIElement? {
        guard let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    static func focusedElement(
        systemFocus: () -> AXUIElement? = {
            focusedElement(in: AXUIElementCreateSystemWide())
        },
        frontmostFocus: () -> AXUIElement? = {
            guard let application = NSWorkspace.shared.frontmostApplication,
                  application.processIdentifier > 0 else { return nil }
            return focusedElement(in: AXUIElementCreateApplication(application.processIdentifier))
        }
    ) -> AXUIElement? {
        // Nonactivating panels can own keyboard focus without becoming frontmost.
        systemFocus() ?? frontmostFocus()
    }

    private static func focusedElement(in root: AXUIElement) -> AXUIElement? {
        guard AXUIElementSetMessagingTimeout(
            root,
            messagingTimeout
        ) == .success else {
            return nil
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            root,
            kAXFocusedUIElementAttribute as CFString,
            &value
        ) == .success,
            let focused = checkedElement(from: value),
            applyBoundedTimeout(to: focused)
        else {
            return nil
        }
        return focused
    }

    private static func applyBoundedTimeout(to focused: AXUIElement) -> Bool {
        return AXUIElementSetMessagingTimeout(focused, messagingTimeout) == .success
    }
}

@MainActor
protocol DictatePasteTargetChecking: AnyObject {
    func prepareAccessibility() async
    func prepareForPaste() -> Bool
    func verifyPaste(of text: String) -> DictatePasteAcceptance
    func reset()
}

extension DictatePasteTargetChecking {
    func prepareAccessibility() async {}
}

@MainActor
final class DictateAccessibilityPasteTargetChecker: DictatePasteTargetChecking {
    private static let maximumObservedValueCharacters = 1_000_000

    private struct Observation {
        let element: AXUIElement
        let value: String?
        let selectedRange: CFRange?
    }

    private var observation: Observation?
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void = { _ in }) {
        self.log = log
    }

    func prepareAccessibility() async {
        guard !Task.isCancelled, AXIsProcessTrusted(),
              let processID = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let enabled = await Task.detached(priority: .userInitiated) {
            DictateAXElementResolver.enableManualAccessibility(for: processID)
        }.value
        guard enabled, !Task.isCancelled else { return }
        log("Dictate enabled application accessibility; processID=\(processID)")
        // Renderer accessibility trees are populated asynchronously after opt-in.
        try? await Task.sleep(for: .milliseconds(50))
    }

    func prepareForPaste() -> Bool {
        observation = nil
        let trusted = AXIsProcessTrusted()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard trusted, let focused = focusedElement() else {
            log("Dictate paste target unavailable; trusted=\(trusted); frontmostPID=\(frontmostPID); focusedElement=false")
            return false
        }
        let role = stringAttribute(kAXRoleAttribute as CFString, from: focused)
        let subrole = stringAttribute(kAXSubroleAttribute as CFString, from: focused)
        let selectedTextIsSettable = isAttributeSettable(
            kAXSelectedTextAttribute as CFString,
            on: focused
        )
        let valueIsSettable = isAttributeSettable(
            kAXValueAttribute as CFString,
            on: focused
        )
        let viable = DictatePasteTargetDecision.isViable(
            accessibilityTrusted: trusted,
            role: role,
            subrole: subrole,
            selectedTextIsSettable: selectedTextIsSettable,
            valueIsSettable: valueIsSettable
        )
        var focusedPID: pid_t = 0
        AXUIElementGetPid(focused, &focusedPID)
        log("Dictate paste target checked; frontmostPID=\(frontmostPID); focusedPID=\(focusedPID); role=\(role ?? "none"); subrole=\(subrole ?? "none"); selectedTextSettable=\(selectedTextIsSettable); valueSettable=\(valueIsSettable); viable=\(viable)")
        guard viable else { return false }

        observation = Observation(
            element: focused,
            value: boundedValue(from: focused),
            selectedRange: selectedTextRange(from: focused)
        )
        return true
    }

    func verifyPaste(of text: String) -> DictatePasteAcceptance {
        guard let observation,
              let focused = focusedElement() else {
            return .unknown
        }

        let currentValue = boundedValue(from: focused)
        return DictatePasteEvidenceDecision.acceptance(
            targetMatches: CFEqual(focused, observation.element),
            pastedText: text,
            previousValue: observation.value,
            currentValue: currentValue,
            previousSelectedRange: observation.selectedRange,
            currentSelectedRange: selectedTextRange(from: focused)
        )
    }

    func reset() {
        observation = nil
    }

    private func focusedElement() -> AXUIElement? {
        DictateAXElementResolver.focusedElement()
    }

    private func isAttributeSettable(
        _ attribute: CFString,
        on element: AXUIElement
    ) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(
            element,
            attribute,
            &settable
        ) == .success && settable.boolValue
    }

    private func stringAttribute(
        _ attribute: CFString,
        from element: AXUIElement
    ) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            attribute,
            &value
        ) == .success else {
            return nil
        }
        return value as? String
    }

    private func boundedValue(from element: AXUIElement) -> String? {
        guard let value = stringAttribute(kAXValueAttribute as CFString, from: element),
              value.count <= Self.maximumObservedValueCharacters else {
            return nil
        }
        return value
    }

    private func selectedTextRange(from element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let rangeValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(rangeValue) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(rangeValue, .cfRange, &range) ? range : nil
    }
}
