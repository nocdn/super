//
//  CaptureViewerToolOptions.swift
//  snap
//
//  Options popovers for the markup tools (Draw, Arrow, Shape, Text,
//  Highlight) and Crop; on a video, the markup tools' popovers also fade
//  the selected markup in and out. Each one is a
//  stack of rows built from the same quiet tiles as the bottom toolbar, with
//  the accent tint marking every current choice, and a row of colour dots.
//  Rows that don't apply (thickness for a filled shape) fade out but keep
//  their place. Choices persist between windows and launches.
//

import AppKit
import QuartzCore
import Combine
import CoreImage
import SwiftUI

// MARK: - Settings

struct CaptureViewerArrowSettings: Equatable {
    static let thicknessOptions: [CGFloat] = [2, 4, 6, 10]

    var style: CaptureViewerLineStyle = .arrow
    var color: CaptureViewerAnnotationColor = .red
    var thickness: CGFloat = 4
}

struct CaptureViewerDrawSettings: Equatable {
    static let thicknessOptions: [CGFloat] = [2, 4, 6, 10]

    var color: CaptureViewerAnnotationColor = .red
    var thickness: CGFloat = 4
}

struct CaptureViewerHighlightSettings: Equatable {
    static let thicknessOptions: [CGFloat] = [8, 12, 18, 24]

    var color: CaptureViewerAnnotationColor = .yellow
    var thickness: CGFloat = 18
}

struct CaptureViewerShapeSettings: Equatable {
    static let thicknessOptions: [CGFloat] = [2, 4, 6, 10]

    var kind: CaptureViewerShapeKind = .rectangle
    var color: CaptureViewerAnnotationColor = .red
    var thickness: CGFloat = 4
    var isFilled = false
}

struct CaptureViewerTextSettings: Equatable {
    static let sizeOptions: [CGFloat] = [14, 20, 28, 40]

    var color: CaptureViewerAnnotationColor = .red
    var fontSize: CGFloat = 20
    var isBold = false
    /// `nil` is plain text; a colour puts it in a rounded rectangle.
    var background: CaptureViewerAnnotationColor? = nil
}

/// One option the user changed, so selected markup can follow just that
/// option and keep the rest of its look.
enum CaptureViewerMarkupChange {
    case drawColor(CaptureViewerAnnotationColor)
    case drawThickness(CGFloat)
    case highlightColor(CaptureViewerAnnotationColor)
    case highlightThickness(CGFloat)
    case arrowStyle(CaptureViewerLineStyle)
    case arrowColor(CaptureViewerAnnotationColor)
    case arrowThickness(CGFloat)
    case shapeKind(CaptureViewerShapeKind)
    case shapeColor(CaptureViewerAnnotationColor)
    case shapeThickness(CGFloat)
    case shapeFilled(Bool)
    case textColor(CaptureViewerAnnotationColor)
    case textSize(CGFloat)
    case textBold(Bool)
    case textBackground(CaptureViewerAnnotationColor?)
}

@MainActor
final class CaptureViewerMarkupSettingsStore {
    static let shared = CaptureViewerMarkupSettingsStore()
    static let didChangeNotification = Notification.Name("CaptureViewerMarkupSettingsDidChange")
    /// `userInfo` key holding the `[CaptureViewerMarkupChange]` just made.
    static let changesKey = "changes"
    /// `userInfo` key set when the change came from `adopt`, so it should
    /// only update what the popovers show, not restyle anything.
    static let adoptedKey = "adopted"

    private let defaults: UserDefaults
    private var isAdopting = false

    var draw: CaptureViewerDrawSettings {
        didSet {
            var changes: [CaptureViewerMarkupChange] = []
            if draw.color != oldValue.color { changes.append(.drawColor(draw.color)) }
            if draw.thickness != oldValue.thickness { changes.append(.drawThickness(draw.thickness)) }
            settingsDidChange(changes)
        }
    }
    var highlight: CaptureViewerHighlightSettings {
        didSet {
            var changes: [CaptureViewerMarkupChange] = []
            if highlight.color != oldValue.color { changes.append(.highlightColor(highlight.color)) }
            if highlight.thickness != oldValue.thickness { changes.append(.highlightThickness(highlight.thickness)) }
            settingsDidChange(changes)
        }
    }
    var arrow: CaptureViewerArrowSettings {
        didSet {
            var changes: [CaptureViewerMarkupChange] = []
            if arrow.style != oldValue.style { changes.append(.arrowStyle(arrow.style)) }
            if arrow.color != oldValue.color { changes.append(.arrowColor(arrow.color)) }
            if arrow.thickness != oldValue.thickness { changes.append(.arrowThickness(arrow.thickness)) }
            settingsDidChange(changes)
        }
    }
    var shape: CaptureViewerShapeSettings {
        didSet {
            var changes: [CaptureViewerMarkupChange] = []
            if shape.kind != oldValue.kind { changes.append(.shapeKind(shape.kind)) }
            if shape.color != oldValue.color { changes.append(.shapeColor(shape.color)) }
            if shape.thickness != oldValue.thickness { changes.append(.shapeThickness(shape.thickness)) }
            if shape.isFilled != oldValue.isFilled { changes.append(.shapeFilled(shape.isFilled)) }
            settingsDidChange(changes)
        }
    }
    var text: CaptureViewerTextSettings {
        didSet {
            var changes: [CaptureViewerMarkupChange] = []
            if text.color != oldValue.color { changes.append(.textColor(text.color)) }
            if text.fontSize != oldValue.fontSize { changes.append(.textSize(text.fontSize)) }
            if text.isBold != oldValue.isBold { changes.append(.textBold(text.isBold)) }
            if text.background != oldValue.background { changes.append(.textBackground(text.background)) }
            settingsDidChange(changes)
        }
    }

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var draw = CaptureViewerDrawSettings()
        if let color = Self.color(defaults, Keys.drawColor) { draw.color = color }
        if let thickness = Self.option(defaults, Keys.drawThickness, CaptureViewerDrawSettings.thicknessOptions) {
            draw.thickness = thickness
        }
        var highlight = CaptureViewerHighlightSettings()
        if let color = Self.color(defaults, Keys.highlightColor) { highlight.color = color }
        if let thickness = Self.option(defaults, Keys.highlightThickness, CaptureViewerHighlightSettings.thicknessOptions) {
            highlight.thickness = thickness
        }
        var arrow = CaptureViewerArrowSettings()
        if let style = defaults.string(forKey: Keys.arrowStyle).flatMap(CaptureViewerLineStyle.init) {
            arrow.style = style
        }
        if let color = Self.color(defaults, Keys.arrowColor) { arrow.color = color }
        if let thickness = Self.option(defaults, Keys.arrowThickness, CaptureViewerArrowSettings.thicknessOptions) {
            arrow.thickness = thickness
        }
        var shape = CaptureViewerShapeSettings()
        if let kind = defaults.string(forKey: Keys.shapeKind).flatMap(CaptureViewerShapeKind.init) {
            shape.kind = kind
        }
        if let color = Self.color(defaults, Keys.shapeColor) { shape.color = color }
        if let thickness = Self.option(defaults, Keys.shapeThickness, CaptureViewerShapeSettings.thicknessOptions) {
            shape.thickness = thickness
        }
        shape.isFilled = defaults.bool(forKey: Keys.shapeFilled)
        var text = CaptureViewerTextSettings()
        if let color = Self.color(defaults, Keys.textColor) { text.color = color }
        if let size = Self.option(defaults, Keys.textSize, CaptureViewerTextSettings.sizeOptions) {
            text.fontSize = size
        }
        if defaults.object(forKey: Keys.textBold) != nil {
            text.isBold = defaults.bool(forKey: Keys.textBold)
        }
        text.background = Self.color(defaults, Keys.textBackground)
        self.draw = draw
        self.highlight = highlight
        self.arrow = arrow
        self.shape = shape
        self.text = text
    }

    private enum Keys {
        static let drawColor = "snap.viewer.draw.color"
        static let drawThickness = "snap.viewer.draw.thickness"
        static let highlightColor = "snap.viewer.highlight.color"
        static let highlightThickness = "snap.viewer.highlight.thickness"
        static let arrowStyle = "snap.viewer.arrow.style"
        static let arrowColor = "snap.viewer.arrow.color"
        static let arrowThickness = "snap.viewer.arrow.thickness"
        static let shapeKind = "snap.viewer.shape.kind"
        static let shapeColor = "snap.viewer.shape.color"
        static let shapeThickness = "snap.viewer.shape.thickness"
        static let shapeFilled = "snap.viewer.shape.filled"
        static let textColor = "snap.viewer.text.color"
        static let textSize = "snap.viewer.text.size"
        /// Versioned: the weight used to default to bold and was saved with
        /// every other change, so a fresh key lets the regular default apply.
        static let textBold = "snap.viewer.text.bold.2"
        static let textBackground = "snap.viewer.text.background"
    }

    /// Takes on the look of picked-up markup, so its tool's popover shows
    /// (and next draws with) that look without restyling anything.
    func adopt(_ update: (CaptureViewerMarkupSettingsStore) -> Void) {
        isAdopting = true
        defer { isAdopting = false }
        update(self)
    }

    private static func color(_ defaults: UserDefaults, _ key: String) -> CaptureViewerAnnotationColor? {
        defaults.string(forKey: key).flatMap(CaptureViewerAnnotationColor.init)
    }

    private static func option(_ defaults: UserDefaults, _ key: String, _ options: [CGFloat]) -> CGFloat? {
        let value = CGFloat(defaults.double(forKey: key))
        return options.contains(value) ? value : nil
    }

    private func settingsDidChange(_ changes: [CaptureViewerMarkupChange]) {
        defaults.set(draw.color.rawValue, forKey: Keys.drawColor)
        defaults.set(Double(draw.thickness), forKey: Keys.drawThickness)
        defaults.set(highlight.color.rawValue, forKey: Keys.highlightColor)
        defaults.set(Double(highlight.thickness), forKey: Keys.highlightThickness)
        defaults.set(arrow.style.rawValue, forKey: Keys.arrowStyle)
        defaults.set(arrow.color.rawValue, forKey: Keys.arrowColor)
        defaults.set(Double(arrow.thickness), forKey: Keys.arrowThickness)
        defaults.set(shape.kind.rawValue, forKey: Keys.shapeKind)
        defaults.set(shape.color.rawValue, forKey: Keys.shapeColor)
        defaults.set(Double(shape.thickness), forKey: Keys.shapeThickness)
        defaults.set(shape.isFilled, forKey: Keys.shapeFilled)
        defaults.set(text.color.rawValue, forKey: Keys.textColor)
        defaults.set(Double(text.fontSize), forKey: Keys.textSize)
        defaults.set(text.isBold, forKey: Keys.textBold)
        defaults.set(text.background?.rawValue, forKey: Keys.textBackground)
        guard !changes.isEmpty else { return }
        NotificationCenter.default.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: [Self.changesKey: changes, Self.adoptedKey: isAdopting]
        )
    }
}

