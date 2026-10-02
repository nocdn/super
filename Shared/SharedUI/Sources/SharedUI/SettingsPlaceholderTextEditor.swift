import AppKit
import SwiftUI

/// Multi-line settings text field with placeholder highlighting. Honors
/// SwiftUI's `.disabled(_:)`: a disabled editor greys its text and stops
/// accepting edits, focus, and selection.
public struct SettingsPlaceholderTextEditor: NSViewRepresentable {
    @Binding var text: String
    var accessibilityLabel: String
    var style: PlaceholderHighlightStyle
    var font: NSFont
    var disablesAutomaticTextSubstitutions: Bool
    /// Whole-field validation state: true tints every character red so
    /// malformed input (e.g. a broken comma list) is visible while typing.
    var invalidText: Bool

    public init(
        text: Binding<String>,
        accessibilityLabel: String,
        style: PlaceholderHighlightStyle,
        font: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
        disablesAutomaticTextSubstitutions: Bool = false,
        invalidText: Bool = false
    ) {
        _text = text
        self.accessibilityLabel = accessibilityLabel
        self.style = style
        self.font = font
        self.disablesAutomaticTextSubstitutions = disablesAutomaticTextSubstitutions
        self.invalidText = invalidText
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, style: style, font: font, invalidText: invalidText)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        textView.delegate = context.coordinator
        textView.string = text
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 1, height: 3)
        textView.setAccessibilityLabel(accessibilityLabel)
        disableAutomaticTextSubstitutionsIfNeeded(in: textView)
        applyEnabledState(context.environment.isEnabled, to: textView, coordinator: context.coordinator)
        context.coordinator.applyHighlight(to: textView)
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.style = style
        context.coordinator.font = font
        context.coordinator.invalidText = invalidText
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.setAccessibilityLabel(accessibilityLabel)
        disableAutomaticTextSubstitutionsIfNeeded(in: textView)
        if textView.string != text {
            textView.string = text
        }
        applyEnabledState(context.environment.isEnabled, to: textView, coordinator: context.coordinator)
        context.coordinator.applyHighlight(to: textView)
    }

    private func applyEnabledState(
        _ isEnabled: Bool,
        to textView: NSTextView,
        coordinator: Coordinator
    ) {
        coordinator.isEnabled = isEnabled
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        if !isEnabled, textView.window?.firstResponder === textView {
            coordinator.text.wrappedValue = textView.string
            textView.window?.makeFirstResponder(nil)
        }
    }

    private func disableAutomaticTextSubstitutionsIfNeeded(in textView: NSTextView) {
        guard disablesAutomaticTextSubstitutions else { return }
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var style: PlaceholderHighlightStyle
        var font: NSFont
        var invalidText: Bool
        var isEnabled = true
        private var isApplyingHighlight = false

        init(text: Binding<String>, style: PlaceholderHighlightStyle, font: NSFont, invalidText: Bool) {
            self.text = text
            self.style = style
            self.font = font
            self.invalidText = invalidText
        }

        public func textDidChange(_ notification: Notification) {
            guard !isApplyingHighlight,
                  let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
            applyHighlight(to: textView)
        }

        public func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            updateTypingAttributes(in: textView)
        }

        public func textView(
            _ textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                text.wrappedValue = textView.string
                textView.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }

        func applyHighlight(to textView: NSTextView) {
            guard !isApplyingHighlight,
                  let storage = textView.textStorage else { return }
            isApplyingHighlight = true
            defer { isApplyingHighlight = false }
            storage.beginEditing()
            PlaceholderHighlighting.apply(to: storage, style: style, font: font)
            if storage.length > 0, !isEnabled || invalidText {
                storage.addAttribute(
                    .foregroundColor,
                    value: isEnabled ? NSColor.systemRed : NSColor.disabledControlTextColor,
                    range: NSRange(location: 0, length: storage.length)
                )
            }
            storage.endEditing()
            updateTypingAttributes(in: textView)
        }

        private func updateTypingAttributes(in textView: NSTextView) {
            var attributes = textView.typingAttributes
            attributes[.font] = font
            attributes[.foregroundColor] = !isEnabled
                ? NSColor.disabledControlTextColor
                : invalidText
                ? NSColor.systemRed
                : PlaceholderHighlighting.typingColor(
                    in: textView.string,
                    insertionLocation: textView.selectedRange().location,
                    style: style
                )
            textView.typingAttributes = attributes
        }
    }
}
