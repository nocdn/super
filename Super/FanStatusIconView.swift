import AppKit
import QuartzCore
import Symbols

/// A rotating maximum-speed fan, or a static lower-speed fan with a down badge.
@MainActor
final class FanStatusIconView: NSView {
    static let iconSize = NSSize(width: 18, height: 18)

    private let fan = NSImageView()
    private let downArrow = NSImageView()
    private let badgeCutout = CAShapeLayer()
    private var lowerSpeed = false

    init(lowerSpeed: Bool) {
        super.init(frame: NSRect(origin: .zero, size: Self.iconSize))
        setAccessibilityHidden(true)

        fan.frame = bounds
        fan.image = NSImage(systemSymbolName: "fan", accessibilityDescription: nil)
        fan.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        fan.imageScaling = .scaleNone
        fan.wantsLayer = true
        addSubview(fan)

        downArrow.frame = NSRect(x: 11.5, y: 0, width: 7, height: 8)
        downArrow.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        downArrow.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .heavy)
        downArrow.imageScaling = .scaleNone
        addSubview(downArrow)

        // A transparent cutout keeps the arrow readable beside the fan
        // without painting a background over the menu bar's native material.
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addEllipse(in: NSRect(x: 9.5, y: -1, width: 11, height: 10))
        badgeCutout.path = path
        badgeCutout.fillRule = .evenOdd

        setLowerSpeed(lowerSpeed)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setLowerSpeed(_ lowerSpeed: Bool) {
        self.lowerSpeed = lowerSpeed
        downArrow.isHidden = !lowerSpeed
        fan.layer?.mask = lowerSpeed ? badgeCutout : nil
        updateRotation()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRotation()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep clicks, highlighting, and accessibility on NSStatusBarButton.
        nil
    }

    override func accessibilityChildren() -> [Any]? {
        []
    }

    private func updateRotation() {
        fan.removeAllSymbolEffects(animated: false)
        guard window != nil, !lowerSpeed else { return }
        fan.addSymbolEffect(
            .rotate.byLayer,
            options: .repeat(.continuous)
        )
    }
}
