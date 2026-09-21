import AppKit
import Carbon.HIToolbox
import SwiftUI

public struct ShortcutRecorderControl: NSViewRepresentable {
    public var shortcut: SharedShortcut?
    public var onRecord: (SharedShortcut?) -> Bool
    public var onRecordingActiveChange: ((Bool) -> Void)?
    public var allowsUnmodifiedKeys: Bool

    public init(
        shortcut: SharedShortcut?,
        onRecord: @escaping (SharedShortcut?) -> Bool,
        onRecordingActiveChange: ((Bool) -> Void)? = nil,
        allowsUnmodifiedKeys: Bool = false
    ) {
        self.shortcut = shortcut
        self.onRecord = onRecord
        self.onRecordingActiveChange = onRecordingActiveChange
        self.allowsUnmodifiedKeys = allowsUnmodifiedKeys
    }

    public func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton()
        button.shortcut = shortcut
        button.onRecord = onRecord
        button.onRecordingActiveChange = onRecordingActiveChange
        button.allowsUnmodifiedKeys = allowsUnmodifiedKeys
        return button
    }

    public func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.shortcut = shortcut
        button.onRecord = onRecord
        button.onRecordingActiveChange = onRecordingActiveChange
        button.allowsUnmodifiedKeys = allowsUnmodifiedKeys
    }
}

public final class ShortcutRecorderButton: NSButton {
    public var shortcut: SharedShortcut? {
        didSet {
            if !isRecording {
                updateTitle()
            }
        }
    }
    public var onRecord: ((SharedShortcut?) -> Bool)?
    public var onRecordingActiveChange: ((Bool) -> Void)?
    public var allowsUnmodifiedKeys = false

    private var isRecording = false

    public override init(frame frameRect: NSRect) {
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

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            finishRecording()
        }
        return resigned
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            finishRecording()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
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

    public override func keyDown(with event: NSEvent) {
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

        guard let shortcut = SharedShortcut.from(event: event, allowsUnmodifiedKeys: allowsUnmodifiedKeys) else {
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
        onRecordingActiveChange?(true)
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
        onRecordingActiveChange?(false)
    }

    private func updateTitle() {
        title = shortcut?.displayString ?? "Record"
        setAccessibilityLabel(shortcut.map {
            "Keyboard shortcut \($0.displayString)"
        } ?? "No keyboard shortcut assigned")
    }
}
