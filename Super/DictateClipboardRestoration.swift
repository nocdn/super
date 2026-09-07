import AppKit
import Foundation

nonisolated struct DictateClipboardRestorationPlan: Sendable {
    let snapshot: DictateClipboardSnapshot
    let expectedChangeCount: Int
    let transaction: DictateClipboardMutationCoordinator.Transaction
}

nonisolated enum DictateClipboardRestorationDecision: Sendable {
    case retry
    case stop
    case restore(DictateClipboardRestorationPlan)
}

@MainActor
final class DictateClipboardRestorationState {
    private let pasteboard: NSPasteboard
    private let mutationCoordinator: DictateClipboardMutationCoordinator
    private let restorationFailureHandler: DictateTextInserter.RestorationFailureHandler
    private var generation: UInt64 = 0
    private var original: DictateClipboardSnapshot?
    private var transcriptChangeCount: Int?
    private var transaction: DictateClipboardMutationCoordinator.Transaction?
    private var pendingRestoration: DictateClipboardMutationCoordinator.PendingRestoration?
    private var insertionLeaseIsActive = false
    private var restorationIsActive = false
    private var insertionLeaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        pasteboard: NSPasteboard,
        mutationCoordinator: DictateClipboardMutationCoordinator,
        restorationFailureHandler: @escaping DictateTextInserter.RestorationFailureHandler
    ) {
        self.pasteboard = pasteboard
        self.mutationCoordinator = mutationCoordinator
        self.restorationFailureHandler = restorationFailureHandler
    }

    func register(
        previous: DictateClipboardSnapshot,
        previousChangeCount: Int,
        transcriptChangeCount: Int,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) -> UInt64 {
        generation &+= 1
        if self.transcriptChangeCount != previousChangeCount {
            original = previous
        }
        self.transcriptChangeCount = transcriptChangeCount
        self.transaction = transaction
        pendingRestoration = nil
        return generation
    }

    func registerRecovery(
        snapshot: DictateClipboardSnapshot,
        expectedChangeCount: Int,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) -> UInt64 {
        generation &+= 1
        original = snapshot
        transcriptChangeCount = expectedChangeCount
        self.transaction = transaction
        pendingRestoration = nil
        return generation
    }

    func acquireInsertionLease() async {
        while insertionLeaseIsActive || restorationIsActive {
            await withCheckedContinuation { continuation in
                insertionLeaseWaiters.append(continuation)
            }
        }
        insertionLeaseIsActive = true
    }

    func releaseInsertionLease() {
        guard insertionLeaseIsActive else { return }
        insertionLeaseIsActive = false
        resumeInsertionLeaseWaiters()
    }

    func abandonSeries() {
        generation &+= 1
        if let transaction {
            mutationCoordinator.end(transaction)
        }
        if let pendingRestoration {
            mutationCoordinator.abandon(pendingRestoration)
        }
        original = nil
        transcriptChangeCount = nil
        transaction = nil
        pendingRestoration = nil
    }

    func rebaseAfterImmediateRecovery(
        previousChangeCount: Int,
        recoveredChangeCount: Int
    ) {
        if transcriptChangeCount == previousChangeCount {
            transcriptChangeCount = recoveredChangeCount
        }
    }

    func restorationDecision(
        generation expectedGeneration: UInt64,
        allowingInsertionLease: Bool = false
    ) -> DictateClipboardRestorationDecision {
        guard generation == expectedGeneration else { return .stop }
        guard (allowingInsertionLease || !insertionLeaseIsActive),
              !restorationIsActive else { return .retry }
        guard transcriptChangeCount == pasteboard.changeCount else {
            if let transaction {
                mutationCoordinator.end(transaction)
            }
            if let pendingRestoration {
                mutationCoordinator.abandon(pendingRestoration)
            }
            original = nil
            transcriptChangeCount = nil
            transaction = nil
            pendingRestoration = nil
            return .stop
        }
        guard let original, let transcriptChangeCount else { return .stop }
        if transaction == nil {
            if let pendingRestoration,
               let resumed = mutationCoordinator.resume(pendingRestoration) {
                transaction = resumed
                self.pendingRestoration = nil
            } else if let pendingRestoration,
                      !mutationCoordinator.contains(pendingRestoration) {
                abandonPending(
                    generation: expectedGeneration,
                    error: .clipboardRestoreFailed
                )
                return .stop
            } else if pendingRestoration == nil {
                transaction = mutationCoordinator.beginIfAvailable(for: pasteboard.name)
            }
        }
        guard let transaction else { return .retry }
        restorationIsActive = true
        return .restore(
            DictateClipboardRestorationPlan(
                snapshot: original,
                expectedChangeCount: transcriptChangeCount,
                transaction: transaction
            )
        )
    }

    var pendingGeneration: UInt64? {
        guard original != nil, transcriptChangeCount != nil else { return nil }
        return generation
    }

    func finish(
        generation expectedGeneration: UInt64,
        result: DictateClipboardRestoreResult,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) {
        switch result {
        case let .restored(changeCount):
            mutationCoordinator.end(
                transaction,
                finalOwnedChangeCount: changeCount
            )
        case .skippedBecauseClipboardChanged:
            mutationCoordinator.end(transaction)
        }
        if generation == expectedGeneration {
            original = nil
            transcriptChangeCount = nil
            self.transaction = nil
            pendingRestoration = nil
        }
        restorationIsActive = false
        resumeInsertionLeaseWaiters()
    }

    func fail(
        generation expectedGeneration: UInt64,
        error: DictateTextInserterError,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) {
        mutationCoordinator.end(transaction)
        if generation == expectedGeneration {
            original = nil
            transcriptChangeCount = nil
            self.transaction = nil
            pendingRestoration = nil
        }
        restorationIsActive = false
        resumeInsertionLeaseWaiters()
        restorationFailureHandler(error)
    }

    func cancel(
        generation expectedGeneration: UInt64,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) {
        guard generation == expectedGeneration else {
            mutationCoordinator.end(transaction)
            restorationIsActive = false
            resumeInsertionLeaseWaiters()
            return
        }
        restorationIsActive = false
        resumeInsertionLeaseWaiters()
    }

    func retry(
        generation expectedGeneration: UInt64,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) {
        guard generation == expectedGeneration else {
            mutationCoordinator.end(transaction)
            restorationIsActive = false
            resumeInsertionLeaseWaiters()
            return
        }
        restorationIsActive = false
        resumeInsertionLeaseWaiters()
    }

    func suspend(
        generation expectedGeneration: UInt64,
        error: DictateTextInserterError,
        transaction: DictateClipboardMutationCoordinator.Transaction
    ) {
        if generation == expectedGeneration {
            if let pending = mutationCoordinator.suspend(
                transaction,
                expectedChangeCount: transcriptChangeCount ?? pasteboard.changeCount
            ) {
                pendingRestoration = pending
                self.transaction = nil
            } else {
                mutationCoordinator.end(transaction)
                original = nil
                transcriptChangeCount = nil
                self.transaction = nil
            }
        } else {
            mutationCoordinator.end(transaction)
        }
        restorationIsActive = false
        resumeInsertionLeaseWaiters()
        restorationFailureHandler(error)
    }

    func abandonPending(
        generation expectedGeneration: UInt64,
        error: DictateTextInserterError
    ) {
        guard generation == expectedGeneration,
              !restorationIsActive else { return }
        generation &+= 1
        if let transaction {
            mutationCoordinator.end(transaction)
        }
        if let pendingRestoration {
            mutationCoordinator.abandon(pendingRestoration)
        }
        original = nil
        transcriptChangeCount = nil
        transaction = nil
        pendingRestoration = nil
        resumeInsertionLeaseWaiters()
        restorationFailureHandler(error)
    }

    private func resumeInsertionLeaseWaiters() {
        let waiters = insertionLeaseWaiters
        insertionLeaseWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters {
            waiter.resume()
        }
    }
}
