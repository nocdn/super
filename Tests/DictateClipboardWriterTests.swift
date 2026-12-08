import AppKit
import ApplicationServices
import Darwin
import Foundation

@main
private enum DictateTextInserterTests {
    nonisolated private struct FixtureError: Error {}

    @MainActor
    static func main() async throws {
        if DictateClipboardHelperRunner.shouldRun {
            exit(Int32(DictateClipboardHelperRunner.runFromStandardInput()))
        }
        if CommandLine.arguments.contains("--benchmark") {
            try await benchmarkInsertion()
            return
        }
        try flavorPolicyDistinguishesAuthoritativeAndSystemTranslatedData()
        semanticKeyResolverChoosesTheMatchingCandidate()
        pasteTargetDecisionRequiresEditableFocus()
        pasteEvidenceRequiresExactTargetSpecificChange()
        terminalOutputDoesNotFalselyRejectPastes()
        unverifiedAcceptanceNeedsSustainedMatchedUnknowns()
        appVerificationMemorySkipsAfterSustainedUnknowns()
        skipPollCounterFiresOnTheNthInconclusivePoll()
        accessibilityWarmGateCoversOneAppPerMinute()
        try await modifierWaitIsBounded()
        accessibilityElementConversionChecksTypeIDs()
        batchedAccessibilityValuesPreservePartialResults()
        applicationAccessibilitySupportsWriteOnlyAndEnhancedActivation()
        keyboardFocusTakesPrecedenceOverFrontmostApplication()
        clipboardLimitsBoundSnapshotAndWireAmplification()
        markerDetectionRecognizesCGAndNSEvents()
        mutationCoordinatorIsBounded()
        try await coordinatorAcquisitionAndReservationsAreBounded()
        try helperCodecEnforcesMessageBounds()
        restoreReadyParserRequiresMatchingNonce()
        helperLifecyclePolicyDistinguishesCaptureAndRestore()
        helperPipeWriterSurvivesClosedReader()
        helperPipeWriterClassifiesFailedAcknowledgement()
        try helperAuthenticationRejectsInvalidParentBeforeReadingInput()
        try shellLaunchedHelperIsRejected()
        try await helperRunnerCapturesAndRestoresNamedPasteboard()
        try restoreRechecksClipboardAfterMutationAuthorization()
        try await snapshotWorkerSerializesHelperInvocations()
        try await structuredPreReadyRestoreFailureIsRetryable()
        try await preparationPrefetchesAndInsertionReusesSnapshot()
        try await repeatedPreparationReusesTheUnchangedClipboard()
        try await insertionOwnsTransactionDuringCapture()
        try await discardedPreparationCancelsWithoutBlockingInsertion()
        try await changedClipboardCancelsStaleInFlightPreparation()
        try await prepareSkipsWhileRestoreTransactionIsActive()
        try await prepareSkipsWhileDelayedRestorationIsPendingAndCallbackRewarms()
        try await keepModePreservesBeforeWritingAnOrdinaryString()
        try await oversizedClipboardStillPastesAndRetainsTranscript()
        try await oversizedClipboardRetainsTranscriptWhenPasteFails()
        try await oversizedClipboardFallbackHonorsCancellationAndExternalCopies()
        try await failedWriteWithoutSnapshotReleasesClipboardTransaction()
        try await settlingClipboardIsRecapturedAndRestored()
        try await unsettledClipboardStillPastesAndRetainsTranscript()
        try await externalCopyDuringTargetPreparationIsNotOverwritten()
        try await unavailablePasteTargetLeavesTranscriptOnClipboard()
        try await pasteDispatchNotificationPrecedesVerification()
        try await rejectedPasteLeavesTranscriptOnClipboard()
        try await slowShortVerificationIsConfirmedBeforeFallback()
        try await rejectedShortVerificationStillFallsBack()
        try await unknownPasteLeavesTranscriptOnClipboard()
        try await restorationStartsOnlyAfterPositiveVerification()
        try await transactionAcquisitionFailureDoesNotBlockFutureOperations()
        try await destructiveWriteFailureRecoversDespiteCallerCancellation()
        try await failedImmediateRecoveryRetriesAutomatically()
        try await injectedModifierWaitRunsBeforeCommitAndPost()
        try await taskCancellationBeforeCommitDoesNotMutateOrPost()
        try await rejectedCommitDoesNotMutateOrPost()
        try await restoresClipboardAfterDelayAndRegistersOwnedCounts()
        try await restoresMultipleItemsAndMaterializableFlavors()
        try await unavailableAdvertisedFlavorDoesNotBlockInsertion()
        try await unreadableClipboardIsLeftUntouched()
        try await externalClipboardChangeSuppressesRestoration()
        try await externalRaceAfterWriteDoesNotRestoreOverNewCopy()
        try await sequentialInsertionsPreserveOriginalClipboard()
        try await failedPostLeavesTranscriptOnClipboard()
        try await restorationFailureIsReported()
        try await scheduledRestorationBoundsPreMutationRetries()
        try await suspendedRestorationReacquiresAndRecovers()
        try await suspendedRestorationRetriesAutomatically()
        try await restorationTransactionWrapsWorkerAndRegistersBeforeEnd()
        try await insertionCancellationBeforeVerificationPreservesTranscript()
        try await terminationFlushesPendingRestoration()
        try await stalePreparedSnapshotIsRecapturedAfterClipboardChange()
        print("Dictate text inserter tests passed")
    }

    @MainActor
    private static func benchmarkInsertion() async throws {
        guard let executable = Bundle.main.executableURL else { throw FixtureError() }
        print("Isolated paste-dispatch benchmark: private pasteboards, real preservation helper, stub paste target, no keyboard events")
        for mode in ["cold", "prefetch-at-release-10ms-transcription", "prefetch-while-recording"] {
            var timings: [Double] = []
            for _ in 0..<15 {
                let pasteboard = makePasteboard()
                defer { pasteboard.releaseGlobally() }
                writeString("Preserve this original clipboard", to: pasteboard)
                let worker = DictatePasteboardSnapshotWorker(
                    pasteboardName: pasteboard.name.rawValue,
                    executableURL: executable
                )
                let inserter = makeInserter(pasteboard: pasteboard, snapshotWorker: worker)
                let preparation: Task<Void, Never>?
                if mode == "prefetch-while-recording" {
                    await inserter.prepare()
                    preparation = nil
                } else if mode == "prefetch-at-release-10ms-transcription" {
                    preparation = Task { await inserter.prepare() }
                    try await sleep(.milliseconds(10))
                } else {
                    preparation = nil
                }
                let start = ContinuousClock.now
                var dispatched: ContinuousClock.Instant?
                _ = try await inserter.insert("Benchmark transcript", keepInClipboard: true,
                    onPasteDispatched: { dispatched = ContinuousClock.now })
                guard let dispatched else { throw FixtureError() }
                timings.append((dispatched - start) / .milliseconds(1))
                await preparation?.value
            }
            timings.sort()
            print("\(mode): median=\(String(format: "%.2f", timings[timings.count / 2]))ms p90=\(String(format: "%.2f", timings[Int(Double(timings.count - 1) * 0.9)]))ms n=\(timings.count)")
        }
    }

