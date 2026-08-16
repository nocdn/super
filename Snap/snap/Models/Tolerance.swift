//
//  Tolerance.swift
//  snap
//
//  Edge-sensitivity for live measuring and selection wrapping.
//  Discrete levels map to the three settings thresholds; continuous
//  mode scrubs a single 1…100 value while measure mode is active.
//

import Foundation

nonisolated enum MeasurementTolerance: Equatable, Sendable {
    case lenient
    case medium
    case strict
    /// Live scrub value while “Scroll to scrub tolerances” is enabled.
    case continuous(Int)

    static let defaultLevel: Self = .medium
    static let continuousRange = 1...100
    static let continuousDefault = 18

    private static let discreteLevels: [Self] = [.lenient, .medium, .strict]

    var edgeThreshold: Float {
        switch self {
        case .lenient:
            return Self.storedThreshold(
                key: SnapPreferenceKey.lenientTolerance,
                fallback: 12
            )
        case .medium:
            return Self.storedThreshold(
                key: SnapPreferenceKey.mediumTolerance,
                fallback: 18
            )
        case .strict:
            return Self.storedThreshold(
                key: SnapPreferenceKey.strictTolerance,
                fallback: 26
            )
        case .continuous(let value):
            return Float(Self.normalizedContinuous(value))
        }
    }

    var displayName: String {
        switch self {
        case .lenient: return "Lenient"
        case .medium: return "Medium"
        case .strict: return "Strict"
        case .continuous(let value): return "\(Self.normalizedContinuous(value))"
        }
    }

    var isContinuous: Bool {
        if case .continuous = self { return true }
        return false
    }

    /// Scrub display value when continuous; otherwise `nil`.
    var continuousValue: Int? {
        if case .continuous(let value) = self {
            return Self.normalizedContinuous(value)
        }
        return nil
    }

    func stepped(by offset: Int) -> Self {
        switch self {
        case .continuous(let value):
            let next = Self.normalizedContinuous(value + offset)
            return .continuous(next)
        case .lenient, .medium, .strict:
            guard let index = Self.discreteLevels.firstIndex(of: self) else { return self }
            let nextIndex = min(
                Self.discreteLevels.count - 1,
                max(0, index + offset)
            )
            return Self.discreteLevels[nextIndex]
        }
    }

    /// Continuous scrub value clamped to `continuousRange`.
    static func scrubbing(_ value: Int) -> Self {
        .continuous(normalizedContinuous(value))
    }

    static func normalizedContinuous(_ value: Int) -> Int {
        min(continuousRange.upperBound, max(continuousRange.lowerBound, value))
    }

    private static func storedThreshold(key: String, fallback: Float) -> Float {
        guard let stored = UserDefaults.standard.object(forKey: key) as? NSNumber else {
            return fallback
        }
        return Float(min(441, max(0, stored.intValue)))
    }
}
