//
//  Measurement.swift
//  snap
//
//  Live measurement results produced by the edge detector.
//

import CoreGraphics
import Foundation

/// Shared geometry for live snap rays. Detection uses the same cap span that
/// the overlay renders so the visible endpoint cannot extend through content.
nonisolated enum MeasurementRayStyle {
    static let lineWidth: CGFloat = 2.5
    static let capHalfLength: CGFloat = 7
}

/// Rays currently visible while the user holds an axis key.
nonisolated struct MeasurementRayAxes: OptionSet, Equatable, Sendable {
    let rawValue: Int

    static let horizontal = Self(rawValue: 1 << 0)
    static let vertical = Self(rawValue: 1 << 1)
    static let both: Self = [.horizontal, .vertical]

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    init(xKeyHeld: Bool, yKeyHeld: Bool) {
        switch (xKeyHeld, yKeyHeld) {
        case (true, false): self = .horizontal
        case (false, true): self = .vertical
        default: self = .both
        }
    }

    func dimensionLabel(width: Int, height: Int) -> String {
        switch self {
        case .horizontal: return "\(width) px"
        case .vertical: return "\(height) px"
        default: return "\(width) × \(height)"
        }
    }
}

nonisolated enum MeasurementSessionPolicy {
    static func shouldHandleManualRefresh(isLiveMeasurementActive: Bool) -> Bool {
        isLiveMeasurementActive
    }

    static func shouldStopAfterEdit(
        isLiveMeasurementActive: Bool,
        isRestoredSelectionMode: Bool,
        isEscapeTransitioning: Bool,
        hasHeldMeasurements: Bool,
        hasGuides: Bool,
        hasRetiringHeldMeasurements: Bool
    ) -> Bool {
        !isLiveMeasurementActive
            && !isRestoredSelectionMode
            && !isEscapeTransitioning
            && !hasHeldMeasurements
            && !hasGuides
            && !hasRetiringHeldMeasurements
    }
}

/// Axis-aligned bounds found by scanning contrast edges from the cursor.
struct MeasurementBounds: Equatable, Sendable {
    /// Global screen coordinates (points).
    var rect: CGRect
    /// Pixel dimensions at the display scale used for capture.
    var pixelWidth: Int
    var pixelHeight: Int

    var dimensionString: String {
        "\(pixelWidth) × \(pixelHeight)"
    }

    var copyString: String {
        "\(pixelWidth) x \(pixelHeight)"
    }

    static let empty = MeasurementBounds(rect: .zero, pixelWidth: 0, pixelHeight: 0)
}

/// A held (locked) distance measurement that stays on screen.
struct HeldMeasurement: Identifiable, Equatable, Sendable {
    let id: UUID
    enum Kind: Equatable, Sendable {
        case horizontal(y: CGFloat, x1: CGFloat, x2: CGFloat, drawsCaps: Bool)
        case vertical(x: CGFloat, y1: CGFloat, y2: CGFloat, drawsCaps: Bool)
        case box(MeasurementBounds)
        /// A live snap measurement frozen at the cursor intersection where
        /// the user clicked.
        case pinnedSnap(cursor: CGPoint, bounds: MeasurementBounds, drawsRayCaps: Bool)
    }
    var kind: Kind
    var label: String

    init(id: UUID = UUID(), kind: Kind, label: String) {
        self.id = id
        self.kind = kind
        self.label = label
    }

    static func pinned(
        from frame: OverlayFrame,
        visibleAxes: MeasurementRayAxes
    ) -> HeldMeasurement? {
        guard let bounds = frame.bounds else { return nil }
        switch visibleAxes {
        case .horizontal:
            return HeldMeasurement(
                kind: .horizontal(
                    y: frame.cursorGlobal.y,
                    x1: bounds.rect.minX,
                    x2: bounds.rect.maxX,
                    drawsCaps: frame.includesRayCaps
                ),
                label: "\(bounds.pixelWidth) px"
            )
        case .vertical:
            return HeldMeasurement(
                kind: .vertical(
                    x: frame.cursorGlobal.x,
                    y1: bounds.rect.minY,
                    y2: bounds.rect.maxY,
                    drawsCaps: frame.includesRayCaps
                ),
                label: "\(bounds.pixelHeight) px"
            )
        default:
            return HeldMeasurement(
                kind: .pinnedSnap(
                    cursor: frame.cursorGlobal,
                    bounds: bounds,
                    drawsRayCaps: frame.includesRayCaps
                ),
                label: bounds.dimensionString
            )
        }
    }
}

/// Snapshot of everything the overlay should draw for one frame.
struct OverlayFrame: Equatable, Sendable {
    var cursorGlobal: CGPoint
    var bounds: MeasurementBounds?
    /// Distances from cursor to nearest guides / edges, for relational labels.
    var leftDistance: Int?
    var rightDistance: Int?
    var topDistance: Int?
    var bottomDistance: Int?
    /// Optional object bounding box (flood-fill / precision selection).
    var objectBox: MeasurementBounds?
    /// Scale factor of the active display (for label sizing).
    var displayScale: CGFloat
    /// Whether these bounds were measured using the perpendicular T-cap span.
    /// This prevents caps from appearing on a stale thin-ray result while
    /// Option is being released.
    var includesRayCaps: Bool = true
}
