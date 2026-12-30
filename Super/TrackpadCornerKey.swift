import AppKit
import SwiftUI

/// A raised key over a corner's area in the live trackpad view, with the icon of what a double-tap
/// there does. It dips with each tap and turns green after a double-tap. A disabled corner is only
/// a dashed outline.
struct TrackpadCornerKey {
    let corner: TrackpadCorner
    let action: TrackpadCornerAction
    /// In millimetres, like every length here, from the bottom left of the trackpad.
    let area: CGRect
    /// Seconds, or infinity.
    let sinceTap: TimeInterval
    let sinceDoubleTap: TimeInterval

    /// Between the key and the trackpad's edges.
    private static let inset: CGFloat = 0.9
    /// Concentric with the trackpad's own corner.
    private static let outerRadius = TrackpadPadNSView.cornerRadius - inset
    private static let innerRadius: CGFloat = 1.9
    private static let dipDuration: TimeInterval = 0.32

    var isActive: Bool { action != .disabled }

    /// From the inset out to the area's inner sides.
    private var face: CGRect {
        CGRect(
            x: isLeft ? area.minX + Self.inset : area.minX,
            y: isBottom ? area.minY + Self.inset : area.minY,
            width: area.width - Self.inset,
            height: area.height - Self.inset
        )
    }

    private var isLeft: Bool { corner == .topLeft || corner == .bottomLeft }
    private var isBottom: Bool { corner == .bottomLeft || corner == .bottomRight }

    /// Whether a dot there would touch the key.
    func covers(_ point: CGPoint, radius: CGFloat) -> Bool {
        isActive && area.insetBy(dx: -radius * 1.5, dy: -radius * 1.5).contains(point)
    }

    /// 1 right after a double-tap, fading to 0.
    private var success: CGFloat {
        let remaining = CGFloat(max(0, 1 - sinceDoubleTap / TrackpadActivity.flashDuration))
        return remaining * (2 - remaining)
    }

    /// Down and up again after each tap, from 0 to 1 and back.
    private var dip: CGFloat {
        let sinceTouch = min(sinceTap, sinceDoubleTap)
        guard sinceTouch < Self.dipDuration else { return 0 }
        return CGFloat(sin(.pi * pow(sinceTouch / Self.dipDuration, 0.6)))
    }

    /// In points. Smaller while the key is down.
    private func bounds(scale: CGFloat) -> CGRect {
        let full = face.applying(CGAffineTransform(scaleX: scale, y: scale))
        let shrink = full.width * 0.045 * dip
        return full.insetBy(dx: shrink, dy: shrink)
    }

    private func outline(in bounds: CGRect, scale: CGFloat) -> CGPath {
        // On the smallest keys the outer corner stays concentric and the others give way.
        let outer = min(Self.outerRadius * scale, bounds.width)
        let inner = min(Self.innerRadius * scale, bounds.width - outer)
        func radius(_ other: TrackpadCorner) -> CGFloat {
            other == corner ? outer : inner
        }
        // SwiftUI's top is the smaller y, which is the bottom here.
        return UnevenRoundedRectangle(
            topLeadingRadius: radius(.bottomLeft),
            bottomLeadingRadius: radius(.topLeft),
            bottomTrailingRadius: radius(.topRight),
            topTrailingRadius: radius(.bottomRight),
            style: .continuous
        ).path(in: bounds).cgPath
    }

    func drawFace(in context: CGContext, scale: CGFloat) {
        let outline = outline(in: bounds(scale: scale), scale: scale)
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(1)

        guard isActive else {
            context.addPath(outline)
            context.setLineDash(phase: 0, lengths: [2.5, 4])
            context.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.2).cgColor)
            context.strokePath()
            return
        }

        let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let color = NSColor(white: isDark ? 0.3 : 1, alpha: 1)
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -1.5 * (1 - dip)),
            blur: 5 * (1 - 0.6 * dip),
            color: NSColor.black.withAlphaComponent(isDark ? 0.5 : 0.22).cgColor
        )
        context.addPath(outline)
        context.setFillColor((color.blended(withFraction: success, of: .systemGreen) ?? color).cgColor)
        context.fillPath()
        context.restoreGState()
        context.addPath(outline)
        context.setStrokeColor((isDark ? NSColor.white : .black).withAlphaComponent(isDark ? 0.14 : 0.08).cgColor)
        context.strokePath()
    }

    func drawIcon(scale: CGFloat) {
        guard isActive else { return }
        let bounds = bounds(scale: scale)
        let color = NSColor.labelColor.withAlphaComponent(0.8)
        let configuration = NSImage.SymbolConfiguration(
            pointSize: min(max(bounds.width * 0.42, 7), 30), weight: .semibold
        ).applying(NSImage.SymbolConfiguration(
            paletteColors: [color.blended(withFraction: min(1, success * 2), of: .white) ?? color]
        ))
        guard let image = NSImage(systemSymbolName: action.iconName, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        image.draw(in: CGRect(
            x: bounds.midX - image.size.width / 2,
            y: bounds.midY - image.size.height / 2,
            width: image.size.width,
            height: image.size.height
        ))
    }
}
