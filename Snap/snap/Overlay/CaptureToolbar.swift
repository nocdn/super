//
//  CaptureToolbar.swift
//  snap
//
//  A floating bar along the bottom of the screen with every way to capture:
//  pictures (area, window, screen, page, full page), recordings (area,
//  screen), measuring, text and colour. Pictures and recordings each end
//  in a settings key for their saved settings; right-clicking a key picks
//  options for that one capture, then starts it. In the capture viewer's
//  style: its grey keys, rounded to match the bar at each end, names in a
//  popover on hover, and options in a native popover.
//
//  It takes the keys while it's up, as Spotlight does, without making Snap
//  the app in front: that app stays frontmost, so Window and Page capture
//  it, and the bar's popovers draw as they should (a popover in an app
//  without focus is drawn dimmed, dark at the top). A key's press hides the
//  bar, then does what it says; the keys go back to that app.
//

import AppKit
import QuartzCore
import SharedUI

@MainActor
final class CaptureToolbarController {
    static let shared = CaptureToolbarController()

    private var panel: CaptureToolbarPanel?
    private(set) var isShown = false

    /// The toolbar's shortcut: shows it, or hides it if it's up.
    func toggle() {
        isShown ? hide() : show()
    }

    /// Along the bottom of the screen the pointer is on.
    func show() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let panel = panel ?? CaptureToolbarPanel { [weak self] in self?.hide() }
        self.panel = panel
        panel.present(on: screen)
        isShown = true
        HotkeyManager.shared.setCaptureToolbarShown(true)
    }

    /// Escape, ×, the shortcut, or a key doing its job.
    func hide(completion: (() -> Void)? = nil) {
        guard isShown, let panel else {
            completion?()
            return
        }
        isShown = false
        HotkeyManager.shared.setCaptureToolbarShown(false)
        panel.dismiss(completion: completion)
    }

    /// Escape: closes the options first, then the bar.
    func handleEscape() -> Bool {
        guard isShown, let panel else { return false }
        if !panel.closeOptions() {
            hide()
        }
        return true
    }
}

// MARK: - Panel

@MainActor
private final class CaptureToolbarPanel: NSPanel {
    static let bottomGap: CGFloat = 20

    private let barView: CaptureToolbarView

    init(onClose: @escaping () -> Void) {
        barView = CaptureToolbarView(onClose: onClose)
        super.init(
            contentRect: CGRect(origin: .zero, size: barView.frame.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        contentView = barView
        var policy = OverlayWindowPolicy.interactive
        policy.ignoresCycle = true
        policy.floatingPanel = true
        // Enumerable, so captures leave it out by its number.
        policy.sharingType = .readOnly
        WindowConfiguration.apply(policy, to: self)
        hasShadow = true
    }

    // Key without activating Snap (it's a non-activating panel).
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Escape when the bar has the keys (the global Escape usually gets
    /// there first).
    override func cancelOperation(_ sender: Any?) {
        _ = CaptureToolbarController.shared.handleEscape()
    }

    func present(on screen: NSScreen) {
        barView.refresh()
        let size = barView.frame.size
        let visible = screen.visibleFrame
        let target = CGRect(
            x: (visible.midX - size.width / 2).rounded(),
            y: visible.minY + Self.bottomGap,
            width: size.width,
            height: size.height
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isAppearing = !isVisible || alphaValue < 1
        if isAppearing {
            setFrame(reduceMotion ? target : target.offsetBy(dx: 0, dy: -Self.entranceRise), display: false)
            alphaValue = 0
        }
        orderFrontRegardless()
        makeKey()
        invalidateShadow()
        let duration: CFTimeInterval = reduceMotion ? 0.15 : 0.24
        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
        if isAppearing, !reduceMotion {
            barView.growIn(from: Self.entranceScale, duration: duration, timing: timing)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = timing
            animator().setFrame(target, display: true)
            animator().alphaValue = 1
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.invalidateShadow() }
        }
    }

    /// How far it rises, and how small it starts, as it comes in.
    private static let entranceRise: CGFloat = 6
    private static let entranceScale: CGFloat = 0.95

    func dismiss(completion: (() -> Void)?) {
        barView.dismissPopovers()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                if self?.alphaValue == 0 { self?.orderOut(nil) }
                completion?()
            }
        }
    }

    /// Whether there were options open to close.
    func closeOptions() -> Bool {
        barView.closeOptions()
    }
}

// MARK: - Bar

@MainActor
private final class CaptureToolbarView: NSView {
    static let height: CGFloat = 52
    static let padding: CGFloat = 8
    static let keyWidth: CGFloat = 44
    static let keyGap: CGFloat = 6
    /// Between groups, with a thin line in the middle.
    static let groupGap: CGFloat = 17
    static let keyRadius: CGFloat = 8
    /// Concentric with the bar's round ends.
    static var outerKeyRadius: CGFloat { height / 2 - padding }