extension CaptureViewerAnnotationColor {
    var nsColor: NSColor {
        let rgb = components
        return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }
}

// MARK: - Popover content

/// Reads and sets whether the selected markup on a video fades in and out.
struct CaptureViewerMarkupFadeControl {
    /// `nil` with no markup selected.
    let current: () -> (in: Bool, out: Bool)?
    let set: (_ fadeIn: Bool, _ on: Bool) -> Void
}

/// One option in a tile row.
struct CaptureViewerOptionItem {
    let label: String
    let glyph: (NSColor, CGFloat) -> CGImage?
    let isSelected: () -> Bool
    let select: () -> Void
    /// Fades just this tile out when it doesn't apply.
    var isEnabled: (() -> Bool)? = nil
    /// Said in a small popover after a moment's hover.
    var explanation: String? = nil
    /// Its key, shown quieter after the explanation.
    var shortcut: String? = nil
    /// Grey at rest, blue under the pointer (an action, not a choice).
    var highlightsOnHover = false
}

enum CaptureViewerOptionRow {
    /// `isEnabled` fades the row out when its option doesn't apply.
    case tiles([CaptureViewerOptionItem], isEnabled: (() -> Bool)? = nil)
    case colors(current: () -> CaptureViewerAnnotationColor, select: (CaptureViewerAnnotationColor) -> Void)
    /// Colours led by a "none" swatch.
    case optionalColors(current: () -> CaptureViewerAnnotationColor?, select: (CaptureViewerAnnotationColor?) -> Void)
    /// A quiet line of text saying what the options below change.
    case label(() -> String)

    var swatchCount: Int {
        switch self {
        case .tiles, .label: return 0
        case .colors: return CaptureViewerAnnotationColor.allCases.count
        case .optionalColors: return CaptureViewerAnnotationColor.allCases.count + 1
        }
    }
}

@MainActor
final class CaptureViewerOptionsController: NSViewController {
    private static let padding: CGFloat = 12
    private static let rowGap: CGFloat = 10
    /// Between a section's title and its options.
    private static let labelGap: CGFloat = 4
    private static let tileGap: CGFloat = 6
    private static let tileHeight: CGFloat = 32
    private static let swatchSize: CGFloat = 26
    private static let swatchGap: CGFloat = 4
    private static let labelHeight: CGFloat = 16

    private let rows: [CaptureViewerOptionRow]
    private var refreshers: [(Bool) -> Void] = []
    /// Each row's views, and which rows are showing.
    private let hint = CaptureViewerOptionHint()