    private static func flavorPolicyDistinguishesAuthoritativeAndSystemTranslatedData() throws {
        let translated = DictateClipboardFlavorPolicy.systemTranslatedMask
        precondition(
            !DictateClipboardFlavorPolicy.shouldPreserve(
                flags: translated,
                itemHasAuthoritativeFlavor: true
            )
        )
        precondition(
            DictateClipboardFlavorPolicy.shouldPreserve(
                flags: translated,
                itemHasAuthoritativeFlavor: false
            )
        )
        precondition(
            DictateClipboardFlavorPolicy.shouldPreserve(
                flags: 0,
                itemHasAuthoritativeFlavor: true
            )
        )
        precondition(
            DictateClipboardFlavorPolicy.settableFlags(from: 0x31f) == 0x0f
        )
        let capturesMissingFlavor = try DictateClipboardFlavorPolicy.shouldCaptureMaterializedFlavor(
            status: OSStatus(badPasteboardFlavorErr),
            dataIsAvailable: false
        )
        precondition(!capturesMissingFlavor)
        let capturesReadableFlavor = try DictateClipboardFlavorPolicy.shouldCaptureMaterializedFlavor(
            status: noErr,
            dataIsAvailable: true
        )
        precondition(capturesReadableFlavor)
        for (status, available) in [
            (noErr, false),
            (OSStatus(badPasteboardFlavorErr), true),
            (OSStatus(badPasteboardSyncErr), false),
            (OSStatus(badPasteboardItemErr), false),
            (OSStatus(paramErr), false),
        ] {
            do {
                _ = try DictateClipboardFlavorPolicy.shouldCaptureMaterializedFlavor(
                    status: status,
                    dataIsAvailable: available
                )
                preconditionFailure("Other materialization failures must still fail closed")
            } catch let error as DictateTextInserterError {
                precondition(error == .clipboardReadFailed)
            }
        }
        do {
            try DictateClipboardFlavorPolicy.validateCapturedItem(
                advertisedPreservableFlavorCount: 1,
                capturedFlavorCount: 0
            )
            preconditionFailure("An advertised item must retain a materialized flavor")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardReadFailed)
        }
    }

    @MainActor
    private static func semanticKeyResolverChoosesTheMatchingCandidate() {
        let result = DictateSemanticKeyResolver.firstKeyCode(
            producing: "v",
            candidates: [CGKeyCode(12), CGKeyCode(42), CGKeyCode(9)],
            modifierFlags: .command
        ) { keyCode, modifiers in
            let withoutCommand = [
                CGKeyCode(12): "v",
                CGKeyCode(42): "x",
                CGKeyCode(9): "q",
            ]
            let withCommand = [
                CGKeyCode(12): "q",
                CGKeyCode(42): "V",
                CGKeyCode(9): "x",
            ]
            return modifiers.contains(.command)
                ? withCommand[keyCode]
                : withoutCommand[keyCode]
        }

        precondition(result == CGKeyCode(42))
    }

    private static func pasteTargetDecisionRequiresEditableFocus() {
        precondition(!DictatePasteTargetDecision.isViable(
            accessibilityTrusted: false,
            role: "AXTextField",
            subrole: nil,
            selectedTextIsSettable: true,
            valueIsSettable: true
        ))
        precondition(DictatePasteTargetDecision.isViable(
            accessibilityTrusted: true,
            role: "AXTextArea",
            subrole: nil,
            selectedTextIsSettable: false,
            valueIsSettable: false
        ))
        precondition(DictatePasteTargetDecision.isViable(
            accessibilityTrusted: true,
            role: "AXGroup",
            subrole: nil,
            selectedTextIsSettable: true,
            valueIsSettable: false
        ))
        precondition(!DictatePasteTargetDecision.isViable(
            accessibilityTrusted: true,
            role: "AXButton",
            subrole: nil,
            selectedTextIsSettable: false,
            valueIsSettable: false
        ))
    }

    private static func pasteEvidenceRequiresExactTargetSpecificChange() {
        let selection = CFRange(location: 2, length: 1)
        let accepted = DictatePasteEvidenceDecision.acceptance(
            targetMatches: true,
            pastedText: "XYZ",
            previousValue: "abc",
            currentValue: "abXYZ",
            previousSelectedRange: selection,
            currentSelectedRange: CFRange(location: 5, length: 0)
        )
        precondition(accepted == .accepted)

        let rejected = DictatePasteEvidenceDecision.acceptance(
            targetMatches: true,
            pastedText: "XYZ",
            previousValue: "abc",
            currentValue: "abc",
            previousSelectedRange: selection,
            currentSelectedRange: selection
        )
        precondition(rejected == .rejected)

        let unexpected = DictatePasteEvidenceDecision.acceptance(
            targetMatches: true,
            pastedText: "XYZ",
            previousValue: "abc",
            currentValue: "unrelated change",
            previousSelectedRange: selection,
            currentSelectedRange: CFRange(location: 4, length: 0)
        )
        precondition(unexpected == .unknown)
        precondition(DictatePasteEvidenceDecision.acceptance(
            targetMatches: false,
            pastedText: "XYZ",
            previousValue: "abc",
            currentValue: "abXYZ",
            previousSelectedRange: selection,
            currentSelectedRange: CFRange(location: 5, length: 0)
        ) == .unknown)
    }

    private static func terminalOutputDoesNotFalselyRejectPastes() {
        let terminalOutput = DictatePasteTargetDecision.textIsTerminalOutput(
            bundleID: "com.mitchellh.ghostty", role: "AXTextArea"
        )
        precondition(terminalOutput)
        precondition(!DictatePasteTargetDecision.textIsTerminalOutput(
            bundleID: "com.mitchellh.ghostty", role: "AXTextField"
        ), "Ghostty's native text fields still need ordinary verification")
        precondition(!DictatePasteTargetDecision.textIsTerminalOutput(
            bundleID: "com.apple.TextEdit", role: "AXTextArea"
        ))
        precondition(!DictatePasteTargetDecision.textIsTerminalOutput(
            bundleID: nil, role: "AXTextArea"
        ))

        // Ghostty can report the same cached output, with no editable cursor,
        // on every poll even though the terminal program received the paste.
        for range in [nil, CFRange(location: 0, length: 0)] as [CFRange?] {
            let acceptance = DictatePasteEvidenceDecision.acceptance(
                targetMatches: true,
                pastedText: "Please fix this.",
                previousValue: "Cached terminal output",
                currentValue: "Cached terminal output",
                previousSelectedRange: range,
                currentSelectedRange: range,
                textIsTerminalOutput: terminalOutput
            )
            precondition(acceptance == .unknown, "stale terminal output cannot prove rejection")
            var tracker = DictateUnverifiedAcceptanceTracker()
            for attempt in 1...DictateUnverifiedAcceptanceTracker.defaultThreshold {
                precondition(tracker.note(acceptance: acceptance, targetMatches: true)
                    == (attempt == DictateUnverifiedAcceptanceTracker.defaultThreshold))
            }
            tracker.reset()
            for _ in 0..<DictateUnverifiedAcceptanceTracker.defaultThreshold {
                precondition(!tracker.note(acceptance: acceptance, targetMatches: false),
                    "losing the terminal focus must not accept the paste")
            }
        }
    }

    private static func unverifiedAcceptanceNeedsSustainedMatchedUnknowns() {
        var tracker = DictateUnverifiedAcceptanceTracker(threshold: 4)
        precondition(!tracker.note(acceptance: .unknown, targetMatches: true))
        precondition(!tracker.note(acceptance: .unknown, targetMatches: true))
        precondition(!tracker.note(acceptance: .unknown, targetMatches: true))
        precondition(tracker.note(acceptance: .unknown, targetMatches: true))

        // A decisive verdict restarts the count.
        var interrupted = DictateUnverifiedAcceptanceTracker(threshold: 4)
        precondition(!interrupted.note(acceptance: .unknown, targetMatches: true))
        precondition(!interrupted.note(acceptance: .unknown, targetMatches: true))
        precondition(!interrupted.note(acceptance: .rejected, targetMatches: true))
        precondition(!interrupted.note(acceptance: .unknown, targetMatches: true))
        precondition(!interrupted.note(acceptance: .unknown, targetMatches: true))
        precondition(!interrupted.note(acceptance: .unknown, targetMatches: true))
        precondition(interrupted.note(acceptance: .unknown, targetMatches: true))

        // Focus moving elsewhere never counts, even when inconclusive.
        var moved = DictateUnverifiedAcceptanceTracker(threshold: 2)
        precondition(!moved.note(acceptance: .unknown, targetMatches: false))
        precondition(!moved.note(acceptance: .unknown, targetMatches: false))
        precondition(!moved.note(acceptance: .unknown, targetMatches: false))

        // An acceptance resets, so a later streak starts over.
        var reset = DictateUnverifiedAcceptanceTracker(threshold: 2)
        precondition(!reset.note(acceptance: .unknown, targetMatches: true))
        reset.reset()
        precondition(!reset.note(acceptance: .unknown, targetMatches: true))
        precondition(reset.note(acceptance: .unknown, targetMatches: true))
    }

    private static func modifierWaitIsBounded() async throws {
        // Released modifiers return immediately.
        try await DictateTextInserter.waitForPhysicalModifierRelease(
            limit: .seconds(5),
            sleep: { _ in },
            isPressed: { false }
        )
        // A stuck modifier fails fast instead of hanging insertion forever.
        do {
            try await DictateTextInserter.waitForPhysicalModifierRelease(
                limit: .milliseconds(50),
                sleep: { _ in },
                isPressed: { true }
            )
            preconditionFailure("stuck modifiers must fail the wait")
        } catch let error as DictateTextInserterError {
            precondition(error == .modifierWaitFailed)
        }
    }

    private static func appVerificationMemorySkipsAfterSustainedUnknowns() {
        var memory = DictateAppVerificationMemory()
        // Unknown apps and fresh apps get full verification.
        precondition(!memory.plan(for: nil))
        precondition(!memory.plan(for: "com.example.OpenCode"))

        // Three consecutive inconclusive runs qualify the app.
        memory.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        precondition(!memory.plan(for: "com.example.OpenCode"))
        memory.note(bundleID: "com.example.OpenCode", outcome: .acceptedUnverified)
        memory.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        precondition(memory.plan(for: "com.example.OpenCode"))

        // A rejection restores full scrutiny immediately, but graduation
        // on confirmations needs them consecutive (see the flake test below).
        memory.note(bundleID: "com.example.OpenCode", outcome: .acceptedConclusive)
        precondition(memory.plan(for: "com.example.OpenCode"), "a lone confirmation must not graduate")
        memory.note(bundleID: "com.example.OpenCode", outcome: .acceptedConclusive)
        precondition(!memory.plan(for: "com.example.OpenCode"), "two consecutive confirmations graduate")
        memory.note(bundleID: "com.example.OpenCode", outcome: .acceptedUnverified)
        memory.note(bundleID: "com.example.OpenCode", outcome: .acceptedUnverified)
        memory.note(bundleID: "com.example.OpenCode", outcome: .acceptedUnverified)
        precondition(memory.plan(for: "com.example.OpenCode"))
        memory.note(bundleID: "com.example.OpenCode", outcome: .fallbackRejected)
        precondition(!memory.plan(for: "com.example.OpenCode"))

        // Apps are independent.
        memory.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        memory.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        memory.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        precondition(memory.plan(for: "com.example.OpenCode"))
        precondition(!memory.plan(for: "com.apple.TextEdit"))

        // Every twentieth run re-probes with full verification.
        var reprobed = false
        for _ in 0..<DictateAppVerificationMemory.reprobeEveryRuns {
            reprobed = reprobed || !memory.plan(for: "com.example.OpenCode")
        }
        precondition(reprobed, "the re-probe cadence must return to full verification")

        // Graduation needs sustained conclusive evidence, not one flake:
        // a single confirmation among inconclusive runs must not eject.
        var flaky = DictateAppVerificationMemory()
        flaky.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        flaky.note(bundleID: "com.example.OpenCode", outcome: .acceptedUnverified)
        flaky.note(bundleID: "com.example.OpenCode", outcome: .fallbackUnknown)
        precondition(flaky.plan(for: "com.example.OpenCode"), "three inconclusive runs must qualify")
        flaky.note(bundleID: "com.example.OpenCode", outcome: .acceptedConclusive)
        precondition(flaky.plan(for: "com.example.OpenCode"), "one flake must not graduate")
        flaky.note(bundleID: "com.example.OpenCode", outcome: .acceptedUnverified)
        flaky.note(bundleID: "com.example.OpenCode", outcome: .acceptedConclusive)
        precondition(flaky.plan(for: "com.example.OpenCode"), "an interleaved inconclusive must reset the graduation count")
        flaky.note(bundleID: "com.example.OpenCode", outcome: .acceptedConclusive)
        flaky.note(bundleID: "com.example.OpenCode", outcome: .acceptedConclusive)
        precondition(!flaky.plan(for: "com.example.OpenCode"), "two consecutive confirmations must graduate")
    }

    private static func skipPollCounterFiresOnTheNthInconclusivePoll() {
        var counter = DictateSkipPollCounter(limit: 2)
        precondition(!counter.note(), "the first inconclusive poll must not accept")
        precondition(counter.note(), "the second inconclusive poll must accept")
        precondition(counter.note(), "further polls stay accepted")
        counter.reset()
        precondition(!counter.note(), "reset must restart the count")
        var single = DictateSkipPollCounter(limit: 1)
        precondition(single.note(), "limit 1 accepts immediately")
        let clamped = DictateSkipPollCounter(limit: 0)
        precondition(clamped.limit == 1, "non-positive limits must clamp to 1")
    }

    private static func accessibilityWarmGateCoversOneAppPerMinute() {
        var gate = DictateAccessibilityWarmGate()
        let start = ContinuousClock().now
        precondition(gate.shouldWarm(pid: 100, now: start))
        gate.noteWarmed(pid: 100, at: start)
        precondition(!gate.shouldWarm(pid: 100, now: start + .seconds(59)))
        precondition(gate.shouldWarm(pid: 100, now: start + .seconds(61)))
        precondition(gate.shouldWarm(pid: 200, now: start + .seconds(1)))
        gate.reset()
        precondition(gate.shouldWarm(pid: 100, now: start + .seconds(1)))
    }

    private static func accessibilityElementConversionChecksTypeIDs() {
        let notAnElement = "not an accessibility element" as CFString
        precondition(DictateAXElementResolver.checkedElement(from: notAnElement) == nil)
        let systemWide = AXUIElementCreateSystemWide()
        precondition(DictateAXElementResolver.checkedElement(from: systemWide) != nil)
    }

    private static func batchedAccessibilityValuesPreservePartialResults() {
        var range = CFRange(location: 3, length: 2)
        let rangeValue = AXValueCreate(.cfRange, &range)!
        let complete = DictateAXTextAttributes(values: ["hello", rangeValue, "AXTextArea", NSNull()])
        precondition(complete.value == "hello" && complete.role == "AXTextArea")
        precondition(complete.selectedRange?.location == 3 && complete.selectedRange?.length == 2)
        precondition(complete.subrole == nil)

        var error = AXError.attributeUnsupported
        let errorValue = AXValueCreate(.axError, &error)!
        let partial = DictateAXTextAttributes(values: [errorValue, rangeValue, "AXTextField", "AXSearchField"])
        precondition(partial.value == nil && partial.selectedRange?.location == 3)
        precondition(partial.role == "AXTextField" && partial.subrole == "AXSearchField")
        let missingRange = DictateAXTextAttributes(values: ["hello", errorValue])
        precondition(missingRange.value == "hello" && missingRange.selectedRange == nil)
        let malformed = DictateAXTextAttributes(values: [NSNumber(value: 3), "not a range", NSNull()])
        precondition(malformed.value == nil && malformed.selectedRange == nil && malformed.role == nil)
        let oversized = DictateAXTextAttributes(values: [String(repeating: "x", count: 1_000_001)])
        precondition(oversized.value == nil)
        let empty = DictateAXTextAttributes(values: [])
        precondition(empty.value == nil && empty.selectedRange == nil)
    }

    private static func applicationAccessibilitySupportsWriteOnlyAndEnhancedActivation() {
        let processID = ProcessInfo.processInfo.processIdentifier
        var enabled: [String] = []
        precondition(DictateAXElementResolver.enableApplicationAccessibility(
            for: processID,
            readEnabled: { _, attribute in attribute as String == "AXEnhancedUserInterface" },
            isSettable: { _, _ in true },
            enable: { _, attribute in enabled.append(attribute as String); return .success }
        ) == "AXManualAccessibility")
        precondition(enabled == ["AXManualAccessibility"])

        // Codex/Chromium-style activation can be write-only or expose only
        // enhanced accessibility. A nil getter must still try both setters.
        for supported in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            enabled = []
            precondition(DictateAXElementResolver.enableApplicationAccessibility(
                for: processID,
                readEnabled: { _, _ in nil },
                isSettable: { _, attribute in attribute as String == supported },
                enable: { _, attribute in
                    enabled.append(attribute as String)
                    return attribute as String == supported ? .success : .attributeUnsupported
                }
            ) == supported)
            precondition(enabled == [supported])
        }
        precondition(DictateAXElementResolver.enableApplicationAccessibility(
            for: processID,
            readEnabled: { _, _ in true },
            isSettable: { _, _ in preconditionFailure("Already enabled attributes need no capability probe") },
            enable: { _, _ in preconditionFailure("Already enabled attributes must not be set again") }
        ) == nil)
        precondition(DictateAXElementResolver.enableApplicationAccessibility(
            for: processID,
            readEnabled: { _, _ in nil },
            isSettable: { _, _ in false },
            enable: { _, _ in preconditionFailure("Native apps with no activation capability must be left alone") }
        ) == nil)
        for error in [AXError.attributeUnsupported, .cannotComplete] {
            precondition(DictateAXElementResolver.enableApplicationAccessibility(
                for: processID,
                readEnabled: { _, _ in nil },
                isSettable: { _, _ in true },
                enable: { _, _ in error }
            ) == nil)
        }
        var activated = false
        precondition(DictateAXElementResolver.enableApplicationAccessibility(
            for: processID,
            readEnabled: { _, _ in activated },
            isSettable: { _, _ in true },
            enable: { _, _ in activated = true; return .notImplemented }
        ) == "AXManualAccessibility", "Confirmed activation must survive an inaccurate setter status")
    }

    private static func keyboardFocusTakesPrecedenceOverFrontmostApplication() {
        let floatingPanelFocus = AXUIElementCreateApplication(101)
        let frontmostFocus = AXUIElementCreateApplication(202)
        let focused = DictateAXElementResolver.focusedElement(
            systemFocus: { floatingPanelFocus },
            frontmostFocus: {
                preconditionFailure("A frontmost app must not replace keyboard focus")
            }
        )
        precondition(focused.map { CFEqual($0, floatingPanelFocus) } == true)

        let fallback = DictateAXElementResolver.focusedElement(
            systemFocus: { nil },
            frontmostFocus: { frontmostFocus }
        )
        precondition(fallback.map { CFEqual($0, frontmostFocus) } == true)
        precondition(DictateAXElementResolver.focusedElement(
            systemFocus: { nil }, frontmostFocus: { nil }
        ) == nil)
    }

    private static func clipboardLimitsBoundSnapshotAndWireAmplification() {
        precondition(DictateClipboardSnapshotLimit.totalBytes == 32 * 1_024 * 1_024)
        precondition(
            DictateClipboardSnapshotLimit.flavorBytes
                <= DictateClipboardSnapshotLimit.totalBytes
        )
        let minimumBase64Headroom = ((DictateClipboardSnapshotLimit.totalBytes + 2) / 3) * 4
        precondition(DictateClipboardWireLimit.messageBytes > minimumBase64Headroom)
        let codec = DictateClipboardJSONCodec()
        precondition(codec.maximumRequestBytes == DictateClipboardWireLimit.messageBytes)
        precondition(codec.maximumResponseBytes == DictateClipboardWireLimit.messageBytes)
    }

    @MainActor
    private static func markerDetectionRecognizesCGAndNSEvents() {
        guard let marked = CGEvent(
            keyboardEventSource: nil,
            virtualKey: 9,
            keyDown: true
        ), let unmarked = CGEvent(
            keyboardEventSource: nil,
            virtualKey: 9,
            keyDown: true
        ) else {
            preconditionFailure("Could not create marker test events")
        }
        marked.setIntegerValueField(
            .eventSourceUserData,
            value: DictateTextInserter.syntheticEventMarker
        )

        precondition(DictateTextInserter.isSyntheticInsertionEvent(marked))
        precondition(!DictateTextInserter.isSyntheticInsertionEvent(unmarked))
        guard let event = NSEvent(cgEvent: marked) else {
            preconditionFailure("Could not bridge a marked event")
        }
        precondition(DictateTextInserter.isSyntheticInsertionEvent(event))
    }

    @MainActor
    private static func mutationCoordinatorIsBounded() {
        let coordinator = DictateClipboardMutationCoordinator(capacity: 2)
        let name = NSPasteboard.Name("bartoszbak.org.Super.DictateCoordinatorTests")
        coordinator.register(1, for: name)
        coordinator.register(2, for: name)
        coordinator.register(3, for: name)

        precondition(!coordinator.contains(1, for: name))
        precondition(coordinator.contains(2, for: name))
        precondition(coordinator.contains(3, for: name))

        guard let outer = coordinator.beginIfAvailable(for: name) else {
            preconditionFailure("The first clipboard transaction should be available")
        }
        precondition(coordinator.beginIfAvailable(for: name) == nil)
        precondition(coordinator.isActive(for: name))
        coordinator.end(outer, finalOwnedChangeCount: 4)
        precondition(!coordinator.isActive(for: name))
        precondition(coordinator.contains(4, for: name))
        guard let exclusive = coordinator.beginIfAvailable(for: name) else {
            preconditionFailure("An exclusive clipboard transaction should now be available")
        }
        let pasteboard = NSPasteboard(name: name)
        guard let pending = coordinator.suspend(
            exclusive,
            expectedChangeCount: pasteboard.changeCount
        ) else {
            preconditionFailure("The active transaction should become a pending restoration")
        }
        precondition(coordinator.hasPendingRestoration(for: name))
        precondition(coordinator.beginIfAvailable(for: name) == nil)
        guard let resumed = coordinator.resume(pending) else {
            preconditionFailure("The pending restoration should resume exclusively")
        }
        coordinator.end(resumed)
        precondition(!coordinator.hasPendingRestoration(for: name))
    }

    @MainActor
    private static func coordinatorAcquisitionAndReservationsAreBounded() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("coordinator", to: pasteboard)
        let coordinator = DictateClipboardMutationCoordinator(
            pendingRestorationLifetime: 0.01
        )
        guard let held = coordinator.beginIfAvailable(for: pasteboard.name) else {
            preconditionFailure("The test transaction should be available")
        }
        let unavailable = try await coordinator.acquire(
            for: pasteboard.name,
            maximumAttempts: 3,
            retryDelay: .milliseconds(1)
        )
        precondition(unavailable == nil)
        coordinator.end(held)

        guard let suspended = coordinator.beginIfAvailable(for: pasteboard.name),
              let reservation = coordinator.suspend(
                suspended,
                expectedChangeCount: pasteboard.changeCount
              ) else {
            preconditionFailure("The test restoration should be reservable")
        }
        precondition(coordinator.contains(reservation))
        try await sleep(.milliseconds(20))
        precondition(!coordinator.contains(reservation))
        guard let future = coordinator.beginIfAvailable(for: pasteboard.name) else {
            preconditionFailure("An expired reservation must not block future features")
        }
        coordinator.end(future)
    }

    private static func helperCodecEnforcesMessageBounds() throws {
        let codec = DictateClipboardJSONCodec(
            maximumRequestBytes: 4 * 1_024,
            maximumResponseBytes: 4 * 1_024
        )
        let request = DictateClipboardHelperRequest.capture(
            pasteboardName: "test.named.pasteboard",
            expectedChangeCount: 7
        )
        let encodedRequest = try codec.encode(request)
        let decodedRequest = try codec.decodeRequest(encodedRequest)
        precondition(decodedRequest == request)
        let response = DictateClipboardHelperResponse.failed(.clipboardReadFailed)
        let encodedResponse = try codec.encode(response)
        let decodedResponse = try codec.decodeResponse(encodedResponse)
        precondition(decodedResponse == response)

        let oversizedSnapshot = DictateClipboardSnapshot(items: [
            DictateClipboardItem(flavors: [
                DictateClipboardFlavor(
                    typeName: "test.large",
                    data: Data(repeating: 1, count: 4 * 1_024),
                    flags: 0
                ),
            ]),
        ])
        do {
            _ = try codec.encode(
                DictateClipboardHelperRequest.restore(
                    oversizedSnapshot,
                    pasteboardName: "test.named.pasteboard",
                    expectedChangeCount: 8
                )
            )
            preconditionFailure("Oversized helper input must be rejected")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardHelperMessageTooLarge)
        }

        do {
            _ = try codec.decodeResponse(Data(repeating: 0, count: 4 * 1_024 + 1))
            preconditionFailure("Oversized helper output must be rejected")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardHelperMessageTooLarge)
        }
    }

    private static func restoreReadyParserRequiresMatchingNonce() {
        let nonce = UUID().uuidString
        var parser = DictateClipboardRestoreReadyParser(restoreNonce: nonce)
        precondition(!parser.consume(Data("Runtime warning: R\n".utf8)))
        precondition(!parser.consume(
            DictateClipboardHelperRunner.restoreReadyMessage(nonce: "wrong")
        ))

        let message = DictateClipboardHelperRunner.restoreReadyMessage(nonce: nonce)
        let midpoint = message.count / 2
        precondition(!parser.consume(message.prefix(midpoint)))
        precondition(parser.consume(message.suffix(from: midpoint)))
    }

    private static func helperLifecyclePolicyDistinguishesCaptureAndRestore() {
        typealias Policy = DictateClipboardHelperLifecyclePolicy
        precondition(
            Policy.action(
                operation: .capture,
                phase: .beforeLaunch,
                event: .cancellation
            ) == .abortBeforeLaunch
        )
        precondition(
            Policy.action(
                operation: .restore,
                phase: .beforeLaunch,
                event: .cancellation
            ) == .abortBeforeLaunch
        )
        precondition(
            Policy.action(
                operation: .capture,
                phase: .preparing,
                event: .cancellation
            ) == .terminate
        )
        precondition(
            Policy.action(
                operation: .restore,
                phase: .preparing,
                event: .cancellation
            ) == .terminate
        )
        precondition(
            Policy.action(
                operation: .capture,
                phase: .preparing,
                event: .timeout
            ) == .terminate
        )
        precondition(
            Policy.action(
                operation: .restore,
                phase: .mutating,
                event: .timeout
            ) == .continueWaiting
        )
        precondition(Policy.timeoutIsEligible(for: .capture, phase: .preparing))
        precondition(Policy.timeoutIsEligible(for: .restore, phase: .preparing))
        precondition(!Policy.timeoutIsEligible(for: .restore, phase: .mutating))
        precondition(Policy.childAlarmSeconds(for: .capture) > 0)
        precondition(Policy.childAlarmSeconds(for: .restore) > 0)
    }

    private static func helperPipeWriterSurvivesClosedReader() {
        let pipe = Pipe()
        try? pipe.fileHandleForReading.close()
        let writer = DictateClipboardPipeWriter(
            handle: pipe.fileHandleForWriting,
            input: Data(repeating: 1, count: 1_024 * 1_024),
            operation: .capture
        )
        writer.start()
        precondition(writer.result() == .requestWriteFailed)
    }

    private static func helperPipeWriterClassifiesFailedAcknowledgement() {
        let pipe = Pipe()
        let input = Data(repeating: 1, count: 4 * 1_024)
        let requestWasRead = DispatchSemaphore(value: 0)
        Thread {
            let descriptor = pipe.fileHandleForReading.fileDescriptor
            let bufferSize = 8 + input.count
            let buffer = UnsafeMutableRawPointer.allocate(
                byteCount: bufferSize,
                alignment: MemoryLayout<UInt8>.alignment
            )
            defer {
                buffer.deallocate()
                try? pipe.fileHandleForReading.close()
                requestWasRead.signal()
            }
            var offset = 0
            while offset < bufferSize {
                let result = Darwin.read(
                    descriptor,
                    buffer.advanced(by: offset),
                    bufferSize - offset
                )
                if result > 0 {
                    offset += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }.start()

        let writer = DictateClipboardPipeWriter(
            handle: pipe.fileHandleForWriting,
            input: input,
            operation: .restore
        )
        writer.start()
        requestWasRead.wait()
        writer.allowRestoreMutation()
        precondition(writer.result() == .acknowledgementWriteFailed)
    }

    @MainActor
    private static func helperAuthenticationRejectsInvalidParentBeforeReadingInput() throws {
        do {
            try DictateClipboardCodeSignatureParentVerifier.validate(parentPID: 1)
            preconditionFailure("PID 1 must never authenticate as the helper parent")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardHelperUnauthorized)
        }

        let codec = DictateClipboardJSONCodec(
            maximumRequestBytes: 4 * 1_024,
            maximumResponseBytes: 4 * 1_024
        )
        var readCount = 0
        var output = Data()
        let status = DictateClipboardHelperRunner.run(
            parentPID: 42,
            expectedOperation: .capture,
            verifier: RejectingParentVerifier(),
            codec: codec,
            readInput: {
                readCount += 1
                return Data("must not be read".utf8)
            },
            writeOutput: { output = $0 }
        )

        precondition(status == 0)
        precondition(readCount == 0)
        let response = try codec.decodeResponse(output)
        precondition(response.failure == .unauthorized)
    }

    private static func shellLaunchedHelperIsRejected() throws {
        guard let executableURL = Bundle.main.executableURL else {
            preconditionFailure("The test executable is unavailable")
        }
        let process = Process()
        let standardInput = Pipe()
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let helperArguments = DictateClipboardHelperRunner.arguments(for: .capture)
        process.arguments = [
            "-c",
            "\"$1\" \"$2\" \"$3\" & child=$!; wait \"$child\"",
            "dictate-helper-shell-parent",
            executableURL.path,
            helperArguments[0],
            helperArguments[1],
        ]
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = standardError
        try process.run()
        try standardInput.fileHandleForWriting.close()
        let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
        _ = standardError.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        precondition(process.terminationStatus == 0)
        let response = try DictateClipboardJSONCodec().decodeResponse(output)
        precondition(response.failure == .unauthorized)
    }

    @MainActor
    private static func helperRunnerCapturesAndRestoresNamedPasteboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("helper original", to: pasteboard)
        guard let executableURL = Bundle.main.executableURL else {
            preconditionFailure("The test executable is unavailable")
        }
        let worker = DictatePasteboardSnapshotWorker(
            pasteboardName: pasteboard.name.rawValue,
            executableURL: executableURL,
            timeout: 5
        )
        let snapshot = try await worker.capture(
            expectedChangeCount: pasteboard.changeCount
        )
        let transcriptChangeCount = writeString("helper transcript", to: pasteboard)

        let result = try await worker.restore(
            snapshot,
            ifCurrentChangeCount: transcriptChangeCount
        )

        guard case let .restored(restoredChangeCount) = result else {
            preconditionFailure("The helper unexpectedly skipped restoration")
        }
        precondition(pasteboard.changeCount == restoredChangeCount)
        precondition(pasteboard.string(forType: .string) == "helper original")
    }

    @MainActor
    private static func restoreRechecksClipboardAfterMutationAuthorization() throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let manager = DictateInProcessPasteboardManager(
            pasteboardName: pasteboard.name.rawValue
        )
        let snapshot = try manager.capture(
            expectedChangeCount: pasteboard.changeCount
        )
        let transcriptChangeCount = writeString("transcript", to: pasteboard)

        let result = try manager.restore(
            snapshot,
            ifCurrentChangeCount: transcriptChangeCount,
            willMutate: {
                writeString("external", to: pasteboard)
            }
        )

        precondition(result == .skippedBecauseClipboardChanged)
        precondition(pasteboard.string(forType: .string) == "external")
    }

    private static func snapshotWorkerSerializesHelperInvocations() async throws {
        let codec = DictateClipboardJSONCodec(
            maximumRequestBytes: 4 * 1_024,
            maximumResponseBytes: 4 * 1_024
        )
        let transport = PausedHelperTransport(codec: codec)
        let worker = DictatePasteboardSnapshotWorker(
            pasteboardName: "test.serialized.helper",
            codec: codec,
            transport: transport
        )
        let first = Task {
            try await worker.capture(expectedChangeCount: 1)
        }
        try await waitForTransportCalls(1, from: transport)
        let cancelledWaiter = Task {
            try await worker.capture(expectedChangeCount: 1)
        }
        try await sleep(.milliseconds(20))
        let callsWhilePaused = await transport.callCount()
        precondition(callsWhilePaused == 1)
        cancelledWaiter.cancel()

        await transport.releaseFirstInvocation()
        _ = try await first.value
        do {
            _ = try await cancelledWaiter.value
            preconditionFailure("A cancelled request-lease waiter must not launch")
        } catch is CancellationError {
            // The request lease removed the cancelled waiter.
        }

        _ = try await worker.capture(expectedChangeCount: 1)
        let finalCallCount = await transport.callCount()
        precondition(finalCallCount == 2)
    }

    private static func structuredPreReadyRestoreFailureIsRetryable() async throws {
        let codec = DictateClipboardJSONCodec(
            maximumRequestBytes: 4 * 1_024,
            maximumResponseBytes: 4 * 1_024
        )
        let worker = DictatePasteboardSnapshotWorker(
            pasteboardName: "test.pre-ready.restore.failure",
            codec: codec,
            transport: PreReadyFailureTransport(codec: codec)
        )
        do {
            _ = try await worker.restore(
                DictateClipboardSnapshot(items: []),
                ifCurrentChangeCount: 1
            )
            preconditionFailure("A pre-ready helper failure must be retryable")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardHelperPreMutationFailed)
        }
    }

    @MainActor
    private static func preparationPrefetchesAndInsertionReusesSnapshot() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = GatedCaptureWorker()
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            mutationCoordinator: coordinator
        )

        let preparation = Task { @MainActor in
            await inserter.prepare()
        }
        try await waitForCaptureCalls(1, from: worker)
        precondition(coordinator.isActive(for: pasteboard.name))
        await worker.release(with: stringSnapshot("original"))
        await preparation.value

        precondition(!coordinator.isActive(for: pasteboard.name))
        guard let probe = coordinator.beginIfAvailable(for: pasteboard.name) else {
            preconditionFailure("Preparation must not retain its clipboard transaction")
        }
        coordinator.end(probe)

        try await inserter.insert("transcript", keepInClipboard: true)
        let finalCaptureCount = await worker.captureCallCount()
        precondition(finalCaptureCount == 1)
        precondition(pasteboard.string(forType: .string) == "transcript")
    }

    @MainActor
    private static func repeatedPreparationReusesTheUnchangedClipboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = GatedCaptureWorker()
        let inserter = makeInserter(pasteboard: pasteboard, snapshotWorker: worker)
        let first = Task { await inserter.prepare() }
        try await waitForCaptureCalls(1, from: worker)
        let second = Task { await inserter.prepare() }
        try await sleep(.milliseconds(20))
        let inFlightCount = await worker.captureCallCount()
        precondition(inFlightCount == 1, "Concurrent preparation must share the existing capture")
        await worker.release(with: stringSnapshot("original"))
        await first.value
        await second.value
        await inserter.prepare()
        _ = try await inserter.insert("transcript", keepInClipboard: true)
        let finalCount = await worker.captureCallCount()
        precondition(finalCount == 1, "A completed, unchanged snapshot must be reused")
    }

    @MainActor
    private static func insertionOwnsTransactionDuringCapture() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = GatedCaptureWorker()
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            mutationCoordinator: coordinator
        )
        let insertion = Task { @MainActor in
            try await inserter.insert(
                "transcript",
                keepInClipboard: false,
                commit: { false }
            )
        }

        try await waitForCaptureCalls(1, from: worker)
        precondition(coordinator.isActive(for: pasteboard.name))
        precondition(coordinator.beginIfAvailable(for: pasteboard.name) == nil)
        await worker.release(with: stringSnapshot("original"))
        do {
            _ = try await insertion.value
            preconditionFailure("The insertion should stop at its commit boundary")
        } catch is CancellationError {
            // The exclusive transaction must unwind without mutating the clipboard.
        }
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(pasteboard.string(forType: .string) == "original")
    }

    @MainActor
    private static func discardedPreparationCancelsWithoutBlockingInsertion() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = CancellableCaptureWorker(
            snapshotAfterCancellation: stringSnapshot("original")
        )
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            mutationCoordinator: coordinator
        )

        let preparation = Task { @MainActor in
            await inserter.prepare()
        }
        try await waitForCaptureCalls(1, from: worker)
        precondition(coordinator.isActive(for: pasteboard.name))
        inserter.discardPreparedSnapshot()
        try await waitForCancellation(from: worker)
        await preparation.value

        precondition(!coordinator.isActive(for: pasteboard.name))
        try await inserter.insert("transcript", keepInClipboard: true)
        let captureCount = await worker.captureCallCount()
        precondition(captureCount == 2)
        precondition(pasteboard.string(forType: .string) == "transcript")
    }

    @MainActor
    private static func changedClipboardCancelsStaleInFlightPreparation() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = CancellableCaptureWorker(snapshotAfterCancellation: stringSnapshot("new clipboard"))
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(pasteboard: pasteboard, snapshotWorker: worker,
            mutationCoordinator: coordinator)
        let preparation = Task { await inserter.prepare() }
        try await waitForCaptureCalls(1, from: worker)
        writeString("new clipboard", to: pasteboard)
        let start = ContinuousClock.now
        _ = try await inserter.insert("transcript", keepInClipboard: true)
        precondition(ContinuousClock.now - start < .seconds(1), "A stale promise must not delay insertion")
        await preparation.value
        let cancellations = await worker.cancellationCount()
        let captures = await worker.captureCallCount()
        precondition(cancellations == 1 && captures == 2)
        precondition(!coordinator.isActive(for: pasteboard.name))
    }

    @MainActor
    private static func prepareSkipsWhileRestoreTransactionIsActive() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let coordinator = DictateClipboardMutationCoordinator()
        let worker = PausedRestoreWorker(snapshot: stringSnapshot("original"))
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationDelay: .milliseconds(5),
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)
        try await waitForRestoreStart(from: worker)
        precondition(coordinator.isActive(for: pasteboard.name))
        await inserter.prepare()
        let captureCount = await worker.captureCallCount()
        precondition(captureCount == 1)

        await worker.releaseRestore()
        try await waitUntil {
            !coordinator.isActive(for: pasteboard.name)
        }
        try await inserter.insert("after restore", keepInClipboard: true)
        precondition(pasteboard.string(forType: .string) == "after restore")
    }

    @MainActor
    private static func prepareSkipsWhileDelayedRestorationIsPendingAndCallbackRewarms() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = CountingSnapshotWorker(snapshot: stringSnapshot("original"))
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationDelay: .milliseconds(40)
        )
        var rewarmTask: Task<Void, Never>?
        inserter.onRestorationFinished = {
            rewarmTask = Task { @MainActor in await inserter.prepare() }
        }

        // First dictation completes and schedules its delayed clipboard restore.
        try await inserter.insert("first", keepInClipboard: false)
        let afterFirst = await worker.captureCallCount()
        precondition(afterFirst == 1)

        // A back-to-back dictation starts before the delayed restore runs:
        // prepare() must not wastefully snapshot the previous transcript.
        await inserter.prepare()
        let whilePending = await worker.captureCallCount()
        precondition(whilePending == 1, "prepare() must skip while delayed restore is pending")

        // Once the delayed restore finishes, the callback re-prepares the restored clipboard.
        try await waitUntil { rewarmTask != nil }
        await rewarmTask?.value
        let afterRewarm = await worker.captureCallCount()
        precondition(afterRewarm == 2, "Re-prepare after restore must capture the restored clipboard")

        // The second dictation's insert reuses that warmed snapshot with no extra capture.
        try await inserter.insert("second", keepInClipboard: true)
        let afterSecond = await worker.captureCallCount()
        precondition(afterSecond == 2, "Second insert must reuse the snapshot warmed after restore")
        precondition(pasteboard.string(forType: .string) == "second")
    }

    @MainActor
    private static func keepModePreservesBeforeWritingAnOrdinaryString() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let snapshotWorker = CountingSnapshotWorker(
            snapshot: stringSnapshot("original")
        )
        let coordinator = DictateClipboardMutationCoordinator()
        var postedChangeCount: Int?
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: snapshotWorker,
            postPaste: {
                postedChangeCount = pasteboard.changeCount
            },
            mutationCoordinator: coordinator
        )

        let transcript = "A normal clipboard entry"
        try await inserter.insert(transcript, keepInClipboard: true)

        let captureCallCount = await snapshotWorker.captureCallCount()
        precondition(captureCallCount == 1)
        guard let postedChangeCount else {
            preconditionFailure("Insertion did not post Paste")
        }
        precondition(coordinator.contains(postedChangeCount, for: pasteboard.name))
        precondition(pasteboard.string(forType: .string) == transcript)
        let items = try requireItems(from: pasteboard)
        precondition(items.count == 1)
        precondition(items[0].types == [.string])

        try await sleep(.milliseconds(60))
        precondition(pasteboard.string(forType: .string) == transcript)
    }

    @MainActor
    private static func oversizedClipboardStillPastesAndRetainsTranscript() async throws {
        let oversizedData = Data(repeating: 0, count: DictateClipboardSnapshotLimit.flavorBytes + 1)
        for useHelper in [false, true] {
            for keepInClipboard in [false, true] {
                let pasteboard = makePasteboard()
                defer { pasteboard.releaseGlobally() }
                pasteboard.clearContents()
                precondition(pasteboard.setData(oversizedData, forType: .tiff))
                let worker: any DictateClipboardSnapshotWorking = useHelper
                    ? DictatePasteboardSnapshotWorker(pasteboardName: pasteboard.name.rawValue)
                    : DictateInProcessPasteboardSnapshotWorker(pasteboardName: pasteboard.name.rawValue)
                let coordinator = DictateClipboardMutationCoordinator()
                var pastedText: String?
                let inserter = makeInserter(
                    pasteboard: pasteboard,
                    snapshotWorker: worker,
                    postPaste: { pastedText = pasteboard.string(forType: .string) },
                    mutationCoordinator: coordinator
                )
                // Exercise the same speculative backup used while speaking.
                await inserter.prepare()
                let outcome = try await inserter.insert("recovered dictation", keepInClipboard: keepInClipboard)
                precondition(outcome == .inserted)
                precondition(pastedText == "recovered dictation", "Paste must receive the actual transcript")
                precondition(pasteboard.string(forType: .string) == pastedText)
                precondition(coordinator.contains(pasteboard.changeCount, for: pasteboard.name))
                precondition(!coordinator.isActive(for: pasteboard.name))
                precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
                let flushed = await inserter.prepareForTermination()
                precondition(flushed)
                precondition(pasteboard.string(forType: .string) == "recovered dictation")

                // A fallback must not poison restoration for the next dictation.
                _ = try await inserter.insert("next dictation", keepInClipboard: false)
                precondition(pastedText == "next dictation")
                let nextFlushed = await inserter.prepareForTermination()
                precondition(nextFlushed)
                precondition(pasteboard.string(forType: .string) == "recovered dictation")
            }
        }
    }

    @MainActor
    private static func oversizedClipboardRetainsTranscriptWhenPasteFails() async throws {
        for reason in [DictatePasteFallbackReason.noEditableTarget, .pastePostFailed, .pasteNotObserved] {
            let pasteboard = makePasteboard()
            defer { pasteboard.releaseGlobally() }
            writeString("original", to: pasteboard)
            let worker = FailingCaptureWorker(error: .clipboardHelperMessageTooLarge)
            let coordinator = DictateClipboardMutationCoordinator()
            var postCount = 0
            let inserter = makeInserter(
                pasteboard: pasteboard,
                snapshotWorker: worker,
                postPaste: {
                    postCount += 1
                    if reason == .pastePostFailed { throw FixtureError() }
                },
                pasteTargetChecker: StubPasteTargetChecker(
                    isAvailable: reason != .noEditableTarget,
                    acceptance: .rejected
                ),
                mutationCoordinator: coordinator
            )
            let outcome = try await inserter.insert("manual paste", keepInClipboard: false)
            precondition(outcome == .copiedToClipboard(reason))
            precondition(postCount == (reason == .noEditableTarget ? 0 : 1))
            let flushed = await inserter.prepareForTermination()
            precondition(flushed)
            precondition(pasteboard.string(forType: .string) == "manual paste")
            precondition(!coordinator.isActive(for: pasteboard.name))
            precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
        }
    }

    @MainActor
    private static func oversizedClipboardFallbackHonorsCancellationAndExternalCopies() async throws {
        for boundary in ["cancel", "supersede", "external-copy"] {
            let pasteboard = makePasteboard()
            defer { pasteboard.releaseGlobally() }
            writeString("original", to: pasteboard)
            let coordinator = DictateClipboardMutationCoordinator()
            var postCount = 0
            let inserter = makeInserter(
                pasteboard: pasteboard,
                snapshotWorker: FailingCaptureWorker(error: .clipboardTooLarge),
                postPaste: { postCount += 1 },
                pasteTargetChecker: StubPasteTargetChecker(onPrepare: {
                    if boundary == "external-copy" { writeString("external", to: pasteboard) }
                    if boundary == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                }),
                mutationCoordinator: coordinator
            )
            let insertion = Task { @MainActor in
                try await inserter.insert("must not paste", keepInClipboard: false,
                    commit: { boundary != "supersede" })
            }
            do {
                _ = try await insertion.value
                preconditionFailure("The fallback must respect insertion boundaries")
            } catch is CancellationError {
                precondition(boundary != "external-copy")
            } catch let error as DictateTextInserterError {
                precondition(boundary == "external-copy" && error == .clipboardChangedDuringCapture)
            }
            precondition(postCount == 0)
            precondition(pasteboard.string(forType: .string) == (boundary == "external-copy" ? "external" : "original"))
            precondition(!coordinator.isActive(for: pasteboard.name))
        }
    }

    /// Universal Clipboard content is fetched when first read and rewrites
    /// the clipboard as it arrives. The dictation must not fail: the next
    /// read captures the settled content, which is then restored.
    @MainActor
    private static func settlingClipboardIsRecapturedAndRestored() async throws {
        for error in [DictateTextInserterError.clipboardChangedDuringCapture, .clipboardReadFailed] {
            let pasteboard = makePasteboard()
            defer { pasteboard.releaseGlobally() }
            writeString("promised", to: pasteboard)
            let clipboard = SettlingClipboard(pasteboard: pasteboard, failures: 1, settledValue: "fetched from iPhone")
            let worker = SettlingCaptureWorker(clipboard: clipboard, error: error)
            let coordinator = DictateClipboardMutationCoordinator()
            var pastedText: String?
            let inserter = makeInserter(
                pasteboard: pasteboard,
                snapshotWorker: worker,
                postPaste: { pastedText = pasteboard.string(forType: .string) },
                mutationCoordinator: coordinator
            )
            let outcome = try await inserter.insert("dictation", keepInClipboard: false)
            precondition(outcome == .inserted)
            precondition(pastedText == "dictation")
            precondition(clipboard.captureCalls == 2)
            let flushed = await inserter.prepareForTermination()
            precondition(flushed)
            precondition(pasteboard.string(forType: .string) == "fetched from iPhone")
            precondition(!coordinator.isActive(for: pasteboard.name))
            precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
        }
    }

    /// A clipboard that never stops changing cannot be preserved. The
    /// dictation is still delivered and left on the clipboard, while an
    /// unreadable clipboard stays untouched.
    @MainActor
    private static func unsettledClipboardStillPastesAndRetainsTranscript() async throws {
        for error in [DictateTextInserterError.clipboardChangedDuringCapture, .clipboardReadFailed] {
            let pasteboard = makePasteboard()
            defer { pasteboard.releaseGlobally() }
            writeString("promised", to: pasteboard)
            let clipboard = SettlingClipboard(pasteboard: pasteboard, failures: .max, settledValue: "never settles")
            let worker = SettlingCaptureWorker(clipboard: clipboard, error: error)
            let coordinator = DictateClipboardMutationCoordinator()
            var pastedText: String?
            let inserter = makeInserter(
                pasteboard: pasteboard,
                snapshotWorker: worker,
                postPaste: { pastedText = pasteboard.string(forType: .string) },
                mutationCoordinator: coordinator
            )
            do {
                let outcome = try await inserter.insert("dictation", keepInClipboard: false)
                precondition(error == .clipboardChangedDuringCapture, "An unreadable clipboard must not be overwritten")
                precondition(outcome == .inserted)
                precondition(pastedText == "dictation")
                precondition(clipboard.captureCalls == 3)
                let flushed = await inserter.prepareForTermination()
                precondition(flushed)
                precondition(pasteboard.string(forType: .string) == "dictation")
                precondition(coordinator.contains(pasteboard.changeCount, for: pasteboard.name))

                // The fallback must not poison restoration for the next dictation.
                clipboard.settle()
                writeString("copied later", to: pasteboard)
                _ = try await inserter.insert("next dictation", keepInClipboard: false)
                precondition(pastedText == "next dictation")
                let nextFlushed = await inserter.prepareForTermination()
                precondition(nextFlushed)
                precondition(pasteboard.string(forType: .string) == "copied later")
            } catch let thrown as DictateTextInserterError {
                precondition(error == .clipboardReadFailed && thrown == .clipboardReadFailed)
                precondition(clipboard.captureCalls == 3)
                precondition(pastedText == nil)
                precondition(pasteboard.string(forType: .string) != "dictation")
            }
            precondition(!coordinator.isActive(for: pasteboard.name))
            precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
        }
    }

    @MainActor
    private static func failedWriteWithoutSnapshotReleasesClipboardTransaction() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let coordinator = DictateClipboardMutationCoordinator()
        var postCount = 0
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: FailingCaptureWorker(error: .clipboardTooLarge),
            postPaste: { postCount += 1 },
            transcriptWriter: { _, pasteboard in
                throw DictateTranscriptWriteFailure(ownedChangeCount: pasteboard.clearContents())
            },
            mutationCoordinator: coordinator
        )
        do {
            _ = try await inserter.insert("failed write", keepInClipboard: false)
            preconditionFailure("A failed write must not be reported as pasted")
        } catch let error as DictateTextInserterError {
            precondition(error == .transcriptWriteFailed)
        }
        precondition(postCount == 0)
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
        let flushed = await inserter.prepareForTermination()
        precondition(flushed)
    }

    @MainActor
    private static func externalCopyDuringTargetPreparationIsNotOverwritten() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        var transcriptWriteCount = 0
        var postCount = 0
        let checker = StubPasteTargetChecker(onPrepare: {
            writeString("external during AX", to: pasteboard)
        })
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: { postCount += 1 },
            transcriptWriter: { text, pasteboard in
                transcriptWriteCount += 1
                return try writeTranscript(text, to: pasteboard)
            },
            pasteTargetChecker: checker,
            mutationCoordinator: coordinator
        )

        do {
            _ = try await inserter.insert("transcript", keepInClipboard: false)
            preconditionFailure("A clipboard change during AX preparation must abort")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardChangedDuringCapture)
        }
        precondition(checker.prepareCount == 1)
        precondition(transcriptWriteCount == 0)
        precondition(postCount == 0)
        precondition(pasteboard.string(forType: .string) == "external during AX")
        precondition(!coordinator.isActive(for: pasteboard.name))
    }

    @MainActor
    private static func unavailablePasteTargetLeavesTranscriptOnClipboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let checker = StubPasteTargetChecker(isAvailable: false)
        var postCount = 0
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: { postCount += 1 },
            pasteTargetChecker: checker,
            mutationCoordinator: coordinator
        )

        let outcome = try await inserter.insert(
            "fallback transcript",
            keepInClipboard: false
        )
        precondition(outcome == .copiedToClipboard(.noEditableTarget))
        precondition(postCount == 0)
        precondition(checker.prepareCount == 1)
        precondition(checker.verifyCount == 0)
        try await sleep(.milliseconds(60))
        precondition(pasteboard.string(forType: .string) == "fallback transcript")
        precondition(!coordinator.isActive(for: pasteboard.name))
    }

    @MainActor
    private static func pasteDispatchNotificationPrecedesVerification() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        var events: [String] = []
        let checker = StubPasteTargetChecker(
            onPrepare: { events.append("focus") },
            onVerify: { events.append("verify") },
            onPrepareAccessibility: { events.append("accessibility") }
        )
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: { events.append("post") },
            pasteTargetChecker: checker
        )

        await inserter.prepare()
        precondition(events == ["accessibility"])
        let outcome = try await inserter.insert(
            "transcript",
            keepInClipboard: true,
            onPasteDispatched: { events.append("dispatched") }
        )

        precondition(outcome == .inserted)
        precondition(events == ["accessibility", "accessibility", "focus", "post", "dispatched", "verify"])
    }

    @MainActor
    private static func rejectedPasteLeavesTranscriptOnClipboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let checker = StubPasteTargetChecker(
            isAvailable: true,
            acceptance: .rejected
        )
        let coordinator = DictateClipboardMutationCoordinator()
        var postCount = 0
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .milliseconds(100),
            postPaste: { postCount += 1 },
            pasteTargetChecker: checker,
            mutationCoordinator: coordinator
        )

        let outcome = try await inserter.insert(
            "rejected transcript",
            keepInClipboard: false
        )
        precondition(outcome == .copiedToClipboard(.pasteNotObserved))
        precondition(postCount == 1)
        precondition(checker.verifyCount > 1)
        try await sleep(.milliseconds(120))
        precondition(pasteboard.string(forType: .string) == "rejected transcript")
        let items = try requireItems(from: pasteboard)
        precondition(items.count == 1)
        precondition(items[0].types == [.string])
        precondition(!coordinator.isActive(for: pasteboard.name))
    }

    /// An Electron renderer can lag the paste by more than the short
    /// tripwire: its .rejected escalates to full verification, which then
    /// sees the paste land.
    @MainActor
    private static func slowShortVerificationIsConfirmedBeforeFallback() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let checker = StubPasteTargetChecker(
            acceptances: [.rejected, .rejected, .rejected, .accepted],
            shortPollLimit: 2
        )
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .milliseconds(1),
            pasteTargetChecker: checker
        )
        let outcome = try await inserter.insert("late transcript", keepInClipboard: false)
        precondition(outcome == .inserted, "a late paste must not fall back")
        precondition(checker.escalationCount == 1)
        precondition(checker.verifyCount == 4)
    }

    @MainActor
    private static func rejectedShortVerificationStillFallsBack() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let checker = StubPasteTargetChecker(acceptance: .rejected, shortPollLimit: 2)
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .milliseconds(1),
            pasteTargetChecker: checker
        )
        let outcome = try await inserter.insert("failed transcript", keepInClipboard: false)
        precondition(outcome == .copiedToClipboard(.pasteNotObserved))
        precondition(checker.escalationCount == 1)
        precondition(checker.verifyCount > 2, "full verification must run after the tripwire")
    }

    @MainActor
    private static func unknownPasteLeavesTranscriptOnClipboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let checker = StubPasteTargetChecker(acceptance: .unknown)
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .milliseconds(1),
            pasteTargetChecker: checker,
            mutationCoordinator: coordinator
        )

        let outcome = try await inserter.insert(
            "unknown transcript",
            keepInClipboard: false
        )
        precondition(outcome == .copiedToClipboard(.pasteNotObserved))
        precondition(checker.verifyCount > 1)
        try await sleep(.milliseconds(30))
        precondition(pasteboard.string(forType: .string) == "unknown transcript")
        let items = try requireItems(from: pasteboard)
        precondition(items.count == 1)
        precondition(items[0].types == [.string])
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
    }

    @MainActor
    private static func restorationStartsOnlyAfterPositiveVerification() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let checker = StubPasteTargetChecker(
            acceptances: [.unknown, .rejected, .accepted],
            onVerify: {
                precondition(
                    pasteboard.string(forType: .string) == "verified transcript",
                    "Clipboard restoration must not race target verification"
                )
            }
        )
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .milliseconds(1),
            pasteTargetChecker: checker
        )

        let outcome = try await inserter.insert(
            "verified transcript",
            keepInClipboard: false
        )
        precondition(outcome == .inserted)
        precondition(checker.verifyCount == 3)
        try await waitUntil {
            pasteboard.string(forType: .string) == "original"
        }
    }

    @MainActor
    private static func transactionAcquisitionFailureDoesNotBlockFutureOperations() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let coordinator = DictateClipboardMutationCoordinator()
        guard let held = coordinator.beginIfAvailable(for: pasteboard.name) else {
            preconditionFailure("The blocking transaction should be available")
        }
        var postCount = 0
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: { postCount += 1 },
            mutationCoordinator: coordinator,
            transactionAcquisitionAttemptLimit: 3
        )

        do {
            _ = try await inserter.insert("blocked", keepInClipboard: true)
            preconditionFailure("Transaction acquisition must have a finite budget")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardTransactionUnavailable)
        }
        precondition(postCount == 0)
        precondition(pasteboard.string(forType: .string) == "original")
        coordinator.end(held)

        let outcome = try await inserter.insert("future", keepInClipboard: true)
        precondition(outcome == .inserted)
        precondition(pasteboard.string(forType: .string) == "future")
        precondition(postCount == 1)
    }

    @MainActor
    private static func destructiveWriteFailureRecoversDespiteCallerCancellation() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let inserter = makeInserter(
            pasteboard: pasteboard,
            transcriptWriter: { _, pasteboard in
                let ownedChangeCount = pasteboard.clearContents()
                withUnsafeCurrentTask { task in
                    task?.cancel()
                }
                throw DictateTranscriptWriteFailure(
                    ownedChangeCount: ownedChangeCount
                )
            }
        )

        let insertion = Task { @MainActor in
            try await inserter.insert("transcript", keepInClipboard: true)
        }
        do {
            _ = try await insertion.value
            preconditionFailure("The destructive transcript write must fail")
        } catch let error as DictateTextInserterError {
            precondition(error == .transcriptWriteFailed)
        }
        precondition(pasteboard.string(forType: .string) == "original")
    }

    @MainActor
    private static func failedImmediateRecoveryRetriesAutomatically() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = RecoveringRestoreWorker(
            worker: DictateInProcessPasteboardSnapshotWorker(
                pasteboardName: pasteboard.name.rawValue
            ),
            failuresBeforeSuccess: 3
        )
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            suspendedRestorationRetryDelay: .milliseconds(20),
            transcriptWriter: { _, pasteboard in
                let ownedChangeCount = pasteboard.clearContents()
                throw DictateTranscriptWriteFailure(
                    ownedChangeCount: ownedChangeCount
                )
            },
            mutationCoordinator: coordinator
        )

        do {
            try await inserter.insert("transcript", keepInClipboard: true)
            preconditionFailure("The transcript write should fail")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardRecoveryFailed)
        }
        try await waitUntil {
            pasteboard.string(forType: .string) == "original"
        }
        let restoreCallCount = await worker.restoreCallCount()
        precondition(restoreCallCount == 4)
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
    }

    @MainActor
    private static func injectedModifierWaitRunsBeforeCommitAndPost() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        var steps: [String] = []
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: {
                precondition(pasteboard.string(forType: .string) == "transcript")
                steps.append("post")
            },
            waitForModifiers: {
                precondition(pasteboard.string(forType: .string) == "original")
                steps.append("wait")
            }
        )

        try await inserter.insert(
            "transcript",
            keepInClipboard: true,
            commit: {
                steps.append("commit")
                return true
            }
        )

        precondition(steps == ["wait", "commit", "post"])
    }

    @MainActor
    private static func rejectedCommitDoesNotMutateOrPost() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let originalChangeCount = pasteboard.changeCount
        var postCount = 0
        var commitCount = 0
        let inserter = makeInserter(pasteboard: pasteboard) {
            postCount += 1
        }

        do {
            try await inserter.insert(
                "transcript",
                keepInClipboard: false,
                commit: {
                    commitCount += 1
                    return false
                }
            )
            preconditionFailure("A rejected commit must cancel insertion")
        } catch is CancellationError {
            // Expected generation-boundary cancellation.
        }

        precondition(commitCount == 1)
        precondition(postCount == 0)
        precondition(pasteboard.changeCount == originalChangeCount)
        precondition(pasteboard.string(forType: .string) == "original")
    }

    @MainActor
    private static func taskCancellationBeforeCommitDoesNotMutateOrPost() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let originalChangeCount = pasteboard.changeCount
        var postCount = 0
        var commitCount = 0
        let inserter = makeInserter(pasteboard: pasteboard) {
            postCount += 1
        }
        let insertion = Task { @MainActor in
            try await inserter.insert(
                "transcript",
                keepInClipboard: false,
                commit: {
                    commitCount += 1
                    return true
                }
            )
        }
        insertion.cancel()

        do {
            _ = try await insertion.value
            preconditionFailure("A cancelled task must not cross the commit boundary")
        } catch is CancellationError {
            // Expected before the first clipboard mutation.
        }

        precondition(commitCount == 0)
        precondition(postCount == 0)
        precondition(pasteboard.changeCount == originalChangeCount)
        precondition(pasteboard.string(forType: .string) == "original")
    }

    @MainActor
    private static func restoresClipboardAfterDelayAndRegistersOwnedCounts() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let coordinator = DictateClipboardMutationCoordinator()
        var transcriptChangeCount: Int?
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: { transcriptChangeCount = pasteboard.changeCount },
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)

        guard let transcriptChangeCount else {
            preconditionFailure("Insertion did not expose its owned generation")
        }
        precondition(pasteboard.string(forType: .string) == "transcript")
        precondition(coordinator.contains(transcriptChangeCount, for: pasteboard.name))
        precondition(coordinator.isActive(for: pasteboard.name))
        try await waitUntil {
            pasteboard.string(forType: .string) == "original"
                && coordinator.contains(pasteboard.changeCount, for: pasteboard.name)
        }
        let restoredChangeCount = pasteboard.changeCount
        precondition(restoredChangeCount != transcriptChangeCount)
        precondition(coordinator.contains(restoredChangeCount, for: pasteboard.name))
        precondition(!coordinator.isActive(for: pasteboard.name))
    }

    @MainActor
    private static func restoresMultipleItemsAndMaterializableFlavors() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        let expected: [[String: Data]] = [
            [
                "com.bartoszbak.super.fixture.text": Data("text".utf8),
                "com.bartoszbak.super.fixture.rich": Data("rich".utf8),
            ],
            [
                "com.bartoszbak.super.fixture.image": Data([1, 2, 3, 4]),
            ],
        ]
        try writeFixture(expected, to: pasteboard)
        let inserter = makeInserter(pasteboard: pasteboard)

        try await inserter.insert("transcript", keepInClipboard: false)

        try await waitUntil {
            materializedFixture(from: pasteboard) == expected
        }
    }

    @MainActor
    private static func unavailableAdvertisedFlavorDoesNotBlockInsertion() async throws {
        for useHelper in [false, true] {
            let pasteboard = makePasteboard()
            let provider = UnavailablePasteboardDataProvider()
            defer {
                pasteboard.releaseGlobally()
                withExtendedLifetime(provider) {}
            }
            let imageType = NSPasteboard.PasteboardType("com.bartoszbak.super.fixture.image")
            let imageData = Data([1, 2, 3, 4])
            let item = NSPasteboardItem()
            precondition(item.setDataProvider(provider, forTypes: [.fileURL]))
            precondition(item.setString("original", forType: .string))
            precondition(item.setData(imageData, forType: imageType))
            pasteboard.clearContents()
            precondition(pasteboard.writeObjects([item]))
            precondition(pasteboard.pasteboardItems?.first?.types.contains(.fileURL) == true)

            let worker: any DictateClipboardSnapshotWorking = useHelper
                ? DictatePasteboardSnapshotWorker(pasteboardName: pasteboard.name.rawValue)
                : DictateInProcessPasteboardSnapshotWorker(pasteboardName: pasteboard.name.rawValue)
            var postCount = 0
            let inserter = makeInserter(pasteboard: pasteboard, snapshotWorker: worker) {
                postCount += 1
            }
            await inserter.prepare()
            let outcome = try await inserter.insert("transcript", keepInClipboard: false)
            precondition(outcome == .inserted)
            precondition(postCount == 1)
            try await waitUntil {
                pasteboard.string(forType: .string) == "original"
                    && pasteboard.data(forType: imageType) == imageData
            }
        }
    }

    @MainActor
    private static func unreadableClipboardIsLeftUntouched() async throws {
        let pasteboard = makePasteboard()
        let provider = UnavailablePasteboardDataProvider()
        defer {
            pasteboard.releaseGlobally()
            withExtendedLifetime(provider) {}
        }
        let item = NSPasteboardItem()
        precondition(item.setDataProvider(provider, forTypes: [.fileURL]))
        pasteboard.clearContents()
        precondition(pasteboard.writeObjects([item]))
        let changeCount = pasteboard.changeCount
        var postCount = 0
        let inserter = makeInserter(pasteboard: pasteboard) { postCount += 1 }
        do {
            _ = try await inserter.insert("transcript", keepInClipboard: false)
            preconditionFailure("An entirely unreadable clipboard must not be overwritten")
        } catch let error as DictateTextInserterError {
            precondition(error == .clipboardReadFailed)
        }
        precondition(postCount == 0)
        precondition(pasteboard.changeCount == changeCount)
        precondition(pasteboard.pasteboardItems?.first?.types.contains(.fileURL) == true)
    }

    @MainActor
    private static func externalClipboardChangeSuppressesRestoration() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let inserter = makeInserter(pasteboard: pasteboard)

        try await inserter.insert("transcript", keepInClipboard: false)
        writeString("external", to: pasteboard)
        let externalChangeCount = pasteboard.changeCount

        try await sleep(.milliseconds(100))
        precondition(pasteboard.changeCount == externalChangeCount)
        precondition(pasteboard.string(forType: .string) == "external")
    }

    @MainActor
    private static func externalRaceAfterWriteDoesNotRestoreOverNewCopy() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let previousChangeCount = pasteboard.changeCount
        let coordinator = DictateClipboardMutationCoordinator()
        var transcriptChangeCount: Int?
        var externalChangeCount: Int?
        let inserter = makeInserter(
            pasteboard: pasteboard,
            postPaste: {
                transcriptChangeCount = pasteboard.changeCount
                externalChangeCount = writeString("external", to: pasteboard)
            },
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)

        guard let transcriptChangeCount, let externalChangeCount else {
            preconditionFailure("The post race was not exercised")
        }
        precondition(transcriptChangeCount == previousChangeCount + 1)
        precondition(coordinator.contains(transcriptChangeCount, for: pasteboard.name))
        try await sleep(.milliseconds(100))
        precondition(pasteboard.changeCount == externalChangeCount)
        precondition(pasteboard.string(forType: .string) == "external")
    }

    @MainActor
    private static func sequentialInsertionsPreserveOriginalClipboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .milliseconds(80)
        )

        try await inserter.insert("first", keepInClipboard: false)
        precondition(pasteboard.string(forType: .string) == "first")
        try await inserter.insert("second", keepInClipboard: false)
        precondition(pasteboard.string(forType: .string) == "second")

        try await waitUntil {
            pasteboard.string(forType: .string) == "original"
        }
    }

    @MainActor
    private static func failedPostLeavesTranscriptOnClipboard() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        var postCount = 0
        let inserter = makeInserter(pasteboard: pasteboard) {
            postCount += 1
            throw FixtureError()
        }

        let outcome = try await inserter.insert(
            "transcript",
            keepInClipboard: false
        )

        precondition(postCount == 1)
        precondition(outcome == .copiedToClipboard(.pastePostFailed))
        try await sleep(.milliseconds(60))
        precondition(pasteboard.string(forType: .string) == "transcript")
    }

    @MainActor
    private static func restorationFailureIsReported() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let snapshot = DictateClipboardSnapshot(items: [
            DictateClipboardItem(flavors: [
                DictateClipboardFlavor(
                    typeName: NSPasteboard.PasteboardType.string.rawValue,
                    data: Data("original".utf8),
                    flags: 0
                ),
            ]),
        ])
        let worker = FailingRestoreWorker(snapshot: snapshot)
        let coordinator = DictateClipboardMutationCoordinator()
        var failures: [DictateTextInserterError] = []
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationFailureHandler: { failures.append($0) },
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)

        try await waitUntil { !failures.isEmpty }
        precondition(failures == [.clipboardRestoreFailed])
        let restoreCallCount = await worker.restoreCallCount()
        precondition(restoreCallCount == 1)
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(pasteboard.string(forType: .string) == "transcript")
    }

    @MainActor
    private static func scheduledRestorationBoundsPreMutationRetries() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = TimeoutRestoreWorker(snapshot: stringSnapshot("original"))
        let coordinator = DictateClipboardMutationCoordinator()
        var failures: [DictateTextInserterError] = []
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationDelay: .milliseconds(1),
            suspendedRestorationRetryDelay: .milliseconds(1),
            restorationFailureHandler: { failures.append($0) },
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while await worker.restoreCallCount() < 6 {
            precondition(clock.now < deadline, "Restoration retries did not terminate")
            try await sleep(.milliseconds(5))
        }
        try await waitUntil { failures.count == 2 }
        precondition(failures == [.clipboardHelperTimedOut, .clipboardHelperTimedOut])
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
        precondition(pasteboard.string(forType: .string) == "transcript")
        guard let futureFeature = coordinator.beginIfAvailable(for: pasteboard.name) else {
            preconditionFailure("Exhausted restoration retries must release reservations")
        }
        coordinator.end(futureFeature)
        let terminationIsSafe = await inserter.prepareForTermination()
        precondition(terminationIsSafe)
    }

    @MainActor
    private static func suspendedRestorationReacquiresAndRecovers() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = RecoveringRestoreWorker(
            worker: DictateInProcessPasteboardSnapshotWorker(
                pasteboardName: pasteboard.name.rawValue
            ),
            failuresBeforeSuccess: 3
        )
        let coordinator = DictateClipboardMutationCoordinator()
        var failures: [DictateTextInserterError] = []
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationDelay: .milliseconds(1),
            restorationFailureHandler: { failures.append($0) },
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)
        try await waitUntil { !failures.isEmpty }
        precondition(coordinator.hasPendingRestoration(for: pasteboard.name))

        let terminationIsSafe = await inserter.prepareForTermination()
        precondition(terminationIsSafe)
        precondition(pasteboard.string(forType: .string) == "original")
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
        let restoreCallCount = await worker.restoreCallCount()
        precondition(restoreCallCount == 4)
    }

    @MainActor
    private static func suspendedRestorationRetriesAutomatically() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let worker = RecoveringRestoreWorker(
            worker: DictateInProcessPasteboardSnapshotWorker(
                pasteboardName: pasteboard.name.rawValue
            ),
            failuresBeforeSuccess: 3
        )
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationDelay: .milliseconds(1),
            suspendedRestorationRetryDelay: .milliseconds(20),
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)
        try await waitUntil {
            pasteboard.string(forType: .string) == "original"
        }
        let restoreCallCount = await worker.restoreCallCount()
        precondition(restoreCallCount == 4)
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
    }

    @MainActor
    private static func restorationTransactionWrapsWorkerAndRegistersBeforeEnd() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let coordinator = DictateClipboardMutationCoordinator()
        let worker = TransactionObservingWorker(
            snapshot: stringSnapshot("original"),
            coordinator: coordinator,
            pasteboardName: pasteboard.name
        )
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker,
            restorationDelay: .milliseconds(20),
            mutationCoordinator: coordinator
        )

        try await inserter.insert("transcript", keepInClipboard: false)

        try await waitUntil {
            worker.restoreWasCalled
                && !coordinator.isActive(for: pasteboard.name)
                && worker.returnedChangeCount.map {
                    coordinator.contains($0, for: pasteboard.name)
                } == true
        }
        precondition(worker.transactionWasActiveDuringRestore)
        try await inserter.insert("after restoration", keepInClipboard: true)
        precondition(pasteboard.string(forType: .string) == "after restoration")
    }

    @MainActor
    private static func insertionCancellationBeforeVerificationPreservesTranscript() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        var didPost = false
        let coordinator = DictateClipboardMutationCoordinator()
        let inserter = DictateTextInserter(
            pasteboard: pasteboard,
            postPaste: { didPost = true },
            waitForModifiers: {},
            sleep: { duration in
                try await sleep(duration)
            },
            pasteSettleDelay: .seconds(1),
            restorationDelay: .milliseconds(30),
            pasteTargetChecker: StubPasteTargetChecker(),
            restorationFailureHandler: { _ in },
            mutationCoordinator: coordinator
        )
        let insertion = Task { @MainActor in
            try await inserter.insert("transcript", keepInClipboard: false)
        }

        try await waitUntil { didPost }
        insertion.cancel()
        do {
            _ = try await insertion.value
            preconditionFailure("The insertion task should observe cancellation")
        } catch is CancellationError {
            // Delivery was not confirmed, so cancellation must retain the transcript.
        }

        try await sleep(.milliseconds(60))
        precondition(pasteboard.string(forType: .string) == "transcript")
        precondition(!coordinator.isActive(for: pasteboard.name))
        precondition(!coordinator.hasPendingRestoration(for: pasteboard.name))
    }

    @MainActor
    private static func terminationFlushesPendingRestoration() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("original", to: pasteboard)
        let inserter = makeInserter(
            pasteboard: pasteboard,
            restorationDelay: .seconds(10)
        )

        try await inserter.insert("transcript", keepInClipboard: false)
        precondition(pasteboard.string(forType: .string) == "transcript")
        let terminationIsSafe = await inserter.prepareForTermination()
        precondition(terminationIsSafe)
        precondition(pasteboard.string(forType: .string) == "original")
    }

    @MainActor
    private static func stalePreparedSnapshotIsRecapturedAfterClipboardChange() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        writeString("prepared original", to: pasteboard)
        let preparedChangeCount = pasteboard.changeCount
        let worker = CountingForwardingSnapshotWorker(
            worker: DictateInProcessPasteboardSnapshotWorker(
                pasteboardName: pasteboard.name.rawValue
            )
        )
        let inserter = makeInserter(
            pasteboard: pasteboard,
            snapshotWorker: worker
        )
        await inserter.prepare()

        writeString("newer original", to: pasteboard)
        let newerChangeCount = pasteboard.changeCount
        try await inserter.insert("transcript", keepInClipboard: false)

        let capturedChangeCounts = await worker.capturedChangeCounts()
        precondition(capturedChangeCounts == [preparedChangeCount, newerChangeCount])
        try await waitUntil {
            pasteboard.string(forType: .string) == "newer original"
        }
    }

    @MainActor
    private static func makePasteboard() -> NSPasteboard {
        NSPasteboard(
            name: NSPasteboard.Name("bartoszbak.org.Super.DictateTests.\(UUID().uuidString)")
        )
    }

    @MainActor
    private static func makeInserter(
        pasteboard: NSPasteboard,
        snapshotWorker: (any DictateClipboardSnapshotWorking)? = nil,
        restorationDelay: Duration = .milliseconds(30),
        suspendedRestorationRetryDelay: Duration = .seconds(2),
        pasteVerificationAttemptLimit: Int = 3,
        postPaste: @escaping DictateTextInserter.PostPaste = {},
        waitForModifiers: @escaping DictateTextInserter.WaitForModifiers = {},
        transcriptWriter: @escaping DictateTextInserter.TranscriptWriter = writeTranscript,
        pasteTargetChecker: (any DictatePasteTargetChecking)? = nil,
        restorationFailureHandler: @escaping DictateTextInserter.RestorationFailureHandler = { _ in },
        mutationCoordinator: DictateClipboardMutationCoordinator = .shared,
        transactionAcquisitionAttemptLimit: Int = 100,
        captureAttemptLimit: Int = 3
    ) -> DictateTextInserter {
        let snapshotWorker = snapshotWorker ?? DictateInProcessPasteboardSnapshotWorker(
            pasteboardName: pasteboard.name.rawValue
        )
        return DictateTextInserter(
            pasteboard: pasteboard,
            snapshotWorker: snapshotWorker,
            postPaste: postPaste,
            waitForModifiers: waitForModifiers,
            sleep: { duration in
                try await sleep(duration)
            },
            pasteSettleDelay: .milliseconds(1),
            pasteVerificationAttemptLimit: pasteVerificationAttemptLimit,
            restorationDelay: restorationDelay,
            suspendedRestorationRetryDelay: suspendedRestorationRetryDelay,
            transactionAcquisitionAttemptLimit: transactionAcquisitionAttemptLimit,
            transactionAcquisitionRetryDelay: .milliseconds(1),
            captureAttemptLimit: captureAttemptLimit,
            captureRetryDelay: .milliseconds(1),
            transcriptWriter: transcriptWriter,
            pasteTargetChecker: pasteTargetChecker ?? StubPasteTargetChecker(),
            restorationFailureHandler: restorationFailureHandler,
            mutationCoordinator: mutationCoordinator
        )
    }

    private static func sleep(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    @MainActor
    private static func stringSnapshot(_ value: String) -> DictateClipboardSnapshot {
        DictateClipboardSnapshot(items: [
            DictateClipboardItem(flavors: [
                DictateClipboardFlavor(
                    typeName: NSPasteboard.PasteboardType.string.rawValue,
                    data: Data(value.utf8),
                    flags: 0
                ),
            ]),
        ])
    }

    private static func waitForCaptureCalls(
        _ expectedCount: Int,
        from worker: GatedCaptureWorker
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await worker.captureCallCount() < expectedCount {
            precondition(clock.now < deadline, "Timed out waiting for capture")
            try await sleep(.milliseconds(5))
        }
    }

    private static func waitForCaptureCalls(
        _ expectedCount: Int,
        from worker: CancellableCaptureWorker
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await worker.captureCallCount() < expectedCount {
            precondition(clock.now < deadline, "Timed out waiting for capture")
            try await sleep(.milliseconds(5))
        }
    }

    private static func waitForCancellation(
        from worker: CancellableCaptureWorker
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await worker.cancellationCount() == 0 {
            precondition(clock.now < deadline, "Timed out waiting for cancellation")
            try await sleep(.milliseconds(5))
        }
    }

    private static func waitForTransportCalls(
        _ expectedCount: Int,
        from transport: PausedHelperTransport
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await transport.callCount() < expectedCount {
            precondition(clock.now < deadline, "Timed out waiting for helper transport")
            try await sleep(.milliseconds(5))
        }
    }

    private static func waitForRestoreStart(
        from worker: PausedRestoreWorker
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while !(await worker.restoreHasStarted()) {
            precondition(clock.now < deadline, "Timed out waiting for restore")
            try await sleep(.milliseconds(5))
        }
    }

    @MainActor
    private static func waitUntil(
        _ condition: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while !condition() {
            precondition(clock.now < deadline, "Timed out waiting for clipboard restoration")
            try await sleep(.milliseconds(5))
        }
    }

    @discardableResult
    @MainActor
    private static func writeString(_ value: String, to pasteboard: NSPasteboard) -> Int {
        let changeCount = pasteboard.clearContents()
        precondition(pasteboard.setString(value, forType: .string))
        precondition(pasteboard.changeCount == changeCount)
        return changeCount
    }

    @MainActor
    private static func writeFixture(
        _ fixture: [[String: Data]],
        to pasteboard: NSPasteboard
    ) throws {
        let items = try fixture.map { flavors in
            let item = NSPasteboardItem()
            for (typeName, data) in flavors {
                guard item.setData(data, forType: NSPasteboard.PasteboardType(typeName)) else {
                    throw FixtureError()
                }
            }
            return item
        }
        pasteboard.clearContents()
        precondition(pasteboard.writeObjects(items))
    }

    @MainActor
    private static func materializedFixture(
        from pasteboard: NSPasteboard
    ) -> [[String: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type.rawValue, $0) }
            })
        }
    }

    @MainActor
    private static func requireItems(from pasteboard: NSPasteboard) throws -> [NSPasteboardItem] {
        guard let items = pasteboard.pasteboardItems else {
            throw FixtureError()
        }
        return items
    }
}

