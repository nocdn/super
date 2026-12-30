import AppKit
import ApplicationServices
import Foundation

nonisolated enum DictateTextInserterError: LocalizedError, Equatable, Sendable {
    case clipboardChangedDuringCapture
    case clipboardTooLarge
    case clipboardReadFailed
    case transcriptWriteFailed
    case clipboardRecoveryFailed
    case clipboardRestoreFailed
    case clipboardTransactionUnavailable
    case clipboardHelperUnavailable
    case clipboardHelperFailed
    case clipboardHelperTimedOut
    case clipboardHelperPreMutationFailed
    case clipboardHelperProtocolFailed
    case clipboardHelperMessageTooLarge
    case clipboardHelperUnauthorized
    case modifierWaitFailed
    case pasteKeyUnavailable
    case pasteEventCreationFailed
    case pastePostFailed
    case pasteSettleFailed

    var errorDescription: String? {
        switch self {
        case .clipboardChangedDuringCapture:
            "The clipboard changed while it was being preserved."
        case .clipboardTooLarge:
            "The clipboard is too large to preserve safely."
        case .clipboardReadFailed:
            "The clipboard could not be preserved."
        case .transcriptWriteFailed:
            "The transcript could not be written to the clipboard."
        case .clipboardRecoveryFailed:
            "The clipboard could not be recovered after a failed transcript write."
        case .clipboardRestoreFailed:
            "The clipboard could not be restored after insertion."
        case .clipboardTransactionUnavailable:
            "The clipboard is busy with another operation."
        case .clipboardHelperUnavailable:
            "The clipboard helper is unavailable."
        case .clipboardHelperFailed:
            "The clipboard helper could not complete its operation."
        case .clipboardHelperTimedOut:
            "The clipboard helper did not finish in time."
        case .clipboardHelperPreMutationFailed:
            "The clipboard helper could not begin restoration."
        case .clipboardHelperProtocolFailed:
            "The clipboard helper returned an invalid response."
        case .clipboardHelperMessageTooLarge:
            "The clipboard helper message exceeded its safety limit."
        case .clipboardHelperUnauthorized:
            "The clipboard helper rejected its caller."
        case .modifierWaitFailed:
            "Keyboard modifiers could not be checked before insertion."
        case .pasteKeyUnavailable:
            "The active keyboard layout has no key for Paste."
        case .pasteEventCreationFailed:
            "The paste shortcut could not be created."
        case .pastePostFailed:
            "The paste shortcut could not be posted."
        case .pasteSettleFailed:
            "The paste operation could not finish waiting for the target application."
        }
    }

    var isConfirmedPreMutationFailure: Bool {
        self == .clipboardHelperTimedOut
            || self == .clipboardHelperUnavailable
            || self == .clipboardHelperPreMutationFailed
            || self == .clipboardHelperUnauthorized
    }
}

@MainActor
final class DictateSemanticKeyResolver {
    static let shared = DictateSemanticKeyResolver()

    func keyCode(for character: Character) throws -> CGKeyCode {
        let target = String(character).lowercased()
        guard let keyCode = Self.firstKeyCode(
            producing: target,
            candidates: (0..<128).map(CGKeyCode.init),
            modifierFlags: .command,
            charactersForKeyCode: Self.characters(for:applying:)
        ) else {
            throw DictateTextInserterError.pasteKeyUnavailable
        }
        return keyCode
    }

    static func firstKeyCode(
        producing target: String,
        candidates: [CGKeyCode],
        modifierFlags: NSEvent.ModifierFlags,
        charactersForKeyCode: (CGKeyCode, NSEvent.ModifierFlags) -> String?
    ) -> CGKeyCode? {
        let target = target.lowercased()
        return candidates.first { keyCode in
            charactersForKeyCode(keyCode, modifierFlags)?.lowercased() == target
        }
    }

    private static func characters(
        for keyCode: CGKeyCode,
        applying modifierFlags: NSEvent.ModifierFlags
    ) -> String? {
        guard let event = CGEvent(
            keyboardEventSource: nil,
            virtualKey: keyCode,
            keyDown: true
        ), let event = NSEvent(cgEvent: event) else {
            return nil
        }
        return event.characters(byApplyingModifiers: modifierFlags)
    }
}