    init(rows: [CaptureViewerOptionRow]) {
        self.rows = rows
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        // As wide as the longest row of colour dots.
        let swatchCount = CGFloat(max(CaptureViewerAnnotationColor.allCases.count, rows.map(\.swatchCount).max() ?? 0))
        let rowWidth = swatchCount * Self.swatchSize + (swatchCount - 1) * Self.swatchGap
        let rowHeights = rows.map { row -> CGFloat in
            switch row {
            case .tiles: return Self.tileHeight
            case .label: return Self.labelHeight
            case .colors, .optionalColors: return Self.swatchSize
            }
        }
        // A section's title sits close to the options it names.
        let gaps = rows.dropLast().map { row -> CGFloat in
            if case .label = row { return Self.labelGap }
            return Self.rowGap
        }
        let height = Self.padding * 2 + rowHeights.reduce(0, +) + gaps.reduce(0, +)
        let view = NSView(frame: CGRect(x: 0, y: 0, width: rowWidth + Self.padding * 2, height: height))

        var top = height - Self.padding
        for (index, (row, rowHeight)) in zip(rows, rowHeights).enumerated() {
            let y = top - rowHeight
            switch row {
            case .tiles(let items, let isEnabled):
                let count = CGFloat(items.count)
                let width = (rowWidth - Self.tileGap * (count - 1)) / count
                for (index, item) in items.enumerated() {
                    let tile = CaptureViewerOptionTile(accessibilityLabel: item.label, makeGlyph: item.glyph)
                    tile.highlightsOnHover = item.highlightsOnHover
                    tile.frame = CGRect(
                        x: Self.padding + CGFloat(index) * (width + Self.tileGap),
                        y: y,
                        width: width,
                        height: rowHeight
                    )
                    tile.onPress = { [weak self] in
                        self?.hint.dismiss()
                        item.select()
                    }
                    if let explanation = item.explanation {
                        tile.setAccessibilityHelp(explanation)
                        tile.onHoverChange = { [weak self, weak tile] hovered in
                            guard let self, let tile else { return }
                            self.hint.hover(hovered ? (explanation, item.shortcut, tile) : nil)
                        }
                    } else {
                        tile.toolTip = item.label
                    }
                    view.addSubview(tile)
                    refreshers.append { animated in
                        tile.setSelected(item.isSelected(), animated: animated)
                        tile.setEnabled((isEnabled?() ?? true) && (item.isEnabled?() ?? true), animated: animated)
                    }
                }
            case .colors(let current, let select):
                addSwatches(
                    CaptureViewerAnnotationColor.allCases,
                    y: y,
                    width: rowWidth,
                    to: view,
                    current: { current() },
                    select: { $0.map(select) }
                )
            case .optionalColors(let current, let select):
                addSwatches(
                    [nil] + CaptureViewerAnnotationColor.allCases,
                    y: y,
                    width: rowWidth,
                    to: view,
                    current: current,
                    select: select
                )
            case .label(let text):
                let label = NSTextField(labelWithString: text())
                label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                label.textColor = .secondaryLabelColor
                label.lineBreakMode = .byTruncatingTail
                label.frame = CGRect(x: Self.padding + 2, y: y, width: rowWidth - 4, height: rowHeight)
                view.addSubview(label)
                refreshers.append { _ in label.stringValue = text() }
            }
            top = y - (gaps.indices.contains(index) ? gaps[index] : Self.rowGap)
        }

        self.view = view
        preferredContentSize = view.frame.size
        refreshers.forEach { $0(false) }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange(_:)),
            name: CaptureViewerMarkupSettingsStore.didChangeNotification,
            object: nil
        )
    }

    /// Dots spread across the row's full width, so rows of different
    /// lengths still line up with the tiles' edges.
    private func addSwatches(
        _ colors: [CaptureViewerAnnotationColor?],
        y: CGFloat,
        width: CGFloat,
        to view: NSView,
        current: @escaping () -> CaptureViewerAnnotationColor?,
        select: @escaping (CaptureViewerAnnotationColor?) -> Void
    ) {
        let count = CGFloat(colors.count)
        let gap = count > 1 ? (width - count * Self.swatchSize) / (count - 1) : 0
        for (index, color) in colors.enumerated() {
            let swatch = CaptureViewerSwatchView(color: color)
            swatch.frame = CGRect(
                x: Self.padding + CGFloat(index) * (Self.swatchSize + gap),
                y: y,
                width: Self.swatchSize,
                height: Self.swatchSize
            )
            swatch.onPress = { select(color) }
            view.addSubview(swatch)
            refreshers.append { animated in swatch.setSelected(current() == color, animated: animated) }
        }
    }

    /// Keeps the tiles in step with shortcuts that change a setting while
    /// the popover is open.
    @objc private func settingsDidChange(_ notification: Notification) {
        refresh()
    }

    /// Re-reads every row, for options kept outside the settings store.
    func refresh() {
        guard isViewLoaded else { return }
        refreshers.forEach { $0(true) }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        hint.dismiss()
    }
}

extension NSPopover {
    /// Gives its window the keys, without making Snap the app in front. A
    /// popover whose window doesn't have them is drawn dimmed, with a dark
    /// band, until it's clicked into. Call once it's shown.
    func takeKeys() {
        guard let window = contentViewController?.view.window as? NSPanel else { return }
        window.styleMask.insert(.nonactivatingPanel)
        window.makeKey()
    }
}

/// A native popover naming what's under the pointer (a key, a tile), with
/// its shortcut quieter beside it. It waits a moment before first
/// appearing, then follows the pointer from one to the next straight away,
/// like system tooltips (and the web's), sized each time to its own words.
/// Shared by the editor's tool keys, the capture bars and option tiles.
@MainActor
final class CaptureViewerHoverHint {
    private static let showDelay: TimeInterval = 0.5
    /// Leaving one key keeps the name up this long, so going on to the next
    /// moves it there rather than closing and opening again.
    private static let hideGrace: TimeInterval = 0.15

    /// Which side it opens on (above, unless a bar says not).
    var preferredEdge: NSRectEdge = .maxY
    /// Takes the keys as it shows, so it draws as active from a bar that
    /// doesn't have them (the editor's leave the keys where they are).
    var takesKeys = false

    private let popover = NSPopover()
    private let label = NSTextField(labelWithString: "")
    private var pendingShow: DispatchWorkItem?
    private var pendingHide: DispatchWorkItem?
    private weak var anchorView: NSView?

    init() {
        let container = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.padding.width),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.padding.width),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.padding.height),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Self.padding.height),
        ])
        let controller = NSViewController()
        controller.view = container
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = true
    }

    private static let padding = CGSize(width: 10, height: 6)

    /// Title and shortcut share one font; only the shortcut's colour is
    /// quieter, so it reads as secondary.
    static func text(_ parts: [(title: String, shortcut: String?)]) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let text = NSMutableAttributedString()
        for (index, part) in parts.enumerated() {
            text.append(NSAttributedString(
                string: (index == 0 ? "" : "     ") + part.title,
                attributes: [.font: font, .foregroundColor: NSColor.labelColor]
            ))
            if let shortcut = part.shortcut {
                text.append(NSAttributedString(
                    string: "  " + shortcut,
                    attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
                ))
            }
        }
        return text
    }

    /// `target` is what to say and where (`rect` in `view`), or `nil` once
    /// the pointer is over nothing to name.
    func hover(_ target: (text: NSAttributedString, rect: CGRect, view: NSView)?) {
        guard let target else {
            pendingShow?.cancel()
            pendingShow = nil
            guard popover.isShown, pendingHide == nil else { return }
            let hide = DispatchWorkItem { [weak self] in self?.dismiss() }
            pendingHide = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideGrace, execute: hide)
            return
        }
        pendingHide?.cancel()
        pendingHide = nil
        if popover.isShown {
            show(target)
            return
        }
        pendingShow?.cancel()
        let show = DispatchWorkItem { [weak self, weak view = target.view] in
            guard let self, let view, view.window != nil else { return }
            self.pendingShow = nil
            self.show((target.text, target.rect, view))
        }
        pendingShow = show
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay, execute: show)
    }

    func dismiss(animated: Bool = true) {
        pendingShow?.cancel()
        pendingShow = nil
        pendingHide?.cancel()
        pendingHide = nil
        if popover.isShown {
            popover.animates = animated
            popover.close()
            popover.animates = true
        }
    }

    private func show(_ target: (text: NSAttributedString, rect: CGRect, view: NSView)) {
        if !label.attributedStringValue.isEqual(to: target.text) {
            label.attributedStringValue = target.text
        }
        // Measured from the words alone: the content view's own fitting size
        // is held at the popover's current width while it's up, so a
        // shorter name would keep a longer one's width.
        let words = label.intrinsicContentSize
        let size = CGSize(
            width: ceil(words.width) + Self.padding.width * 2,
            height: ceil(words.height) + Self.padding.height * 2
        )
        let resizes = size != popover.contentSize
        popover.contentSize = size
        if popover.isShown, anchorView === target.view, !resizes {
            popover.positioningRect = target.rect
        } else if popover.isShown, anchorView === target.view {
            // Another width: opened afresh at it, at once, rather than
            // resized in place, which could leave a longer name's width.
            popover.animates = false
            popover.close()
            popover.show(relativeTo: target.rect, of: target.view, preferredEdge: preferredEdge)
            popover.animates = true
            if takesKeys {
                popover.takeKeys()
            }
        } else {
            anchorView = target.view
            popover.show(relativeTo: target.rect, of: target.view, preferredEdge: preferredEdge)
            if takesKeys {
                popover.takeKeys()
            }
        }
    }
}

