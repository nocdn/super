//
//  CaptureViewerTabBar.swift
//  snap
//
//  The viewer's tabs, a row under the top bar while a window holds more
//  than one capture. Each tab is a quiet rounded tile like the tool keys:
//  grey at rest, the accent tint for the one showing, a touch deeper on
//  hover and a small press-in while held. It's named after its file and
//  has an × to close it. A + right after the tabs opens files in new tabs.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerTabBarView: NSView {
    struct Tab: Equatable {
        let id: UUID
        let title: String
    }

    private static let padding = CaptureViewerLayout.contentPadding
    private static let gap = CaptureViewerLayout.toolButtonSpacing
    private static let tileHeight: CGFloat = 28
    /// A tab never gets wider than this, so a couple don't stretch absurdly.
    private static let maximumTabWidth: CGFloat = 220

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onAdd: (() -> Void)?

    private(set) var tabs: [Tab] = []
    private(set) var selectedID: UUID?
    private var tabViews: [UUID: CaptureViewerTabView] = [:]
    private let addButton = CaptureViewerOptionTile(
        accessibilityLabel: "Open in New Tab",
        makeGlyph: { CaptureViewerOptionGlyphs.symbol("plus", pointSize: 12, color: $0, scale: $1) }
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addButton.toolTip = "Open…  ⌘O"
        addButton.onPress = { [weak self] in self?.onAdd?() }
        addSubview(addButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    /// The bar moves into whichever tab's view is showing, which leaves no
    /// "mouse exited" behind: the tiles re-check the pointer themselves.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        DispatchQueue.main.async { [weak self] in self?.refreshHover() }
    }

    private func refreshHover() {
        tabViews.values.forEach { $0.refreshHover() }
        addButton.refreshHover()
    }

    /// The gaps between tabs still drag the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    /// New tabs grow in; closed ones shrink away; the rest slide over.
    func setTabs(_ tabs: [Tab], selectedID: UUID?, animated: Bool) {
        let old = Set(self.tabs.map(\.id))
        self.tabs = tabs
        self.selectedID = selectedID
        for (id, view) in tabViews where !tabs.contains(where: { $0.id == id }) {
            tabViews[id] = nil
            if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    view.animator().alphaValue = 0
                } completionHandler: {
                    view.removeFromSuperview()
                }
            } else {
                view.removeFromSuperview()
            }
        }
        for tab in tabs {
            let view = tabViews[tab.id] ?? {
                let view = CaptureViewerTabView(id: tab.id)
                view.onSelect = { [weak self] id in self?.onSelect?(id) }
                view.onClose = { [weak self] id in self?.onClose?(id) }
                addSubview(view, positioned: .below, relativeTo: addButton)
                tabViews[tab.id] = view
                return view
            }()
            view.title = tab.title
            view.setSelected(tab.id == selectedID, animated: animated && old.contains(tab.id))
        }
        layoutTabs(animated: animated, appearing: Set(tabs.map(\.id)).subtracting(old))
        refreshHover()
    }

    override func layout() {
        super.layout()
        layoutTabs(animated: false, appearing: [])
    }

    private func layoutTabs(animated: Bool, appearing: Set<UUID>) {
        let y = bounds.height - Self.tileHeight
        let addSize = Self.tileHeight
        // The + follows the last tab; tabs share what's left of the row.
        let available = bounds.width - Self.padding * 2 - Self.gap - addSize
        let count = CGFloat(max(1, tabs.count))
        let width = max(40, min(Self.maximumTabWidth, ((available - Self.gap * (count - 1)) / count).rounded(.down)))
        let animates = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let addFrame = CGRect(
            x: Self.padding + CGFloat(tabs.count) * (width + Self.gap),
            y: y,
            width: addSize,
            height: Self.tileHeight
        )
        if animates, addButton.frame != .zero {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                addButton.animator().frame = addFrame
            }
        } else {
            addButton.frame = addFrame
        }
        for (index, tab) in tabs.enumerated() {
            guard let view = tabViews[tab.id] else { continue }
            let frame = CGRect(x: Self.padding + CGFloat(index) * (width + Self.gap), y: y, width: width, height: Self.tileHeight)
            if appearing.contains(tab.id), animates {
                view.frame = frame
                view.alphaValue = 0
                view.popIn()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    view.animator().alphaValue = 1
                }
            } else if animates {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.22
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                    view.animator().frame = frame
                }
            } else {
                view.frame = frame
            }
        }
    }
}

/// One tab: its file name, centred, and an × at its end.
@MainActor
private final class CaptureViewerTabView: NSView {
    private static let heldScale: CGFloat = 0.94
    private static let closeSize: CGFloat = 16
    private static let cornerRadius = CaptureViewerLayout.toolButtonCornerRadius

    let id: UUID
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var title = "" {
        didSet {
            guard title != oldValue else { return }
            titleLayer.string = title
            setAccessibilityLabel(title)
            toolTip = title
        }
    }