@MainActor
private final class UnavailablePasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        // Reproduce a declared format whose source cannot supply any data.
    }
}

private actor FailingCaptureWorker: DictateClipboardSnapshotWorking {
    private let error: DictateTextInserterError

    init(error: DictateTextInserterError) {
        self.error = error
    }

    func capture(expectedChangeCount: Int) throws -> DictateClipboardSnapshot {
        throw error
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) -> DictateClipboardRestoreResult {
        preconditionFailure("A failed capture must never restore a fabricated snapshot")
    }
}

/// Mimics lazily provided clipboard content (Universal Clipboard): the first
/// reads find it still arriving, and the system rewrites the clipboard.
@MainActor
private final class SettlingClipboard {
    let pasteboard: NSPasteboard
    private var remainingFailures: Int
    private let settledValue: String
    private(set) var captureCalls = 0

    init(pasteboard: NSPasteboard, failures: Int, settledValue: String) {
        self.pasteboard = pasteboard
        remainingFailures = failures
        self.settledValue = settledValue
    }

    func settle() {
        remainingFailures = 0
    }

    /// Whether this read fails; a failed read rewrites the clipboard as the
    /// content arrives.
    func readFails() -> Bool {
        captureCalls += 1
        guard remainingFailures > 0 else { return false }
        remainingFailures -= 1
        pasteboard.clearContents()
        _ = pasteboard.setString(settledValue, forType: .string)
        return true
    }
}

