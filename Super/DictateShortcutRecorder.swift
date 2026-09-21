import AppKit
import SharedUI
import SwiftUI

@MainActor
struct DictateShortcutRecorder: NSViewRepresentable {
    var shortcut: DictateShortcut
    var onRecord: (DictateShortcut) -> String?
    var onRecordingActiveChange: ((Bool) -> Void)?

    init(
        shortcut: DictateShortcut,
        onRecord: @escaping (DictateShortcut) -> String?,
        onRecordingActiveChange: ((Bool) -> Void)? = nil
    ) {
        self.shortcut = shortcut
        self.onRecord = onRecord
        self.onRecordingActiveChange = onRecordingActiveChange
    }

    func makeNSView(context: Context) -> DictateShortcutRecorderButton {
        let button = DictateShortcutRecorderButton()
        button.shortcut = shortcut
        button.onRecord = onRecord
        button.onRecordingActiveChange = onRecordingActiveChange
        return button
    }

    func updateNSView(_ button: DictateShortcutRecorderButton, context: Context) {
        button.shortcut = shortcut
        button.onRecord = onRecord
        button.onRecordingActiveChange = onRecordingActiveChange
    }
}

@MainActor
final class DictateShortcutRecorderButton: NSButton {
    var shortcut = DictateShortcut.defaultRightOption {
        didSet {
            if !isRecording {
                updateTitle()
            }
        }
    }
    var onRecord: ((DictateShortcut) -> String?)?
    var onRecordingActiveChange: ((Bool) -> Void)?

    private(set) var isRecording = false
    private var didNotifyRecordingActive = false
    private var localEventMonitor: Any?
    private var heldModifierKeyCodes = Set<UInt16>()
    private var pendingModifierOnlyKeyCode: UInt16?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded
        controlSize = .regular
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(beginRecording)
        focusRingType = .exterior
        font = .systemFont(ofSize: NSFont.systemFontSize)
        toolTip = "Click, then press any key or chord. Release one modifier to use it alone; click elsewhere to cancel. Escape and Delete are recorded."
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            finishRecording()
        }
        return resigned
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            finishRecording()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didResignKeyNotification,
            object: nil
        )
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidResignKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
        }
    }

    @objc private func beginRecording() {
        guard !isRecording,
              window?.makeFirstResponder(self) == true else { return }

        heldModifierKeyCodes.removeAll()
        pendingModifierOnlyKeyCode = nil
        isRecording = true
        title = "Press Shortcut…"

        let mask: NSEvent.EventTypeMask = [
            .keyDown,
            .flagsChanged,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
        ]
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.observe(event)
            // Recording observes the event only. The active app still receives it normally.
            return event
        }

        guard localEventMonitor != nil else {
            NSSound.beep()
            finishAndResign()
            return
        }
        didNotifyRecordingActive = true
        onRecordingActiveChange?(true)
    }

    private func observe(_ event: NSEvent) {
        guard isRecording else { return }
        switch event.type {
        case .keyDown:
            recordKeyDown(event)
        case .flagsChanged:
            recordFlagsChanged(event)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            cancelIfClickIsOutside(event)
        default:
            break
        }
    }

    private func recordKeyDown(_ event: NSEvent) {
        pendingModifierOnlyKeyCode = nil
        guard let candidate = DictateShortcutPolicy.shortcut(fromKeyDown: event) else {
            NSSound.beep()
            return
        }
        accept(candidate)
    }

    private func recordFlagsChanged(_ event: NSEvent) {
        let keyCode = event.keyCode
        guard let modifier = DictateShortcutPolicy.physicalModifier(forKeyCode: keyCode) else {
            return
        }

        if heldModifierKeyCodes.remove(keyCode) != nil {
            let shouldRecordModifierOnly = pendingModifierOnlyKeyCode == keyCode
            pendingModifierOnlyKeyCode = nil
            if shouldRecordModifierOnly {
                accept(DictateShortcut(modifierOnly: modifier))
            }
            return
        }

        guard DictateShortcutPolicy.isModifierDown(modifier, in: event.modifierFlags) else {
            // This is the release of a modifier that was already held when recording began.
            return
        }

        heldModifierKeyCodes.insert(keyCode)
        let isOnlySupportedModifier = DictateShortcutPolicy.modifiersMatchExactly(
            modifier.modifierFlag,
            eventFlags: event.modifierFlags
        )
        if heldModifierKeyCodes.count == 1 && isOnlySupportedModifier {
            pendingModifierOnlyKeyCode = keyCode
        } else {
            pendingModifierOnlyKeyCode = nil
        }
    }

    private func accept(_ candidate: DictateShortcut) {
        if onRecord?(candidate) != nil {
            NSSound.beep()
            return
        }
        shortcut = candidate
        finishAndResign()
    }

    private func cancelIfClickIsOutside(_ event: NSEvent) {
        guard let window,
              event.window === window,
              bounds.contains(convert(event.locationInWindow, from: nil)) else {
            finishAndResign()
            return
        }
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        finishAndResign()
    }

    private func finishAndResign() {
        finishRecording()
        window?.makeFirstResponder(nil)
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        heldModifierKeyCodes.removeAll()
        pendingModifierOnlyKeyCode = nil
        updateTitle()
        if didNotifyRecordingActive {
            didNotifyRecordingActive = false
            onRecordingActiveChange?(false)
        }
    }

    private func updateTitle() {
        title = shortcut.displayString
        setAccessibilityLabel("Dictate hold shortcut \(shortcut.displayString)")
        setAccessibilityHelp(
            "Click to record. Escape and Delete are shortcuts; click elsewhere to cancel."
        )
    }
}

