import ApplicationServices
import Foundation
import QuartzCore

/// The focused window's text as the app itself reports it through
/// Accessibility, read at key-down for Super Cleanup's training data only.
/// Unlike OCR it has exact characters (no `l`/`I` or `0`/`O` misreads), but
/// some apps expose little or nothing, so OCR stays alongside it. Secure
/// fields and elements outside the window's visible bounds are skipped.
nonisolated enum DictateAccessibilityText {
    /// Long trees (chat histories, big web pages) stop here instead of
    /// keeping the target app's accessibility server busy.
    static let budgetSeconds: CFTimeInterval = 1.5
    static let maximumElements = 20_000
    static let maximumCharacters = 50_000
    private static let messagingTimeout: Float = 0.25
    private static let maximumDepth = 60

    struct Snapshot: Sendable {
        /// Distinct texts in tree order: values, titles and descriptions.
        let lines: [String]
        let elements: Int
        /// The tree was cut short by the time, element or character budget.
        let truncated: Bool
        let milliseconds: Int
        var text: String { lines.joined(separator: "\n") }
    }

    static func capture(applicationPID pid: pid_t) -> Snapshot? {
        let started = CACurrentMediaTime()
        let application = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(application, messagingTimeout) == .success else { return nil }
        // Electron apps only build their tree for an assistive client that asks.
        AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let window = elementAttribute(kAXFocusedWindowAttribute, of: application) else { return nil }
        let bounds = attributes(of: window).frame

        var lines: [String] = []
        var seen = Set<String>()
        var characters = 0
        var elements = 0
        var truncated = false
        var stack: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        while let (element, depth) = stack.popLast() {
            guard elements < maximumElements, characters < maximumCharacters,
                  CACurrentMediaTime() - started < budgetSeconds else {
                truncated = true
                break
            }
            elements += 1
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            let node = attributes(of: element)
            if let bounds, let frame = node.frame, frame.width > 0, frame.height > 0, !frame.intersects(bounds) { continue }
            if node.subrole == kAXSecureTextFieldSubrole as String { continue }
            for text in node.texts {
                let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, seen.insert(line).inserted else { continue }
                lines.append(line)
                characters += line.count
            }
            if depth < maximumDepth {
                stack.append(contentsOf: node.children.reversed().map { ($0, depth + 1) })
            }
        }
        return Snapshot(
            lines: lines,
            elements: elements,
            truncated: truncated,
            milliseconds: Int(((CACurrentMediaTime() - started) * 1_000).rounded())
        )
    }

    private struct Node {
        var subrole: String?
        var texts: [String] = []
        var frame: CGRect?
        var children: [AXUIElement] = []
    }

    private static let names = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
    ] as [CFString]

    /// One round trip for everything a node needs.
    private static func attributes(of element: AXUIElement) -> Node {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
              let values = values as? [AnyObject], values.count == names.count else { return Node() }
        var node = Node()
        let role = values[0] as? String
        node.subrole = values[1] as? String
        // A web area's value is its URL, not page text.
        node.texts = [role == "AXWebArea" ? nil : values[2] as? String, values[3] as? String, values[4] as? String]
            .compactMap { $0 }
        var origin = CGPoint.zero
        var size = CGSize.zero
        if CFGetTypeID(values[5]) == AXValueGetTypeID(), CFGetTypeID(values[6]) == AXValueGetTypeID(),
           AXValueGetValue(values[5] as! AXValue, .cgPoint, &origin),
           AXValueGetValue(values[6] as! AXValue, .cgSize, &size) {
            node.frame = CGRect(origin: origin, size: size)
        }
        node.children = (values[7] as? [AnyObject] ?? []).compactMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeDowncast($0, to: AXUIElement.self) : nil
        }
        return node
    }

    private static func elementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
