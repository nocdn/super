import CoreGraphics
import Foundation

/// Coordinates are local to a shallow strip at the bottom of the target window.
/// The upper window edges never enter the overlay's drawing surface.
nonisolated enum DictateWindowGlowRenderer {
    static func stripHeight(windowHeight: CGFloat) -> CGFloat {
        min(200, windowHeight * 0.30)
    }

    static func appKitFrame(axFrame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: axFrame.minX,
            y: primaryScreenHeight - axFrame.maxY,
            width: axFrame.width,
            height: axFrame.height
        )
    }

    static func draw(in context: CGContext, size: CGSize, level: CGFloat, time: TimeInterval) {
        guard size.width > 0, size.height > 0 else { return }
        let energy = min(1, max(0, level))
        let width = size.width
        let height = size.height
        let radius = min(12, height * 0.45, width * 0.1)
        let sideRise = height * (0.89 + 0.03 * sin(time * 0.7))
        // Clip to rounded lower corners, while leaving the strip's top open.
        let windowClip = CGPath(
            roundedRect: CGRect(x: 0, y: 0, width: width, height: height + radius * 2),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        context.saveGState()
        context.addPath(windowClip)
        context.clip()

        // Several overlapping translucent ribbons give the rolling mist a soft
        // falloff without a full-window blur or an offscreen filter every frame.
        for ribbon in 0..<16 {
            let index = CGFloat(ribbon)
            // A substantial resting glow stays alive between words; speech
            // adds to it rather than having to wake it from a thin line.
            let depth = min(height * 0.58, 64 + energy * 50) * (1 - index * 0.045)
            let path = CGMutablePath()
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: 0, y: depth))
            let steps = max(24, Int(width / 12))
            for step in 0...steps {
                let x = CGFloat(step) / CGFloat(steps)
                // Broad swells with smaller ripples drift in opposite
                // directions, so speech lifts an uneven, flowing silhouette.
                let wave = sin(x * 7.5 + time * 0.8 + Double(ribbon) * 0.07) * 0.26
                    + sin(x * 16.5 - time * 1.1) * 0.18
                    + sin(x * 32 + time * 0.6) * 0.08
                let corner = pow(abs(x * 2 - 1), 9) * 0.4
                let y = min(height * 0.94, depth * (0.62 + (wave + corner) * (0.65 + energy * 0.65)))
                path.addLine(to: CGPoint(x: x * width, y: y))
            }
            path.addLine(to: CGPoint(x: width, y: 0))
            path.closeSubpath()
            context.saveGState()
            context.addPath(path)
            context.clip()
            gradient(
                in: context,
                from: .zero,
                to: CGPoint(x: 0, y: depth * 1.25),
                alpha: (0.035 + energy * 0.015) * (1 + index * 0.025)
            )
            context.restoreGState()
        }

        // Narrow plumes wrap the lower corners, disappearing a short way up
        // each side. Their width responds to speech but stays unobtrusive.
        for right in [false, true] {
            context.saveGState()
            context.clip(to: CGRect(x: 0, y: 0, width: width, height: sideRise))
            let plumeWidth = 20 + energy * 24
            let steps = 48
            for step in 0..<steps {
                let fraction = CGFloat(step) / CGFloat(steps)
                let y = fraction * sideRise
                let falloff = pow(1 - fraction, 1.35)
                let drift = 0.92
                    + (0.18 + energy * 0.18) * sin(time * 1.6 + fraction * 6 + (right ? 2 : 0))
                    + 0.08 * sin(time * 0.7 - fraction * 11 + (right ? 0 : 1))
                let extent = plumeWidth * falloff * drift
                context.saveGState()
                context.clip(to: CGRect(x: 0, y: y, width: width, height: sideRise / CGFloat(steps) + 0.5))
                gradient(
                    in: context,
                    from: CGPoint(x: right ? width : 0, y: 0),
                    to: CGPoint(x: right ? width - extent : extent, y: 0),
                    alpha: (0.25 + energy * 0.25) * falloff
                )
                context.restoreGState()
            }
            context.restoreGState()
        }

        let edge = CGMutablePath()
        edge.move(to: CGPoint(x: 0.8, y: sideRise))
        edge.addLine(to: CGPoint(x: 0.8, y: radius))
        edge.addQuadCurve(to: CGPoint(x: radius, y: 0.8), control: CGPoint(x: 0.8, y: 0.8))
        edge.addLine(to: CGPoint(x: width - radius, y: 0.8))
        edge.addQuadCurve(to: CGPoint(x: width - 0.8, y: radius), control: CGPoint(x: width - 0.8, y: 0.8))
        edge.addLine(to: CGPoint(x: width - 0.8, y: sideRise))
        context.addPath(edge)
        context.setLineWidth(1.4)
        context.replacePathWithStrokedPath()
        context.clip()
        gradient(
            in: context,
            from: .zero,
            to: CGPoint(x: 0, y: sideRise),
            alpha: 0.58 + energy * 0.35
        )
        context.restoreGState()
    }

    private static func gradient(in context: CGContext, from: CGPoint, to: CGPoint, alpha: CGFloat) {
        let colors = [
            CGColor(srgbRed: 0.26, green: 0.72, blue: 1, alpha: alpha),
            CGColor(srgbRed: 0.12, green: 0.43, blue: 1, alpha: alpha * 0.42),
            CGColor(srgbRed: 0.10, green: 0.34, blue: 1, alpha: 0),
        ]
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: colors as CFArray,
            locations: [0, 0.35, 1]
        ) else { return }
        context.drawLinearGradient(gradient, start: from, end: to, options: [])
    }
}