@MainActor
struct DictateShortcutRecorderRow: View {
    let title: String
    let subtitle: String
    let shortcut: DictateShortcut
    let onRecord: (DictateShortcut) -> String?
    var onRecordingActiveChange: ((Bool) -> Void)?
    var resetShortcut: DictateShortcut = .defaultRightOption
    var resetAccessibilityLabel: String = "Reset Dictate shortcut to Right Option"

    @State private var errorMessage: String?
    @State private var warningMessage: String?

    init(
        title: String = "Hold shortcut",
        subtitle: String = "Hold to dictate, then release to finish.",
        shortcut: DictateShortcut,
        onRecord: @escaping (DictateShortcut) -> String?,
        onRecordingActiveChange: ((Bool) -> Void)? = nil,
        resetShortcut: DictateShortcut = .defaultRightOption,
        resetAccessibilityLabel: String = "Reset Dictate shortcut to Right Option"
    ) {
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
        self.onRecord = onRecord
        self.onRecordingActiveChange = onRecordingActiveChange
        self.resetShortcut = resetShortcut
        self.resetAccessibilityLabel = resetAccessibilityLabel
        _warningMessage = State(
            initialValue: DictateShortcutPolicy.disruptionWarning(for: shortcut)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                SettingLabel(title: title, subtitle: subtitle)
                Spacer()
                Button("Reset") {
                    _ = accept(resetShortcut)
                }
                .disabled(shortcut == resetShortcut)
                .accessibilityLabel(resetAccessibilityLabel)
                DictateShortcutRecorder(
                    shortcut: shortcut,
                    onRecord: accept,
                    onRecordingActiveChange: { active in
                        if active {
                            errorMessage = nil
                        }
                        onRecordingActiveChange?(active)
                    }
                )
                .frame(width: 140, height: 26)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let warningMessage {
                Text(warningMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .onChange(of: shortcut) { _, newValue in
            errorMessage = nil
            warningMessage = DictateShortcutPolicy.disruptionWarning(for: newValue)
        }
    }

    private func accept(_ candidate: DictateShortcut) -> String? {
        if let error = DictateShortcutPolicy.validationError(for: candidate) {
            errorMessage = error
            return error
        }
        if let error = onRecord(candidate) {
            errorMessage = error
            return error
        }
        errorMessage = nil
        warningMessage = DictateShortcutPolicy.disruptionWarning(for: candidate)
        return nil
    }
}