nonisolated private final class SettlingCaptureWorker: DictateClipboardSnapshotWorking {
    private let clipboard: SettlingClipboard
    private let inner: DictateInProcessPasteboardSnapshotWorker
    private let error: DictateTextInserterError

    @MainActor
    init(clipboard: SettlingClipboard, error: DictateTextInserterError) {
        self.clipboard = clipboard
        inner = DictateInProcessPasteboardSnapshotWorker(pasteboardName: clipboard.pasteboard.name.rawValue)
        self.error = error
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        if await clipboard.readFails() { throw error }
        return try await inner.capture(expectedChangeCount: expectedChangeCount)
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        try await inner.restore(snapshot, ifCurrentChangeCount: expectedChangeCount)
    }
}

private actor CountingSnapshotWorker: DictateClipboardSnapshotWorking {
    private let snapshot: DictateClipboardSnapshot
    private var captureCalls = 0

    init(snapshot: DictateClipboardSnapshot) {
        self.snapshot = snapshot
    }

    func capture(expectedChangeCount: Int) -> DictateClipboardSnapshot {
        captureCalls += 1
        return snapshot
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) throws -> DictateClipboardRestoreResult {
        .skippedBecauseClipboardChanged
    }

    func captureCallCount() -> Int {
        captureCalls
    }
}