nonisolated enum DictatePasteFallbackReason: String, Equatable, Sendable {
    case noEditableTarget = "no-editable-target"
    case pastePostFailed = "paste-post-failed"
    case pasteNotObserved = "paste-not-observed"

    var message: String {
        switch self {
        case .noEditableTarget:
            return "No editable text input was focused. The transcript was copied to the clipboard."
        case .pastePostFailed:
            return "Automatic paste failed. The transcript was copied to the clipboard."
        case .pasteNotObserved:
            return "The focused input did not accept the paste. The transcript was copied to the clipboard."
        }
    }
}

nonisolated enum DictateTextInsertionOutcome: Equatable, Sendable {
    case inserted
    case copiedToClipboard(DictatePasteFallbackReason)
}

@MainActor
final class DictateTextInserter {
    typealias PostPaste = @MainActor () throws -> Void
    typealias WaitForModifiers = @MainActor () async throws -> Void
    typealias Sleep = @Sendable (Duration) async throws -> Void
    typealias TranscriptWriter = @MainActor (String, NSPasteboard) throws -> Int
    typealias RestorationFailureHandler = @MainActor (DictateTextInserterError) -> Void

    nonisolated static let syntheticEventMarker = DictateSyntheticEvent.marker

    private static let commandKeyCode = CGKeyCode(55)
    nonisolated private static let blockingModifierFlags: CGEventFlags = [
        .maskCommand,
        .maskAlternate,
        .maskShift,
        .maskControl,
        .maskSecondaryFn,
    ]
    nonisolated private static let modifierKeyCodes = [
        CGKeyCode(55), // Left Command
        CGKeyCode(54), // Right Command
        CGKeyCode(58), // Left Option
        CGKeyCode(61), // Right Option
        CGKeyCode(56), // Left Shift
        CGKeyCode(60), // Right Shift
        CGKeyCode(59), // Left Control
        CGKeyCode(62), // Right Control
        CGKeyCode(63), // Globe/Fn
    ]

    private let pasteboard: NSPasteboard
    private let snapshotWorker: any DictateClipboardSnapshotWorking
    private let postPaste: PostPaste
    private let waitForModifiers: WaitForModifiers
    private let sleep: Sleep
    private let pasteSettleDelay: Duration
    private let pasteVerificationAttemptLimit: Int
    private let restorationDelay: Duration
    private let suspendedRestorationRetryDelay: Duration
    private let transactionAcquisitionAttemptLimit: Int
    private let transactionAcquisitionRetryDelay: Duration
    private let captureAttemptLimit: Int
    private let captureRetryDelay: Duration
    private let transcriptWriter: TranscriptWriter
    private let pasteTargetChecker: any DictatePasteTargetChecking
    private let restorationFailureHandler: RestorationFailureHandler
    private let log: (String) -> Void
    private let mutationCoordinator: DictateClipboardMutationCoordinator
    private let restorationState: DictateClipboardRestorationState

    private var preparedSnapshotGeneration: UInt64 = 0
    private var preparedClipboard: DictatePreparedClipboard?
    private var inFlightPreparedCapture: DictateInFlightPreparedClipboard?
    private var restorationTask: Task<Void, Never>?
    private var restorationTaskID: UUID?
    /// Fires on the main actor after a delayed clipboard restoration finishes,
    /// so an in-progress back-to-back dictation can warm its clipboard snapshot
    /// while recording instead of waiting at key-up.
    var onRestorationFinished: (@MainActor () -> Void)?
    /// Fires on the main actor whenever a delayed clipboard restoration task
    /// ends (completed, abandoned, failed, or cancelled) or clipboard fallback
    /// takes over, so `DictateController` can clear its active-dictation state.
    var onRestorationTaskSettled: (@MainActor () -> Void)?

    var hasPendingRestoration: Bool {
        restorationTask != nil
    }

