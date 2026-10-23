import AppKit
import ApplicationServices
import Foundation

nonisolated struct DictateClipboardSnapshot: Codable, Sendable, Equatable {
    let items: [DictateClipboardItem]
}

nonisolated struct DictateClipboardItem: Codable, Sendable, Equatable {
    let flavors: [DictateClipboardFlavor]
}

nonisolated struct DictateClipboardFlavor: Codable, Sendable, Equatable {
    let typeName: String
    let data: Data
    let flags: UInt32
}

nonisolated enum DictateClipboardRestoreResult: Codable, Sendable, Equatable {
    case restored(changeCount: Int)
    case skippedBecauseClipboardChanged
}

nonisolated protocol DictateClipboardSnapshotWorking: Sendable {
    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot
    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult
}

nonisolated func restoreClipboardWithPreMutationRetries(
    worker: any DictateClipboardSnapshotWorking,
    _ snapshot: DictateClipboardSnapshot,
    expectedChangeCount: Int,
    maximumAttempts: Int = 3
) async throws -> DictateClipboardRestoreResult {
    let attemptLimit = max(1, maximumAttempts)
    for attempt in 1...attemptLimit {
        do {
            return try await worker.restore(
                snapshot,
                ifCurrentChangeCount: expectedChangeCount
            )
        } catch let error as DictateTextInserterError
            where attempt < attemptLimit
                && error.isConfirmedPreMutationFailure
        {
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    throw DictateTextInserterError.clipboardRestoreFailed
}

nonisolated enum DictateClipboardFlavorPolicy {
    static let systemTranslatedMask: UInt32 = 1 << 8
    private static let settableMask: UInt32 = 0x0f

    static func shouldPreserve(
        flags: UInt32,
        itemHasAuthoritativeFlavor: Bool
    ) -> Bool {
        !itemHasAuthoritativeFlavor || flags & systemTranslatedMask == 0
    }

    static func settableFlags(from flags: UInt32) -> UInt32 {
        flags & settableMask
    }

    static func shouldCaptureMaterializedFlavor(
        status: OSStatus,
        dataIsAvailable: Bool
    ) throws -> Bool {
        // Finder can advertise public.file-url even when no such data exists.
        // Preserve the item's readable formats; validateCapturedItem below
        // still refuses to replace an item whose contents are all unavailable.
        if status == OSStatus(badPasteboardFlavorErr), !dataIsAvailable {
            return false
        }
        guard status == noErr, dataIsAvailable else {
            throw DictateTextInserterError.clipboardReadFailed
        }
        return true
    }

    static func validateCapturedItem(
        advertisedPreservableFlavorCount: Int,
        capturedFlavorCount: Int
    ) throws {
        guard advertisedPreservableFlavorCount == 0 || capturedFlavorCount > 0 else {
            throw DictateTextInserterError.clipboardReadFailed
        }
    }
}

nonisolated enum DictateClipboardSnapshotLimit {
    static let itemCount = 64
    static let flavorCount = 256
    static let typeNameBytes = 4 * 1_024
    static let flavorBytes = 32 * 1_024 * 1_024
    static let totalBytes = 32 * 1_024 * 1_024
}

@MainActor
final class DictateInProcessPasteboardSnapshotWorker: DictateClipboardSnapshotWorking {
    private let manager: DictateInProcessPasteboardManager

    init(pasteboardName: String) {
        manager = DictateInProcessPasteboardManager(pasteboardName: pasteboardName)
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        try await manager.capture(expectedChangeCount: expectedChangeCount)
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        try await manager.restore(
            snapshot,
            ifCurrentChangeCount: expectedChangeCount
        )
    }
}

@MainActor
final class DictateInProcessPasteboardManager {
    private static let duplicateFlavorStatus = OSStatus(duplicatePasteboardFlavorErr)
    private static let clientIsOwnerMask: UInt32 = 1 << 1

    private let pasteboardName: String
    private let cocoaPasteboard: NSPasteboard
    private var managerPasteboard: Pasteboard?

    init(pasteboardName: String) {
        self.pasteboardName = pasteboardName
        cocoaPasteboard = NSPasteboard(name: NSPasteboard.Name(pasteboardName))
    }

    func capture(expectedChangeCount: Int) throws -> DictateClipboardSnapshot {
        let pasteboard = try managerReference(for: .clipboardReadFailed)
        _ = PasteboardSynchronize(pasteboard)
        guard cocoaPasteboard.changeCount == expectedChangeCount else {
            throw DictateTextInserterError.clipboardChangedDuringCapture
        }

        var itemCount = 0
        try check(
            PasteboardGetItemCount(pasteboard, &itemCount),
            error: .clipboardReadFailed
        )
        guard itemCount >= 0,
              itemCount <= DictateClipboardSnapshotLimit.itemCount else {
            throw DictateTextInserterError.clipboardTooLarge
        }

        var totalFlavorCount = 0
        var totalByteCount = 0
        var capturedItems: [DictateClipboardItem] = []
        capturedItems.reserveCapacity(itemCount)

        for zeroBasedIndex in 0..<itemCount {
            try Task.checkCancellation()
            let index = zeroBasedIndex + 1
            var itemIdentifier: UnsafeMutableRawPointer?
            try check(
                PasteboardGetItemIdentifier(
                    pasteboard,
                    index,
                    &itemIdentifier
                ),
                error: .clipboardReadFailed
            )
            guard let itemIdentifier else {
                throw DictateTextInserterError.clipboardReadFailed
            }

            var flavorArray: CFArray?
            try check(
                PasteboardCopyItemFlavors(
                    pasteboard,
                    itemIdentifier,
                    &flavorArray
                ),
                error: .clipboardReadFailed
            )
            guard let flavorArray else {
                throw DictateTextInserterError.clipboardReadFailed
            }

            let flavorCount = CFArrayGetCount(flavorArray)
            guard flavorCount >= 0,
                  flavorCount <= DictateClipboardSnapshotLimit.flavorCount - totalFlavorCount else {
                throw DictateTextInserterError.clipboardTooLarge
            }
            totalFlavorCount += flavorCount

            var flavorsWithFlags: [(String, UInt32)] = []
            flavorsWithFlags.reserveCapacity(flavorCount)
            for flavorIndex in 0..<flavorCount {
                try Task.checkCancellation()
                guard let value = CFArrayGetValueAtIndex(flavorArray, flavorIndex) else {
                    throw DictateTextInserterError.clipboardReadFailed
                }
                let flavorType = unsafeBitCast(value, to: CFString.self)
                let typeName = try boundedTypeName(flavorType)
                var flags = PasteboardFlavorFlags(rawValue: 0)
                try check(
                    PasteboardGetItemFlavorFlags(
                        pasteboard,
                        itemIdentifier,
                        flavorType,
                        &flags
                    ),
                    error: .clipboardReadFailed
                )
                flavorsWithFlags.append((typeName, flags.rawValue))
            }

            let hasAuthoritativeFlavor = flavorsWithFlags.contains {
                $0.1 & DictateClipboardFlavorPolicy.systemTranslatedMask == 0
            }
            var capturedFlavors: [DictateClipboardFlavor] = []
            capturedFlavors.reserveCapacity(flavorsWithFlags.count)

            for (typeName, flags) in flavorsWithFlags where DictateClipboardFlavorPolicy.shouldPreserve(
                flags: flags,
                itemHasAuthoritativeFlavor: hasAuthoritativeFlavor
            ) {
                try Task.checkCancellation()
                let flavorType = typeName as CFString
                var flavorData: CFData?
                let status = PasteboardCopyItemFlavorData(
                    pasteboard,
                    itemIdentifier,
                    flavorType,
                    &flavorData
                )
                guard try DictateClipboardFlavorPolicy.shouldCaptureMaterializedFlavor(
                    status: status,
                    dataIsAvailable: flavorData != nil
                ) else { continue }
                guard let flavorData else {
                    throw DictateTextInserterError.clipboardReadFailed
                }

                let length = CFDataGetLength(flavorData)
                guard length >= 0,
                      length <= DictateClipboardSnapshotLimit.flavorBytes,
                      length <= DictateClipboardSnapshotLimit.totalBytes - totalByteCount else {
                    throw DictateTextInserterError.clipboardTooLarge
                }
                let data: Data
                if length == 0 {
                    data = Data()
                } else {
                    guard let bytes = CFDataGetBytePtr(flavorData) else {
                        throw DictateTextInserterError.clipboardReadFailed
                    }
                    data = Data(bytes: bytes, count: length)
                }
                totalByteCount += length
                capturedFlavors.append(
                    DictateClipboardFlavor(
                        typeName: typeName,
                        data: data,
                        flags: DictateClipboardFlavorPolicy.settableFlags(from: flags)
                    )
                )
            }
            let advertisedPreservableFlavorCount = flavorsWithFlags.lazy.filter {
                DictateClipboardFlavorPolicy.shouldPreserve(
                    flags: $0.1,
                    itemHasAuthoritativeFlavor: hasAuthoritativeFlavor
                )
            }.count
            try DictateClipboardFlavorPolicy.validateCapturedItem(
                advertisedPreservableFlavorCount: advertisedPreservableFlavorCount,
                capturedFlavorCount: capturedFlavors.count
            )
            capturedItems.append(DictateClipboardItem(flavors: capturedFlavors))
        }

        guard cocoaPasteboard.changeCount == expectedChangeCount else {
            throw DictateTextInserterError.clipboardChangedDuringCapture
        }
        return DictateClipboardSnapshot(items: capturedItems)
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int,
        willMutate: () throws -> Void = {}
    ) throws -> DictateClipboardRestoreResult {
        try validate(snapshot)
        let pasteboard = try managerReference(for: .clipboardRestoreFailed)
        _ = PasteboardSynchronize(pasteboard)
        guard cocoaPasteboard.changeCount == expectedChangeCount else {
            return .skippedBecauseClipboardChanged
        }

        try willMutate()
        _ = PasteboardSynchronize(pasteboard)
        guard cocoaPasteboard.changeCount == expectedChangeCount else {
            return .skippedBecauseClipboardChanged
        }
        try check(
            PasteboardClear(pasteboard),
            error: .clipboardRestoreFailed
        )

        for (itemIndex, item) in snapshot.items.enumerated() {
            try Task.checkCancellation()
            guard let itemIdentifier = UnsafeMutableRawPointer(
                bitPattern: itemIndex + 1
            ) else {
                throw DictateTextInserterError.clipboardRestoreFailed
            }
            for flavor in item.flavors {
                try Task.checkCancellation()
                let status = PasteboardPutItemFlavor(
                    pasteboard,
                    itemIdentifier,
                    flavor.typeName as CFString,
                    flavor.data as CFData,
                    PasteboardFlavorFlags(rawValue: flavor.flags)
                )
                if status == Self.duplicateFlavorStatus {
                    continue
                }
                try check(status, error: .clipboardRestoreFailed)
            }
        }

        let ownership = PasteboardSynchronize(pasteboard)
        let restoredChangeCount = expectedChangeCount &+ 1
        guard ownership.rawValue & Self.clientIsOwnerMask != 0,
              observedChangeCount(after: expectedChangeCount) == restoredChangeCount else {
            throw DictateTextInserterError.clipboardRestoreFailed
        }
        return .restored(changeCount: restoredChangeCount)
    }

    private func managerReference(
        for error: DictateTextInserterError
    ) throws -> Pasteboard {
        if let managerPasteboard {
            return managerPasteboard
        }
        var pasteboard: Pasteboard?
        try check(
            PasteboardCreate(pasteboardName as CFString, &pasteboard),
            error: error
        )
        guard let pasteboard else { throw error }
        managerPasteboard = pasteboard
        return pasteboard
    }

    private func boundedTypeName(_ value: CFString) throws -> String {
        let length = CFStringGetLength(value)
        let maximumBytes = CFStringGetMaximumSizeForEncoding(
            length,
            CFStringBuiltInEncodings.UTF8.rawValue
        )
        guard length >= 0,
              maximumBytes >= 0,
              maximumBytes <= DictateClipboardSnapshotLimit.typeNameBytes else {
            throw DictateTextInserterError.clipboardTooLarge
        }
        return value as String
    }

    private func check(
        _ status: OSStatus,
        error: DictateTextInserterError
    ) throws {
        guard status == noErr else { throw error }
    }

    private func observedChangeCount(after previousChangeCount: Int) -> Int {
        for _ in 0..<20 {
            let changeCount = cocoaPasteboard.changeCount
            if changeCount != previousChangeCount {
                return changeCount
            }
            Thread.sleep(forTimeInterval: 0.000_5)
        }
        return cocoaPasteboard.changeCount
    }

    private func validate(_ snapshot: DictateClipboardSnapshot) throws {
        guard snapshot.items.count <= DictateClipboardSnapshotLimit.itemCount else {
            throw DictateTextInserterError.clipboardTooLarge
        }
        var flavorCount = 0
        var byteCount = 0
        for item in snapshot.items {
            try Task.checkCancellation()
            guard item.flavors.count <= DictateClipboardSnapshotLimit.flavorCount - flavorCount else {
                throw DictateTextInserterError.clipboardTooLarge
            }
            flavorCount += item.flavors.count
            for flavor in item.flavors {
                try Task.checkCancellation()
                guard flavor.typeName.utf8.count <= DictateClipboardSnapshotLimit.typeNameBytes,
                      flavor.data.count <= DictateClipboardSnapshotLimit.flavorBytes,
                      flavor.data.count <= DictateClipboardSnapshotLimit.totalBytes - byteCount,
                      flavor.flags == DictateClipboardFlavorPolicy.settableFlags(from: flavor.flags) else {
                    throw DictateTextInserterError.clipboardTooLarge
                }
                byteCount += flavor.data.count
            }
        }
    }
}

nonisolated struct DictateTranscriptWriteFailure: Error, Sendable {
    let ownedChangeCount: Int
}

@MainActor
func writeTranscript(_ text: String, to pasteboard: NSPasteboard) throws -> Int {
    let ownedChangeCount = pasteboard.clearContents()
    guard pasteboard.changeCount == ownedChangeCount,
          pasteboard.setString(text, forType: .string),
          pasteboard.changeCount == ownedChangeCount,
          pasteboard.string(forType: .string) == text,
          let items = pasteboard.pasteboardItems,
          items.count == 1,
          items[0].types == [.string],
          pasteboard.changeCount == ownedChangeCount else {
        throw DictateTranscriptWriteFailure(ownedChangeCount: ownedChangeCount)
    }
    return ownedChangeCount
}
