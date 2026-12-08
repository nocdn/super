import Foundation

@main
private enum RightOptionHoldStateTests {
    static func main() {
        normalReleaseWaitsForToggleGrace()
        longHoldSkipsReleaseGrace()
        secondPressLatchesUntilThirdPress()
        handsFreeSwitchLatchesMidHold()
        handsFreeSwitchLatchesDuringReleaseGrace()
        handsFreeSwitchIgnoresOtherPhases()
        pillConfirmFinishesOnlyLatchedSessions()
        nonExclusiveSecondPressCancels()
        otherInputSuppressesUntilRelease()
        otherInputEndsActiveHold()
        disablingEndsEveryActivePhase()
        explicitCancellationDoesNotCompleteHold()
        recordingLimitCompletesEveryActivePhaseOnce()
        physicalStateReconciliation()
        holdAdmissionBlocksProcessing()
        captureStartPolicy()
        completionRequiresActiveCapture()
        print("Right Option hold state tests passed")
    }

    private static func recordingLimitCompletesEveryActivePhaseOnce() {
        for phase in ["held", "latched", "releaseGrace"] {
            for physicallyDown in [false, true] {
                var state = RightOptionHoldState()
                _ = state.setEnabled(true)
                _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
                if phase == "latched" {
                    _ = state.latchHeldTrigger()
                } else if phase == "releaseGrace" {
                    _ = state.rightOptionChanged(isDown: false, isExclusiveModifier: true)
                }
                let expected: [RightOptionHoldState.Action] = phase == "releaseGrace"
                    ? [.cancelScheduledEnd, .end(.released)]
                    : [.end(.released)]
                expect(state.finishEarly(rightOptionIsDown: physicallyDown), equals: expected)
                expect(state.isActive, equals: false)
                expect(state.completionDelayElapsed(), equals: [])
                expect(state.finishEarly(rightOptionIsDown: physicallyDown), equals: [])
                // Neither auto-repeat nor the final physical release may
                // restart or cancel the completed dictation.
                if physicallyDown {
                    expect(state.rightOptionChanged(isDown: true, isExclusiveModifier: true), equals: [])
                }
                expect(state.rightOptionChanged(isDown: false, isExclusiveModifier: true), equals: [])
                expect(state.rightOptionChanged(isDown: true, isExclusiveModifier: true), equals: [.begin])
            }
        }
    }

    private static func longHoldSkipsReleaseGrace() {
        // Just under the limit still waits for a possible double-tap.
        var short = RightOptionHoldState()
        _ = short.setEnabled(true)
        _ = short.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(
            short.rightOptionChanged(isDown: false, isExclusiveModifier: true, heldSeconds: 6.99),
            equals: [.scheduleEnd]
        )

        var long = RightOptionHoldState()
        _ = long.setEnabled(true)
        _ = long.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(
            long.rightOptionChanged(isDown: false, isExclusiveModifier: true, heldSeconds: 7),
            equals: [.releaseWithoutGrace, .end(.released)]
        )
        expect(long.isActive, equals: false)
        expect(long.completionDelayElapsed(), equals: [])
        // The next press starts a new dictation rather than latching.
        expect(long.rightOptionChanged(isDown: true, isExclusiveModifier: true), equals: [.begin])

        // A latched session ignores hold length; its next press ends it.
        var latched = RightOptionHoldState()
        _ = latched.setEnabled(true)
        _ = latched.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(latched.latchHeldTrigger(), equals: [.latch])
        expect(
            latched.rightOptionChanged(isDown: false, isExclusiveModifier: true, heldSeconds: 30),
            equals: []
        )
    }

