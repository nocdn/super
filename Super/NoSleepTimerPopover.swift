import AppKit

/// Popover under Super's menu-bar icon for a timed No Sleep session (⌃⌥⌘S).
/// It reads like the ⌥⌘S confirmation, "No sleep on lid close enabled for
/// [      ]", with a light gray field at the end that takes "2h 40m",
/// "1.5 hours", "until 5pm", "forever" and the like. Enter replaces the field
/// with what it understood, starts the timer and closes a moment later, as
/// the confirmation does. An empty field uses the last duration, shown as
/// its placeholder; "off" turns No Sleep off; Escape cancels.
@MainActor
final class NoSleepTimerPopover: NSObject, NSPopoverDelegate {
    static let shared = NoSleepTimerPopover()

    static let feature = "No sleep on lid close"

    private var popover: NSPopover?
    private var line: NoSleepTimerLineView?
    private var previousApplication: NSRunningApplication?
    private var outsideClickMonitor: Any?
    private var dismissItem: DispatchWorkItem?
    private let defaults = UserDefaults.standard

    private override init() {
        super.init()
    }

    func toggle() {
        if let popover {
            popover.performClose(nil)
        } else {
            show()
        }
    }

    /// Makes way for another popover under the same icon.
    func dismiss() {
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        guard popover === notification.object as? NSPopover else { return }
        popover = nil
        line = nil
        dismissItem?.cancel()
        dismissItem = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        // Hand focus back to whatever the user was in, unless they already
        // clicked into another app to dismiss the popover.
        if NSWorkspace.shared.frontmostApplication == NSRunningApplication.current,
           let previousApplication, !previousApplication.isTerminated {
            NSApp.yieldActivation(to: previousApplication)
            previousApplication.activate()
        }
        previousApplication = nil
    }

    private func show() {
        guard let button = MenuBarConfirmationPopover.menuBarButton() else {
            SuperLog.warning("no sleep timer popover skipped; status item button not found")
            return
        }
        MenuBarConfirmationPopover.shared.dismiss()

        let line = NoSleepTimerLineView(placeholder: lastDuration().fieldText)
        line.onSubmit = { [weak self] text in self?.submit(text) }
        line.onCancel = { [weak self] in self?.popover?.performClose(nil) }
        line.onResize = { [weak self] size in self?.popover?.contentSize = size }
        self.line = line

        let container = NSView(frame: line.frame)
        container.addSubview(line)
        let controller = NSViewController()
        controller.view = container

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = controller
        popover.contentSize = line.frame.size
        self.popover = popover

        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApplication = frontmost == NSRunningApplication.current ? nil : frontmost
        if button.isHighlighted {
            // The menu extra is open; click it closed so the popover is visible.
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak button, weak popover] in
                guard let self, let button, let popover else { return }
                self.present(popover, from: button)
            }
        } else {
            present(popover, from: button)
        }
    }

    private func present(_ popover: NSPopover, from button: NSStatusBarButton) {
        guard self.popover === popover else { return }
        MenuBarPopoverPresenter.show(popover, from: button)
        line?.focusField()
        // While Super stays inactive, clicks in other apps need an explicit
        // monitor to dismiss the popover.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.popover?.performClose(nil) }
        }
        SuperLog.info("no sleep timer popover shown")
    }

    private func submit(_ text: String) {
        guard dismissItem == nil else { return }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let duration = typed.isEmpty ? lastDuration() : NoSleepTimerDurationParser.parse(typed) else {
            SuperLog.info("no sleep timer input not understood; text=\(String(reflecting: typed))")
            NSSound.beep()
            line?.selectField()
            return
        }

        let appState = SuperAppState.shared
        if duration == .minutes(0) {
            guard appState.noSleepLidCloseEnabled else {
                NSSound.beep()
                line?.selectField()
                return
            }
            // The usual "disabled" confirmation takes over from here.
            popover?.performClose(nil)
            appState.setNoSleepLidCloseEnabled(false)
            return
        }

        guard appState.startNoSleepLidCloseTimer(duration, showsConfirmation: false) else {
            line?.selectField()
            return
        }
        defaults.set(duration.storedValue, forKey: SuperPreferenceKey.noSleepTimerLastDuration)
        showResolved(duration)
    }

    /// Fades the field's line into the plain confirmation, with the field
    /// replaced by what was understood, then closes as the confirmation does.
    private func showResolved(_ duration: NoSleepTimerDuration) {
        guard let popover, let line, let container = line.superview else { return }
        let detail = duration == .indefinite
            ? "until turned off"
            : "for \(duration.spokenLabel)"
        let resolved = MenuBarConfirmationPopover.makeContent(
            feature: Self.feature,
            isEnabled: true,
            detail: detail
        )
        resolved.alphaValue = 0
        container.addSubview(resolved)
        container.window?.makeFirstResponder(nil)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0 : 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            line.animator().alphaValue = 0
            resolved.animator().alphaValue = 1
        }
        popover.contentSize = resolved.frame.size

        let work = DispatchWorkItem { [weak self, weak popover] in
            guard let self, let popover, self.popover === popover else { return }
            popover.performClose(nil)
        }
        dismissItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + MenuBarConfirmationPopover.visibleDuration, execute: work)
    }

    private func lastDuration() -> NoSleepTimerDuration {
        (defaults.object(forKey: SuperPreferenceKey.noSleepTimerLastDuration) as? Int)
            .map(NoSleepTimerDuration.init(storedValue:))
            ?? NoSleepTimerDuration.defaultDuration
    }
}

