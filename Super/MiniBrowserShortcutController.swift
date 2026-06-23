import Carbon
import Foundation

protocol MiniBrowserShortcutControllerDelegate: AnyObject {
    func toggleMiniBrowserFromShortcut()
}

final class MiniBrowserShortcutController {
    weak var delegate: MiniBrowserShortcutControllerDelegate?

    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private let hotKeyID = EventHotKeyID(
        signature: MiniBrowserShortcutController.fourCharCode("SMBR"),
        id: 1
    )

    deinit {
        stop()
    }

    func start() {
        guard hotKey == nil else {
            return
        }

        installEventHandlerIfNeeded()

        var registeredHotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_B),
            UInt32(cmdKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &registeredHotKey
        )

        guard status == noErr, let registeredHotKey else {
            SuperLog.error("could not register mini browser shortcut; status=\(status)")
            return
        }

        hotKey = registeredHotKey
        SuperLog.info("registered mini browser shortcut Option-Command-B")
    }

    func stop() {
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }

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
              eventHotKeyID.signature == hotKeyID.signature,
              eventHotKeyID.id == hotKeyID.id
        else {
            return status
        }

        DispatchQueue.main.async { [weak self] in
            self?.delegate?.toggleMiniBrowserFromShortcut()
        }

        return noErr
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
            miniBrowserHotKeyEventHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &installedHandler
        )

        guard status == noErr, let installedHandler else {
            SuperLog.error("could not install mini browser shortcut event handler; status=\(status)")
            return
        }

        eventHandler = installedHandler
    }

    private static func fourCharCode(_ value: String) -> OSType {
        value.utf8.reduce(0) { result, byte in
            (result << 8) + OSType(byte)
        }
    }
}

private let miniBrowserHotKeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let userData else {
        return noErr
    }

    let controller = Unmanaged<MiniBrowserShortcutController>
        .fromOpaque(userData)
        .takeUnretainedValue()

    return controller.handleHotKeyEvent(event)
}