    init(
        pasteboard: NSPasteboard = .general,
        snapshotWorker: (any DictateClipboardSnapshotWorking)? = nil,
        postPaste: @escaping PostPaste = DictateTextInserter.postCommandV,
        waitForModifiers: @escaping WaitForModifiers = {
            try await DictateTextInserter.waitForPhysicalModifierRelease(
                limit: .seconds(30)
            )
        },
        sleep: @escaping Sleep = { duration in
            try await Task.sleep(for: duration)
        },
        pasteSettleDelay: Duration = .milliseconds(25),
        pasteVerificationAttemptLimit: Int = 12,
        restorationDelay: Duration = .milliseconds(500),
        suspendedRestorationRetryDelay: Duration = .seconds(2),
        transactionAcquisitionAttemptLimit: Int = 100,
        transactionAcquisitionRetryDelay: Duration = .milliseconds(10),
        captureAttemptLimit: Int = 3,
        captureRetryDelay: Duration = .milliseconds(150),
        transcriptWriter: @escaping TranscriptWriter = writeTranscript,
        pasteTargetChecker: (any DictatePasteTargetChecking)? = nil,
        restorationFailureHandler: @escaping RestorationFailureHandler = { error in
            NSLog("Dictate clipboard restoration failed: %@", error.localizedDescription)
        },
        log: @escaping (String) -> Void = { _ in },
        mutationCoordinator: DictateClipboardMutationCoordinator? = nil
    ) {
        let mutationCoordinator = mutationCoordinator ?? .shared
        self.pasteboard = pasteboard
        self.snapshotWorker = snapshotWorker ?? DictatePasteboardSnapshotWorker(
            pasteboardName: pasteboard.name.rawValue
        )
        self.postPaste = postPaste
        self.waitForModifiers = waitForModifiers
        self.sleep = sleep
        self.pasteSettleDelay = pasteSettleDelay
        self.pasteVerificationAttemptLimit = max(1, pasteVerificationAttemptLimit)
        self.restorationDelay = restorationDelay
        self.suspendedRestorationRetryDelay = suspendedRestorationRetryDelay
        self.transactionAcquisitionAttemptLimit = max(
            1,
            transactionAcquisitionAttemptLimit
        )
        self.transactionAcquisitionRetryDelay = transactionAcquisitionRetryDelay
        self.captureAttemptLimit = max(1, captureAttemptLimit)
        self.captureRetryDelay = captureRetryDelay
        self.transcriptWriter = transcriptWriter
        self.pasteTargetChecker = pasteTargetChecker
            ?? DictateAccessibilityPasteTargetChecker()
        self.restorationFailureHandler = restorationFailureHandler
        self.log = log
        self.mutationCoordinator = mutationCoordinator
        restorationState = DictateClipboardRestorationState(
            pasteboard: pasteboard,
            mutationCoordinator: mutationCoordinator,
            restorationFailureHandler: restorationFailureHandler
        )
    }

    /// Best-effort preparation only holds the mutation transaction while the clipboard
    /// is captured. The completed snapshot can then wait for transcription
    /// without blocking other clipboard features.
    func prepare() async {
        if preparedClipboard?.changeCount == pasteboard.changeCount { return }
        if let capture = inFlightPreparedCapture,
           capture.changeCount == pasteboard.changeCount {
            await cachePreparedCapture(capture)
            return
        }
        discardPreparedSnapshot()
        await pasteTargetChecker.prepareAccessibility()
        // Wait until a previous dictation's delayed clipboard restore finishes
        // rather than snapshotting its temporary transcript; `onRestorationFinished`
        // lets an active recording re-prepare once the real clipboard is back.
        guard !Task.isCancelled,
              restorationState.pendingGeneration == nil,
              let transaction = mutationCoordinator.beginIfAvailable(
                  for: pasteboard.name
              ) else { return }

        let changeCount = pasteboard.changeCount
        let capture = preparedCapture(
            for: changeCount,
            speculativeTransaction: transaction
        )
        await cachePreparedCapture(capture)
    }

    func discardPreparedSnapshot() {
        preparedSnapshotGeneration &+= 1
        preparedClipboard = nil
        if let capture = inFlightPreparedCapture {
            capture.task.cancel()
            endSpeculativeTransaction(for: capture)
        }
        inFlightPreparedCapture = nil
    }

    /// Warms the target app's accessibility tree while recording runs, so
    /// the post-transcription opt-in plus its tree-settle sleep is already
    /// paid. Safe to call redundantly: the checker gates repeats per app.
    func warmPasteTargetAccessibility() async {
        await pasteTargetChecker.prepareAccessibility()
    }