    /// What a key's options are about.
    private enum OptionsKind {
        case picture, recording, text, color
    }

    private struct Key {
        let title: String
        let symbol: String
        /// Its global shortcut, shown in its name.
        let shortcut: AppShortcutAction?
        /// Its options, for a right-click (one capture only).
        let options: OptionsKind?
        let run: () async -> Void
    }

    private enum Slot {
        case key(Key)
        /// The saved settings for a group's keys.
        case settings(OptionsKind)
        case close
    }

    private let onClose: () -> Void
    private var tiles: [(tile: CaptureViewerOptionTile, key: Key?)] = []
    private var settingsTiles: [(tile: CaptureViewerOptionTile, kind: OptionsKind)] = []
    private var separators: [CALayer] = []
    private let outlineLayer = CALayer()
    private let highlightLayer = CALayer()
    private let hint = CaptureViewerOptionHint()
    private var optionsPopover: NSPopover?
    private var optionsController: CaptureViewerOptionsController?
    /// The key the open options came from (shown selected meanwhile).
    private weak var optionsAnchor: CaptureViewerOptionTile?
    private var outsideClickMonitor: Any?

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        highlightLayer.cornerCurve = .continuous
        layer?.addSublayer(highlightLayer)
        outlineLayer.cornerCurve = .continuous
        layer?.addSublayer(outlineLayer)
        build()
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static var groups: [[Slot]] {
        [
            [
                .key(Key(title: "Capture Area", symbol: "rectangle.dashed", shortcut: .screenshotSelection, options: .picture) {
                    await SystemScreenshotService.captureSelectionToClipboard()
                }),
                .key(Key(title: "Capture Window", symbol: "macwindow", shortcut: .screenshotWindow, options: .picture) {
                    await SystemScreenshotService.captureActiveWindowToClipboard()
                }),
                .key(Key(title: "Capture Screen", symbol: "menubar.dock.rectangle", shortcut: .screenshotScreen, options: .picture) {
                    await SystemScreenshotService.captureScreenToClipboard()
                }),
                .key(Key(title: "Capture Page", symbol: "globe", shortcut: .screenshotPage, options: .picture) {
                    await SystemScreenshotService.captureBrowserPageToClipboard()
                }),
                .key(Key(title: "Capture Full Page", symbol: "scroll", shortcut: .screenshotFullPage, options: .picture) {
                    await SystemScreenshotService.captureBrowserFullPageToClipboard()
                }),
                .settings(.picture),
            ],
            [
                .key(Key(title: "Record Area", symbol: "rectangle.dashed.badge.record", shortcut: .selectionRecording, options: .recording) {
                    await SelectionRecordingService.selectAndStart()
                }),
                .key(Key(title: "Record Screen", symbol: "menubar.dock.rectangle.badge.record", shortcut: .fullScreenRecording, options: .recording) {
                    await FullScreenRecordingService.shared.start()
                }),
                .settings(.recording),
            ],
            [
                .key(Key(title: "Measure", symbol: "ruler", shortcut: .toggleMeasure, options: nil) {
                    AppState.shared.toggleMeasuring()
                }),
                .key(Key(title: "Copy Text", symbol: "text.viewfinder", shortcut: .recognizeText, options: .text) {
                    await SystemScreenshotService.recognizeSelectionToClipboard()
                }),
                .key(Key(title: "Pick Color", symbol: "eyedropper", shortcut: .pickColor, options: .color) {
                    ColorSamplerService.shared.pickColor()
                }),
            ],
            [.close],
        ]
    }