/// A hint above an option tile (or a bar's key) naming it.
@MainActor
final class CaptureViewerOptionHint {
    private let hint = CaptureViewerHoverHint()

    var preferredEdge: NSRectEdge {
        get { hint.preferredEdge }
        set { hint.preferredEdge = newValue }
    }
    var takesKeys: Bool {
        get { hint.takesKeys }
        set { hint.takesKeys = newValue }
    }

    /// The text (and key) for the tile under the pointer, or `nil` once
    /// it leaves. Placed by the tiles' shared view, so moving from tile to
    /// tile slides it along rather than opening it afresh.
    func hover(_ target: (text: String, shortcut: String?, tile: NSView)?) {
        guard let target else {
            hint.hover(nil)
            return
        }
        let view = target.tile.superview ?? target.tile
        let rect = target.tile.superview == nil ? target.tile.bounds : target.tile.frame
        hint.hover((CaptureViewerHoverHint.text([(target.text, target.shortcut)]), rect, view))
    }

    func dismiss() {
        hint.dismiss()
    }
}

// MARK: - Tool popovers

@MainActor
extension CaptureViewerOptionsController {
    private static var store: CaptureViewerMarkupSettingsStore { .shared }

    /// `drawn` is how thick each option looks on its tile, for options
    /// too thick to draw at their size.
    private static func strokeTiles(
        _ options: [CGFloat],
        current: @escaping () -> CGFloat,
        select: @escaping (CGFloat) -> Void,
        isEnabled: (() -> Bool)? = nil,
        drawn: [CGFloat]? = nil
    ) -> CaptureViewerOptionRow {
        .tiles(options.enumerated().map { index, thickness in
            CaptureViewerOptionItem(
                label: "\(Int(thickness)) point thickness",
                glyph: {
                    CaptureViewerOptionGlyphs.stroke(thickness: drawn?[index] ?? thickness, color: $0, scale: $1)
                },
                isSelected: { current() == thickness },
                select: { select(thickness) }
            )
        }, isEnabled: isEnabled)
    }

    /// On a video: Fade In and Fade Out for the selected markup (faded out
    /// with nothing selected).
    private static func fadeRow(_ fades: CaptureViewerMarkupFadeControl?) -> [CaptureViewerOptionRow] {
        guard let fades else { return [] }
        return [.tiles([true, false].map { fadeIn in
            let title = fadeIn ? "Fade In" : "Fade Out"
            return CaptureViewerOptionItem(
                label: title,
                glyph: {
                    CaptureViewerOptionGlyphs.label(
                        title,
                        symbol: fadeIn ? "chart.line.uptrend.xyaxis" : "chart.line.downtrend.xyaxis",
                        color: $0,
                        scale: $1
                    )
                },
                isSelected: { fadeIn ? fades.current()?.in == true : fades.current()?.out == true },
                select: {
                    let isOn = fadeIn ? fades.current()?.in == true : fades.current()?.out == true
                    fades.set(fadeIn, !isOn)
                }
            )
        }, isEnabled: { fades.current() != nil })]
    }

    /// Colour and thickness of freehand drawing.
    static func draw(fades: CaptureViewerMarkupFadeControl? = nil) -> CaptureViewerOptionsController {
        CaptureViewerOptionsController(rows: [
            .colors(current: { store.draw.color }, select: { store.draw.color = $0 }),
            strokeTiles(
                CaptureViewerDrawSettings.thicknessOptions,
                current: { store.draw.thickness },
                select: { store.draw.thickness = $0 }
            ),
        ] + fadeRow(fades))
    }

    /// Colour and thickness of highlighter strokes.
    static func highlight(fades: CaptureViewerMarkupFadeControl? = nil) -> CaptureViewerOptionsController {
        CaptureViewerOptionsController(rows: [
            .colors(current: { store.highlight.color }, select: { store.highlight.color = $0 }),
            strokeTiles(
                CaptureViewerHighlightSettings.thicknessOptions,
                current: { store.highlight.thickness },
                select: { store.highlight.thickness = $0 },
                drawn: [4, 6, 8, 10]
            ),
        ] + fadeRow(fades))
    }

    /// Aspect ratio, then Measure (drags draw crops that tighten around what
    /// they hold, as in measure mode) beside Last (the frame of the last crop
    /// saved, to crop several images alike; faded out without one, or when
    /// it's already there), then Reset (back to the whole image; faded out
    /// when there is nothing to reset) and Done (applies the crop). On a
    /// video, led by what it crops (as for speed); a keyframe's crop keeps
    /// the video's shape, so the aspects fade out there.
    static func crop(
        target: (() -> String)? = nil,
        aspect: @escaping () -> CaptureViewerCropAspect,
        setAspect: @escaping (CaptureViewerCropAspect) -> Void,
        canChangeAspect: (() -> Bool)? = nil,
        isMeasuring: @escaping () -> Bool,
        toggleMeasuring: @escaping () -> Void,
        canUseLast: @escaping () -> Bool,
        useLast: @escaping () -> Void,
        canReset: @escaping () -> Bool,
        reset: @escaping () -> Void,
        done: @escaping () -> Void
    ) -> CaptureViewerOptionsController {
        CaptureViewerOptionsController(rows: (target.map { [CaptureViewerOptionRow.label($0)] } ?? []) + [
            .tiles(CaptureViewerCropAspect.allCases.map { option in
                CaptureViewerOptionItem(
                    label: option.accessibilityTitle,
                    glyph: { CaptureViewerOptionGlyphs.text(option.title, pointSize: NSFont.systemFontSize, bold: false, color: $0, scale: $1) },
                    isSelected: { aspect() == option },
                    select: { setAspect(option) }
                )
            }, isEnabled: canChangeAspect),
            .tiles([
                CaptureViewerOptionItem(
                    label: "Measure",
                    glyph: { CaptureViewerOptionGlyphs.label("Measure", symbol: "ruler", color: $0, scale: $1) },
                    isSelected: isMeasuring,
                    select: toggleMeasuring,
                    explanation: "Drag around something to crop tight to it",
                    shortcut: "M"
                ),
                CaptureViewerOptionItem(
                    label: "Last",
                    glyph: { CaptureViewerOptionGlyphs.label("Last", symbol: "clock.arrow.circlepath", color: $0, scale: $1) },
                    isSelected: { false },
                    select: useLast,
                    isEnabled: canUseLast,
                    explanation: "Applies the last crop you saved",
                    shortcut: "L"
                ),
            ]),
            .tiles([
                CaptureViewerOptionItem(
                    label: "Reset",
                    glyph: { CaptureViewerOptionGlyphs.label("Reset", symbol: "arrow.counterclockwise", color: $0, scale: $1) },
                    isSelected: { false },
                    select: reset,
                    isEnabled: canReset
                ),
                CaptureViewerOptionItem(
                    label: "Done",
                    glyph: { CaptureViewerOptionGlyphs.label("Done", symbol: "checkmark", color: $0, scale: $1) },
                    isSelected: { false },
                    select: done
                ),
            ]),
        ])
    }

