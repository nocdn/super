import AppKit
import ApplicationServices

/// Receives the host app's selection on its Services pasteboard. No return
/// type is advertised: neither the selection nor the general clipboard changes.
@MainActor
final class DictateDictionaryService: NSObject {
    static let menuTitle = "Add to Dictation Dictionary"
    private let add: (String) throws -> DictateDictionary.Addition
    private let feedback: (String) -> Void
    private var readingSelection = false

    init(
        add: @escaping (String) throws -> DictateDictionary.Addition,
        feedback: @escaping (String) -> Void
    ) {
        self.add = add
        self.feedback = feedback
        super.init()
    }

    @objc(addToDictationDictionary:userData:error:)
    func addToDictationDictionary(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error errorPointer: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        errorPointer?.pointee = nil
        do {
            guard let text = pasteboard.string(forType: .string)
                    ?? pasteboard.string(forType: NSPasteboard.PasteboardType("NSStringPboardType")) else {
                throw DictateDictionary.AdditionError.emptySelection
            }
            try save(text)
        } catch {
            errorPointer?.pointee = error.localizedDescription as NSString
            feedback(error.localizedDescription)
        }
    }

    func addFromCurrentSelection() {
        guard !readingSelection else { return }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            feedback("Select a word or phrase first.")
            return
        }
        readingSelection = true
        Task {
            defer { readingSelection = false }
            do {
                let text = try await Task.detached(priority: .userInitiated) {
                    try DictateDictionarySelectionReader.read(applicationPID: pid)
                }.value
                try save(text)
            } catch {
                feedback(error.localizedDescription)
            }
        }
    }

    private func save(_ text: String) throws {
        let addition = try add(text)
        feedback(addition.wasAdded ? "Added to Dictation Dictionary" : "Already in Dictation Dictionary")
    }
}

/// Reads only the current selection, off the main thread, using Super's
/// existing Accessibility permission. A Services command is the fallback in
/// apps that do not expose selected text through Accessibility.
nonisolated enum DictateDictionarySelectionReader {
    enum SelectionError: LocalizedError {
        case permission, unavailable
        var errorDescription: String? {
            switch self {
            case .permission: return "Enable Super in Accessibility settings to use this shortcut."
            case .unavailable: return "Selection unavailable. Use right-click → Services in this app."
            }
        }
    }

    static func read(applicationPID pid: pid_t) throws -> String {
        guard AXIsProcessTrusted() else { throw SelectionError.permission }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw SelectionError.unavailable
        }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        guard subrole as? String != kAXSecureTextFieldSubrole as String else {
            throw SelectionError.unavailable
        }
        var selected: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected) == .success,
           let text = selected as? String, !text.isEmpty {
            return text
        }
        // Some text views expose a range and a parameterized string rather
        // than AXSelectedText. Request that range, not the whole document.
        var range: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
           let range, CFGetTypeID(range) == AXValueGetTypeID() {
            let axRange = unsafeBitCast(range, to: AXValue.self)
            var selectedRange = CFRange()
            if AXValueGetValue(axRange, .cfRange, &selectedRange),
               selectedRange.length > 0, selectedRange.length <= 1_024,
               AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, axRange, &selected) == .success,
               let text = selected as? String, !text.isEmpty {
                return text
            }
        }
        throw SelectionError.unavailable
    }
}