    private func build() {
        let groups = Self.groups
        let slotCount = groups.reduce(0) { $0 + $1.count }
        var x = Self.padding
        var index = 0
        for (groupIndex, group) in groups.enumerated() {
            if groupIndex > 0 {
                let line = CALayer()
                line.frame = CGRect(x: (x - Self.keyGap + Self.groupGap / 2).rounded() - 0.5, y: 16, width: 1, height: Self.height - 32)
                layer?.addSublayer(line)
                separators.append(line)
                x += Self.groupGap - Self.keyGap
            }
            for slot in group {
                let leading = index == 0 ? Self.outerKeyRadius : Self.keyRadius
                let trailing = index == slotCount - 1 ? Self.outerKeyRadius : Self.keyRadius
                let tile: CaptureViewerOptionTile
                switch slot {
                case .key(let key):
                    tile = Self.makeTile(key.title, symbol: key.symbol, radii: (leading, trailing))
                    tile.onPress = { [weak self] in self?.perform(key, with: nil) }
                    if key.options != nil {
                        tile.onSecondaryPress = { [weak self, weak tile] in
                            guard let self, let tile else { return }
                            self.showOneTimeOptions(for: key, from: tile)
                        }
                    }
                    tiles.append((tile, key))
                case .settings(let kind):
                    let title = kind == .picture ? "Capture Settings" : "Recording Settings"
                    tile = Self.makeTile(title, symbol: "slider.horizontal.3", radii: (leading, trailing))
                    tile.onPress = { [weak self, weak tile] in
                        guard let self, let tile else { return }
                        self.showSettings(kind, from: tile)
                    }
                    // A right-click opens them too, as on the other keys.
                    tile.onSecondaryPress = tile.onPress
                    settingsTiles.append((tile, kind))
                    tiles.append((tile, nil))
                case .close:
                    tile = Self.makeTile("Close", symbol: "xmark", radii: (leading, trailing))
                    tile.onPress = { [weak self] in self?.onClose() }
                    tiles.append((tile, nil))
                }
                tile.frame = CGRect(x: x, y: Self.padding, width: Self.keyWidth, height: Self.height - Self.padding * 2)
                tile.onHoverChange = { [weak self, weak tile] hovered in
                    guard let self, let tile else { return }
                    self.hover(tile, hovered)
                }
                addSubview(tile)
                x += Self.keyWidth + Self.keyGap
                index += 1
            }
        }
        frame = CGRect(x: 0, y: 0, width: x - Self.keyGap + Self.padding, height: Self.height)
    }

