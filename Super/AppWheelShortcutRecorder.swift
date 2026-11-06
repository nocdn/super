import AppKit
import Carbon.HIToolbox
import SharedUI
import SwiftUI

/// Settings row for the App Wheel shortcut. Super's other recorders don't capture which side of the
/// keyboard a modifier is on, so this one has its own.
struct AppWheelShortcutRow: View {
    @ObservedObject private var settings = SuperSettings.shared
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                SettingLabel(
                    title: "Hold shortcut",
                    subtitle: "Hold to open the wheel, then let go over an app to switch to it. Left and right modifier keys count as different."
                )
                Spacer()
                Button("Reset") {
                    errorMessage = nil
                    settings.appWheelShortcut = .defaultShortcut
                }
                .disabled(settings.appWheelShortcut == .defaultShortcut)
                .accessibilityLabel("Reset App Wheel shortcut")
                AppWheelShortcutRecorder(
                    shortcut: settings.appWheelShortcut,
                    onRecord: record,
                    onRecordingActiveChange: { active in
                        if active { errorMessage = nil }
                        SuperGlobalHotKeyController.shared.setShortcutRecordingActive(active)
                    }
                )
                .frame(width: 150, height: 26)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Returns an error to keep recording, or nil once the shortcut has been accepted.
    private func record(_ candidate: AppWheelShortcut?) -> String? {
        let error = candidate.flatMap { $0.validationError ?? settings.conflictDescription(forAppWheel: $0).map { "Already used by \($0)." } }
        errorMessage = error
        if error == nil { settings.appWheelShortcut = candidate }
        return error
    }
}

private struct AppWheelShortcutRecorder: NSViewRepresentable {
    var shortcut: AppWheelShortcut?
    var onRecord: (AppWheelShortcut?) -> String?
    var onRecordingActiveChange: (Bool) -> Void

    func makeNSView(context: Context) -> AppWheelShortcutRecorderButton {
        let button = AppWheelShortcutRecorderButton()
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: AppWheelShortcutRecorderButton, context: Context) {
        button.shortcut = shortcut
        button.onRecord = onRecord
        button.onRecordingActiveChange = onRecordingActiveChange
    }
}

private final class AppWheelShortcutRecorderButton: NSButton {
    var shortcut: AppWheelShortcut? {
        didSet {
            if !isRecording { updateTitle() }
        }
    }
    var onRecord: ((AppWheelShortcut?) -> String?)?
    var onRecordingActiveChange: ((Bool) -> Void)?

    private var isRecording = false
    private var eventMonitor: Any?
    private var modifierTracker = AppWheelModifierTracker()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded
        controlSize = .regular
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(beginRecording)
        focusRingType = .exterior
        font = .systemFont(ofSize: NSFont.systemFontSize)
        toolTip = "Click, then press the shortcut. Press Delete to clear it or Escape to cancel."
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        NotificationCenter.default.removeObserver(self)
    }

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { finishRecording() }
        return resigned
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finishRecording() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidResignKey),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
        }
    }

    @objc private func beginRecording() {
        guard !isRecording else { return }
        // Only a key window receives the keys, and only losing key status ends recording on its
        // own. Started any other way, such as through accessibility, it would never finish.
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        guard window?.isKeyWindow == true, window?.makeFirstResponder(self) == true else { return }
        isRecording = true
        title = "Press Shortcut…"
        // Modifiers may already be down, and their press won't be seen below.
        modifierTracker = AppWheelModifierTracker(held: Set(DictatePhysicalModifier.allCases.filter {
            CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0.keyCode))
        }))
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            self?.observe(event) ?? event
        }
        onRecordingActiveChange?(true)
    }

    /// Returns the event to pass along, or nil to keep it from the rest of the app.
    private func observe(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .flagsChanged:
            modifierTracker.update(keyCode: event.keyCode, flags: DictateShortcutPolicy.modifierFlags(from: event.modifierFlags))
            return event
        case .keyDown:
            recordKeyDown(event)
            return nil
        default:
            if event.window !== window || !bounds.contains(convert(event.locationInWindow, from: nil)) {
                finishAndResign()
            }
            return event
        }
    }

    private func recordKeyDown(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        let held = modifierTracker.held

        if held.isEmpty, event.keyCode == UInt16(kVK_Escape) {
            finishAndResign()
            return
        }
        let isDelete = event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete)
        let candidate = held.isEmpty && isDelete
            ? nil
            : AppWheelShortcut(keyCode: event.keyCode, modifiers: held, keyLabel: event.charactersIgnoringModifiers)
        if onRecord?(candidate) != nil {
            NSSound.beep()
            return
        }
        shortcut = candidate
        finishAndResign()
    }

    @objc private func windowDidResignKey() {
        finishAndResign()
    }

    private func finishAndResign() {
        finishRecording()
        window?.makeFirstResponder(nil)
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        updateTitle()
        onRecordingActiveChange?(false)
    }

    private func updateTitle() {
        title = shortcut?.displayString ?? "Record"
        setAccessibilityLabel(shortcut.map { "App Wheel shortcut \($0.displayString)" } ?? "No App Wheel shortcut assigned")
    }
}
