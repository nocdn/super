import AppKit
import Carbon.HIToolbox
import CoreGraphics

nonisolated enum RightOptionHoldPhysicalStateResolution: Equatable {
    case valid
    case awaitingEvents
    case released
    case cancelled

    static func resolve(
        triggerIsPhysicallyDown: Bool,
        physicalHoldIsValid: Bool
    ) -> Self {
        guard triggerIsPhysicallyDown else { return .released }
        return physicalHoldIsValid ? .valid : .cancelled
    }
}

/// Live key state can run ahead of queued NSEvents, especially while the
/// microphone starts. Let those events arrive before repairing a missed edge.
nonisolated struct RightOptionHoldPhysicalStateReconciler {
    private var mismatchBeganAt: CFTimeInterval?

    mutating func resolve(
        triggerIsPhysicallyDown: Bool,
        physicalHoldIsValid: Bool,
        at timestamp: CFTimeInterval
    ) -> RightOptionHoldPhysicalStateResolution {
        let resolution = RightOptionHoldPhysicalStateResolution.resolve(
            triggerIsPhysicallyDown: triggerIsPhysicallyDown,
            physicalHoldIsValid: physicalHoldIsValid
        )
        guard resolution != .valid else {
            reset()
            return .valid
        }
        guard let mismatchBeganAt else {
            self.mismatchBeganAt = timestamp
            return .awaitingEvents
        }
        return timestamp - mismatchBeganAt >= 0.1 ? resolution : .awaitingEvents
    }

    mutating func reset() {
        mismatchBeganAt = nil
    }
}

@MainActor
final class RightOptionHoldMonitor {
    var onHoldBegan: ((CFTimeInterval) -> Void)?
    var onHoldLatched: (() -> Void)?
    var onHoldEnded: ((RightOptionHoldState.EndReason) -> Void)?
    /// The trigger was released; the hold ends after the toggle grace
    /// unless the trigger is pressed again first. Not called when a long
    /// hold skips the grace and ends immediately.
    var onReleaseGraceBegan: (() -> Void)?
    /// A pending release was withdrawn (pressed again, or cancelled).
    var onReleaseGraceCancelled: (() -> Void)?
    var onCancellationRequested: (() -> Void)?

    private static let supportedModifierFlags: [DictateModifierFlags] = [
        .command,
        .option,
        .shift,
        .control,
        .function,
    ]
    private static let toggleGraceDuration = Duration.milliseconds(70)

    private var state = RightOptionHoldState()
    private var physicalStateReconciler = RightOptionHoldPhysicalStateReconciler()
    private var shortcut = DictateShortcut.defaultRightOption
    private var handsFreeShortcut = DictateShortcut.defaultRightCommand
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var globalSystemMonitor: Any?
    private var scheduledEndTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var trackedModifierKeyCodes = Set<UInt16>()
    private var uncertainModifierFlags: DictateModifierFlags = []
    private var lastObservedModifierFlags: DictateModifierFlags = []
    private var monitorsAreInstalled = false
    private var monitorGeneration: UInt = 0
    private var scheduledEndTaskGeneration: UInt = 0
    private var watchdogTaskGeneration: UInt = 0
    private var triggerDownTimestamp: CFTimeInterval?

    var isRecordingSessionActive: Bool { state.isActive }

    func setShortcut(_ shortcut: DictateShortcut) {
        guard self.shortcut != shortcut else { return }
        let wasEnabled = state.isEnabled
        if wasEnabled {
            handle(state.setEnabled(false))
            removeMonitors()
        }

        self.shortcut = shortcut
        SuperLog.info("Dictate shortcut monitor configuration changed")

        if wasEnabled {
            handle(state.setEnabled(true))
            guard installMonitors() else {
                handle(state.setEnabled(false))
                return
            }
        }
    }

    func setHandsFreeShortcut(_ shortcut: DictateShortcut) {
        guard handsFreeShortcut != shortcut else { return }
        handsFreeShortcut = shortcut
        SuperLog.info("Dictate hands-free switch shortcut changed")
    }

