import AppKit
import SwiftUI

public struct SettingsPlaceholderTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var accessibilityLabel: String
    var style: PlaceholderHighlightStyle
    var allowsChange: ((String) -> Bool)?

    public init(
        text: Binding<String>,
        placeholder: String = "",
        accessibilityLabel: String,
        style: PlaceholderHighlightStyle = .anyBraces,
        allowsChange: ((String) -> Bool)? = nil
    ) {
        _text = text
        self.placeholder = placeholder
        self.accessibilityLabel = accessibilityLabel
        self.style = style
        self.allowsChange = allowsChange
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, style: style, allowsChange: allowsChange)
    }

    public func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.delegate = context.coordinator
        field.isEditable = true
        field.isSelectable = true
        field.isEnabled = true
        field.isBordered = false
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.controlSize = .regular
        field.alignment = .natural
        field.focusRingType = .default
        field.allowsEditingTextAttributes = true
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = placeholder
        if let cell = field.cell as? NSTextFieldCell {
            cell.isEditable = true
            cell.isSelectable = true
            cell.isScrollable = true
            cell.wraps = false
            cell.lineBreakMode = .byClipping
            cell.drawsBackground = false
        }
        field.setAccessibilityLabel(accessibilityLabel)
        context.coordinator.applyHighlight(to: field)
        return field
    }

    public func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.style = style
        context.coordinator.allowsChange = allowsChange
        if field.stringValue != text {
            field.stringValue = text
        }
        context.coordinator.applyHighlight(to: field)
    }

    public final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var style: PlaceholderHighlightStyle
        var allowsChange: ((String) -> Bool)?

        init(
            text: Binding<String>,
            style: PlaceholderHighlightStyle,
            allowsChange: ((String) -> Bool)?
        ) {
            self.text = text
            self.style = style
            self.allowsChange = allowsChange
        }

        public func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            applyHighlight(to: field)
            updateTypingColor(in: field.currentEditor() as? NSTextView)
        }

        public func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
            applyHighlight(to: field)
            updateTypingColor(in: field.currentEditor() as? NSTextView)
        }

        public func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            applyHighlight(to: field)
        }

        public func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch NSStringFromSelector(commandSelector) {
            case "cancelOperation:",
                 "insertNewline:",
                 "insertNewlineIgnoringFieldEditor:":
                text.wrappedValue = textView.string
                control.window?.makeFirstResponder(nil)
                return true
            default:
                return false
            }
        }

        public func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            guard let allowsChange else { return true }
            let proposed = (textView.string as NSString).replacingCharacters(
                in: affectedCharRange,
                with: replacementString ?? ""
            )
            return allowsChange(proposed)
        }

        func applyHighlight(to field: NSTextField) {
            if let editor = field.currentEditor() as? NSTextView,
               let storage = editor.textStorage {
                PlaceholderHighlighting.apply(to: storage, style: style)
                return
            }
            let attributed = NSMutableAttributedString(string: field.stringValue)
            PlaceholderHighlighting.apply(to: attributed, style: style)
            field.attributedStringValue = attributed
        }

        private func updateTypingColor(in editor: NSTextView?) {
            guard let editor else { return }
            var attributes = editor.typingAttributes
            attributes[.font] = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            attributes[.foregroundColor] = PlaceholderHighlighting.typingColor(
                in: editor.string,
                insertionLocation: editor.selectedRange().location,
                style: style
            )
            editor.typingAttributes = attributes
        }
    }
}
