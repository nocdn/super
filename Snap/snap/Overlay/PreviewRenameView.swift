import AppKit
import QuartzCore

/// A native field editor above the thumbnail's interaction surface.
@MainActor
final class PreviewRenameView: NSView, NSTextFieldDelegate {
    let textField = NSTextField(string: "")
    private let errorLabel = NSTextField(labelWithString: "")
    private var errorTask: Task<Void, Never>?
    private let supportedExtensions: Set<String>
    private let onSubmit: (String) -> Void
    private let onCancel: () -> Void
    private let errorHeight: CGFloat = 18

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
        wantsLayer = true
        textField.stringValue = name
        textField.delegate = self
        textField.isEditable = true
        textField.isSelectable = true
        textField.isBordered = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: 12)
        textField.textColor = MeasurementPillLayout.labelColor
        textField.allowsEditingTextAttributes = true
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byTruncatingTail
        textField.cell?.isScrollable = true
        textField.wantsLayer = true
        textField.layer?.masksToBounds = true
        textField.setAccessibilityLabel("Capture file name")
        addSubview(textField)
        errorLabel.font = .systemFont(ofSize: 10)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isHidden = true
        addSubview(errorLabel)
        applyTextColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func position(in fieldFrame: CGRect) {
        frame = CGRect(x: fieldFrame.minX, y: fieldFrame.minY - errorHeight,
                       width: fieldFrame.width, height: fieldFrame.height + errorHeight)
        // Use the native cell height so its line box is centered, rather than
        // top-aligned inside an oversized, hard-coded text field.
        let textHeight = textField.intrinsicContentSize.height
        textField.frame = CGRect(x: 7, y: errorHeight + (fieldFrame.height - textHeight) / 2,
                                width: max(0, fieldFrame.width - 14), height: textHeight)
        errorLabel.frame = CGRect(x: 0, y: 0, width: fieldFrame.width, height: 14)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        PillChrome.drawPreviewChrome(in: CGRect(
            x: 0, y: errorHeight, width: bounds.width, height: bounds.height - errorHeight
        ))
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

    func setVisible(_ visible: Bool, completion: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ScreenshotFeedbackStyle.previewControlFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = visible ? 1 : 0
        } completionHandler: { completion?() }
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
        applyTextColor()
        textField.needsDisplay = true
    }

    func showError(_ message: String, highlightExtension: Bool) {
        clearError()
        NSAccessibility.post(element: textField, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        // Extension validity is shown only in the text itself, continuously.
        // Keep the caption for unrelated failures such as a failed save.
        guard !highlightExtension else { return }
        errorLabel.stringValue = message
        errorLabel.isHidden = false
        errorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.clearError()
        }
    }

    func clearError() {
        errorTask?.cancel()
        errorTask = nil
        errorLabel.isHidden = true
        applyTextColor()
    }

    func controlTextDidChange(_ notification: Notification) { clearError() }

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
            .font: textField.font!, .foregroundColor: MeasurementPillLayout.labelColor,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSMutableAttributedString(string: string, attributes: attributes)
        let normalizedName = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let extensionRange = PreviewSaveRequest.extensionRange(in: normalizedName),
           extensionRange.length > 0,
           !supportedExtensions.contains((normalizedName as NSString).substring(with: extensionRange).lowercased()),
           let range = PreviewSaveRequest.extensionRange(in: string) {
            attributed.addAttribute(.foregroundColor, value: NSColor.systemRed, range: range)
        }
        if let editor, let storage = editor.textStorage {
            // Change only attributes, preserving native undo and marked text.
            storage.beginEditing()
            attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, range, _ in
                storage.setAttributes(attributes, range: range)
            }
            storage.endEditing()
            editor.typingAttributes = attributes
        } else {
            textField.attributedStringValue = attributed
        }
    }
}