    /// What it changes (the selected keyframe, or the whole video), the
    /// speed, and whether a keyframe ramps to the next one or jumps there.
    static func speed(
        target: @escaping () -> String,
        current: @escaping () -> Double,
        select: @escaping (Double) -> Void,
        ramps: @escaping () -> Bool?,
        setRamps: @escaping (Bool) -> Void
    ) -> CaptureViewerOptionsController {
        let options = CaptureViewerVideoEdit.speedOptions
        func speedTiles(_ speeds: ArraySlice<Double>) -> CaptureViewerOptionRow {
            .tiles(speeds.map { speed in
                let title = speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
                return CaptureViewerOptionItem(
                    label: "\(title) speed",
                    glyph: { CaptureViewerOptionGlyphs.text(title, pointSize: NSFont.systemFontSize, bold: false, color: $0, scale: $1) },
                    isSelected: { abs(current() - speed) < 0.001 },
                    select: { select(speed) }
                )
            })
        }
        return CaptureViewerOptionsController(rows: [
            .label(target),
            speedTiles(options[..<4]),
            speedTiles(options[4...]),
            .tiles([true, false].map { ramp in
                let title = ramp ? "Ramp" : "Jump"
                return CaptureViewerOptionItem(
                    label: ramp ? "Ease to the next keyframe's speed" : "Hold until the next keyframe",
                    glyph: {
                        CaptureViewerOptionGlyphs.label(title, symbol: ramp ? "point.bottomleft.forward.to.point.topright.scurvepath" : "stairs", color: $0, scale: $1)
                    },
                    isSelected: { ramps() == ramp },
                    select: { setRamps(ramp) }
                )
            }, isEnabled: { ramps() != nil }),
        ])
    }

    /// What it changes (as for speed), the volume, and fades at the edges
    /// (a segment's, or the whole video's start and end; not a keyframe's).
    /// With several sound tracks, each track's own volume below, by name;
    /// a track laid in from another file can be removed there too.
    static func volume(
        target: @escaping () -> String,
        current: @escaping () -> Double,
        select: @escaping (Double) -> Void,
        fades: @escaping () -> (in: Bool, out: Bool)?,
        setFade: @escaping (_ fadeIn: Bool, _ on: Bool) -> Void,
        tracks: [(name: String, isRemovable: Bool)] = [],
        trackVolume: @escaping (Int) -> Double = { _ in 1 },
        setTrackVolume: @escaping (_ track: Int, _ volume: Double) -> Void = { _, _ in },
        removeTrack: @escaping (Int) -> Void = { _ in }
    ) -> CaptureViewerOptionsController {
        func volumeTiles(current: @escaping () -> Double, select: @escaping (Double) -> Void) -> CaptureViewerOptionRow {
            .tiles(CaptureViewerVideoEdit.volumeOptions.map { volume in
                let title = volume == 0 ? "Mute" : "\(Int(volume * 100))%"
                return CaptureViewerOptionItem(
                    label: volume == 0 ? "Mute" : "\(title) volume",
                    glyph: { CaptureViewerOptionGlyphs.text(title, pointSize: NSFont.systemFontSize, bold: false, color: $0, scale: $1) },
                    isSelected: { abs(current() - volume) < 0.001 },
                    select: { select(volume) }
                )
            })
        }
        let trackRows: [CaptureViewerOptionRow] = tracks.count > 1 ? tracks.enumerated().flatMap { track, info in
            let remove: [CaptureViewerOptionRow] = info.isRemovable ? [.tiles([
                CaptureViewerOptionItem(
                    label: "Remove \(info.name)",
                    glyph: { CaptureViewerOptionGlyphs.label("Remove", symbol: "trash", color: $0, scale: $1) },
                    isSelected: { false },
                    select: { removeTrack(track) }
                ),
            ])] : []
            return [.label { info.name }, volumeTiles(current: { trackVolume(track) }, select: { setTrackVolume(track, $0) })] + remove
        } : []
        return CaptureViewerOptionsController(rows: [
            .label(target),
            volumeTiles(current: current, select: select),
            .tiles([true, false].map { fadeIn in
                let title = fadeIn ? "Fade In" : "Fade Out"
                return CaptureViewerOptionItem(
                    label: title,
                    glyph: {
                        CaptureViewerOptionGlyphs.label(
                            title,
                            symbol: fadeIn ? "chart.line.uptrend.xyaxis" : "chart.line.downtrend.xyaxis",
                            color: $0,
                            scale: $1
                        )
                    },
                    isSelected: { fadeIn ? fades()?.in == true : fades()?.out == true },
                    select: {
                        let isOn = fadeIn ? fades()?.in == true : fades()?.out == true
                        setFade(fadeIn, !isOn)
                    }
                )
            }, isEnabled: { fades() != nil }),
        ] + trackRows)
    }

    /// Style (arrow or line), colour, thickness.
    static func arrow(fades: CaptureViewerMarkupFadeControl? = nil) -> CaptureViewerOptionsController {
        CaptureViewerOptionsController(rows: [
            .tiles(CaptureViewerLineStyle.allCases.map { style in
                CaptureViewerOptionItem(
                    label: style.title,
                    glyph: { CaptureViewerOptionGlyphs.label(style.title, symbol: style.symbolName, color: $0, scale: $1) },
                    isSelected: { store.arrow.style == style },
                    select: { store.arrow.style = style }
                )
            }),
            .colors(current: { store.arrow.color }, select: { store.arrow.color = $0 }),
            strokeTiles(
                CaptureViewerArrowSettings.thicknessOptions,
                current: { store.arrow.thickness },
                select: { store.arrow.thickness = $0 }
            ),
        ] + fadeRow(fades))
    }

    /// Kind (the shape itself, unlabelled), colour, outline thickness (faded
    /// out for filled shapes, which have none), outline or fill.
    static func shape(fades: CaptureViewerMarkupFadeControl? = nil) -> CaptureViewerOptionsController {
        CaptureViewerOptionsController(rows: [
            .tiles(CaptureViewerShapeKind.allCases.map { kind in
                CaptureViewerOptionItem(
                    label: kind.title,
                    glyph: { CaptureViewerOptionGlyphs.shape(kind, color: $0, scale: $1) },
                    isSelected: { store.shape.kind == kind },
                    select: { store.shape.kind = kind }
                )
            }),
            .colors(current: { store.shape.color }, select: { store.shape.color = $0 }),
            strokeTiles(
                CaptureViewerShapeSettings.thicknessOptions,
                current: { store.shape.thickness },
                select: { store.shape.thickness = $0 },
                isEnabled: { !store.shape.isFilled }
            ),
            .tiles([false, true].map { filled in
                let title = filled ? "Filled" : "Outline"
                let symbol = filled ? "square.fill" : "square"
                return CaptureViewerOptionItem(
                    label: title,
                    glyph: { CaptureViewerOptionGlyphs.label(title, symbol: symbol, color: $0, scale: $1) },
                    isSelected: { store.shape.isFilled == filled },
                    select: { store.shape.isFilled = filled }
                )
            }),
        ] + fadeRow(fades))
    }

    /// Weight (regular or bold), colour, size, background.
    static func text(fades: CaptureViewerMarkupFadeControl? = nil) -> CaptureViewerOptionsController {
        CaptureViewerOptionsController(rows: [
            .tiles([false, true].map { bold in
                let title = bold ? "Bold" : "Regular"
                return CaptureViewerOptionItem(
                    label: title,
                    glyph: { CaptureViewerOptionGlyphs.text(title, pointSize: 13, bold: bold, color: $0, scale: $1) },
                    isSelected: { store.text.isBold == bold },
                    select: { store.text.isBold = bold }
                )
            }),
            .colors(current: { store.text.color }, select: { store.text.color = $0 }),
            .tiles(CaptureViewerTextSettings.sizeOptions.enumerated().map { index, size in
                CaptureViewerOptionItem(
                    label: "\(Int(size)) point text",
                    glyph: {
                        CaptureViewerOptionGlyphs.text(
                            "Aa",
                            pointSize: [11, 14, 17, 21][min(index, 3)],
                            bold: store.text.isBold,
                            color: $0,
                            scale: $1
                        )
                    },
                    isSelected: { store.text.fontSize == size },
                    select: { store.text.fontSize = size }
                )
            }),
            .optionalColors(current: { store.text.background }, select: { store.text.background = $0 }),
        ] + fadeRow(fades))
    }
}