private actor CountingForwardingSnapshotWorker: DictateClipboardSnapshotWorking {
    private let worker: any DictateClipboardSnapshotWorking
    private var changeCounts: [Int] = []

    init(worker: any DictateClipboardSnapshotWorking) {
        self.worker = worker
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        changeCounts.append(expectedChangeCount)
        return try await worker.capture(expectedChangeCount: expectedChangeCount)
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        try await worker.restore(
            snapshot,
            ifCurrentChangeCount: expectedChangeCount
        )
    }

    func capturedChangeCounts() -> [Int] {
        changeCounts
    }
}

nonisolated private struct RejectingParentVerifier:
    DictateClipboardHelperParentVerifying
{
    func verify(parentPID: pid_t) throws {
        throw DictateTextInserterError.clipboardHelperUnauthorized
    }
}

private actor FailingRestoreWorker: DictateClipboardSnapshotWorking {
    private let snapshot: DictateClipboardSnapshot
    private var restoreCalls = 0

    init(snapshot: DictateClipboardSnapshot) {
        self.snapshot = snapshot
    }

    func capture(expectedChangeCount: Int) -> DictateClipboardSnapshot {
        snapshot
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) throws -> DictateClipboardRestoreResult {
        restoreCalls += 1
        throw FixtureRestoreError()
    }

    func restoreCallCount() -> Int {
        restoreCalls
    }

    nonisolated private struct FixtureRestoreError: Error {}
}

