import SharedUI
import Carbon
import Foundation

/// Permission-free Carbon hotkeys for Super's configurable feature shortcuts.
final class SuperGlobalHotKeyController {
    static let shared = SuperGlobalHotKeyController()

    weak var delegate: SuperGlobalHotKeyControllerDelegate?
    var onShortcutRecordingChanged: ((Bool) -> Void)?

    private var eventHandler: EventHandlerRef?
    private var hotKeys: [SuperShortcutAction: EventHotKeyRef] = [:]
    private var isStarted = false
    private var isRecordingShortcut = false
    private static let signature = fourCharCode("SUPR")

    deinit {
        stop()
    }

    func start() {
        guard !isStarted else {
            shortcutsDidChange()
            return
        }

        isStarted = true
        installEventHandlerIfNeeded()
        registerConfiguredHotKeys()
    }

    func stop() {
        isStarted = false
        isRecordingShortcut = false
        unregisterConfiguredHotKeys()

        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    func shortcutsDidChange() {
        guard isStarted else { return }
        unregisterConfiguredHotKeys()
        if !isRecordingShortcut {
            registerConfiguredHotKeys()
        }
    }

    func setShortcutRecordingActive(_ active: Bool) {
        guard isRecordingShortcut != active else { return }
        isRecordingShortcut = active

        if active {
            unregisterConfiguredHotKeys()
            onShortcutRecordingChanged?(true)
        } else {
            onShortcutRecordingChanged?(false)
            if isStarted {
                registerConfiguredHotKeys()
            }
        }
    }

    fileprivate func handleHotKeyEvent(_ event: EventRef?) -> OSStatus {
        guard let event else {
            return noErr
        }

        var eventHotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &eventHotKeyID
        )

        guard status == noErr,
              eventHotKeyID.signature == Self.signature,
              let action = SuperShortcutAction.allCases.first(where: {
                  $0.hotKeyID == eventHotKeyID.id
              })
        else {
            return status == noErr ? OSStatus(eventNotHandledErr) : status
        }

        let shortcut = SuperSettings.shared.shortcut(for: action)?.displayString ?? "Unassigned"
        SuperLog.info("global hotkey received; shortcut=\(shortcut); action=\(action.title)")

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch action {
            case .toggleMiniBrowser:
                self.delegate?.toggleMiniBrowserFromShortcut()
            case .toggleBrightScreen:
                self.delegate?.toggleBrightScreenFromShortcut()
            case .toggleNoSleepLidClose:
                self.delegate?.toggleNoSleepLidCloseFromShortcut()
            case .timedNoSleepLidClose:
                self.delegate?.showNoSleepLidCloseTimerFromShortcut()
            case .toggleMaxFanSpeed:
                self.delegate?.toggleMaxFanSpeedFromShortcut()
            case .toggleLowerFanSpeed:
                self.delegate?.toggleLowerFanSpeedFromShortcut()
            case .pastePlainText:
                self.delegate?.pastePlainTextFromShortcut()
            case .showAgentQuotaUsage:
                self.delegate?.showAgentQuotaUsageFromShortcut()
            case .addToDictationDictionary:
                self.delegate?.addToDictationDictionaryFromShortcut()
            }
        }

        return noErr
    }

    private func registerConfiguredHotKeys() {
        guard hotKeys.isEmpty, !isRecordingShortcut else { return }
        installEventHandlerIfNeeded()

        for action in SuperShortcutAction.allCases {
            // Pure Paste's shortcut is the paste *action*, not an enable toggle.
            // Leave the combo free for other apps when the feature is off, or when
            // automatic purify is on (normal paste already uses cleaned text).
            if action == .pastePlainText {
                let purePasteEnabled = SuperAppState.shared.purePasteEnabled
                let automaticallyPurify = SuperSettings.shared.purePasteAutomaticallyPurify
                if !purePasteEnabled || automaticallyPurify {
                    continue
                }
            }
            // Leave ⌥A typing å everywhere while the quota gauge is off.
            if action == .showAgentQuotaUsage, !SuperAppState.shared.agentQuotaUsageEnabled {
                continue
            }
            guard let shortcut = SuperSettings.shared.shortcut(for: action) else {
                continue
            }
            registerHotKey(action: action, shortcut: shortcut)
        }
    }

    private func unregisterConfiguredHotKeys() {
        for hotKey in hotKeys.values {
            UnregisterEventHotKey(hotKey)
        }
        hotKeys.removeAll()
    }

    private func registerHotKey(action: SuperShortcutAction, shortcut: SuperShortcut) {
        var registeredHotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: action.hotKeyID
        )

        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &registeredHotKey
        )

        guard status == noErr, let registeredHotKey else {
            SuperLog.error(
                "could not register global hotkey; shortcut=\(shortcut.displayString); action=\(action.title); status=\(status)"
            )
            return
        }

        hotKeys[action] = registeredHotKey
        SuperLog.info("registered global hotkey \(shortcut.displayString) for \(action.title)")
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else {
            return
        }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var installedHandler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            superGlobalHotKeyEventHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &installedHandler
        )

        guard status == noErr, let installedHandler else {
            SuperLog.error("could not install global hotkey event handler; status=\(status)")
            return
        }

        eventHandler = installedHandler
        SuperLog.info("installed global hotkey event handler")
    }

    private static func fourCharCode(_ value: String) -> OSType {
        value.utf8.reduce(0) { result, byte in
            (result << 8) + OSType(byte)
        }
    }
}

protocol SuperGlobalHotKeyControllerDelegate: AnyObject {
    func toggleMiniBrowserFromShortcut()
    func toggleBrightScreenFromShortcut()
    func toggleNoSleepLidCloseFromShortcut()
    func showNoSleepLidCloseTimerFromShortcut()
    func toggleMaxFanSpeedFromShortcut()
    func toggleLowerFanSpeedFromShortcut()
    func pastePlainTextFromShortcut()
    func showAgentQuotaUsageFromShortcut()
    func addToDictationDictionaryFromShortcut()
}

private let superGlobalHotKeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let userData else {
        return noErr
    }

    let controller = Unmanaged<SuperGlobalHotKeyController>
        .fromOpaque(userData)
        .takeUnretainedValue()

    return controller.handleHotKeyEvent(event)
}
