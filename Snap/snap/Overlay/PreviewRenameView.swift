import AppKit
import QuartzCore

/// The name field in the rename popover that comes out of a preview's save
/// button: bare text, the popover's padding its only frame, with a quiet
/// line beneath for a save that went wrong. Return saves; Escape dismisses.
@MainActor
final class PreviewRenameView: NSView, NSTextFieldDelegate {
    static let padding: CGFloat = 12
    static let fieldWidth: CGFloat = 260
    private static let errorGap: CGFloat = 6
    private static let errorHeight: CGFloat = 14

    let textField = NSTextField(string: "")
    /// At the field's right end while a save (say, a conversion) runs.
    private let spinner = NSProgressIndicator()
    private static let spinnerSize: CGFloat = 16
    private static let spinnerGap: CGFloat = 8
    private let errorLabel = NSTextField(labelWithString: "")
    private var errorTask: Task<Void, Never>?
    private let supportedExtensions: Set<String>
    private let onSubmit: (String) -> Void
    private let onCancel: () -> Void
    /// Whether the name has been changed since the field opened.
    private(set) var hasEdited = false
    /// The popover's size changed (the error line shows or goes).
    var onSizeChange: ((CGSize) -> Void)?

    init(
        name: String,
        supportedExtensions: Set<String>,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.supportedExtensions = supportedExtensions
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        super.init(frame: .zero)
        textField.stringValue = name
        textField.delegate = self
        textField.isEditable = true
        textField.isSelectable = true
        textField.isBordered = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: NSFont.systemFontSize)
        textField.textColor = .labelColor
        textField.allowsEditingTextAttributes = true
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byTruncatingTail
        textField.cell?.isScrollable = true
        textField.setAccessibilityLabel("Capture file name")
        addSubview(textField)
        errorLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isHidden = true
        addSubview(errorLabel)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel("Saving")
        addSubview(spinner)
        applyTextColor()
        setFrameSize(size(showingError: false))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The field's own line height, padded, and the error line if shown.
    private func size(showingError: Bool) -> CGSize {
        CGSize(
            width: Self.fieldWidth + Self.padding * 2,
            height: textField.intrinsicContentSize.height + Self.padding * 2
                + (showingError ? Self.errorGap + Self.errorHeight : 0)
        )
    }

    override func layout() {
        super.layout()
        let textHeight = textField.intrinsicContentSize.height
        let textY = bounds.height - Self.padding - textHeight
        // The name gives way to the spinner while it shows.
        let spinnerRoom = isLoading ? Self.spinnerSize + Self.spinnerGap : 0
        textField.frame = CGRect(x: Self.padding, y: textY, width: Self.fieldWidth - spinnerRoom, height: textHeight)
        spinner.frame = CGRect(
            x: Self.padding + Self.fieldWidth - Self.spinnerSize,
            y: (textY + (textHeight - Self.spinnerSize) / 2).rounded(),
            width: Self.spinnerSize,
            height: Self.spinnerSize
        )
        errorLabel.frame = CGRect(x: Self.padding, y: Self.padding - 2, width: Self.fieldWidth, height: Self.errorHeight + 2)
    }

    func focus() {
        window?.makeFirstResponder(textField)
        guard let editor = textField.currentEditor() as? NSTextView else { return }
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.setSelectedRange(PreviewSaveRequest.stemRange(in: textField.stringValue))
        editor.scrollRangeToVisible(editor.selectedRange())
    }

    private var isLoading = false

    /// Shows (or hides) the spinner; nothing else about the popover changes.
    func setLoading(_ loading: Bool) {
        guard loading != isLoading else { return }
        isLoading = loading
        loading ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        needsLayout = true
    }

    func setSaving(_ saving: Bool) {
        if saving {
            // End the scrolling field editor before switching to display mode.
            // Its horizontally scrolled layout must stay inside the input.
            if let editor = textField.currentEditor() {
                textField.stringValue = editor.string
            }
            window?.makeFirstResponder(nil)
        }
        textField.cell?.isScrollable = !saving
        textField.isEditable = !saving
        textField.alphaValue = saving ? 0.5 : 1
        applyTextColor()
        textField.needsDisplay = true
    }

    func showError(_ message: String, highlightExtension: Bool) {
        clearError()
        NSAccessibility.post(element: textField, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        // Extension validity is shown only in the text itself, continuously.
        // Keep the line beneath for other failures such as a failed save.
        guard !highlightExtension else { return }
        errorLabel.stringValue = message
        setErrorVisible(true)
        errorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.clearError()
        }
    }

    func clearError() {
        errorTask?.cancel()
        errorTask = nil
        setErrorVisible(false)
        applyTextColor()
    }

    private func setErrorVisible(_ visible: Bool) {
        guard errorLabel.isHidden == visible else { return }
        errorLabel.isHidden = !visible
        onSizeChange?(size(showingError: visible))
    }

    func controlTextDidChange(_ notification: Notification) {
        hasEdited = true
        clearError()
    }

    func controlTextDidBeginEditing(_ notification: Notification) { applyTextColor() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch NSStringFromSelector(selector) {
        case "insertNewline:", "insertNewlineIgnoringFieldEditor:":
            if textField.isEditable { onSubmit(textView.string) }
            return true
        case "cancelOperation:":
            onCancel()
            return true
        default: return false
        }
    }

    private func applyTextColor() {
        let editor = textField.currentEditor() as? NSTextView
        let string = editor?.string ?? textField.stringValue
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = textField.isEditable ? .byClipping : .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: textField.font!, .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSMutableAttributedString(string: string, attributes: attributes)
        if let range = PreviewSaveRequest.unsupportedExtensionRange(in: string, supportedExtensions: supportedExtensions) {
            attributed.addAttribute(.foregroundColor, value: NSColor.systemRed, range: range)
        }
        textField.restyle(attributed, typingAttributes: attributes)
    }
}

extension NSTextField {
    /// Shows `styled`, the field's own text restyled. While it's being
    /// edited only attributes change, preserving native undo and marked text.
    func restyle(_ styled: NSAttributedString, typingAttributes: [NSAttributedString.Key: Any]) {
        guard let editor = currentEditor() as? NSTextView, let storage = editor.textStorage else {
            attributedStringValue = styled
            return
        }
        storage.beginEditing()
        styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
            storage.setAttributes(attributes, range: range)
        }
        storage.endEditing()
        editor.typingAttributes = typingAttributes
    }
}
