//
//  HeldMeasurementSnapshot.swift
//  snap
//
//  Lock-protected copy of the persistent measurements and their cross-display
//  setting. The recorder's writer queue reads this to burn measurements into
//  video frames without hopping to the main actor; AppState / AppSettings push
//  updates on every change.
//

import Foundation

nonisolated final class HeldMeasurementSnapshot: @unchecked Sendable {
    static let shared = HeldMeasurementSnapshot()

    private let lock = NSLock()
    private var storedMeasurements: [HeldMeasurement] = []
    private var storedAllowAcrossDisplays = false

    private init() {}

    var current: (measurements: [HeldMeasurement], allowAcrossDisplays: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (storedMeasurements, storedAllowAcrossDisplays)
    }

    func update(measurements: [HeldMeasurement], allowAcrossDisplays: Bool) {
        lock.lock()
        storedMeasurements = measurements
        storedAllowAcrossDisplays = allowAcrossDisplays
        lock.unlock()
    }

    /// Re-reads the live main-actor state. Called from the didSet observers of
    /// both sources so the snapshot can never drift from what is on screen.
    @MainActor
    func updateFromCurrentState() {
        update(
            measurements: AppState.shared.heldMeasurements,
            allowAcrossDisplays: AppSettings.shared.allowMeasurementsAcrossDisplays
        )
    }
}
