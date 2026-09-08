//
//  HeldMeasurementSnapshot.swift
//  snap
//
//  Lock-protected copy of the persistent measurement chrome and its
//  cross-display setting. The recorder's writer queue reads this to burn
//  guides and measurements into video frames without hopping to the main
//  actor; AppState / AppSettings push updates on every change.
//

import Foundation

nonisolated final class HeldMeasurementSnapshot: @unchecked Sendable {
    static let shared = HeldMeasurementSnapshot()

    private let lock = NSLock()
    private var storedGuides: [Guide] = []
    private var storedMeasurements: [HeldMeasurement] = []
    private var storedAllowAcrossDisplays = false

    private init() {}

    var current: (
        guides: [Guide],
        measurements: [HeldMeasurement],
        allowAcrossDisplays: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (storedGuides, storedMeasurements, storedAllowAcrossDisplays)
    }

    func update(
        guides: [Guide],
        measurements: [HeldMeasurement],
        allowAcrossDisplays: Bool
    ) {
        lock.lock()
        storedGuides = guides
        storedMeasurements = measurements
        storedAllowAcrossDisplays = allowAcrossDisplays
        lock.unlock()
    }

    /// Re-reads the live main-actor state. Called from the didSet observers of
    /// both sources so the snapshot can never drift from what is on screen.
    @MainActor
    func updateFromCurrentState() {
        update(
            guides: AppState.shared.guides,
            measurements: AppState.shared.heldMeasurements,
            allowAcrossDisplays: AppSettings.shared.allowMeasurementsAcrossDisplays
        )
    }
}