private actor TimeoutRestoreWorker: DictateClipboardSnapshotWorking {
    private let snapshot: DictateClipboardSnapshot
    private var restoreCalls = 0

    init(snapshot: DictateClipboardSnapshot) {
        self.snapshot = snapshot
    }

    func capture(expectedChangeCount: Int) -> DictateClipboardSnapshot {
        snapshot
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) throws -> DictateClipboardRestoreResult {
        restoreCalls += 1
        throw DictateTextInserterError.clipboardHelperTimedOut
    }

    func restoreCallCount() -> Int {
        restoreCalls
    }
}

private actor RecoveringRestoreWorker: DictateClipboardSnapshotWorking {
    private let worker: DictateInProcessPasteboardSnapshotWorker
    private let failuresBeforeSuccess: Int
    private var restoreCalls = 0

    init(
        worker: DictateInProcessPasteboardSnapshotWorker,
        failuresBeforeSuccess: Int
    ) {
        self.worker = worker
        self.failuresBeforeSuccess = failuresBeforeSuccess
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        try await worker.capture(expectedChangeCount: expectedChangeCount)
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        restoreCalls += 1
        if restoreCalls <= failuresBeforeSuccess {
            throw DictateTextInserterError.clipboardHelperTimedOut
        }
        return try await worker.restore(
            snapshot,
            ifCurrentChangeCount: expectedChangeCount
        )
    }

    func restoreCallCount() -> Int {
        restoreCalls
    }
}

