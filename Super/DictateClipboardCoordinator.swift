import AppKit
import Foundation

@MainActor
final class DictateClipboardMutationCoordinator {
    static let shared = DictateClipboardMutationCoordinator()

    nonisolated struct Transaction: Hashable, Sendable {
        fileprivate let coordinatorID: UUID
        fileprivate let pasteboardName: String
        fileprivate let generation: UInt64
    }

    nonisolated struct PendingRestoration: Hashable, Sendable {
        fileprivate let coordinatorID: UUID
        fileprivate let pasteboardName: String
        fileprivate let generation: UInt64
        fileprivate let expectedChangeCount: Int
        fileprivate let expiresAtUptime: TimeInterval
    }

    private struct Mutation: Equatable {
        let pasteboardName: String
        let changeCount: Int
    }

    private let capacity: Int
    private let pendingRestorationLifetime: TimeInterval
    private let coordinatorID = UUID()
    private var mutations: [Mutation] = []
    private var nextTransactionGeneration: UInt64 = 0
    private var activeTransactionGenerations: [String: Set<UInt64>] = [:]
    private var pendingRestorations: [String: PendingRestoration] = [:]

    init(
        capacity: Int = 64,
        pendingRestorationLifetime: TimeInterval = 30
    ) {
        self.capacity = max(1, capacity)
        self.pendingRestorationLifetime = max(0.01, pendingRestorationLifetime)
    }

    func register(
        _ changeCount: Int,
        for pasteboardName: NSPasteboard.Name = .general
    ) {
        let mutation = Mutation(
            pasteboardName: pasteboardName.rawValue,
            changeCount: changeCount
        )
        mutations.removeAll { $0 == mutation }
        mutations.append(mutation)
        if mutations.count > capacity {
            mutations.removeFirst(mutations.count - capacity)
        }
    }

    func contains(
        _ changeCount: Int,
        for pasteboardName: NSPasteboard.Name = .general
    ) -> Bool {
        mutations.contains(
            Mutation(
                pasteboardName: pasteboardName.rawValue,
                changeCount: changeCount
            )
        )
    }

    private func begin(
        for pasteboardName: NSPasteboard.Name = .general
    ) -> Transaction {
        nextTransactionGeneration &+= 1
        let name = pasteboardName.rawValue
        activeTransactionGenerations[name, default: []].insert(
            nextTransactionGeneration
        )
        return Transaction(
            coordinatorID: coordinatorID,
            pasteboardName: name,
            generation: nextTransactionGeneration
        )
    }

    func beginIfAvailable(
        for pasteboardName: NSPasteboard.Name = .general
    ) -> Transaction? {
        removeStalePendingRestoration(for: pasteboardName)
        guard !isActive(for: pasteboardName),
              pendingRestorations[pasteboardName.rawValue] == nil else { return nil }
        return begin(for: pasteboardName)
    }

    func acquire(
        for pasteboardName: NSPasteboard.Name = .general,
        maximumAttempts: Int = 100,
        retryDelay: Duration = .milliseconds(10),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        }
    ) async throws -> Transaction? {
        let attemptLimit = max(1, maximumAttempts)
        for attempt in 1...attemptLimit {
            try Task.checkCancellation()
            if let transaction = beginIfAvailable(for: pasteboardName) {
                return transaction
            }
            if attempt < attemptLimit {
                try await sleep(retryDelay)
            }
        }
        return nil
    }

    func suspend(
        _ transaction: Transaction,
        expectedChangeCount: Int
    ) -> PendingRestoration? {
        guard transaction.coordinatorID == coordinatorID,
              activeTransactionGenerations[transaction.pasteboardName]?.contains(
                transaction.generation
              ) == true else {
            return nil
        }
        removeActiveTransaction(transaction)
        let pending = PendingRestoration(
            coordinatorID: coordinatorID,
            pasteboardName: transaction.pasteboardName,
            generation: transaction.generation,
            expectedChangeCount: expectedChangeCount,
            expiresAtUptime: ProcessInfo.processInfo.systemUptime
                + pendingRestorationLifetime
        )
        pendingRestorations[transaction.pasteboardName] = pending
        return pending
    }

    func resume(_ pending: PendingRestoration) -> Transaction? {
        let pasteboardName = NSPasteboard.Name(pending.pasteboardName)
        removeStalePendingRestoration(for: pasteboardName)
        guard pending.coordinatorID == coordinatorID,
              pendingRestorations[pending.pasteboardName] == pending,
              activeTransactionGenerations[pending.pasteboardName]?.isEmpty ?? true,
              NSPasteboard(name: pasteboardName).changeCount
                == pending.expectedChangeCount else {
            return nil
        }
        pendingRestorations.removeValue(forKey: pending.pasteboardName)
        activeTransactionGenerations[pending.pasteboardName, default: []].insert(
            pending.generation
        )
        return Transaction(
            coordinatorID: coordinatorID,
            pasteboardName: pending.pasteboardName,
            generation: pending.generation
        )
    }

    func abandon(_ pending: PendingRestoration) {
        guard pending.coordinatorID == coordinatorID,
              pendingRestorations[pending.pasteboardName] == pending else { return }
        pendingRestorations.removeValue(forKey: pending.pasteboardName)
    }

    func contains(_ pending: PendingRestoration) -> Bool {
        let pasteboardName = NSPasteboard.Name(pending.pasteboardName)
        removeStalePendingRestoration(for: pasteboardName)
        return pending.coordinatorID == coordinatorID
            && pendingRestorations[pending.pasteboardName] == pending
    }

    func end(
        _ transaction: Transaction,
        finalOwnedChangeCount: Int? = nil
    ) {
        guard transaction.coordinatorID == coordinatorID,
              activeTransactionGenerations[transaction.pasteboardName]?.contains(
                transaction.generation
              ) == true else {
            return
        }
        if let finalOwnedChangeCount {
            register(
                finalOwnedChangeCount,
                for: NSPasteboard.Name(transaction.pasteboardName)
            )
        }
        removeActiveTransaction(transaction)
    }

    func isActive(
        for pasteboardName: NSPasteboard.Name = .general
    ) -> Bool {
        activeTransactionGenerations[pasteboardName.rawValue]?.isEmpty == false
    }

    func hasPendingRestoration(
        for pasteboardName: NSPasteboard.Name = .general
    ) -> Bool {
        removeStalePendingRestoration(for: pasteboardName)
        return pendingRestorations[pasteboardName.rawValue] != nil
    }

    private func removeActiveTransaction(_ transaction: Transaction) {
        activeTransactionGenerations[transaction.pasteboardName]?.remove(
            transaction.generation
        )
        if activeTransactionGenerations[transaction.pasteboardName]?.isEmpty == true {
            activeTransactionGenerations.removeValue(
                forKey: transaction.pasteboardName
            )
        }
    }

    private func removeStalePendingRestoration(
        for pasteboardName: NSPasteboard.Name
    ) {
        guard let pending = pendingRestorations[pasteboardName.rawValue],
              NSPasteboard(name: pasteboardName).changeCount != pending.expectedChangeCount
                || ProcessInfo.processInfo.systemUptime >= pending.expiresAtUptime else {
            return
        }
        pendingRestorations.removeValue(forKey: pasteboardName.rawValue)
    }
}