    @discardableResult
    func insert(
        _ text: String,
        keepInClipboard: Bool,
        commit: @MainActor () -> Bool = { true },
        onPasteDispatched: @MainActor () -> Void = {}
    ) async throws -> DictateTextInsertionOutcome {
        do {
            try await waitForModifiers()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DictateTextInserterError.modifierWaitFailed
        }

        await finishInFlightPreparationIfNeeded()
        await pasteTargetChecker.prepareAccessibility()
        try Task.checkCancellation()
        try await flushPendingRestoration()
        await restorationState.acquireInsertionLease()
        var holdsInsertionLease = true
        var transaction: DictateClipboardMutationCoordinator.Transaction?
        var holdsClipboardTransaction = false
        defer {
            if holdsClipboardTransaction, let transaction {
                mutationCoordinator.end(transaction)
            }
            if holdsInsertionLease {
                restorationState.releaseInsertionLease()
            }
        }
        try Task.checkCancellation()

        transaction = try await mutationCoordinator.acquire(
            for: pasteboard.name,
            maximumAttempts: transactionAcquisitionAttemptLimit,
            retryDelay: transactionAcquisitionRetryDelay,
            sleep: sleep
        )
        guard let transaction else {
            throw DictateTextInserterError.clipboardTransactionUnavailable
        }
        holdsClipboardTransaction = true
        var currentChangeCount = pasteboard.changeCount
        var snapshot: DictateClipboardSnapshot?
        for attempt in 1...captureAttemptLimit {
            do {
                snapshot = try await captureSnapshot(
                    expectedChangeCount: currentChangeCount
                )
                break
            } catch let error as DictateTextInserterError
                where error == .clipboardTooLarge || error == .clipboardHelperMessageTooLarge
            {
                // Large images can exceed the bounded preservation helper. Prefer
                // delivering the dictation and retaining it for manual paste to
                // aborting before the transcript ever reaches the clipboard.
                snapshot = nil
                log("Dictate clipboard preservation skipped; reason=size-limit; transcriptWillRemainInClipboard=true; error=\(error.localizedDescription)")
                break
            } catch let error as DictateTextInserterError
                where error == .clipboardChangedDuringCapture || error == .clipboardReadFailed
            {
                // Universal Clipboard and other lazily provided content is
                // fetched when first read, and the system rewrites the
                // clipboard as it arrives, so a capture can see it change
                // underneath it or find its data not there yet. Read it
                // again once it has had time to settle.
                guard attempt == captureAttemptLimit else {
                    log("Dictate clipboard capture retrying; attempt=\(attempt); error=\(error.localizedDescription)")
                    try await sleep(captureRetryDelay * attempt)
                    try Task.checkCancellation()
                    currentChangeCount = pasteboard.changeCount
                    continue
                }
                // A clipboard that stays unreadable (such as a copied file
                // whose source is gone) is left untouched, not overwritten.
                guard error == .clipboardChangedDuringCapture else { throw error }
                // One that never stops changing cannot be preserved. Deliver
                // the dictation and leave it on the clipboard rather than
                // losing it, as for oversized content.
                snapshot = nil
                currentChangeCount = pasteboard.changeCount
                log("Dictate clipboard preservation skipped; reason=kept-changing; attempts=\(attempt); transcriptWillRemainInClipboard=true; error=\(error.localizedDescription)")
            }
        }
        discardPreparedSnapshot()

        try Task.checkCancellation()
        guard commit() else {
            throw CancellationError()
        }
        let pasteTargetIsViable = pasteTargetChecker.prepareForPaste()
        defer { pasteTargetChecker.reset() }
        try Task.checkCancellation()
        guard pasteboard.changeCount == currentChangeCount else {
            throw DictateTextInserterError.clipboardChangedDuringCapture
        }

        let transcriptChangeCount: Int
        do {
            transcriptChangeCount = try transcriptWriter(text, pasteboard)
        } catch let writeFailure as DictateTranscriptWriteFailure {
            guard let snapshot else {
                mutationCoordinator.end(
                    transaction,
                    finalOwnedChangeCount: writeFailure.ownedChangeCount
                )
                holdsClipboardTransaction = false
                restorationState.abandonSeries()
                throw DictateTextInserterError.transcriptWriteFailed
            }
            let worker = snapshotWorker
            let recovery = Task.detached(priority: .userInitiated) {
                try await restoreClipboardWithPreMutationRetries(
                    worker: worker,
                    snapshot,
                    expectedChangeCount: writeFailure.ownedChangeCount
                )
            }
            do {
                let result = try await recovery.value
                if case let .restored(recoveredChangeCount) = result {
                    mutationCoordinator.end(
                        transaction,
                        finalOwnedChangeCount: recoveredChangeCount
                    )
                    restorationState.rebaseAfterImmediateRecovery(
                        previousChangeCount: currentChangeCount,
                        recoveredChangeCount: recoveredChangeCount
                    )
                } else {
                    mutationCoordinator.end(transaction)
                }
                holdsClipboardTransaction = false
            } catch let error as DictateTextInserterError
                where error.isConfirmedPreMutationFailure
            {
                let generation = restorationState.registerRecovery(
                    snapshot: snapshot,
                    expectedChangeCount: writeFailure.ownedChangeCount,
                    transaction: transaction
                )
                holdsClipboardTransaction = false
                let failure = DictateTextInserterError.clipboardRecoveryFailed
                restorationState.suspend(
                    generation: generation,
                    error: failure,
                    transaction: transaction
                )
                schedulePendingRestorationIfNeeded()
                throw failure
            } catch {
                mutationCoordinator.end(transaction)
                holdsClipboardTransaction = false
                let failure = DictateTextInserterError.clipboardRecoveryFailed
                restorationFailureHandler(failure)
                restorationTask?.cancel()
                restorationTask = nil
                restorationTaskID = nil
                restorationState.abandonSeries()
                throw failure
            }
            throw DictateTextInserterError.transcriptWriteFailed
        }

        mutationCoordinator.register(transcriptChangeCount, for: pasteboard.name)

        let restorationGeneration: UInt64?
        restorationTask?.cancel()
        restorationTask = nil
        restorationTaskID = nil
        if !keepInClipboard, let snapshot {
            restorationGeneration = restorationState.register(
                previous: snapshot,
                previousChangeCount: currentChangeCount,
                transcriptChangeCount: transcriptChangeCount,
                transaction: transaction
            )
            holdsClipboardTransaction = false
        } else {
            restorationState.abandonSeries()
            mutationCoordinator.end(
                transaction,
                finalOwnedChangeCount: transcriptChangeCount
            )
            holdsClipboardTransaction = false
            restorationGeneration = nil
        }
        restorationState.releaseInsertionLease()
        holdsInsertionLease = false

        guard pasteTargetIsViable else {
            retainTranscriptAsClipboardFallback()
            return .copiedToClipboard(.noEditableTarget)
        }

        let postingError: Error?
        do {
            try postPaste()
            onPasteDispatched()
            postingError = nil
        } catch {
            postingError = error
        }

        if let postingError {
            retainTranscriptAsClipboardFallback()
            if postingError is CancellationError {
                throw CancellationError()
            }
            return .copiedToClipboard(.pastePostFailed)
        }

        let acceptance: DictatePasteAcceptance
        do {
            acceptance = try await pollForPasteAcceptance(of: text)
        } catch is CancellationError {
            retainTranscriptAsClipboardFallback()
            throw CancellationError()
        } catch {
            retainTranscriptAsClipboardFallback()
            throw DictateTextInserterError.pasteSettleFailed
        }

        guard acceptance == .accepted else {
            retainTranscriptAsClipboardFallback()
            log(
                "Dictate paste acceptance; result=\(Self.acceptanceLogValue(acceptance))"
            )
            pasteTargetChecker.noteRunVerdict(
                acceptance == .rejected ? .fallbackRejected : .fallbackUnknown
            )
            return .copiedToClipboard(.pasteNotObserved)
        }
        pasteTargetChecker.noteRunVerdict(
            pasteTargetChecker.lastAcceptanceWasConclusive
                ? .acceptedConclusive
                : .acceptedUnverified
        )
        if let restorationGeneration {
            scheduleRestoration(generation: restorationGeneration)
        }
        return .inserted
    }