private actor GatedCaptureWorker: DictateClipboardSnapshotWorking {
    private var captureCalls = 0
    private var continuation: CheckedContinuation<DictateClipboardSnapshot, Error>?
    private var releasedSnapshot: DictateClipboardSnapshot?

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        captureCalls += 1
        if let releasedSnapshot {
            return releasedSnapshot
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) -> DictateClipboardRestoreResult {
        .skippedBecauseClipboardChanged
    }

    func release(with snapshot: DictateClipboardSnapshot) {
        releasedSnapshot = snapshot
        continuation?.resume(returning: snapshot)
        continuation = nil
    }

    func captureCallCount() -> Int {
        captureCalls
    }
}

private actor CancellableCaptureWorker: DictateClipboardSnapshotWorking {
    private let snapshotAfterCancellation: DictateClipboardSnapshot
    private var captureCalls = 0
    private var cancellations = 0

    init(snapshotAfterCancellation: DictateClipboardSnapshot) {
        self.snapshotAfterCancellation = snapshotAfterCancellation
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        captureCalls += 1
        if captureCalls > 1 {
            return snapshotAfterCancellation
        }
        do {
            try await Task.sleep(for: .seconds(10))
        } catch {
            cancellations += 1
            throw error
        }
        throw FixtureError()
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) -> DictateClipboardRestoreResult {
        .skippedBecauseClipboardChanged
    }

    func captureCallCount() -> Int {
        captureCalls
    }

    func cancellationCount() -> Int {
        cancellations
    }

    nonisolated private struct FixtureError: Error {}
}