    func setEnabled(_ enabled: Bool) {
        guard state.isEnabled != enabled else { return }
        if enabled {
            handle(state.setEnabled(true))
            guard installMonitors() else {
                handle(state.setEnabled(false))
                return
            }
        } else {
            handle(state.setEnabled(false))
            removeMonitors()
        }
    }

    func stop() {
        setEnabled(false)
    }

    /// The pill's confirm button: ends hands-free recording and transcribes,
    /// as pressing the shortcut again would.
    func finishLatchedHold() {
        let actions = state.finishLatched()
        guard !actions.isEmpty else { return }
        SuperLog.info("Dictate hands-free recording finished from the pill")
        handle(actions)
    }

    func cancelUntilRelease() {
        guard state.isActive || state.isRightOptionDown else {
            triggerDownTimestamp = nil
            onCancellationRequested?()
            return
        }
        let triggerIsDown = state.isRightOptionDown && triggerIsPhysicallyDown()
        handle(state.cancelUntilRelease(rightOptionIsDown: triggerIsDown))
        triggerDownTimestamp = nil
        startSuppressedReleaseWatchdogIfNeeded()
    }

    func finishEarly() {
        let triggerIsDown = state.isRightOptionDown && triggerIsPhysicallyDown()
        let actions = state.finishEarly(rightOptionIsDown: triggerIsDown)
        triggerDownTimestamp = nil
        handle(actions)
        startSuppressedReleaseWatchdogIfNeeded()
    }

    @discardableResult
    func reconcilePhysicalState() -> Bool {
        guard state.isRightOptionDown else {
            physicalStateReconciler.reset()
            return state.isActive
        }

        let holdIsValid = physicalHoldIsValid()
        let triggerIsDown = holdIsValid || triggerIsPhysicallyDown()
        switch physicalStateReconciler.resolve(
            triggerIsPhysicallyDown: triggerIsDown,
            physicalHoldIsValid: holdIsValid,
            at: ProcessInfo.processInfo.systemUptime
        ) {
        case .valid, .awaitingEvents:
            return true
        case .released:
            SuperLog.info("Dictate shortcut physical state reconciled as released")
            setTriggerDown(false, canArm: false)
        case .cancelled:
            SuperLog.warning("Dictate shortcut physical state reconciled as cancelled")
            cancelHeldTrigger()
        }
        return false
    }