    private static func makeTile(_ title: String, symbol: String, radii: (CGFloat, CGFloat)) -> CaptureViewerOptionTile {
        CaptureViewerOptionTile(accessibilityLabel: title, cornerRadii: radii) { color, scale in
            CaptureViewerOptionGlyphs.symbol(symbol, pointSize: 14, color: color, scale: scale)
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let hairline = 1 / max(1, window?.backingScaleFactor ?? 2)
        outlineLayer.frame = bounds
        outlineLayer.cornerRadius = Self.height / 2
        outlineLayer.borderWidth = hairline
        highlightLayer.frame = bounds.insetBy(dx: hairline, dy: hairline)
        highlightLayer.cornerRadius = Self.height / 2 - hairline
        highlightLayer.borderWidth = hairline
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let appearance = effectiveAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = CaptureViewerStyle.windowBackgroundColor(for: appearance)
        outlineLayer.borderColor = CaptureViewerStyle.windowOuterOutlineColor(for: appearance)
        highlightLayer.borderColor = CaptureViewerStyle.windowInnerHighlightColor(for: appearance)
        var separator = NSColor.separatorColor.cgColor
        appearance.performAsCurrentDrawingAppearance { separator = NSColor.separatorColor.cgColor }
        separators.forEach { $0.backgroundColor = separator }
        CATransaction.commit()
    }

    /// Grows from `scale` to full size about its middle, as it comes in.
    func growIn(from scale: CGFloat, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        guard let layer else { return }
        // A view's layer turns about its corner; turn this one about the middle.
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        var start = CATransform3DMakeTranslation(middle.x, middle.y, 0)
        start = CATransform3DScale(start, scale, scale, 1)
        start = CATransform3DTranslate(start, -middle.x, -middle.y, 0)
        let grow = CABasicAnimation(keyPath: #keyPath(CALayer.transform))
        grow.fromValue = NSValue(caTransform3D: start)
        grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        grow.duration = duration
        grow.timingFunction = timing
        layer.add(grow, forKey: "capture-toolbar-entrance")
    }

    /// Before showing: recording keys (and their settings) only when
    /// nothing is recording.
    func refresh() {
        let recording = Self.isRecording
        for (tile, key) in tiles where key?.options == .recording {
            tile.setEnabled(!recording, animated: false)
        }
        optionsController?.refresh()
    }

    private static var isRecording: Bool {
        FullScreenRecordingService.shared.isActive
            || MeasurementSession.shared.isSelectionRecordingActive
            || RegionRecorder.shared.isActive
    }

    // MARK: Keys

    private func hover(_ tile: CaptureViewerOptionTile, _ hovered: Bool) {
        guard hovered, tile !== optionsAnchor else {
            hint.hover(nil)
            return
        }
        let key = tiles.first { $0.tile === tile }?.key
        let title = key?.title ?? tile.accessibilityLabel() ?? ""
        let shortcut = key?.shortcut.flatMap { AppSettings.shared.shortcut(for: $0)?.displayString }
        hint.hover((title, shortcut, tile))
    }

    /// Out of the way first, then the capture, so nothing of the bar is
    /// in it or in the way of choosing an area. `options` are for this
    /// capture only.
    private func perform(_ key: Key, with options: CaptureOptions?) {
        hint.dismiss()
        CaptureToolbarController.shared.hide {
            Task { @MainActor in
                if let options {
                    await AppSettings.shared.withCaptureOptions(options) { await key.run() }
                } else {
                    await key.run()
                }
            }
        }
    }

    // MARK: Options

    /// A group's settings key: the saved settings, changed as they're picked.
    private func showSettings(_ kind: OptionsKind, from tile: CaptureViewerOptionTile) {
        let settings = AppSettings.shared
        let rows = Self.optionRows(
            kind,
            get: { settings.savedCaptureOptions },
            set: { settings.save($0) },
            refresh: { [weak self] in self?.optionsController?.refresh() }
        )
        showPopover(rows, from: tile)
    }

    /// A right-click: the same options, starting from the saved ones, for
    /// this capture only, and the key itself at the bottom to start it.
    private func showOneTimeOptions(for key: Key, from tile: CaptureViewerOptionTile) {
        guard let kind = key.options else { return }
        final class Choice { var options = AppSettings.shared.savedCaptureOptions }
        let choice = Choice()
        var rows = Self.optionRows(
            kind,
            get: { choice.options },
            set: { choice.options = $0 },
            refresh: { [weak self] in self?.optionsController?.refresh() }
        )
        rows.append(.tiles([
            CaptureViewerOptionItem(
                label: key.title,
                glyph: { CaptureViewerOptionGlyphs.label(key.title, symbol: key.symbol, color: $0, scale: $1) },
                isSelected: { false },
                select: { [weak self] in
                    guard let self else { return }
                    self.closeOptions()
                    self.perform(key, with: choice.options)
                },
                highlightsOnHover: true
            ),
        ]))
        showPopover(rows, from: tile)
    }

    /// Options in a native popover above `tile`; the same key again (or
    /// a click elsewhere) closes it.
    private func showPopover(_ rows: [CaptureViewerOptionRow], from tile: CaptureViewerOptionTile) {
        let sameKey = tile === optionsAnchor
        closeOptions()
        guard !sameKey else { return }
        hint.dismiss()
        let controller = CaptureViewerOptionsController(rows: rows)
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.show(relativeTo: tile.bounds, of: tile, preferredEdge: .maxY)
        if let popoverWindow = controller.view.window {
            // Above the bar, and left out of captures as it is.
            popoverWindow.level = window?.level ?? .screenSaver
            CaptureExclusionRegistry.shared.register(popoverWindow)
        }
        optionsPopover = popover
        optionsController = controller
        optionsAnchor = tile
        tile.setSelected(true, animated: true)
        // A click anywhere else (in another app) closes them.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.closeOptions() }
        }
    }

    @discardableResult
    func closeOptions() -> Bool {
        guard let optionsPopover else { return false }
        optionsPopover.close()
        self.optionsPopover = nil
        optionsController = nil
        optionsAnchor?.setSelected(false, animated: true)
        optionsAnchor = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
        return true
    }

    func dismissPopovers() {
        hint.dismiss()
        optionsPopover?.animates = false
        closeOptions()
    }

    /// The options for one kind of capture, read with `get` and changed
    /// with `set` (the saved settings, or one capture's own).
    private static func optionRows(
        _ kind: OptionsKind,
        get: @escaping () -> CaptureOptions,
        set: @escaping (CaptureOptions) -> Void,
        refresh: @escaping () -> Void
    ) -> [CaptureViewerOptionRow] {
        func text(_ title: String) -> (NSColor, CGFloat) -> CGImage? {
            { CaptureViewerOptionGlyphs.text(title, pointSize: NSFont.systemFontSize, bold: false, color: $0, scale: $1) }
        }
        func label(_ title: String, _ symbol: String) -> (NSColor, CGFloat) -> CGImage? {
            { CaptureViewerOptionGlyphs.label(title, symbol: symbol, color: $0, scale: $1) }
        }
        func item(
            _ title: String,
            glyph: @escaping (NSColor, CGFloat) -> CGImage?,
            isSelected: @escaping (CaptureOptions) -> Bool,
            change: @escaping (inout CaptureOptions) -> Void
        ) -> CaptureViewerOptionItem {
            CaptureViewerOptionItem(label: title, glyph: glyph, isSelected: { isSelected(get()) }, select: {
                var options = get()
                change(&options)
                set(options)
                refresh()
            })
        }
        let notRecording: () -> Bool = { !isRecording }
        switch kind {
        case .picture:
            return [
                .label { "Cursor" },
                .tiles([
                    item("Hide Cursor", glyph: label("Hidden", "cursorarrow.slash"),
                         isSelected: { !$0.pictureIncludesCursor }, change: { $0.pictureIncludesCursor = false }),
                    item("Show Cursor", glyph: label("Shown", "cursorarrow"),
                         isSelected: { $0.pictureIncludesCursor }, change: { $0.pictureIncludesCursor = true }),
                ]),
                .label { "After capturing" },
                .tiles([
                    item("Copy Automatically", glyph: label("Copy", "doc.on.doc"),
                         isSelected: { $0.pictureAutomaticallyCopies }, change: { $0.pictureAutomaticallyCopies.toggle() }),
                    item("Save Automatically", glyph: label("Save", "square.and.arrow.down"),
                         isSelected: { $0.pictureAutomaticallySaves }, change: { $0.pictureAutomaticallySaves.toggle() }),
                ]),
            ]
        case .recording:
            let frameRates: [RecordingFrameRate] = [.fps24, .fps30, .fps60, .fps120]
            return [
                .label { "Recording format" },
                .tiles(RecordingFormat.allCases.map { format in
                    item(format.rawValue.uppercased(), glyph: text(format.rawValue.uppercased()),
                         isSelected: { $0.recordingFormat == format }, change: { $0.recordingFormat = format })
                }, isEnabled: notRecording),
                .label { "Frame rate" },
                .tiles(frameRates.map { rate in
                    item(rate.displayName, glyph: text("\(rate.rawValue)"),
                         isSelected: { $0.recordingFrameRate == rate }, change: { $0.recordingFrameRate = rate })
                }, isEnabled: notRecording),
                .label { "Sound" },
                .tiles([
                    item("No Sound", glyph: label("Off", "speaker.slash"),
                         isSelected: { !$0.recordingAudioEnabled }, change: { $0.recordingAudioEnabled = false }),
                    item("Internal Sound", glyph: label("Mac", "speaker.wave.2"),
                         isSelected: { $0.recordingAudioEnabled && $0.recordingAudioSource == .internalAudio },
                         change: {
                             $0.recordingAudioSource = .internalAudio
                             $0.recordingAudioEnabled = true
                         }),
                    item("Microphone", glyph: label("Mic", "mic"),
                         isSelected: { $0.recordingAudioEnabled && $0.recordingAudioSource == .microphone },
                         change: {
                             $0.recordingAudioSource = .microphone
                             $0.recordingAudioEnabled = true
                         }),
                ], isEnabled: notRecording),
                .label { "Size" },
                .tiles(RecordingScale.allCases.map { scale in
                    item(scale.displayName, glyph: text(scale.displayName),
                         isSelected: { $0.recordingScale == scale }, change: { $0.recordingScale = scale })
                }, isEnabled: notRecording),
            ]
        case .text:
            return [
                .label { "Recognition" },
                .tiles(OCRRecognitionMode.allCases.map { mode in
                    item(mode.displayName, glyph: text(mode.displayName),
                         isSelected: { $0.ocrRecognitionMode == mode }, change: { $0.ocrRecognitionMode = mode })
                }),
                .label { "Line breaks" },
                .tiles([
                    item("Keep Line Breaks", glyph: label("Keep", "text.alignleft"),
                         isSelected: { !$0.automaticallyStripOCRLineBreaks }, change: { $0.automaticallyStripOCRLineBreaks = false }),
                    item("Join Lines", glyph: label("Join", "text.justify.leading"),
                         isSelected: { $0.automaticallyStripOCRLineBreaks }, change: { $0.automaticallyStripOCRLineBreaks = true }),
                ], isEnabled: { get().ocrRecognitionMode != .llm }),
            ]
        case .color:
            return [
                .label { "Copy as" },
                .tiles(ColorCopyFormat.allCases.map { format in
                    item(format.displayName, glyph: text(format.displayName),
                         isSelected: { $0.colorCopyFormat == format }, change: { $0.colorCopyFormat = format })
                }),
            ]
        }
    }
}