private actor PausedHelperTransport: DictateClipboardHelperTransporting {
    private let codec: DictateClipboardJSONCodec
    private var calls = 0
    private var firstInvocationContinuation: CheckedContinuation<Void, Never>?

    init(codec: DictateClipboardJSONCodec) {
        self.codec = codec
    }

    func invoke(
        input: Data,
        operation: DictateClipboardHelperRequest.Operation,
        restoreNonce: String?
    ) async throws -> DictateClipboardHelperTransportResponse {
        let request = try codec.decodeRequest(input)
        precondition(request.operation == operation)
        precondition(request.restoreNonce == restoreNonce)
        calls += 1
        if calls == 1 {
            await withCheckedContinuation { continuation in
                firstInvocationContinuation = continuation
            }
        }
        return try DictateClipboardHelperTransportResponse(
            data: codec.encode(
                .captured(DictateClipboardSnapshot(items: []))
            ),
            restoreMutationWasAuthorized: false
        )
    }

    func releaseFirstInvocation() {
        firstInvocationContinuation?.resume()
        firstInvocationContinuation = nil
    }

    func callCount() -> Int {
        calls
    }
}

nonisolated private struct PreReadyFailureTransport:
    DictateClipboardHelperTransporting
{
    let codec: DictateClipboardJSONCodec

    func invoke(
        input: Data,
        operation: DictateClipboardHelperRequest.Operation,
        restoreNonce: String?
    ) async throws -> DictateClipboardHelperTransportResponse {
        precondition(operation == .restore)
        precondition(restoreNonce != nil)
        return try DictateClipboardHelperTransportResponse(
            data: codec.encode(.failed(.clipboardRestoreFailed)),
            restoreMutationWasAuthorized: false
        )
    }
}

private actor PausedRestoreWorker: DictateClipboardSnapshotWorking {
    private let snapshot: DictateClipboardSnapshot
    private var captureCalls = 0
    private var restoreStarted = false
    private var restoreContinuation: CheckedContinuation<Void, Never>?

    init(snapshot: DictateClipboardSnapshot) {
        self.snapshot = snapshot
    }

    func capture(expectedChangeCount: Int) -> DictateClipboardSnapshot {
        captureCalls += 1
        return snapshot
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async -> DictateClipboardRestoreResult {
        restoreStarted = true
        await withCheckedContinuation { continuation in
            restoreContinuation = continuation
        }
        return .skippedBecauseClipboardChanged
    }

    func releaseRestore() {
        restoreContinuation?.resume()
        restoreContinuation = nil
    }

    func captureCallCount() -> Int {
        captureCalls
    }

    func restoreHasStarted() -> Bool {
        restoreStarted
    }
}

@MainActor
private final class StubPasteTargetChecker: DictatePasteTargetChecking {
    private let isAvailable: Bool
    private let acceptances: [DictatePasteAcceptance]
    private let onPrepare: @MainActor () -> Void
    private let onVerify: @MainActor () -> Void
    private let onPrepareAccessibility: @MainActor () -> Void
    private var shortPollLimit: Int?
    private(set) var prepareCount = 0
    private(set) var verifyCount = 0
    private(set) var escalationCount = 0

    init(
        isAvailable: Bool = true,
        acceptance: DictatePasteAcceptance = .accepted,
        acceptances: [DictatePasteAcceptance]? = nil,
        onPrepare: @escaping @MainActor () -> Void = {},
        onVerify: @escaping @MainActor () -> Void = {},
        onPrepareAccessibility: @escaping @MainActor () -> Void = {},
        shortPollLimit: Int? = nil
    ) {
        self.shortPollLimit = shortPollLimit
        self.isAvailable = isAvailable
        self.acceptances = acceptances?.isEmpty == false ? acceptances! : [acceptance]
        self.onPrepare = onPrepare
        self.onVerify = onVerify
        self.onPrepareAccessibility = onPrepareAccessibility
    }

    func prepareAccessibility() async {
        onPrepareAccessibility()
    }

    func prepareForPaste() -> Bool {
        prepareCount += 1
        onPrepare()
        return isAvailable
    }

    func verifyPaste(of text: String) -> DictatePasteAcceptance {
        onVerify()
        let index = min(verifyCount, acceptances.count - 1)
        verifyCount += 1
        return acceptances[index]
    }

    var verificationAttemptLimitOverride: Int? { shortPollLimit }

    func escalateRejectedShortVerification() -> Bool {
        guard shortPollLimit != nil else { return false }
        shortPollLimit = nil
        escalationCount += 1
        return true
    }

    func reset() {}
}

@MainActor
private final class TransactionObservingWorker: DictateClipboardSnapshotWorking {
    private let snapshot: DictateClipboardSnapshot
    private let coordinator: DictateClipboardMutationCoordinator
    private let pasteboardName: NSPasteboard.Name

    private(set) var restoreWasCalled = false
    private(set) var transactionWasActiveDuringRestore = false
    private(set) var returnedChangeCount: Int?

    init(
        snapshot: DictateClipboardSnapshot,
        coordinator: DictateClipboardMutationCoordinator,
        pasteboardName: NSPasteboard.Name
    ) {
        self.snapshot = snapshot
        self.coordinator = coordinator
        self.pasteboardName = pasteboardName
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        await MainActor.run { snapshot }
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        await MainActor.run {
            restoreWasCalled = true
            transactionWasActiveDuringRestore = coordinator.isActive(for: pasteboardName)
            let changeCount = expectedChangeCount + 1
            returnedChangeCount = changeCount
            return .restored(changeCount: changeCount)
        }
    }
}