    nonisolated static func isSyntheticInsertionEvent(_ event: CGEvent) -> Bool {
        DictateSyntheticEvent.isMarked(event)
    }

    nonisolated static func isSyntheticInsertionEvent(_ event: NSEvent) -> Bool {
        DictateSyntheticEvent.isMarked(event)
    }

    nonisolated static func acceptanceLogValue(
        _ acceptance: DictatePasteAcceptance
    ) -> String {
        switch acceptance {
        case .accepted: return "accepted"
        case .rejected: return "rejected"
        case .unknown: return "unknown"
        }
    }

    func prepareForTermination() async -> Bool {
        do {
            try await flushPendingRestoration()
            return true
        } catch {
            // The restoration state reports the concrete failure through its handler.
            schedulePendingRestorationIfNeeded()
            return false
        }
    }

    private func flushPendingRestoration() async throws {
        let scheduledRestoration = restorationTask
        scheduledRestoration?.cancel()
        restorationTask = nil
        restorationTaskID = nil
        if let scheduledRestoration {
            await scheduledRestoration.value
        }

        await restorationState.acquireInsertionLease()
        var holdsInsertionLease = true
        defer {
            if holdsInsertionLease {
                restorationState.releaseInsertionLease()
            }
        }
        guard let generation = restorationState.pendingGeneration else { return }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        while true {
            switch restorationState.restorationDecision(
                generation: generation,
                allowingInsertionLease: true
            ) {
            case .retry:
                guard clock.now < deadline else {
                    let failure = DictateTextInserterError.clipboardRestoreFailed
                    restorationState.abandonPending(
                        generation: generation,
                        error: failure
                    )
                    throw failure
                }
                try? await Task.sleep(for: .milliseconds(10))
            case .stop:
                return
            case let .restore(plan):
                restorationState.releaseInsertionLease()
                holdsInsertionLease = false
                let worker = snapshotWorker
                let restoration = Task.detached(priority: .userInitiated) {
                    try await restoreClipboardWithPreMutationRetries(
                        worker: worker,
                        plan.snapshot,
                        expectedChangeCount: plan.expectedChangeCount
                    )
                }
                do {
                    let result = try await restoration.value
                    restorationState.finish(
                        generation: generation,
                        result: result,
                        transaction: plan.transaction
                    )
                } catch let error as DictateTextInserterError
                    where error.isConfirmedPreMutationFailure
                {
                    restorationState.suspend(
                        generation: generation,
                        error: error,
                        transaction: plan.transaction
                    )
                    schedulePendingRestorationIfNeeded()
                    throw error
                } catch {
                    let failure = (error as? DictateTextInserterError)
                        ?? .clipboardRestoreFailed
                    restorationState.fail(
                        generation: generation,
                        error: failure,
                        transaction: plan.transaction
                    )
                    throw failure
                }
                return
            }
        }
    }