// MARK: - Tile

/// A rounded option tile styled like the toolbar keys: a faint fill that
/// darkens on hover, presses in while held, and takes the accent tint when
/// it is the current choice.
@MainActor
final class CaptureViewerOptionTile: NSView {
    private static let heldScale: CGFloat = 0.94

    var onPress: (() -> Void)?
    /// The pointer came onto the tile or left it, enabled or not.
    var onHoverChange: ((Bool) -> Void)?
    /// A live label in place of the glyph (text or an icon that animates
    /// as it changes), coloured, pressed in and faded with the tile.
    private var label: CaptureViewerTileLabel?
    private let cornerRadius: CGFloat
    /// Different rounding at its leading and trailing ends, for tiles
    /// joined side by side; `nil` rounds all four corners alike.
    private let cornerRadii: (leading: CGFloat, trailing: CGFloat)?
    private var makeGlyph: (NSColor, CGFloat) -> CGImage?
    /// Holds the fill and glyph so the press-in scales about the centre
    /// without touching the view's own backing layer.
    private let contentLayer = CALayer()
    private let fillLayer = CAShapeLayer()
    private let glyphLayer = CALayer()
    private var palette: CaptureViewerToolKeyPalette?
    private var glyph: CGImage?
    private var selectedGlyph: CGImage?
    private var isSelected = false
    private var isHovered = false
    private var isHeld = false
    private var isEnabled = true
    /// Draws as selected while the pointer is over it, for a tile that
    /// does something (rather than one that's chosen).
    var highlightsOnHover = false {
        didSet { applyState(duration: nil) }
    }
    /// How it's drawn: chosen, or lit up by the pointer.
    private var looksSelected: Bool { isSelected || (highlightsOnHover && isHovered && isEnabled) }

