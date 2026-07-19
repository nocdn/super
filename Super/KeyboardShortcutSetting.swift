import AppKit
import Carbon.HIToolbox
import SwiftUI

struct KeyboardShortcutSettingRow: View {
    @ObservedObject private var settings = SuperSettings.shared
    let action: SuperShortcutAction

    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                SettingLabel(title: action.title, subtitle: action.subtitle)
                Spacer()
                KeyboardShortcutRecorder(
                    shortcut: settings.shortcut(for: action),
                    onRecord: record
                )
                .frame(width: 104, height: 26)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func record(_ shortcut: SuperShortcut?) -> Bool {
        if let shortcut,
           let conflict = settings.conflictDescription(for: shortcut, excluding: action) {
            errorMessage = "Already used by \(conflict)."
            return false
        }

        errorMessage = nil
        settings.setShortcut(shortcut, for: action)
        return true
    }
}

private struct KeyboardShortcutRecorder: NSViewRepresentable {
    let shortcut: SuperShortcut?
    let onRecord: (SuperShortcut?) -> Bool

    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton()
        button.shortcut = shortcut
        button.onRecord = onRecord
        return button
    }

    func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.shortcut = shortcut
        button.onRecord = onRecord
    }
}

@MainActor
private final class ShortcutRecorderButton: NSButton {
    var shortcut: SuperShortcut? {
        didSet {
            if !isRecording {
                updateTitle()
            }
        }
    }
    var onRecord: ((SuperShortcut?) -> Bool)?

    private var isRecording = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded
        controlSize = .regular
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(beginRecording)
        focusRingType = .exterior
        font = .systemFont(ofSize: NSFont.systemFontSize)
        toolTip = "Click and type a shortcut. Press Delete to clear it or Escape to cancel."
        updateTitle()
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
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

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        if event.keyCode == UInt16(kVK_Escape) {
            finishAndResign()
            return
        }

        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.control, .option, .shift, .command])
        if flags.isEmpty,
           (event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete)) {
            if onRecord?(nil) != false {
                finishAndResign()
            }
            return
        }

        guard let shortcut = SuperShortcut.from(event: event) else {
            NSSound.beep()
            return
        }
        guard onRecord?(shortcut) != false else {
            NSSound.beep()
            return
        }
        self.shortcut = shortcut
        finishAndResign()
    }

    @objc private func beginRecording() {
        guard !isRecording else { return }
        guard window?.makeFirstResponder(self) == true else { return }
        isRecording = true
        title = "Type Shortcut"
        SuperGlobalHotKeyController.shared.setShortcutRecordingActive(true)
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
        updateTitle()
        SuperGlobalHotKeyController.shared.setShortcutRecordingActive(false)
    }

    private func updateTitle() {
        title = shortcut?.displayString ?? "Record"
        setAccessibilityLabel(shortcut.map {
            "Keyboard shortcut \($0.displayString)"
        } ?? "No keyboard shortcut assigned")
    }
}
