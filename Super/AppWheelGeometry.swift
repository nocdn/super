import CoreGraphics
import Foundation

/// The wheel's shape for a given number of apps. Proportions are measured from the design
/// reference. All coordinates are relative to the wheel's centre, with y pointing up.
nonisolated struct AppWheelGeometry {
    let count: Int
    let radius: CGFloat
    /// Where wedge 0 is centred, in radians counter-clockwise from 3 o'clock. The rest follow
    /// clockwise.
    let firstWedgeAngle: CGFloat

    /// Width of the ring around the wedges, on both the rim and the hub side.
    private let ringWidth: CGFloat = 9
    /// Width of the gaps between neighbouring wedges.
    private var gap: CGFloat { Self.wedgeGap }
    private static let wedgeGap: CGFloat = 7

    private static let baseRadius: CGFloat = 170
    private static let holeRatio: CGFloat = 0.337
    private static let outerCornerRatio: CGFloat = 0.12
    private static let innerCornerRatio: CGFloat = 0.065
    private static let maxIconSize: CGFloat = 56
    private static let minIconSize: CGFloat = 40
    private static let iconFill: CGFloat = 0.78
    /// How far along the wedge the icon's centre sits, from its inner edge (0) to its outer edge (1).
    private static let iconDepth: CGFloat = 0.555

    /// The wheel stays at its base size until wedges get too narrow for a legible icon, then
    /// grows, up to `maxRadius` (which keeps it on screen).
    init(count: Int, maxRadius: CGFloat, firstWedgeAngle: CGFloat = .pi / 2) {
        let halfAngleSine = count > 1 ? sin(.pi / CGFloat(count)) : 1
        let midRatio = (Self.holeRatio + 1) / 2
        let radiusForMinIcon = (Self.minIconSize / Self.iconFill + Self.wedgeGap) / (2 * midRatio * halfAngleSine)
        self.init(count: count, radius: min(max(Self.baseRadius, radiusForMinIcon), maxRadius), firstWedgeAngle: firstWedgeAngle)
    }

    /// A wheel of exactly `radius`, so that a second set of wedges can replace the first in place.
    init(count: Int, radius: CGFloat, firstWedgeAngle: CGFloat = .pi / 2) {
        self.count = count
        self.radius = radius
        self.firstWedgeAngle = firstWedgeAngle
    }

    var holeRadius: CGFloat { radius * Self.holeRatio }
    var wedgeInnerRadius: CGFloat { holeRadius + ringWidth }
    var wedgeOuterRadius: CGFloat { radius - ringWidth }
    /// Slightly past the middle of the wedge, where it's wider and the icon sits better.
    private var iconRadius: CGFloat { wedgeInnerRadius + (wedgeOuterRadius - wedgeInnerRadius) * Self.iconDepth }

    var iconSize: CGFloat {
        guard count > 1 else { return Self.maxIconSize }
        let chord = 2 * iconRadius * sin(.pi / CGFloat(count)) - gap
        return min(chord * Self.iconFill, Self.maxIconSize)
    }

    /// Wedge 0 is centred at `firstWedgeAngle`, 12 o'clock by default, and the rest follow clockwise.
    private func centerAngle(ofWedge index: Int) -> CGFloat {
        firstWedgeAngle - CGFloat(index) * 2 * .pi / CGFloat(count)
    }

    func iconCenter(ofWedge index: Int) -> CGPoint {
        let angle = centerAngle(ofWedge: index)
        return CGPoint(x: iconRadius * cos(angle), y: iconRadius * sin(angle))
    }

    /// Halfway between the wedge's inner and outer edges, so a label has equal room either side.
    func labelCenter(ofWedge index: Int) -> CGPoint {
        let angle = centerAngle(ofWedge: index)
        let middle = (wedgeInnerRadius + wedgeOuterRadius) / 2
        return CGPoint(x: middle * cos(angle), y: middle * sin(angle))
    }

    /// The wedge selected by a pointer at `offset` from the centre, or nil inside the hub.
    /// Anything past the rim still counts, so a quick flick outward can't overshoot its target.
    func wedgeIndex(atOffset offset: CGPoint) -> Int? {
        guard hypot(offset.x, offset.y) >= wedgeInnerRadius else { return nil }
        guard count > 1 else { return 0 }
        let sweep = 2 * .pi / CGFloat(count)
        let clockwiseFromFirst = atan2(offset.x, offset.y) - (.pi / 2 - firstWedgeAngle)
        let index = Int(((clockwiseFromFirst + sweep / 2) / sweep).rounded(.down))
        return (index % count + count) % count
    }

    /// The full band behind the wedges, with the hub hole cut out. Fill with the even-odd rule.
    func platePath() -> CGPath {
        annulusPath(inner: holeRadius, outer: radius)
    }

    /// Fill with the even-odd rule: a single app's wedge is a whole ring.
    func wedgePath(index: Int) -> CGPath {
        guard count > 1 else { return annulusPath(inner: wedgeInnerRadius, outer: wedgeOuterRadius) }
        var rotation = CGAffineTransform(rotationAngle: centerAngle(ofWedge: index))
        return unrotatedWedgePath().copy(using: &rotation) ?? unrotatedWedgePath()
    }

    private func annulusPath(inner: CGFloat, outer: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addEllipse(in: CGRect(x: -outer, y: -outer, width: outer * 2, height: outer * 2))
        path.addEllipse(in: CGRect(x: -inner, y: -inner, width: inner * 2, height: inner * 2))
        return path
    }

    /// A wedge pointing along +x: bounded by the outer and inner arcs and by two straight sides,
    /// each `gap / 2` from the sector's edge so that gaps have parallel sides, with every
    /// corner filleted. The traversal is counter-clockwise, starting on the outer arc.
    private func unrotatedWedgePath() -> CGPath {
        let outerCorner = corner(arcRadius: wedgeOuterRadius, isOuter: true, wanted: radius * Self.outerCornerRatio)
        let innerCorner = corner(arcRadius: wedgeInnerRadius, isOuter: false, wanted: radius * Self.innerCornerRatio)

        func arcAngle(_ point: CGPoint, around center: CGPoint = .zero) -> CGFloat {
            atan2(point.y - center.y, point.x - center.x)
        }

        let path = CGMutablePath()
        path.move(to: outerCorner.onArc.mirrored)
        path.addArc(center: .zero, radius: wedgeOuterRadius,
                    startAngle: arcAngle(outerCorner.onArc.mirrored), endAngle: arcAngle(outerCorner.onArc), clockwise: false)
        path.addArc(center: outerCorner.center, radius: outerCorner.radius,
                    startAngle: arcAngle(outerCorner.onArc, around: outerCorner.center),
                    endAngle: arcAngle(outerCorner.onSide, around: outerCorner.center), clockwise: false)
        path.addLine(to: innerCorner.onSide)
        path.addArc(center: innerCorner.center, radius: innerCorner.radius,
                    startAngle: arcAngle(innerCorner.onSide, around: innerCorner.center),
                    endAngle: arcAngle(innerCorner.onArc, around: innerCorner.center), clockwise: false)
        path.addArc(center: .zero, radius: wedgeInnerRadius,
                    startAngle: arcAngle(innerCorner.onArc), endAngle: arcAngle(innerCorner.onArc.mirrored), clockwise: true)
        path.addArc(center: innerCorner.center.mirrored, radius: innerCorner.radius,
                    startAngle: arcAngle(innerCorner.onArc.mirrored, around: innerCorner.center.mirrored),
                    endAngle: arcAngle(innerCorner.onSide.mirrored, around: innerCorner.center.mirrored), clockwise: false)
        path.addLine(to: outerCorner.onSide.mirrored)
        path.addArc(center: outerCorner.center.mirrored, radius: outerCorner.radius,
                    startAngle: arcAngle(outerCorner.onSide.mirrored, around: outerCorner.center.mirrored),
                    endAngle: arcAngle(outerCorner.onArc.mirrored, around: outerCorner.center.mirrored), clockwise: false)
        path.closeSubpath()
        return path
    }

    private struct Corner {
        let center: CGPoint
        let radius: CGFloat
        let onArc: CGPoint
        let onSide: CGPoint
    }

    /// The fillet joining the wedge's upper side to one of its arcs. Narrow wedges can't fit the
    /// `wanted` radius, because the fillet would cross the wedge's axis, so it's reduced to fit.
    private func corner(arcRadius: CGFloat, isOuter: Bool, wanted: CGFloat) -> Corner {
        let halfAngle = CGFloat.pi / CGFloat(count)
        let sideDirection = CGPoint(x: cos(halfAngle), y: sin(halfAngle))
        let sideNormal = CGPoint(x: sin(halfAngle), y: -cos(halfAngle))

        func make(_ radius: CGFloat) -> Corner? {
            let toCenter = isOuter ? arcRadius - radius : arcRadius + radius
            let inset = gap / 2 + radius
            guard toCenter > inset else { return nil }
            let along = (toCenter * toCenter - inset * inset).squareRoot()
            let center = CGPoint(x: along * sideDirection.x + inset * sideNormal.x,
                                 y: along * sideDirection.y + inset * sideNormal.y)
            guard center.y >= 0 else { return nil }
            let onSide = CGPoint(x: along * sideDirection.x + gap / 2 * sideNormal.x,
                                 y: along * sideDirection.y + gap / 2 * sideNormal.y)
            let scale = arcRadius / toCenter
            return Corner(center: center, radius: radius,
                          onArc: CGPoint(x: center.x * scale, y: center.y * scale), onSide: onSide)
        }

        if let corner = make(wanted) { return corner }
        var fits: CGFloat = 0
        var tooBig = wanted
        for _ in 0..<20 {
            let middle = (fits + tooBig) / 2
            if make(middle) != nil { fits = middle } else { tooBig = middle }
        }
        // make(0) can only fail once the gap is wider than the wedge, which `maxRadius` would
        // have to be absurdly small to cause; a degenerate corner at the arc is fine then.
        return make(fits) ?? Corner(center: .zero, radius: 0, onArc: .zero, onSide: .zero)
    }
}

private nonisolated extension CGPoint {
    var mirrored: CGPoint { CGPoint(x: x, y: -y) }
}
