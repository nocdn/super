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
        case horizontal(y: CGFloat, x1: CGFloat, x2: CGFloat)
        case vertical(x: CGFloat, y1: CGFloat, y2: CGFloat)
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