    @discardableResult
    private func installMonitors() -> Bool {
        removeMonitors()
        seedModifierTracking()
        let generation = monitorGeneration
        let keyboardMask: NSEvent.EventTypeMask = [
            .flagsChanged,
            .keyDown,
            .keyUp,
        ]
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: keyboardMask.union(.systemDefined)
        ) { [weak self] event in
            guard !DictateSyntheticEvent.isMarked(event) else {
                return event
            }
            self?.process(
                type: event.type,
                keyCode: Self.keyCode(for: event),
                flags: event.modifierFlags,
                isARepeat: event.type == .keyDown && event.isARepeat,
                eventTimestamp: event.timestamp,
                generation: generation
            )
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: keyboardMask) { [weak self] event in
            guard !DictateSyntheticEvent.isMarked(event) else { return }
            self?.process(
                type: event.type,
                keyCode: Self.keyCode(for: event),
                flags: event.modifierFlags,
                isARepeat: event.type == .keyDown && event.isARepeat,
                eventTimestamp: event.timestamp,
                generation: generation
            )
        }
        globalSystemMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .systemDefined
        ) { [weak self] event in
            guard !DictateSyntheticEvent.isMarked(event) else { return }
            self?.process(
                type: event.type,
                keyCode: Self.keyCode(for: event),
                flags: event.modifierFlags,
                isARepeat: false,
                eventTimestamp: event.timestamp,
                generation: generation
            )
        }
        let installed = localMonitor != nil
            && globalMonitor != nil
            && globalSystemMonitor != nil
        if installed {
            monitorsAreInstalled = true
            installWorkspaceObservers(generation: generation)
        }
        SuperLog.info(
            "Dictate shortcut monitor installed; local=\(localMonitor != nil); global=\(globalMonitor != nil); system=\(globalSystemMonitor != nil)"
        )
        if !installed {
            SuperLog.error("Dictate shortcut monitor could not be installed")
            removeMonitors()
        }
        return installed
    }

    private func removeMonitors() {
        monitorGeneration &+= 1
        monitorsAreInstalled = false
        cancelScheduledEndTask()
        cancelWatchdogTask()
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let globalSystemMonitor {
            NSEvent.removeMonitor(globalSystemMonitor)
            self.globalSystemMonitor = nil
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(center.removeObserver)
        workspaceObservers.removeAll()
        trackedModifierKeyCodes.removeAll()
        uncertainModifierFlags = []
        lastObservedModifierFlags = []
        triggerDownTimestamp = nil
        physicalStateReconciler.reset()
    }

    private func process(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        isARepeat: Bool,
        eventTimestamp: CFTimeInterval,
        generation: UInt
    ) {
        guard generation == monitorGeneration,
              monitorsAreInstalled,
              state.isEnabled else { return }

        // Escape discards the whole dictation — capture (held or
        // latched/hands-free) or an in-flight transcription — unless
        // Escape itself is the dictation shortcut.
        if type == .keyDown,
           keyCode == UInt16(kVK_Escape),
           keyCode != shortcut.keyCode,
           !isARepeat {
            SuperLog.info("Dictate discarded; reason=escape")
            cancelUntilRelease()
            return
        }

        let handsFreeWasDown = trackedModifierKeyCodes.contains(handsFreeShortcut.keyCode)
        if type == .flagsChanged {
            updateModifierTracking(keyCode: keyCode, flags: flags)
        }

        // Track even consumed modifier events, and latch only on a press,
        // not the switch's release. A quick roll may release the trigger first.
        if !isARepeat, isHandsFreeSwitchEvent(
            type: type,
            keyCode: keyCode,
            flags: flags,
            wasDown: handsFreeWasDown
        ) {
            let actions = state.latchHeldTrigger()
            if !actions.isEmpty {
                let timing = triggerDownTimestamp.map {
                    String(format: "%.1f", max(0, eventTimestamp - $0) * 1_000)
                } ?? "unavailable"
                SuperLog.info(
                    "Dictate hands-free switch pressed; latching held recording; triggerToSwitchMilliseconds=\(timing)"
                )
                handle(actions)
                return
            }
        }

        if shortcut.isModifierOnly {
            processModifierOnlyTrigger(
                type: type,
                keyCode: keyCode,
                flags: flags,
                eventTimestamp: eventTimestamp
            )
        } else {
            processRegularTrigger(
                type: type,
                keyCode: keyCode,
                flags: flags,
                isARepeat: isARepeat,
                eventTimestamp: eventTimestamp
            )
        }
    }

    private func processModifierOnlyTrigger(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        eventTimestamp: CFTimeInterval
    ) {
        switch type {
        case .flagsChanged:
            let triggerIsDown = trackedModifierKeyCodes.contains(shortcut.keyCode)
            if keyCode == shortcut.keyCode
                || (state.isRightOptionDown && !triggerIsDown) {
                setTriggerDown(
                    triggerIsDown,
                    canArm: modifierOnlyTriggerIsExclusive(eventFlags: flags),
                    eventTimestamp: eventTimestamp
                )
                return
            }

            if state.isRightOptionDown {
                cancelHeldTrigger()
            }
        case .keyDown, .systemDefined:
            if state.isRightOptionDown {
                cancelHeldTrigger()
            }
        case .keyUp:
            if state.isRightOptionDown, keyCode != shortcut.keyCode {
                cancelHeldTrigger()
            }
        default:
            break
        }
    }

    private func processRegularTrigger(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        isARepeat: Bool,
        eventTimestamp: CFTimeInterval
    ) {
        switch type {
        case .keyDown:
            if keyCode == shortcut.keyCode {
                guard !isARepeat else { return }
                setTriggerDown(
                    true,
                    canArm: DictateShortcutPolicy.modifiersMatchExactly(
                        shortcut,
                        eventFlags: flags
                    ),
                    eventTimestamp: eventTimestamp
                )
            } else if state.isRightOptionDown {
                cancelHeldTrigger()
            }
        case .keyUp:
            guard state.isRightOptionDown else { return }
            guard keyCode == shortcut.keyCode else {
                cancelHeldTrigger()
                return
            }
            setTriggerDown(false, canArm: false, eventTimestamp: eventTimestamp)
        case .flagsChanged:
            guard state.isRightOptionDown else { return }
            if keyCode == UInt16(kVK_CapsLock)
                || !DictateShortcutPolicy.modifiersMatchExactly(
                    shortcut,
                    eventFlags: flags
                ) {
                cancelHeldTrigger()
            }
        case .systemDefined:
            if state.isRightOptionDown {
                cancelHeldTrigger()
            }
        default:
            break
        }
    }

    private func setTriggerDown(
        _ isDown: Bool,
        canArm: Bool,
        eventTimestamp: CFTimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let wasDown = state.isRightOptionDown
        let heldSeconds = isDown ? nil : triggerDownTimestamp.map { max(0, eventTimestamp - $0) }
        let actions = state.rightOptionChanged(
            isDown: isDown,
            isExclusiveModifier: canArm,
            heldSeconds: heldSeconds
        )
        guard wasDown != state.isRightOptionDown else { return }
        if isDown {
            triggerDownTimestamp = eventTimestamp
        }

        SuperLog.info("Dictate shortcut trigger event; isDown=\(isDown)")
        handle(actions)
        if !isDown {
            triggerDownTimestamp = nil
        }

        if isDown, actions.isEmpty, !state.isActive {
            startSuppressedReleaseWatchdogIfNeeded()
        } else if !isDown, actions.isEmpty {
            cancelWatchdogTask()
        }
    }

    private func cancelHeldTrigger() {
        guard state.isRightOptionDown else { return }
        let actions = state.otherInputWhileHeld()
        handle(actions)
        triggerDownTimestamp = nil
        if actions.isEmpty {
            startSuppressedReleaseWatchdogIfNeeded()
        }
    }

    private func modifierOnlyTriggerIsExclusive(
        eventFlags: NSEvent.ModifierFlags
    ) -> Bool {
        DictateShortcutPolicy.modifiersMatchExactly(shortcut, eventFlags: eventFlags)
            && trackedModifierKeyCodes.count == 1
            && trackedModifierKeyCodes.contains(shortcut.keyCode)
            && uncertainModifierFlags.isEmpty
    }

    /// The configured hands-free switch key going down. Modifier-only
    /// switches surface as flagsChanged on their key; regular keys match
    /// on keyDown with exact modifiers. Never matches the dictation
    /// shortcut itself.
    private func isHandsFreeSwitchEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        wasDown: Bool
    ) -> Bool {
        guard handsFreeShortcut != shortcut else { return false }
        if handsFreeShortcut.isModifierOnly {
            return type == .flagsChanged && keyCode == handsFreeShortcut.keyCode
                && !wasDown && trackedModifierKeyCodes.contains(keyCode)
        }
        return type == .keyDown
            && keyCode == handsFreeShortcut.keyCode
            && DictateShortcutPolicy.modifiersMatchExactly(
                handsFreeShortcut,
                eventFlags: flags
            )
    }

    private func handle(_ actions: [RightOptionHoldState.Action]) {
        for action in actions {
            switch action {
            case .begin:
                physicalStateReconciler.reset()
                SuperLog.info("Dictate shortcut hold began")
                startWatchdog()
                onHoldBegan?(triggerDownTimestamp ?? ProcessInfo.processInfo.systemUptime)
            case .releaseWithoutGrace:
                physicalStateReconciler.reset()
                SuperLog.info("Dictate shortcut release grace skipped; long hold")
                cancelWatchdogTask()
            case .scheduleEnd:
                physicalStateReconciler.reset()
                SuperLog.info("Dictate shortcut release grace began")
                cancelWatchdogTask()
                scheduleEndAfterToggleGrace()
                onReleaseGraceBegan?()
            case .cancelScheduledEnd:
                cancelScheduledEndTask()
                onReleaseGraceCancelled?()
                if state.isRightOptionDown, state.isActive {
                    startWatchdog()
                }
            case .latch:
                physicalStateReconciler.reset()
                cancelWatchdogTask()
                SuperLog.info("Dictate recording latched")
                onHoldLatched?()
            case let .end(reason):
                physicalStateReconciler.reset()
                SuperLog.info("Dictate shortcut hold ended; reason=\(reason)")
                cancelScheduledEndTask()
                cancelWatchdogTask()
                onHoldEnded?(reason)
                startSuppressedReleaseWatchdogIfNeeded()
            }
        }
    }

    private static func keyCode(for event: NSEvent) -> UInt16 {
        switch event.type {
        case .flagsChanged, .keyDown, .keyUp:
            return event.keyCode
        default:
            return 0
        }
    }

    private func physicalHoldIsValid() -> Bool {
        guard state.isRightOptionDown else { return false }

        if shortcut.isModifierOnly {
            return trackedModifierKeyCodes.count == 1
                && trackedModifierKeyCodes.contains(shortcut.keyCode)
                && uncertainModifierFlags.isEmpty
                && aggregateModifiersMatchShortcut()
        }

        return CGEventSource.keyState(
            .combinedSessionState,
            key: CGKeyCode(shortcut.keyCode)
        ) && aggregateModifiersMatchShortcut()
    }

    private func triggerIsPhysicallyDown() -> Bool {
        if let modifier = shortcut.physicalModifier {
            guard trackedModifierKeyCodes.contains(shortcut.keyCode) else { return false }
            return DictateShortcutPolicy.modifierFlags(
                from: CGEventSource.flagsState(.combinedSessionState)
            ).contains(modifier.modifierFlag)
        }

        return CGEventSource.keyState(
            .combinedSessionState,
            key: CGKeyCode(shortcut.keyCode)
        )
    }

    private func aggregateModifiersMatchShortcut() -> Bool {
        DictateShortcutPolicy.modifiersMatchExactly(
            shortcut,
            eventFlags: CGEventSource.flagsState(.combinedSessionState)
        )
    }

    private func startWatchdog() {
        cancelWatchdogTask()
        let taskGeneration = watchdogTaskGeneration
        let generation = monitorGeneration
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    self?.clearWatchdogTask(generation: taskGeneration)
                    return
                }
                guard let self,
                      generation == monitorGeneration,
                      taskGeneration == watchdogTaskGeneration,
                      state.isActive else {
                    self?.clearWatchdogTask(generation: taskGeneration)
                    return
                }
                guard reconcilePhysicalState() else { return }
            }
        }
    }

    private func scheduleEndAfterToggleGrace() {
        cancelScheduledEndTask()
        let taskGeneration = scheduledEndTaskGeneration
        let generation = monitorGeneration
        scheduledEndTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.toggleGraceDuration)
            } catch {
                self?.clearScheduledEndTask(generation: taskGeneration)
                return
            }
            guard !Task.isCancelled,
                  let self,
                  generation == monitorGeneration,
                  taskGeneration == scheduledEndTaskGeneration else { return }
            clearScheduledEndTask(generation: taskGeneration)
            handle(state.completionDelayElapsed())
        }
    }

    private func startSuppressedReleaseWatchdogIfNeeded() {
        guard state.isEnabled, state.isRightOptionDown else { return }
        cancelWatchdogTask()
        let taskGeneration = watchdogTaskGeneration
        let generation = monitorGeneration
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    self?.clearWatchdogTask(generation: taskGeneration)
                    return
                }
                guard let self,
                      generation == monitorGeneration,
                      taskGeneration == watchdogTaskGeneration,
                      state.isEnabled,
                      state.isRightOptionDown else {
                    self?.clearWatchdogTask(generation: taskGeneration)
                    return
                }
                guard !triggerIsPhysicallyDown() else { continue }
                setTriggerDown(false, canArm: false)
                clearWatchdogTask(generation: taskGeneration)
                return
            }
        }
    }

    private func cancelWatchdogTask() {
        watchdogTaskGeneration &+= 1
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func cancelScheduledEndTask() {
        scheduledEndTaskGeneration &+= 1
        scheduledEndTask?.cancel()
        scheduledEndTask = nil
    }

    private func clearScheduledEndTask(generation: UInt) {
        guard generation == scheduledEndTaskGeneration else { return }
        scheduledEndTask = nil
    }

    private func clearWatchdogTask(generation: UInt) {
        guard generation == watchdogTaskGeneration else { return }
        watchdogTask = nil
    }

    private func seedModifierTracking() {
        trackedModifierKeyCodes.removeAll()
        let flags = DictateShortcutPolicy.modifierFlags(
            from: CGEventSource.flagsState(.combinedSessionState)
        )
        lastObservedModifierFlags = flags
        uncertainModifierFlags = flags
    }

    private func updateModifierTracking(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags
    ) {
        let currentFlags = DictateShortcutPolicy.modifierFlags(from: flags)

        for modifierFlag in Self.supportedModifierFlags
        where !currentFlags.contains(modifierFlag) {
            removeTrackedModifierKeys(for: modifierFlag)
            uncertainModifierFlags.remove(modifierFlag)
        }

        if let changedModifier = DictatePhysicalModifier(keyCode: keyCode) {
            let modifierFlag = changedModifier.modifierFlag
            if currentFlags.contains(modifierFlag) {
                if !lastObservedModifierFlags.contains(modifierFlag) {
                    removeTrackedModifierKeys(for: modifierFlag)
                    trackedModifierKeyCodes.insert(keyCode)
                    uncertainModifierFlags.remove(modifierFlag)
                } else if trackedModifierKeyCodes.remove(keyCode) == nil {
                    // The aggregate flag stays set when the opposite side is held,
                    // so the changed key's tracked state is the reliable edge.
                    trackedModifierKeyCodes.insert(keyCode)
                }
            }
        } else {
            for modifierFlag in Self.supportedModifierFlags
            where currentFlags.contains(modifierFlag)
                && !lastObservedModifierFlags.contains(modifierFlag) {
                uncertainModifierFlags.insert(modifierFlag)
            }
        }

        // Device-specific bits are supplemental. Some keyboards omit right-side
        // bits, but a present bit still recovers an opposite-side press that an
        // NSEvent monitor may have missed (notably Left Option for the default).
        for modifier in DictatePhysicalModifier.allCases {
            guard currentFlags.contains(modifier.modifierFlag),
                  let deviceBit = Self.deviceBit(for: modifier),
                  flags.rawValue & deviceBit != 0 else { continue }
            trackedModifierKeyCodes.insert(modifier.keyCode)
        }

        lastObservedModifierFlags = currentFlags
    }

    private func removeTrackedModifierKeys(for flag: DictateModifierFlags) {
        for modifier in DictatePhysicalModifier.allCases
        where modifier.modifierFlag == flag {
            trackedModifierKeyCodes.remove(modifier.keyCode)
        }
    }

    private static func deviceBit(for modifier: DictatePhysicalModifier) -> UInt? {
        switch modifier {
        case .leftControl: 0x0001
        case .leftShift: 0x0002
        case .rightShift: 0x0004
        case .leftCommand: 0x0008
        case .rightCommand: 0x0010
        case .leftOption: 0x0020
        case .rightOption: 0x0040
        case .rightControl: 0x2000
        case .function: nil
        }
    }

    private func installWorkspaceObservers(generation: UInt) {
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            workspaceObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self,
                              generation == self.monitorGeneration else { return }
                        self.cancelUntilRelease()
                    }
                }
            )
        }
    }
}
