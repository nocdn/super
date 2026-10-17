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
    var tolerance: MeasurementTolerance
    /// Frozen (⌥-click on its pill): it keeps its dimensions while what's
    /// under it changes, rather than following it live.
    var isFrozen = false
    /// Re-detect from here: the original click, which a live single-axis
    /// measurement moves to the middle of what it measures (see
    /// `centeredOnSpan`) so it follows a gap as the gap changes.
    private(set) var detectionOrigin: CGPoint
    /// Keep the control under the pointer while its measured bounds change.
    let pillOrigin: CGPoint

    init(
        id: UUID = UUID(),
        kind: Kind,
        label: String,
        tolerance: MeasurementTolerance = .defaultLevel,
        detectionOrigin: CGPoint? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.tolerance = tolerance
        let anchor: CGPoint
        switch kind {
        case .horizontal(let y, let x1, let x2, _):
            anchor = CGPoint(x: (x1 + x2) / 2, y: y)
            pillOrigin = CGPoint(x: anchor.x, y: y + 8)
        case .vertical(let x, let y1, let y2, _):
            anchor = CGPoint(x: x, y: (y1 + y2) / 2)
            pillOrigin = CGPoint(x: x + 10, y: anchor.y)
        case .box(let bounds):
            anchor = CGPoint(x: bounds.rect.midX, y: bounds.rect.midY)
            pillOrigin = CGPoint(x: anchor.x + 14, y: anchor.y + 14)
        case .pinnedSnap(let cursor, _, _):
            anchor = cursor
            pillOrigin = CGPoint(x: cursor.x + 14, y: cursor.y + 14)
        }
        self.detectionOrigin = detectionOrigin ?? anchor
    }

    static func pinned(
        from frame: OverlayFrame,
        visibleAxes: MeasurementRayAxes,
        tolerance: MeasurementTolerance = .defaultLevel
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
                label: "\(bounds.pixelWidth) px",
                tolerance: tolerance,
                detectionOrigin: frame.cursorGlobal
            )
        case .vertical:
            return HeldMeasurement(
                kind: .vertical(
                    x: frame.cursorGlobal.x,
                    y1: bounds.rect.minY,
                    y2: bounds.rect.maxY,
                    drawsCaps: frame.includesRayCaps
                ),
                label: "\(bounds.pixelHeight) px",
                tolerance: tolerance,
                detectionOrigin: frame.cursorGlobal
            )
        default:
            return HeldMeasurement(
                kind: .pinnedSnap(
                    cursor: frame.cursorGlobal,
                    bounds: bounds,
                    drawsRayCaps: frame.includesRayCaps
                ),
                label: bounds.dimensionString,
                tolerance: tolerance,
                detectionOrigin: frame.cursorGlobal
            )
        }
    }

    nonisolated var drawsRayCaps: Bool {
        switch kind {
        case .horizontal(_, _, _, let caps), .vertical(_, _, _, let caps): return caps
        case .pinnedSnap(_, _, let caps): return caps
        case .box: return true
        }
    }

    mutating func toggleRayCaps() {
        switch kind {
        case .horizontal(let y, let x1, let x2, let caps):
            kind = .horizontal(y: y, x1: x1, x2: x2, drawsCaps: !caps)
        case .vertical(let x, let y1, let y2, let caps):
            kind = .vertical(x: x, y1: y1, y2: y2, drawsCaps: !caps)
        case .pinnedSnap(let cursor, let bounds, let caps):
            kind = .pinnedSnap(cursor: cursor, bounds: bounds, drawsRayCaps: !caps)
        case .box(let bounds):
            kind = .pinnedSnap(cursor: detectionOrigin, bounds: bounds, drawsRayCaps: false)
        }
    }

    /// Live measurements follow what's under them, save the old held boxes
    /// (which measure differently) and frozen ones.
    nonisolated var followsScreen: Bool {
        if case .box = kind { return false }
        return !isFrozen
    }

    /// A single-axis measurement measures from the middle of its span from
    /// now on, so a gap that narrows keeps its point inside it. A cross
    /// keeps where it was clicked: moving it would move its other line.
    func centeredOnSpan() -> Self {
        var result = self
        switch kind {
        case .horizontal(_, let x1, let x2, _):
            result.detectionOrigin.x = (x1 + x2) / 2
        case .vertical(_, let y1, let y2, _):
            result.detectionOrigin.y = (y1 + y2) / 2
        case .box, .pinnedSnap:
            break
        }
        return result
    }

    func remeasured(with frame: OverlayFrame) -> Self? {
        guard let bounds = frame.bounds else { return nil }
        var result = self
        switch kind {
        case .horizontal:
            result.kind = .horizontal(
                y: detectionOrigin.y, x1: bounds.rect.minX, x2: bounds.rect.maxX,
                drawsCaps: drawsRayCaps
            )
            result.label = "\(bounds.pixelWidth) px"
        case .vertical:
            result.kind = .vertical(
                x: detectionOrigin.x, y1: bounds.rect.minY, y2: bounds.rect.maxY,
                drawsCaps: drawsRayCaps
            )
            result.label = "\(bounds.pixelHeight) px"
        case .box, .pinnedSnap:
            result.kind = .pinnedSnap(cursor: detectionOrigin, bounds: bounds, drawsRayCaps: drawsRayCaps)
            result.label = bounds.dimensionString
        }
        return result
    }
}

/// An Option press belongs to the pill hovered at key-down until key-up.
/// A tap toggles that pill's caps as Option is let go, unless a pill was
/// ⌥-clicked (frozen) meanwhile: then the press was for the click.
nonisolated struct HeldMeasurementOptionKeyState {
    private var isPressed = false
    private var pressedMeasurementID: UUID?
    private(set) var targetsHeldMeasurement = false

    /// Returns the pill whose caps toggle now, if any.
    mutating func update(isPressed: Bool, hoveredMeasurementID: UUID?) -> UUID? {
        defer { self.isPressed = isPressed }
        if isPressed, !self.isPressed {
            pressedMeasurementID = hoveredMeasurementID
            targetsHeldMeasurement = hoveredMeasurementID != nil
            return nil
        }
        guard !isPressed, self.isPressed else { return nil }
        targetsHeldMeasurement = false
        defer { pressedMeasurementID = nil }
        return pressedMeasurementID
    }

    /// A pill was ⌥-clicked: letting go of Option leaves the caps alone.
    mutating func optionClickDidHappen() {
        pressedMeasurementID = nil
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