    init(
        accessibilityLabel: String,
        cornerRadius: CGFloat = 8,
        cornerRadii: (leading: CGFloat, trailing: CGFloat)? = nil,
        makeGlyph: @escaping (NSColor, CGFloat) -> CGImage?
    ) {
        self.makeGlyph = makeGlyph
        self.cornerRadius = cornerRadius
        self.cornerRadii = cornerRadii
        super.init(frame: .zero)
        wantsLayer = true
        contentLayer.addSublayer(fillLayer)
        glyphLayer.contentsGravity = .center
        contentLayer.addSublayer(glyphLayer)
        layer?.addSublayer(contentLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityEnabled(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Moves (and resizes) to `newFrame`, springing there as a tool key does
    /// when it's chosen when `springs`: its fill, glyph and label with it.
    func setFrame(_ newFrame: CGRect, springs: Bool) {
        guard springs, window != nil, frame != newFrame,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let layer else {
            frame = newFrame
            return
        }
        let moving = [layer, contentLayer, fillLayer, glyphLayer]
            + [label?.view.layer, alternateLabel?.view.layer].compactMap { $0 }
        let before = moving.map { ($0.presentation()?.bounds ?? $0.bounds, $0.presentation()?.position ?? $0.position) }
        let fromPath = fillLayer.presentation()?.path ?? fillLayer.path
        frame = newFrame
        layoutSubtreeIfNeeded()
        for (moved, (bounds, position)) in zip(moving, before) {
            moved.add(captureViewerKeySpring(#keyPath(CALayer.bounds), from: NSValue(rect: bounds), to: NSValue(rect: moved.bounds)), forKey: "tile-spring-bounds")
            moved.add(captureViewerKeySpring(#keyPath(CALayer.position), from: NSValue(point: position), to: NSValue(point: moved.position)), forKey: "tile-spring-position")
        }
        fillLayer.add(captureViewerKeySpring("path", from: fromPath, to: fillLayer.path), forKey: "tile-spring-path")
    }

    /// A second face sharing the label's model (colour, press, fade), shown
    /// in its place by `showAlternateLabel`. The swap is drawn by Core
    /// Animation, so it runs smoothly however busy the main thread is.
    private var alternateLabel: CaptureViewerTileLabel?
    private var showsAlternateLabel = false
    private static let faceBlurKeyPath = "filters.faceBlur.inputRadius"

    /// Shows `primary`, and later (`showAlternateLabel`) `alternate`, both
    /// SwiftUI reading `model`, instead of a glyph.
    func setLabels<Primary: View, Alternate: View>(
        _ model: CaptureViewerTileLabelModel,
        @ViewBuilder primary: () -> Primary,
        @ViewBuilder alternate: () -> Alternate
    ) {
        setLabel(model, content: primary)
        let alternateLabel = CaptureViewerTileLabel(model: model, content: alternate())
        self.alternateLabel?.view.removeFromSuperview()
        self.alternateLabel = alternateLabel
        addSubview(alternateLabel.view)
        for face in [label?.view, alternateLabel.view].compactMap({ $0 }) {
            face.wantsLayer = true
            face.layerUsesCoreImageFilters = true
            let blur = CIFilter(name: "CIGaussianBlur")
            blur?.name = "faceBlur"
            blur?.setValue(0, forKey: kCIInputRadiusKey)
            face.layer?.filters = blur.map { [$0] }
        }
        showsAlternateLabel = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        applyFaces(animated: false)
    }

    /// Swaps to the alternate face (or back): the one going shrinks, blurs
    /// and fades as the other grows in from small and blurred.
    func showAlternateLabel(_ shown: Bool, animated: Bool) {
        guard alternateLabel != nil, shown != showsAlternateLabel else { return }
        showsAlternateLabel = shown
        applyFaces(animated: animated && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func applyFaces(animated: Bool) {
        let faces = [(label?.view, !showsAlternateLabel), (alternateLabel?.view, showsAlternateLabel)]
        for case let (view?, visible) in faces {
            guard let layer = view.layer else { continue }
            let bounds = layer.bounds
            var hidden = CATransform3DMakeTranslation(bounds.midX, bounds.midY, 0)
            hidden = CATransform3DScale(hidden, 0.25, 0.25, 1)
            hidden = CATransform3DTranslate(hidden, -bounds.midX, -bounds.midY, 0)
            let transform = visible ? CATransform3DIdentity : hidden
            let opacity: Float = visible ? 1 : 0
            let radius: CGFloat = visible ? 0 : 4
            let presentation = layer.presentation()
            // From where it is mid-swap; otherwise from its other state at
            // the key's size now (it may have been hidden at another size).
            let isSwapping = layer.animation(forKey: "face-swap-\(#keyPath(CALayer.transform))") != nil
            let fromTransform = isSwapping
                ? presentation?.transform ?? layer.transform
                : (visible ? hidden : CATransform3DIdentity)
            let from: [(String, Any?)] = [
                (#keyPath(CALayer.transform), NSValue(caTransform3D: fromTransform)),
                (#keyPath(CALayer.opacity), presentation?.opacity ?? layer.opacity),
                (Self.faceBlurKeyPath, presentation?.value(forKeyPath: Self.faceBlurKeyPath)
                    ?? layer.value(forKeyPath: Self.faceBlurKeyPath)),
            ]
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            layer.opacity = opacity
            layer.setValue(radius, forKeyPath: Self.faceBlurKeyPath)
            CATransaction.commit()
            guard animated else { continue }
            let to: [Any] = [NSValue(caTransform3D: transform), opacity, radius]
            for ((keyPath, fromValue), toValue) in zip(from, to) {
                let spring = CASpringAnimation(perceptualDuration: MotionSpec.videoPlaybackIcon, bounce: 0)
                spring.keyPath = keyPath
                spring.fromValue = fromValue
                spring.toValue = toValue
                spring.duration = spring.settlingDuration
                layer.add(spring, forKey: "face-swap-\(keyPath)")
            }
        }
    }

    /// Shows `content` (SwiftUI, reading `model`) instead of a glyph.
    func setLabel<Content: View>(_ model: CaptureViewerTileLabelModel, @ViewBuilder content: () -> Content) {
        let label = CaptureViewerTileLabel(model: model, content: content())
        self.label?.view.removeFromSuperview()
        self.label = label
        addSubview(label.view)
        makeGlyph = { _, _ in nil }
        needsLayout = true
        refreshAppearance()
    }

    override func layout() {
        super.layout()
        label?.view.frame = bounds
        alternateLabel?.view.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.bounds = bounds
        contentLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        fillLayer.frame = bounds
        if let cornerRadii {
            fillLayer.path = captureViewerRoundedPath(bounds, radii: CaptureViewerLayout.CornerRadii(
                topLeft: cornerRadii.leading,
                topRight: cornerRadii.trailing,
                bottomRight: cornerRadii.trailing,
                bottomLeft: cornerRadii.leading
            ))
        } else {
            fillLayer.path = CGPath(
                roundedRect: bounds,
                cornerWidth: min(cornerRadius, bounds.height / 2),
                cornerHeight: min(cornerRadius, bounds.height / 2),
                transform: nil
            )
        }
        glyphLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        // ⌃-click is a right-click.
        if event.modifierFlags.contains(.control), let onSecondaryPress {
            onSecondaryPress()
            return
        }
        setHeld(true)
    }

    /// A right-click (or ⌃-click), for tiles that have more to offer.
    var onSecondaryPress: (() -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        guard isEnabled, let onSecondaryPress else {
            super.rightMouseDown(with: event)
            return
        }
        onSecondaryPress()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        setHeld(bounds.contains(convert(event.locationInWindow, from: nil)))
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        setHeld(false)
        if inside { onPress?() }
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        isSelected = selected
        setAccessibilityValue(selected)
        applyState(duration: animated ? 0.16 : nil)
    }

    /// Swaps what the tile shows, e.g. a button's label as its state moves on.
    func setGlyph(accessibilityLabel: String, _ makeGlyph: @escaping (NSColor, CGFloat) -> CGImage?) {
        self.makeGlyph = makeGlyph
        setAccessibilityLabel(accessibilityLabel)
        refreshAppearance()
    }

    /// A disabled tile fades back and ignores the mouse, keeping its place.
    func setEnabled(_ enabled: Bool, animated: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        setAccessibilityEnabled(enabled)
        if !enabled {
            isHovered = false
            isHeld = false
        }
        applyState(duration: animated ? 0.2 : nil)
    }

    /// Hovered only if the pointer really is on it now (after the tile
    /// moved under, or out from under, a still pointer).
    func refreshHover() {
        guard let window else { return }
        let inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        setHovered(inside)
        if !inside { setHeld(false) }
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered, isEnabled || !hovered else { return }
        isHovered = hovered
        // Hover lights up at once; presses still animate.
        applyState(duration: nil)
    }

    private func setHeld(_ held: Bool) {
        guard isHeld != held else { return }
        isHeld = held
        applyState(duration: held ? 0.06 : 0.18)
    }

    private func refreshAppearance() {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        self.palette = palette
        let scale = window?.backingScaleFactor ?? 2
        glyphLayer.contentsScale = scale
        glyph = makeGlyph(palette.glyph, scale)
        selectedGlyph = makeGlyph(palette.selectedGlyph, scale)
        applyState(duration: nil)
    }

    private func applyState(duration: CFTimeInterval?) {
        guard let palette else { return }
        CATransaction.begin()
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        fillLayer.fillColor = palette.fill(selected: looksSelected, hovered: isHovered, held: isHeld)
        glyphLayer.contents = looksSelected ? selectedGlyph : glyph
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let scale = isHeld && !reduceMotion ? Self.heldScale : 1
        contentLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        contentLayer.opacity = isEnabled ? 1 : 0.3
        CATransaction.commit()
        if let label {
            let model = label.model
            let color = Color(nsColor: looksSelected ? palette.selectedGlyph : palette.glyph)
            let pressed = isHeld && !reduceMotion
            withAnimation(.easeOut(duration: duration ?? 0)) {
                model.color = color
                model.scale = pressed ? Self.heldScale : 1
                model.opacity = isEnabled ? 1 : 0.3
            }
        }
    }
}

// MARK: - Swatch

/// A colour dot. The current colour gets an accent ring around it, the same
/// accent that marks selection everywhere else in the viewer. With no colour
/// it is the "none" choice: an empty dot struck through.
@MainActor
final class CaptureViewerSwatchView: NSView {
    private static let ringWidth: CGFloat = 2
    private static let dotInset: CGFloat = 4

    var onPress: (() -> Void)?
    private let color: CaptureViewerAnnotationColor?
    private let ringLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private let slashLayer = CAShapeLayer()
    private var isSelected = false
    private var isHovered = false
    private var isHeld = false

    init(color: CaptureViewerAnnotationColor?) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        ringLayer.fillColor = nil
        ringLayer.lineWidth = Self.ringWidth
        layer?.addSublayer(ringLayer)
        dotLayer.fillColor = color?.nsColor.cgColor
        layer?.addSublayer(dotLayer)
        slashLayer.lineWidth = 1.5
        slashLayer.lineCap = .round
        slashLayer.isHidden = color != nil
        dotLayer.addSublayer(slashLayer)
        let title = color?.title ?? "No Background"
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.frame = bounds
        ringLayer.path = CGPath(
            ellipseIn: bounds.insetBy(dx: Self.ringWidth / 2, dy: Self.ringWidth / 2),
            transform: nil
        )
        let dotBounds = CGRect(origin: .zero, size: bounds.insetBy(dx: Self.dotInset, dy: Self.dotInset).size)
        dotLayer.bounds = dotBounds
        dotLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dotLayer.path = CGPath(ellipseIn: dotBounds, transform: nil)
        slashLayer.frame = dotBounds
        let slash = CGMutablePath()
        let inset = dotBounds.width * 0.2
        slash.move(to: CGPoint(x: dotBounds.minX + inset, y: dotBounds.minY + inset))
        slash.addLine(to: CGPoint(x: dotBounds.maxX - inset, y: dotBounds.maxY - inset))
        slashLayer.path = slash
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyState(duration: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyState(duration: nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; applyState(duration: nil) }
    override func mouseExited(with event: NSEvent) { isHovered = false; applyState(duration: nil) }

    override func mouseDown(with event: NSEvent) { isHeld = true; applyState(duration: 0.06) }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isHeld = false
        applyState(duration: 0.18)
        if inside { onPress?() }
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        isSelected = selected
        setAccessibilityValue(selected)
        applyState(duration: animated ? 0.16 : nil)
    }

    private func applyState(duration: CFTimeInterval?) {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        CATransaction.begin()
        if let duration {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        // Hover previews the ring faintly; the chosen colour gets the accent.
        ringLayer.strokeColor = isSelected
            ? palette.accent.cgColor
            : palette.neutral.withAlphaComponent(isHovered ? 0.18 : 0).cgColor
        // A hairline keeps white (and black, in dark mode) dots visible; the
        // empty "none" dot gets a firmer one so it reads as a dot at all.
        let hairline = (isDark ? NSColor.white : NSColor.black)
        if color == nil {
            dotLayer.strokeColor = hairline.withAlphaComponent(0.3).cgColor
            dotLayer.lineWidth = 1
            slashLayer.strokeColor = hairline.withAlphaComponent(0.45).cgColor
        } else {
            dotLayer.strokeColor = hairline.withAlphaComponent(0.14).cgColor
            dotLayer.lineWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let scale: CGFloat = isHeld && !reduceMotion ? 0.86 : 1
        dotLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }
}

// MARK: - Glyphs

@MainActor
enum CaptureViewerOptionGlyphs {
    /// Symbol and title side by side, in the same font as the tool popovers.
    static func label(_ title: String, symbol: String, color: NSColor, scale: CGFloat) -> CGImage? {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let text = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(configuration)
        let symbolSize = image?.size ?? .zero
        let textSize = text.size()
        let gap: CGFloat = image == nil ? 0 : 6
        let size = CGSize(
            width: ceil(symbolSize.width + gap + textSize.width),
            height: ceil(max(symbolSize.height, textSize.height))
        )
        return render(size: size, scale: scale) {
            image?.draw(in: CGRect(
                x: 0,
                y: (size.height - symbolSize.height) / 2,
                width: symbolSize.width,
                height: symbolSize.height
            ))
            text.draw(at: CGPoint(x: symbolSize.width + gap, y: (size.height - textSize.height) / 2))
        }
    }

    /// An SF Symbol on its own, e.g. the timeline's play key.
    static func symbol(_ name: String, pointSize: CGFloat, color: NSColor, scale: CGFloat) -> CGImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        let size = CGSize(width: ceil(image.size.width), height: ceil(image.size.height))
        return render(size: size, scale: scale) { image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// A word set in the system font, for weight and size choices.
    static func text(_ string: String, pointSize: CGFloat, bold: Bool, color: NSColor, scale: CGFloat) -> CGImage? {
        let text = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: pointSize, weight: bold ? .bold : .regular),
            .foregroundColor: color,
        ])
        let size = text.size()
        let canvas = CGSize(width: ceil(size.width), height: ceil(size.height))
        return render(size: canvas, scale: scale) { text.draw(at: .zero) }
    }

    /// The shape's outline on its own, as the shape tiles' only label.
    static func shape(_ kind: CaptureViewerShapeKind, color: NSColor, scale: CGFloat) -> CGImage? {
        let lineWidth: CGFloat = 1.6
        let box: CGRect
        switch kind {
        case .oval: box = CGRect(x: 0, y: 0, width: 19, height: 15)
        case .triangle: box = CGRect(x: 0, y: 0, width: 18, height: 15)
        default: box = CGRect(x: 0, y: 0, width: 20, height: 15)
        }
        let size = CGSize(width: box.width + lineWidth, height: box.height + lineWidth)
        return render(size: size, scale: scale) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            var path = CaptureViewerAnnotationGeometry.shapePath(
                CaptureViewerAnnotationKind(kind),
                in: box.offsetBy(dx: lineWidth / 2, dy: lineWidth / 2)
            )
            if kind == .roundedRectangle {
                // The markup's 20% radius reads as square at glyph size.
                path = CGPath(
                    roundedRect: box.offsetBy(dx: lineWidth / 2, dy: lineWidth / 2),
                    cornerWidth: 4.5,
                    cornerHeight: 4.5,
                    transform: nil
                )
            }
            context.addPath(path)
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.setLineJoin(.round)
            context.strokePath()
        }
    }

    /// A short rounded stroke at the given weight.
    static func stroke(thickness: CGFloat, color: NSColor, scale: CGFloat) -> CGImage? {
        let height = min(thickness, 10)
        let size = CGSize(width: 26, height: 12)
        return render(size: size, scale: scale) {
            color.setFill()
            NSBezierPath(
                roundedRect: CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height),
                xRadius: height / 2,
                yRadius: height / 2
            ).fill()
        }
    }

    private static func render(size: CGSize, scale: CGFloat, draw: () -> Void) -> CGImage? {
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: Int((size.width * scale).rounded(.up)),
                  pixelsHigh: Int((size.height * scale).rounded(.up)),
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}

// MARK: - Live tile labels

/// What a tile's live label reads to look like the tile around it.
@MainActor
final class CaptureViewerTileLabelModel: ObservableObject {
    @Published var color = Color.accentColor
    @Published var scale: CGFloat = 1
    @Published var opacity: Double = 1
    /// What it says, or which of its states it shows.
    @Published var text: String
    @Published var isOn = false

    init(text: String = "") {
        self.text = text
    }
}

@MainActor
private final class CaptureViewerTileLabel {
    let model: CaptureViewerTileLabelModel
    let view: NSView

    init<Content: View>(model: CaptureViewerTileLabelModel, content: Content) {
        self.model = model
        let hosting = CaptureViewerPassThroughHostingView(rootView: CaptureViewerTileLabelBody(model: model, content: content))
        hosting.safeAreaRegions = []
        view = hosting
    }
}

private struct CaptureViewerTileLabelBody<Content: View>: View {
    @ObservedObject var model: CaptureViewerTileLabelModel
    let content: Content

    var body: some View {
        content
            .foregroundStyle(model.color)
            .scaleEffect(model.scale)
            .opacity(model.opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The tiles sit in the top bar, whose height SwiftUI would
            // otherwise keep clear, pushing the label out below its tile.
            .ignoresSafeArea()
    }
}

/// Clicks go to the tile underneath.
private final class CaptureViewerPassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Save's words, rolling from one to the next like changing numbers.
struct CaptureViewerSaveLabel: View {
    @ObservedObject var model: CaptureViewerTileLabelModel

    var body: some View {
        Text(model.text)
            .font(.system(size: NSFont.systemFontSize))
            .monospacedDigit()
            .contentTransition(.numericText())
            // Centred inside the animation, so the word glides to its new
            // width as its letters roll, rather than jumping first.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.snappy(duration: 0.3), value: model.text)
    }
}

/// The copy icon, swapping to a tick (and back) the way the corner
/// preview's play and pause icons swap: shrinking away blurred as the
/// other grows in.
struct CaptureViewerCopyLabel: View {
    @ObservedObject var model: CaptureViewerTileLabelModel

    var body: some View {
        ZStack {
            if model.isOn {
                Image(systemName: "checkmark")
                    .transition(.captureViewerIconSwap)
            } else {
                Image(systemName: "doc.on.doc")
                    .transition(.captureViewerIconSwap)
            }
        }
        .font(.system(size: 11, weight: .medium))
        // One box for both (the copy icon is the bigger), so nothing
        // resizes mid-swap and both grow and shrink about the same middle.
        .frame(width: 16, height: 16)
        .animation(.spring(duration: MotionSpec.videoPlaybackIcon, bounce: 0), value: model.isOn)
    }
}

private struct CaptureViewerIconSwap: ViewModifier {
    let isVisible: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .scaleEffect(isVisible ? 1 : 0.25)
            .blur(radius: isVisible ? 0 : 4)
    }
}

extension AnyTransition {
    /// One icon shrinking away blurred as the next grows in.
    static var captureViewerIconSwap: AnyTransition {
        .modifier(active: CaptureViewerIconSwap(isVisible: false), identity: CaptureViewerIconSwap(isVisible: true))
    }
}
