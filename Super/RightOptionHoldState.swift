import Foundation

nonisolated struct RightOptionHoldState {
    enum EndReason: Equatable {
        case released
        case cancelled
    }

    enum Action: Equatable {
        case begin
        /// The trigger was released after a long hold: the hold ends at
        /// once, with no toggle grace. Always followed by `.end(.released)`.
        case releaseWithoutGrace
        case scheduleEnd
        case cancelScheduledEnd
        case latch
        case end(EndReason)
    }

    private enum Phase {
        case idle
        case active
        case pendingEnd
        case latched
        case suppressedUntilRelease
    }

    private(set) var isEnabled = false
    private(set) var isRightOptionDown = false
    private(set) var isActive = false
    private var phase = Phase.idle

    mutating func setEnabled(_ enabled: Bool) -> [Action] {
        guard isEnabled != enabled else { return [] }
        isEnabled = enabled
        guard !enabled else { return [] }

        let actions = cancellationActions(reason: .cancelled)
        phase = .idle
        isRightOptionDown = false
        isActive = false
        return actions
    }

    /// Holds at least this long end at release without the toggle grace: a
    /// double-tap to go hands-free only makes sense near the start, and the
    /// hands-free switch shortcut still latches a long hold.
    static let releaseGraceHoldLimit: TimeInterval = 7

    mutating func rightOptionChanged(
        isDown: Bool,
        isExclusiveModifier: Bool,
        heldSeconds: TimeInterval? = nil
    ) -> [Action] {
        guard isEnabled, isRightOptionDown != isDown else { return [] }
        isRightOptionDown = isDown

        if !isDown {
            switch phase {
            case .active:
                if let heldSeconds, heldSeconds >= Self.releaseGraceHoldLimit {
                    phase = .idle
                    isActive = false
                    return [.releaseWithoutGrace, .end(.released)]
                }
                phase = .pendingEnd
                return [.scheduleEnd]
            case .latched:
                return []
            case .idle, .pendingEnd:
                isActive = false
                return []
            case .suppressedUntilRelease:
                phase = .idle
                isActive = false
                return []
            }
        }

        switch phase {
        case .idle:
            guard isExclusiveModifier else {
                phase = .suppressedUntilRelease
                return []
            }
            phase = .active
            isActive = true
            return [.begin]
        case .pendingEnd:
            guard isExclusiveModifier else {
                phase = .suppressedUntilRelease
                isActive = false
                return [.cancelScheduledEnd, .end(.cancelled)]
            }
            phase = .latched
            return [.cancelScheduledEnd, .latch]
        case .latched:
            phase = .suppressedUntilRelease
            isActive = false
            return [.end(isExclusiveModifier ? .released : .cancelled)]
        case .active:
            return []
        case .suppressedUntilRelease:
            return []
        }
    }

    mutating func otherInputWhileHeld() -> [Action] {
        guard isEnabled, isRightOptionDown else { return [] }
        let actions = cancellationActions(reason: .cancelled)
        phase = .suppressedUntilRelease
        isActive = false
        return actions
    }

    /// Latches a held trigger, or a quick roll onto the hands-free switch
    /// during release grace. The original press/release is consumed; the
    /// next deliberate trigger press ends the latched session as usual.
    mutating func latchHeldTrigger() -> [Action] {
        guard isEnabled, phase == .active || phase == .pendingEnd else { return [] }
        let wasPendingEnd = phase == .pendingEnd
        phase = .latched
        isRightOptionDown = false
        return wasPendingEnd ? [.cancelScheduledEnd, .latch] : [.latch]
    }

    /// Ends a latched (hands-free) session as a deliberate press would, for
    /// the pill's confirm button. The trigger is up, so no release follows.
    mutating func finishLatched() -> [Action] {
        guard isEnabled, phase == .latched, !isRightOptionDown else { return [] }
        phase = .idle
        isActive = false
        return [.end(.released)]
    }

    mutating func cancelUntilRelease(rightOptionIsDown: Bool) -> [Action] {
        guard isEnabled else { return [] }
        let actions = cancellationActions(reason: .cancelled)
        isRightOptionDown = rightOptionIsDown
        phase = rightOptionIsDown ? .suppressedUntilRelease : .idle
        isActive = false
        return actions
    }

    /// Ends the recording normally before the user does (recording limit
    /// reached, or the microphone changed), even while the shortcut is
    /// still held. Consume that release so it cannot finish or restart it
    /// again.
    mutating func finishEarly(rightOptionIsDown: Bool) -> [Action] {
        guard isEnabled else { return [] }
        let actions = cancellationActions(reason: .released)
        isRightOptionDown = rightOptionIsDown
        phase = rightOptionIsDown ? .suppressedUntilRelease : .idle
        isActive = false
        return actions
    }

    mutating func completionDelayElapsed() -> [Action] {
        guard isEnabled, !isRightOptionDown, phase == .pendingEnd else { return [] }
        phase = .idle
        isActive = false
        return [.end(.released)]
    }

    private func cancellationActions(reason: EndReason) -> [Action] {
        switch phase {
        case .active, .latched:
            return [.end(reason)]
        case .pendingEnd:
            return [.cancelScheduledEnd, .end(reason)]
        case .idle, .suppressedUntilRelease:
            return []
        }
    }
}

nonisolated enum DictateStartPolicy {
    static func shouldStartCapture(
        microphoneAccessGranted: Bool,
        permissionPromptWasRequired: Bool,
        recordingSessionIsActive: Bool
    ) -> Bool {
        microphoneAccessGranted
            && !permissionPromptWasRequired
            && recordingSessionIsActive
    }
}

nonisolated enum DictateHoldAdmissionPolicy {
    static func isAvailable(
        isEnabled: Bool,
        isShortcutRecording: Bool,
        isProcessing: Bool
    ) -> Bool {
        isEnabled && !isShortcutRecording && !isProcessing
    }
}

nonisolated enum DictateCompletionPolicy {
    static func shouldProcess(
        activeHoldID: UUID?,
        capturingHoldID: UUID?,
        captureIsActive: Bool,
        microphoneIsAuthorized: Bool
    ) -> Bool {
        activeHoldID != nil
            && activeHoldID == capturingHoldID
            && captureIsActive
            && microphoneIsAuthorized
    }
}