    private static func normalReleaseWaitsForToggleGrace() {
        var state = RightOptionHoldState()
        expect(state.setEnabled(true), equals: [])
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.begin]
        )
        expect(state.isActive, equals: true)
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: true),
            equals: [.scheduleEnd]
        )
        expect(state.isActive, equals: true)
        expect(state.completionDelayElapsed(), equals: [.end(.released)])
        expect(state.isActive, equals: false)
        expect(state.completionDelayElapsed(), equals: [])
    }

    private static func secondPressLatchesUntilThirdPress() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.begin]
        )
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: [.scheduleEnd]
        )
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.cancelScheduledEnd, .latch]
        )
        expect(state.completionDelayElapsed(), equals: [])
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: []
        )
        expect(state.isActive, equals: true)
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.end(.released)]
        )
        expect(state.isActive, equals: false)
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: []
        )
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.begin]
        )
    }

    private static func handsFreeSwitchLatchesMidHold() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.begin]
        )
        expect(state.latchHeldTrigger(), equals: [.latch])
        expect(state.isActive, equals: true)
        // The still-held trigger's release is consumed: no schedule, no end.
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: []
        )
        expect(state.isActive, equals: true)
        // A later deliberate press ends the latched session as usual.
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.end(.released)]
        )
        expect(state.isActive, equals: false)
    }

    private static func pillConfirmFinishesOnlyLatchedSessions() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        expect(state.finishLatched(), equals: [])
        _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        // A held (not latched) trigger is ended by its release, not the pill.
        expect(state.finishLatched(), equals: [])
        expect(state.latchHeldTrigger(), equals: [.latch])
        expect(state.finishLatched(), equals: [.end(.released)])
        expect(state.isActive, equals: false)
        // Idle again: the next press starts a new hold.
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.begin]
        )
    }

    private static func handsFreeSwitchIgnoresOtherPhases() {
        var idle = RightOptionHoldState()
        _ = idle.setEnabled(true)
        expect(idle.latchHeldTrigger(), equals: [])

        var latched = RightOptionHoldState()
        _ = latched.setEnabled(true)
        _ = latched.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = latched.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        _ = latched.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(latched.latchHeldTrigger(), equals: [])
        expect(latched.isActive, equals: true)
    }

    private static func handsFreeSwitchLatchesDuringReleaseGrace() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = state.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        expect(state.latchHeldTrigger(), equals: [.cancelScheduledEnd, .latch])
        expect(state.completionDelayElapsed(), equals: [])
        expect(state.isActive, equals: true)
        expect(state.finishLatched(), equals: [.end(.released)])
        expect(state.latchHeldTrigger(), equals: [])
    }

    private static func nonExclusiveSecondPressCancels() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = state.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: false),
            equals: [.cancelScheduledEnd, .end(.cancelled)]
        )
        expect(state.completionDelayElapsed(), equals: [])
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: []
        )
    }

    private static func otherInputSuppressesUntilRelease() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: false),
            equals: []
        )
        expect(state.otherInputWhileHeld(), equals: [])
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: []
        )
        expect(
            state.rightOptionChanged(isDown: true, isExclusiveModifier: true),
            equals: [.begin]
        )
    }

    private static func disablingEndsEveryActivePhase() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(state.setEnabled(false), equals: [.end(.cancelled)])
        expect(state.isActive, equals: false)

        var pendingState = RightOptionHoldState()
        _ = pendingState.setEnabled(true)
        _ = pendingState.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = pendingState.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        expect(
            pendingState.setEnabled(false),
            equals: [.cancelScheduledEnd, .end(.cancelled)]
        )

        var latchedState = RightOptionHoldState()
        _ = latchedState.setEnabled(true)
        _ = latchedState.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = latchedState.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        _ = latchedState.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = latchedState.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        expect(latchedState.setEnabled(false), equals: [.end(.cancelled)])
    }

    private static func otherInputEndsActiveHold() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(state.otherInputWhileHeld(), equals: [.end(.cancelled)])
        expect(state.completionDelayElapsed(), equals: [])
    }

    private static func explicitCancellationDoesNotCompleteHold() {
        var state = RightOptionHoldState()
        _ = state.setEnabled(true)
        _ = state.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        expect(
            state.cancelUntilRelease(rightOptionIsDown: true),
            equals: [.end(.cancelled)]
        )
        expect(
            state.rightOptionChanged(isDown: false, isExclusiveModifier: false),
            equals: []
        )

        var physicallyReleasedState = RightOptionHoldState()
        _ = physicallyReleasedState.setEnabled(true)
        _ = physicallyReleasedState.rightOptionChanged(
            isDown: true,
            isExclusiveModifier: true
        )
        _ = physicallyReleasedState.rightOptionChanged(
            isDown: false,
            isExclusiveModifier: false
        )
        expect(
            physicallyReleasedState.cancelUntilRelease(rightOptionIsDown: false),
            equals: [.cancelScheduledEnd, .end(.cancelled)]
        )

        var latchedState = RightOptionHoldState()
        _ = latchedState.setEnabled(true)
        _ = latchedState.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = latchedState.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        _ = latchedState.rightOptionChanged(isDown: true, isExclusiveModifier: true)
        _ = latchedState.rightOptionChanged(isDown: false, isExclusiveModifier: false)
        expect(
            latchedState.cancelUntilRelease(rightOptionIsDown: false),
            equals: [.end(.cancelled)]
        )
    }

    private static func physicalStateReconciliation() {
        expect(
            RightOptionHoldPhysicalStateResolution.resolve(
                triggerIsPhysicallyDown: false,
                physicalHoldIsValid: false
            ),
            equals: .released
        )
        expect(
            RightOptionHoldPhysicalStateResolution.resolve(
                triggerIsPhysicallyDown: true,
                physicalHoldIsValid: false
            ),
            equals: .cancelled
        )
        expect(
            RightOptionHoldPhysicalStateResolution.resolve(
                triggerIsPhysicallyDown: true,
                physicalHoldIsValid: true
            ),
            equals: .valid
        )

        var reconciler = RightOptionHoldPhysicalStateReconciler()
        // Command is physically down before its queued event can latch.
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: true, physicalHoldIsValid: false, at: 10
        ), equals: .awaitingEvents)
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: true, physicalHoldIsValid: false, at: 10.05
        ), equals: .awaitingEvents)
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: true, physicalHoldIsValid: true, at: 10.06
        ), equals: .valid)
        // A later, genuinely missed release still gets repaired after grace.
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: false, physicalHoldIsValid: false, at: 11
        ), equals: .awaitingEvents)
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: false, physicalHoldIsValid: false, at: 11.11
        ), equals: .released)
        reconciler.reset()
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: true, physicalHoldIsValid: false, at: 12
        ), equals: .awaitingEvents)
        expect(reconciler.resolve(
            triggerIsPhysicallyDown: true, physicalHoldIsValid: false, at: 12.11
        ), equals: .cancelled)
    }

    private static func captureStartPolicy() {
        expect(
            DictateStartPolicy.shouldStartCapture(
                microphoneAccessGranted: true,
                permissionPromptWasRequired: false,
                recordingSessionIsActive: true
            ),
            equals: true
        )
        expect(
            DictateStartPolicy.shouldStartCapture(
                microphoneAccessGranted: true,
                permissionPromptWasRequired: true,
                recordingSessionIsActive: true
            ),
            equals: false
        )
        expect(
            DictateStartPolicy.shouldStartCapture(
                microphoneAccessGranted: true,
                permissionPromptWasRequired: false,
                recordingSessionIsActive: false
            ),
            equals: false
        )
    }

    private static func holdAdmissionBlocksProcessing() {
        expect(
            DictateHoldAdmissionPolicy.isAvailable(
                isEnabled: true,
                isShortcutRecording: false,
                isProcessing: false
            ),
            equals: true
        )
        expect(
            DictateHoldAdmissionPolicy.isAvailable(
                isEnabled: true,
                isShortcutRecording: false,
                isProcessing: true
            ),
            equals: false
        )
        expect(
            DictateHoldAdmissionPolicy.isAvailable(
                isEnabled: true,
                isShortcutRecording: true,
                isProcessing: false
            ),
            equals: false
        )
        expect(
            DictateHoldAdmissionPolicy.isAvailable(
                isEnabled: false,
                isShortcutRecording: false,
                isProcessing: false
            ),
            equals: false
        )
    }

    private static func completionRequiresActiveCapture() {
        let activeHoldID = UUID()
        expect(
            DictateCompletionPolicy.shouldProcess(
                activeHoldID: activeHoldID,
                capturingHoldID: activeHoldID,
                captureIsActive: true,
                microphoneIsAuthorized: true
            ),
            equals: true
        )
        expect(
            DictateCompletionPolicy.shouldProcess(
                activeHoldID: activeHoldID,
                capturingHoldID: nil,
                captureIsActive: true,
                microphoneIsAuthorized: true
            ),
            equals: false
        )
        expect(
            DictateCompletionPolicy.shouldProcess(
                activeHoldID: activeHoldID,
                capturingHoldID: UUID(),
                captureIsActive: true,
                microphoneIsAuthorized: true
            ),
            equals: false
        )
        expect(
            DictateCompletionPolicy.shouldProcess(
                activeHoldID: activeHoldID,
                capturingHoldID: activeHoldID,
                captureIsActive: false,
                microphoneIsAuthorized: true
            ),
            equals: false
        )
        expect(
            DictateCompletionPolicy.shouldProcess(
                activeHoldID: activeHoldID,
                capturingHoldID: activeHoldID,
                captureIsActive: true,
                microphoneIsAuthorized: false
            ),
            equals: false
        )
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard actual == expected else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }
}