    private let contentLayer = CALayer()
    private let fillLayer = CAShapeLayer()
    private let titleLayer = CATextLayer()
    private let closeBackLayer = CAShapeLayer()
    private let closeLayer = CALayer()
    private var isSelected = false
    private var isHovered = false
    private var isHeld = false
    private var isCloseHovered = false
    /// Where the press landed: the tab, or its ×.
    private var pressedClose: Bool?

    init(id: UUID) {
        self.id = id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(contentLayer)
        contentLayer.addSublayer(fillLayer)
        titleLayer.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        titleLayer.fontSize = NSFont.systemFontSize
        titleLayer.alignmentMode = .left
        titleLayer.truncationMode = .middle
        contentLayer.addSublayer(titleLayer)
        contentLayer.addSublayer(closeBackLayer)
        closeLayer.contentsGravity = .center
        contentLayer.addSublayer(closeLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var closeRect: CGRect {
        CGRect(x: bounds.maxX - 6 - Self.closeSize, y: (bounds.height - Self.closeSize) / 2, width: Self.closeSize, height: Self.closeSize)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.bounds = bounds
        contentLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        fillLayer.frame = bounds
        fillLayer.path = CGPath(roundedRect: bounds, cornerWidth: Self.cornerRadius, cornerHeight: Self.cornerRadius, transform: nil)
        let scale = window?.backingScaleFactor ?? 2
        titleLayer.contentsScale = scale
        closeLayer.contentsScale = scale
        // From the tab's start, clear of the × at its end.
        let leading: CGFloat = 10
        let trailing = Self.closeSize + 10
        let lineHeight = ceil(NSFont.systemFont(ofSize: NSFont.systemFontSize).boundingRectForFont.height)
        titleLayer.frame = CGRect(x: leading, y: ((bounds.height - lineHeight) / 2).rounded() - 1, width: max(0, bounds.width - leading - trailing), height: lineHeight)
        closeLayer.frame = closeRect
        closeBackLayer.frame = bounds
        closeBackLayer.path = CGPath(ellipseIn: closeRect, transform: nil)
        CATransaction.commit()
        applyState(duration: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyState(duration: nil)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        setAccessibilityValue(selected)
        applyState(duration: animated ? 0.16 : nil)
    }

    /// A new tab springs up from a little smaller.
    func popIn() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let grow = CASpringAnimation(perceptualDuration: 0.3, bounce: 0.3)
        grow.keyPath = "transform.scale"
        grow.fromValue = 0.82
        grow.toValue = 1
        grow.duration = grow.settlingDuration
        contentLayer.add(grow, forKey: "tab-pop-in")
    }

    /// Hovered only if the pointer really is on it now.
    func refreshHover() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let hovered = bounds.contains(point) && window.isVisible
        let closeHovered = hovered && closeRect.insetBy(dx: -2, dy: -2).contains(point)
        guard hovered != isHovered || closeHovered != isCloseHovered || (!hovered && isHeld) else { return }
        isHovered = hovered
        isCloseHovered = closeHovered
        if !hovered { isHeld = false }
        applyState(duration: 0.12)
    }

    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isCloseHovered = false
        applyState(duration: 0.12)
    }

    private func updateHover(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let closeHovered = closeRect.insetBy(dx: -2, dy: -2).contains(point)
        guard !isHovered || closeHovered != isCloseHovered else { return }
        isHovered = true
        isCloseHovered = closeHovered
        applyState(duration: 0.12)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let onClose = closeRect.insetBy(dx: -2, dy: -2).contains(point)
        pressedClose = onClose
        isHeld = !onClose
        applyState(duration: 0.06)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressedClose, !pressedClose else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        guard inside != isHeld else { return }
        isHeld = inside
        applyState(duration: inside ? 0.06 : 0.18)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let wasClose = pressedClose
        pressedClose = nil
        isHeld = false
        applyState(duration: 0.18)
        if wasClose == true {
            if closeRect.insetBy(dx: -2, dy: -2).contains(point) { onClose?(id) }
        } else if bounds.contains(point) {
            onSelect?(id)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        // A middle click closes it, as in browsers.
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClose?(id) }
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect?(id)
        return true
    }

    private func applyState(duration: CFTimeInterval?) {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        let scale = window?.backingScaleFactor ?? 2
        CATransaction.begin()
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        fillLayer.fillColor = palette.fill(selected: isSelected, hovered: isHovered, held: isHeld)
        let ink = isSelected ? palette.selectedGlyph : palette.glyph
        titleLayer.foregroundColor = ink.cgColor
        // The × is quiet until the pointer is on the tab (always on the one showing).
        closeLayer.opacity = isHovered || isSelected ? 1 : 0.55
        closeLayer.contents = CaptureViewerOptionGlyphs.symbol("xmark", pointSize: 9, color: ink, scale: scale)
        closeBackLayer.fillColor = (isSelected ? palette.accent : palette.neutral)
            .withAlphaComponent(isCloseHovered ? (pressedClose == true ? 0.22 : 0.14) : 0).cgColor
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let keyScale = isHeld && !reduceMotion ? Self.heldScale : 1
        contentLayer.transform = CATransform3DMakeScale(keyScale, keyScale, 1)
        CATransaction.commit()
    }
}