private extension NoSleepTimerDuration {
    /// How a duration reads in the field: "2h 40m", or "forever".
    var fieldText: String {
        self == .indefinite ? "forever" : shortLabel
    }
}

// MARK: - Line

/// "No sleep on lid close enabled for" and the duration field, laid out on
/// one line with the confirmation popover's font and padding. The field
/// grows with what is typed.
@MainActor
private final class NoSleepTimerLineView: NSView, NSTextFieldDelegate {
    private static let fieldInset: CGFloat = 3
    private static let fieldMinimumWidth: CGFloat = 24
    private static let fieldMaximumWidth: CGFloat = 220
    private static let fieldGap: CGFloat = 4

    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onResize: ((NSSize) -> Void)?

    private let label: NSTextField
    private let fieldBox = NoSleepTimerFieldBox()
    private let field: NSTextField

    init(placeholder: String) {
        let font = NSFont.menuBarFont(ofSize: 0)
        let text = NSMutableAttributedString(
            string: "\(NoSleepTimerPopover.feature) ",
            attributes: [.font: font, .foregroundColor: NSColor.labelColor]
        )
        text.append(NSAttributedString(
            string: "enabled",
            attributes: [.font: font, .foregroundColor: NSColor.systemGreen]
        ))
        text.append(NSAttributedString(
            string: " for",
            attributes: [.font: font, .foregroundColor: NSColor.labelColor]
        ))
        label = NSTextField(labelWithAttributedString: text)

        field = NSTextField(string: "")
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.placeholderString = placeholder
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("No Sleep duration")

        super.init(frame: .zero)
        field.delegate = self
        addSubview(label)
        addSubview(fieldBox)
        fieldBox.addSubview(field)
        layoutLine()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func focusField() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self.field)
            self.field.currentEditor()?.selectAll(nil)
        }
    }

    func selectField() {
        guard let window else { return }
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Sizes the field to its text (or placeholder) and the view around it.
    private func layoutLine() {
        let horizontal = MenuBarConfirmationPopover.horizontalPadding
        let vertical = MenuBarConfirmationPopover.verticalPadding
        let labelSize = label.fittingSize
        let shown = field.stringValue.isEmpty ? (field.placeholderString ?? "") : field.stringValue
        let textWidth = ceil((shown as NSString).size(withAttributes: [.font: field.font ?? NSFont.menuBarFont(ofSize: 0)]).width)
        // Just enough room past the text for the caret. The text cell adds
        // about 2 pt of its own on each side, inside `fieldInset`.
        let fieldWidth = min(max(textWidth + 2, Self.fieldMinimumWidth), Self.fieldMaximumWidth)
        let fieldHeight = field.fittingSize.height
        let boxSize = NSSize(width: fieldWidth + Self.fieldInset * 2, height: fieldHeight + 2)
        let lineHeight = max(labelSize.height, boxSize.height)

        label.frame = NSRect(
            x: horizontal,
            y: vertical + (lineHeight - labelSize.height) / 2,
            width: labelSize.width,
            height: labelSize.height
        )
        fieldBox.frame = NSRect(
            x: label.frame.maxX + Self.fieldGap,
            y: vertical + (lineHeight - boxSize.height) / 2,
            width: boxSize.width,
            height: boxSize.height
        )
        field.frame = NSRect(x: Self.fieldInset, y: 1, width: fieldWidth, height: fieldHeight)
        let size = NSSize(width: fieldBox.frame.maxX + horizontal, height: lineHeight + vertical * 2)
        if frame.size != size {
            setFrameSize(size)
            onResize?(size)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        layoutLine()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onSubmit?(field.stringValue)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onCancel?()
            return true
        default:
            return false
        }
    }
}

/// The field's light gray rounded backing, resolved for the popover's
/// light or dark appearance.
private final class NoSleepTimerFieldBox: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
        }
    }
}
