import Carbon
import Foundation

/// Global Carbon hotkeys for Super menu-bar features.
/// SwiftUI MenuBarExtra `.keyboardShortcut` only works while the menu is key,
/// so accessory apps need RegisterEventHotKey for system-wide shortcuts.
final class SuperGlobalHotKeyController {
    enum Action: UInt32 {
        case toggleMiniBrowser = 1
        case toggleBrightScreen = 2
        case toggleNoSleepLidClose = 3

        var shortcutDescription: String {
            switch self {
            case .toggleMiniBrowser:
                return "Option-Command-B"
            case .toggleBrightScreen:
                return "Option-B"
            case .toggleNoSleepLidClose:
                return "Option-Command-S"
            }
        }
    }

    weak var delegate: SuperGlobalHotKeyControllerDelegate?

    private var eventHandler: EventHandlerRef?
    private var hotKeys: [Action: EventHotKeyRef] = [:]
    private static let signature = fourCharCode("SUPR")

    deinit {
        stop()
    }

    func start() {
        installEventHandlerIfNeeded()
        registerHotKey(
            action: .toggleMiniBrowser,
            keyCode: UInt32(kVK_ANSI_B),
            modifiers: UInt32(cmdKey | optionKey)
        )
        registerHotKey(
            action: .toggleBrightScreen,
            keyCode: UInt32(kVK_ANSI_B),
            modifiers: UInt32(optionKey)
        )
        registerHotKey(
            action: .toggleNoSleepLidClose,
            keyCode: UInt32(kVK_ANSI_S),
            modifiers: UInt32(cmdKey | optionKey)
        )
    }

    func stop() {
        for hotKey in hotKeys.values {
            UnregisterEventHotKey(hotKey)
        }
        hotKeys.removeAll()

        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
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
              let action = Action(rawValue: eventHotKeyID.id)
        else {
            return status == noErr ? OSStatus(eventNotHandledErr) : status
        }

        SuperLog.info("global hotkey received; shortcut=\(action.shortcutDescription)")

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch action {
            case .toggleMiniBrowser:
                self.delegate?.toggleMiniBrowserFromShortcut()
            case .toggleBrightScreen:
                self.delegate?.toggleBrightScreenFromShortcut()
            case .toggleNoSleepLidClose:
                self.delegate?.toggleNoSleepLidCloseFromShortcut()
            }
        }

        return noErr
    }

    private func registerHotKey(action: Action, keyCode: UInt32, modifiers: UInt32) {
        if hotKeys[action] != nil {
            SuperLog.info("global hotkey already registered; shortcut=\(action.shortcutDescription)")
            return
        }

        var registeredHotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(
            signature: Self.signature,
            id: action.rawValue
        )

        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &registeredHotKey
        )

        guard status == noErr, let registeredHotKey else {
            SuperLog.error("could not register global hotkey; shortcut=\(action.shortcutDescription); status=\(status)")
            return
        }

        hotKeys[action] = registeredHotKey
        SuperLog.info("registered global hotkey \(action.shortcutDescription)")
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