    private func captureSnapshot(
        expectedChangeCount: Int
    ) async throws -> DictateClipboardSnapshot {
        if let preparedClipboard {
            self.preparedClipboard = nil
            if preparedClipboard.changeCount == expectedChangeCount {
                return preparedClipboard.snapshot
            }
        }

        let capture = preparedCapture(for: expectedChangeCount)
        do {
            let snapshot = try await awaitPreparedCapture(capture)
            guard capture.generation == preparedSnapshotGeneration else {
                throw CancellationError()
            }
            return snapshot
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DictateTextInserterError {
            throw error
        } catch {
            throw DictateTextInserterError.clipboardReadFailed
        }
    }

    private func preparedCapture(
        for changeCount: Int,
        speculativeTransaction: DictateClipboardMutationCoordinator.Transaction? = nil
    ) -> DictateInFlightPreparedClipboard {
        if let capture = inFlightPreparedCapture,
           capture.changeCount == changeCount {
            if let speculativeTransaction {
                mutationCoordinator.end(speculativeTransaction)
            }
            return capture
        }

        if let capture = inFlightPreparedCapture {
            capture.task.cancel()
            endSpeculativeTransaction(for: capture)
        }
        preparedSnapshotGeneration &+= 1
        let generation = preparedSnapshotGeneration
        let worker = snapshotWorker
        let task = Task {
            try await worker.capture(expectedChangeCount: changeCount)
        }
        let capture = DictateInFlightPreparedClipboard(
            changeCount: changeCount,
            generation: generation,
            task: task,
            speculativeTransaction: speculativeTransaction
        )
        inFlightPreparedCapture = capture
        return capture
    }

    private func cachePreparedCapture(
        _ capture: DictateInFlightPreparedClipboard
    ) async {
        do {
            let snapshot = try await awaitPreparedCapture(capture)
            guard !Task.isCancelled,
                  capture.generation == preparedSnapshotGeneration,
                  pasteboard.changeCount == capture.changeCount else { return }
            preparedClipboard = DictatePreparedClipboard(
                changeCount: capture.changeCount,
                snapshot: snapshot
            )
        } catch {
            // Preparation is speculative. Insertion will make a fresh capture.
        }
    }

    private func finishInFlightPreparationIfNeeded() async {
        guard let capture = inFlightPreparedCapture,
              capture.speculativeTransaction != nil else { return }
        guard capture.changeCount == pasteboard.changeCount else {
            discardPreparedSnapshot()
            return
        }
        await cachePreparedCapture(capture)
    }

    private func awaitPreparedCapture(
        _ capture: DictateInFlightPreparedClipboard
    ) async throws -> DictateClipboardSnapshot {
        do {
            let snapshot = try await withTaskCancellationHandler {
                try await capture.task.value
            } onCancel: {
                capture.task.cancel()
            }
            if inFlightPreparedCapture?.generation == capture.generation {
                inFlightPreparedCapture = nil
            }
            endSpeculativeTransaction(for: capture)
            return snapshot
        } catch {
            if inFlightPreparedCapture?.generation == capture.generation {
                inFlightPreparedCapture = nil
            }
            endSpeculativeTransaction(for: capture)
            throw error
        }
    }

    private func endSpeculativeTransaction(
        for capture: DictateInFlightPreparedClipboard
    ) {
        guard let transaction = capture.speculativeTransaction else { return }
        mutationCoordinator.end(transaction)
    }

    private func scheduleRestoration(
        generation: UInt64,
        initialDelay: Duration? = nil
    ) {
        let state = restorationState
        let worker = snapshotWorker
        let delay = initialDelay ?? restorationDelay
        let suspendedRetryDelay = suspendedRestorationRetryDelay
        let sleep = sleep
        let taskID = UUID()
        restorationTaskID = taskID
        restorationTask = Task.detached { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.clearRestorationTask(id: taskID)
                }
            }
            var preMutationFailureCount = 0
            var acquisitionRetryCount = 0
            do {
                try await sleep(delay)
            } catch is CancellationError {
                return
            } catch {
                await state.abandonPending(
                    generation: generation,
                    error: .clipboardRestoreFailed
                )
                return
            }
            while !Task.isCancelled {
                switch await state.restorationDecision(generation: generation) {
                case .retry:
                    acquisitionRetryCount += 1
                    guard acquisitionRetryCount < 100 else {
                        await state.abandonPending(
                            generation: generation,
                            error: .clipboardRestoreFailed
                        )
                        return
                    }
                    do {
                        try await sleep(.milliseconds(10))
                    } catch is CancellationError {
                        return
                    } catch {
                        await state.abandonPending(
                            generation: generation,
                            error: .clipboardRestoreFailed
                        )
                        return
                    }
                case .stop:
                    return
                case let .restore(plan):
                    acquisitionRetryCount = 0
                    do {
                        let result = try await worker.restore(
                            plan.snapshot,
                            ifCurrentChangeCount: plan.expectedChangeCount
                        )
                        await state.finish(
                            generation: generation,
                            result: result,
                            transaction: plan.transaction
                        )
                        await MainActor.run { [weak self] in
                            self?.onRestorationFinished?()
                        }
                    } catch is CancellationError {
                        await state.cancel(
                            generation: generation,
                            transaction: plan.transaction
                        )
                    } catch let error as DictateTextInserterError
                        where error == .clipboardHelperTimedOut
                            || error == .clipboardHelperUnavailable
                            || error == .clipboardHelperPreMutationFailed
                    {
                        preMutationFailureCount += 1
                        if preMutationFailureCount == 3 {
                            await state.suspend(
                                generation: generation,
                                error: error,
                                transaction: plan.transaction
                            )
                            do {
                                try await sleep(suspendedRetryDelay)
                            } catch is CancellationError {
                                return
                            } catch {
                                await state.abandonPending(
                                    generation: generation,
                                    error: .clipboardRestoreFailed
                                )
                                return
                            }
                            continue
                        }
                        guard preMutationFailureCount < 6 else {
                            await state.fail(
                                generation: generation,
                                error: error,
                                transaction: plan.transaction
                            )
                            return
                        }
                        await state.retry(
                            generation: generation,
                            transaction: plan.transaction
                        )
                        do {
                            let backoff: Duration = preMutationFailureCount == 1
                                ? .milliseconds(100)
                                : .milliseconds(250)
                            try await sleep(backoff)
                        } catch is CancellationError {
                            return
                        } catch {
                            await state.abandonPending(
                                generation: generation,
                                error: .clipboardRestoreFailed
                            )
                            return
                        }
                        continue
                    } catch {
                        let failure = (error as? DictateTextInserterError)
                            ?? .clipboardRestoreFailed
                        await state.fail(
                            generation: generation,
                            error: failure,
                            transaction: plan.transaction
                        )
                    }
                    return
                }
            }
        }
    }

    private func schedulePendingRestorationIfNeeded() {
        guard restorationTask == nil,
              let generation = restorationState.pendingGeneration else { return }
        scheduleRestoration(
            generation: generation,
            initialDelay: suspendedRestorationRetryDelay
        )
    }

    private func retainTranscriptAsClipboardFallback() {
        restorationTask?.cancel()
        restorationTask = nil
        restorationTaskID = nil
        restorationState.abandonSeries()
        onRestorationTaskSettled?()
    }

    private func clearRestorationTask(id: UUID) {
        guard restorationTaskID == id else { return }
        restorationTask = nil
        restorationTaskID = nil
        onRestorationTaskSettled?()
    }

    private func pollForPasteAcceptance(
        of text: String
    ) async throws -> DictatePasteAcceptance {
        let limit = pasteTargetChecker.verificationAttemptLimitOverride
            ?? pasteVerificationAttemptLimit
        let settle = pasteTargetChecker.verificationSettleDelayOverride
            ?? pasteSettleDelay
        let latest = try await pollPasteTarget(of: text, attempts: limit, settle: settle)
        // A tripwire .rejected ~30 ms after posting is usually an app that
        // has not reflected the paste yet: confirm with the full window
        // before falling back. Accepted pastes never reach this.
        guard latest == .rejected,
              pasteTargetChecker.escalateRejectedShortVerification() else {
            return latest
        }
        return try await pollPasteTarget(
            of: text,
            attempts: pasteVerificationAttemptLimit,
            settle: pasteSettleDelay
        )
    }

    private func pollPasteTarget(
        of text: String,
        attempts: Int,
        settle: Duration
    ) async throws -> DictatePasteAcceptance {
        var latest = DictatePasteAcceptance.unknown
        for _ in 0..<attempts {
            try await sleep(settle)
            try Task.checkCancellation()
            latest = pasteTargetChecker.verifyPaste(of: text)
            if latest == .accepted {
                return .accepted
            }
        }
        return latest
    }

    private static func waitForPhysicalModifierRelease() async throws {
        try await waitForPhysicalModifierRelease(limit: .seconds(30))
    }

    /// Bounded so a stuck modifier state (synthetic holds, Bluetooth
    /// glitches) fails insertion instead of hanging it forever; the failure
    /// path keeps the transcript on the clipboard. A physically held
    /// modifier still simply waits, up to the bound.
    static func waitForPhysicalModifierRelease(
        limit: Duration,
        sleep: Sleep = { duration in
            try await Task.sleep(for: duration)
        },
        isPressed: @Sendable () -> Bool = { physicalModifiersArePressed }
    ) async throws {
        let deadline = ContinuousClock.now + limit
        while isPressed() {
            guard ContinuousClock.now < deadline else {
                throw DictateTextInserterError.modifierWaitFailed
            }
            try await sleep(.milliseconds(10))
        }
    }

    /// Pure HID query; safe from any thread.
    nonisolated private static var physicalModifiersArePressed: Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        if flags.rawValue & blockingModifierFlags.rawValue != 0 {
            return true
        }
        return modifierKeyCodes.contains(where: {
            CGEventSource.keyState(.hidSystemState, key: $0)
        })
    }

    private static func postCommandV() throws {
        let vKeyCode = try DictateSemanticKeyResolver.shared.keyCode(for: "v")
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DictateTextInserterError.pasteEventCreationFailed
        }
        source.localEventsSuppressionInterval = 0

        let specifications: [(CGKeyCode, Bool, CGEventFlags)] = [
            (commandKeyCode, true, .maskCommand),
            (vKeyCode, true, .maskCommand),
            (vKeyCode, false, .maskCommand),
            (commandKeyCode, false, []),
        ]
        var events: [CGEvent] = []
        events.reserveCapacity(specifications.count)

        for (keyCode, isDown, flags) in specifications {
            guard let event = CGEvent(
                keyboardEventSource: source,
                virtualKey: keyCode,
                keyDown: isDown
            ) else {
                throw DictateTextInserterError.pasteEventCreationFailed
            }
            event.flags = flags
            event.setIntegerValueField(
                .eventSourceUserData,
                value: syntheticEventMarker
            )
            events.append(event)
        }

        for event in events {
            event.post(tap: .cghidEventTap)
        }
    }
}

nonisolated struct DictatePreparedClipboard: Sendable {
    let changeCount: Int
    let snapshot: DictateClipboardSnapshot
}

private struct DictateInFlightPreparedClipboard {
    let changeCount: Int
    let generation: UInt64
    let task: Task<DictateClipboardSnapshot, Error>
    let speculativeTransaction: DictateClipboardMutationCoordinator.Transaction?
}
