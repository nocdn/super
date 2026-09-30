//
//  CaptureViewerTimelineView.swift
//  snap
//
//  The video editor's timeline, a row between the video and its tool keys.
//  Each segment of the edit is a run of the video's frames with rounded
//  ends, framed in the accent colour; its handles drag in from either end
//  to trim it, with the cut-off parts dimmed. Clicking a segment selects it
//  (the others' frames fade back) and moves the playhead there; dragging
//  scrubs. Keyframes are diamonds on the track's top edge: click one to
//  select it and jump there, drag it to move it within its segment. While
//  dragging, a popover above shows the time under the pointer.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerTimelineView: NSView {
    private static let handleWidth: CGFloat = 12.5
    /// Keyframe diamonds: the side of the square turned on its corner, and
    /// how near the pointer must be to grab one.
    private static let keyframeSide: CGFloat = 9
    private static let keyframeReach: CGFloat = 8
    private static let borderWidth: CGFloat = 3
    /// The track's corners and the outer corners of each segment's frame;
    /// the frames' rounded ends inside it are rounded less.
    private static let trackCornerRadius: CGFloat = 8
    private static let stripCornerRadius: CGFloat = 5
    /// Handles are easier to grab than they look.
    private static let handleSlop: CGFloat = 6

    private enum Drag {
        /// `offset` keeps the handle where it was grabbed rather than
        /// jumping its edge to the pointer; `before` is what undo restores.
        case start(UUID, offset: CGFloat, before: CaptureViewerVideoEdit)
        case end(UUID, offset: CGFloat, before: CaptureViewerVideoEdit)
        case keyframe(UUID, offset: CGFloat, before: CaptureViewerVideoEdit)
        case scrub
    }

    /// The playhead was clicked or dragged to a time.
    var onScrub: ((Double) -> Void)?
    /// A handle moved; the time is the handle's, to show that frame.
    var onEditChange: ((CaptureViewerVideoEdit, Double) -> Void)?
    /// A drag finished having changed the edit from `before`.
    var onEditCommit: ((_ before: CaptureViewerVideoEdit, _ actionName: String) -> Void)?

    private let viewerLayout: CaptureViewerLayout
    private(set) var edit = CaptureViewerVideoEdit(duration: 0)
    private(set) var selectedSegmentID: UUID?
    /// A keyframe or a segment is selected, never both.
    private(set) var selectedKeyframeID: UUID?
    private var playhead: Double = 0
    private var thumbnails: [CGImage] = []
    private var drag: Drag?

    private let trackLayer = CALayer()
    private let trackMask = CAShapeLayer()
    /// One per segment: its frames, rounded, with the dimming inside.
    private var stripLayers: [CALayer] = []
    private var dimLayers: [CAShapeLayer] = []
    /// What the strips were built for, so trimming doesn't rebuild them.
    private var builtStrips: (slots: [ClosedRange<Double>], size: CGSize, thumbnails: Int)?
    private let mutedFrameLayer = CAShapeLayer()
    private let frameLayer = CAShapeLayer()
    private let gripLayer = CAShapeLayer()
    private let playheadLayer = CAShapeLayer()
    /// Above the track rather than in it, so the diamonds can sit across
    /// its top edge.
    private let keyframeLayer = CAShapeLayer()
    private let selectedKeyframeLayer = CAShapeLayer()
    private let timeBubble = NSPopover()
    private let timeLabel = NSTextField(labelWithString: "")

    init(layout: CaptureViewerLayout) {
        viewerLayout = layout
        super.init(frame: .zero)
        wantsLayer = true
        trackLayer.mask = trackMask
        layer?.addSublayer(trackLayer)
        for shape in [mutedFrameLayer, frameLayer] {
            shape.fillRule = .evenOdd
            trackLayer.addSublayer(shape)
        }
        gripLayer.fillColor = NSColor.white.cgColor
        trackLayer.addSublayer(gripLayer)
        playheadLayer.fillColor = NSColor.white.cgColor
        playheadLayer.strokeColor = NSColor.black.withAlphaComponent(0.25).cgColor
        playheadLayer.lineWidth = 0.5
        playheadLayer.shadowColor = NSColor.black.cgColor
        playheadLayer.shadowOpacity = 0.3
        playheadLayer.shadowRadius = 1.5
        playheadLayer.shadowOffset = .zero
        trackLayer.addSublayer(playheadLayer)
        for shape in [keyframeLayer, selectedKeyframeLayer] {
            shape.lineWidth = 1.5
            shape.lineJoin = .round
            shape.shadowColor = NSColor.black.cgColor
            shape.shadowOpacity = 0.25
            shape.shadowRadius = 1.5
            shape.shadowOffset = CGSize(width: 0, height: -0.5)
            layer?.addSublayer(shape)
        }
        configureTimeBubble()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Timeline")
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(systemColorsDidChange(_:)),
            name: NSColor.systemColorsDidChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: State

    func setEdit(_ edit: CaptureViewerVideoEdit) {
        self.edit = edit
        if let selectedSegmentID, edit.index(of: selectedSegmentID) == nil {
            self.selectedSegmentID = nil
        }
        if let selectedKeyframeID, !edit.visibleKeyframes.contains(where: { $0.keyframe.id == selectedKeyframeID }) {
            self.selectedKeyframeID = nil
        }
        updateLayers()
    }

    /// Returns whether the selection changed.
    @discardableResult
    func setSelectedSegment(_ id: UUID?) -> Bool {
        guard selectedSegmentID != id || (id != nil && selectedKeyframeID != nil) else { return false }
        selectedSegmentID = id
        if id != nil { selectedKeyframeID = nil }
        updateLayers()
        return true
    }

    /// Returns whether the selection changed.
    @discardableResult
    func setSelectedKeyframe(_ id: UUID?) -> Bool {
        guard selectedKeyframeID != id else { return false }
        selectedKeyframeID = id
        if id != nil { selectedSegmentID = nil }
        updateLayers()
        return true
    }

    func setPlayhead(_ time: Double) {
        // A drag owns the playhead until it lets go.
        guard drag == nil else { return }
        playhead = time
        updatePlayhead()
    }

    func setThumbnails(_ images: [CGImage]) {
        thumbnails = images
        builtStrips = nil
        updateLayers()
    }

    // MARK: Layout

    /// The full width between the side paddings, below the gap that
    /// separates it from the video.
    private var trackFrame: CGRect {
        let padding = viewerLayout.padding
        return CGRect(
            x: padding,
            y: 0,
            width: max(0, bounds.width - padding * 2),
            height: max(0, bounds.height - padding)
        )
    }

    private var geometry: CaptureViewerTimelineGeometry {
        CaptureViewerTimelineGeometry(
            width: trackFrame.width,
            handleWidth: Self.handleWidth,
            slots: edit.segments.map(\.slot)
        )
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let track = trackFrame
        trackLayer.frame = track
        trackMask.frame = CGRect(origin: .zero, size: track.size)
        trackMask.path = CGPath(
            roundedRect: CGRect(origin: .zero, size: track.size),
            cornerWidth: Self.trackCornerRadius,
            cornerHeight: Self.trackCornerRadius,
            transform: nil
        )
        for sublayer in [mutedFrameLayer, frameLayer, gripLayer, playheadLayer] {
            sublayer.frame = CGRect(origin: .zero, size: track.size)
        }
        keyframeLayer.frame = bounds
        selectedKeyframeLayer.frame = bounds
        CATransaction.commit()
        refreshAppearance()
        updateLayers()
    }

    /// Rebuilds each segment's run of frames when the segments or the size
    /// change. Frames tile at the video's aspect ratio, each showing the
    /// thumbnail nearest its time.
    private func rebuildStripsIfNeeded(_ geometry: CaptureViewerTimelineGeometry) {
        let size = trackFrame.size
        let slots = edit.segments.map(\.slot)
        if let built = builtStrips, built.slots == slots, built.size == size, built.thumbnails == thumbnails.count {
            return
        }
        builtStrips = (slots, size, thumbnails.count)
        stripLayers.forEach { $0.removeFromSuperlayer() }
        stripLayers = []
        dimLayers = []
        let scale = window?.backingScaleFactor ?? 2
        let aspect = thumbnails.first.map { CGFloat($0.width) / CGFloat(max(1, $0.height)) } ?? 16 / 9
        let tileWidth = max(8, size.height * aspect)
        for (slot, strip) in zip(slots, geometry.strips) {
            let stripLayer = CALayer()
            stripLayer.masksToBounds = true
            stripLayer.cornerRadius = Self.stripCornerRadius
            stripLayer.cornerCurve = .continuous
            stripLayer.frame = CGRect(x: strip.minX, y: 0, width: strip.width, height: size.height)
            if !thumbnails.isEmpty, strip.width > 0, edit.duration > 0 {
                let count = Int((strip.width / tileWidth).rounded(.up))
                for index in 0..<count {
                    // The middle of the part of the tile that shows, so the
                    // last one never shows a frame past the segment's end.
                    let tileMinX = CGFloat(index) * tileWidth
                    let fraction = (tileMinX + min(tileMinX + tileWidth, strip.width)) / 2 / strip.width
                    let time = slot.lowerBound + Double(fraction) * (slot.upperBound - slot.lowerBound)
                    let nearest = min(thumbnails.count - 1, Int(time / edit.duration * Double(thumbnails.count)))
                    let tile = CALayer()
                    tile.contentsGravity = .resizeAspectFill
                    tile.masksToBounds = true
                    tile.contents = thumbnails[nearest]
                    tile.contentsScale = scale
                    // Whole points, overlapping a little, so no hairline
                    // shows between neighbouring frames.
                    tile.frame = CGRect(x: tileMinX.rounded(.down), y: 0, width: tileWidth.rounded(.up) + 1, height: size.height)
                    stripLayer.addSublayer(tile)
                }
            }
            // The dimming of cut-off frames sits inside the rounded ends.
            let dim = CAShapeLayer()
            dim.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
            dim.frame = stripLayer.bounds
            stripLayer.addSublayer(dim)
            trackLayer.insertSublayer(stripLayer, below: mutedFrameLayer)
            stripLayers.append(stripLayer)
            dimLayers.append(dim)
        }
    }

    private func updateLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let geometry = geometry
        rebuildStripsIfNeeded(geometry)
        let height = trackFrame.height
        let hasVideo = edit.duration > 0
        for sublayer in [mutedFrameLayer, frameLayer, gripLayer] {
            sublayer.isHidden = !hasVideo
        }
        guard hasVideo else { return }
        let border = Self.borderWidth
        let handle = Self.handleWidth
        let frames = CGMutablePath()
        let mutedFrames = CGMutablePath()
        let grips = CGMutablePath()
        let gripHeight = min(14, height * 0.4)
        for (index, segment) in edit.segments.enumerated() {
            let strip = geometry.strips[index]
            let startX = geometry.x(for: segment.start, in: index)
            let endX = geometry.x(for: segment.end, in: index)
            if dimLayers.indices.contains(index) {
                let dim = CGMutablePath()
                dim.addRect(CGRect(x: 0, y: 0, width: max(0, startX - strip.minX), height: height))
                dim.addRect(CGRect(x: endX - strip.minX, y: 0, width: max(0, strip.minX + strip.width - endX), height: height))
                dimLayers[index].path = dim
            }
            // Everyone's frame is full colour until one is selected.
            let target = selectedSegmentID == nil || selectedSegmentID == segment.id ? frames : mutedFrames
            target.addPath(CGPath(
                roundedRect: CGRect(x: startX - handle, y: 0, width: endX - startX + handle * 2, height: height),
                cornerWidth: Self.trackCornerRadius,
                cornerHeight: Self.trackCornerRadius,
                transform: nil
            ))
            target.addPath(CGPath(
                roundedRect: CGRect(x: startX, y: border, width: max(0, endX - startX), height: max(0, height - border * 2)),
                cornerWidth: min(2, (endX - startX) / 2),
                cornerHeight: 2,
                transform: nil
            ))
            for centerX in [startX - handle / 2, endX + handle / 2] {
                grips.addPath(CGPath(
                    roundedRect: CGRect(x: centerX - 1.25, y: (height - gripHeight) / 2, width: 2.5, height: gripHeight),
                    cornerWidth: 1.25,
                    cornerHeight: 1.25,
                    transform: nil
                ))
            }
        }
        frameLayer.path = frames
        mutedFrameLayer.path = mutedFrames
        gripLayer.path = grips
        updateKeyframes(geometry)
        updatePlayhead()
    }

    /// Where a keyframe's diamond is centred, in this view: on the track's
    /// top edge at its time.
    private func keyframeCenter(_ keyframe: CaptureViewerVideoKeyframe, in segment: Int, _ geometry: CaptureViewerTimelineGeometry) -> CGPoint {
        CGPoint(x: trackFrame.minX + geometry.x(for: keyframe.time, in: segment), y: trackFrame.maxY - Self.borderWidth / 2)
    }

    /// Squares turned on their corners, the corners softened like the
    /// rest of the viewer.
    private func updateKeyframes(_ geometry: CaptureViewerTimelineGeometry) {
        let normal = CGMutablePath()
        let selected = CGMutablePath()
        let side = Self.keyframeSide
        for (keyframe, segment) in edit.visibleKeyframes {
            let center = keyframeCenter(keyframe, in: segment, geometry)
            var turn = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: .pi / 4)
            let diamond = CGPath(
                roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side),
                cornerWidth: 2,
                cornerHeight: 2,
                transform: &turn
            )
            (keyframe.id == selectedKeyframeID ? selected : normal).addPath(diamond)
        }
        keyframeLayer.path = normal
        selectedKeyframeLayer.path = selected
    }

    private func updatePlayhead() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard edit.duration > 0, let index = edit.segmentIndex(at: edit.clamped(playhead)) else {
            playheadLayer.isHidden = true
            return
        }
        let segment = edit.segments[index]
        let time = min(max(playhead, segment.start), segment.end)
        let x = geometry.x(for: time, in: index)
        let height = trackFrame.height
        let inset = Self.borderWidth + 1
        playheadLayer.isHidden = false
        playheadLayer.path = CGPath(
            roundedRect: CGRect(x: x - 1.25, y: inset, width: 2.5, height: max(0, height - inset * 2)),
            cornerWidth: 1.25,
            cornerHeight: 1.25,
            transform: nil
        )
    }

    // MARK: Appearance

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearance()
    }

    @objc private func systemColorsDidChange(_ notification: Notification) {
        refreshAppearance()
    }

    private func refreshAppearance() {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.backgroundColor = palette.fill(selected: false, hovered: false, held: false)
        frameLayer.fillColor = palette.accent.cgColor
        mutedFrameLayer.fillColor = palette.accent.withAlphaComponent(0.4).cgColor
        // White with an accent edge, or the other way round when selected.
        keyframeLayer.fillColor = NSColor.white.cgColor
        keyframeLayer.strokeColor = palette.accent.cgColor
        selectedKeyframeLayer.fillColor = palette.accent.cgColor
        selectedKeyframeLayer.strokeColor = NSColor.white.cgColor
        CATransaction.commit()
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    /// Only the track and its keyframes take clicks; the gaps around them
    /// drag the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        return trackFrame.contains(local) || grabbedKeyframe(at: local) != nil ? self : nil
    }

    override func mouseMoved(with event: NSEvent) {
        guard drag == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if grabbedKeyframe(at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        switch grabbedHandle(at: point) {
        case .start?: NSCursor.frameResize(position: .left, directions: .all).set()
        case .end?: NSCursor.frameResize(position: .right, directions: .all).set()
        default: NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard edit.duration > 0 else { return }
        if let keyframe = grabbedKeyframe(at: point) {
            // Select it and show its frame; a drag moves it.
            setSelectedKeyframe(keyframe.id)
            drag = .keyframe(keyframe.id, offset: keyframe.center.x - point.x, before: edit)
            playhead = keyframe.time
            updatePlayhead()
            onScrub?(keyframe.time)
            return
        }
        guard trackFrame.contains(point) else { return }
        if let handle = grabbedHandle(at: point) {
            drag = handle
        } else {
            if let index = geometry.segmentIndex(at: point.x - trackFrame.minX) {
                setSelectedSegment(edit.segments[index].id)
            }
            drag = .scrub
        }
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let x = convert(event.locationInWindow, from: nil).x - trackFrame.minX
        let geometry = geometry
        switch drag {
        case .start(let id, let offset, _):
            guard let index = edit.index(of: id) else { return }
            var edit = edit
            edit.setStart(geometry.time(for: x + offset, in: index), of: id)
            let time = edit.segments[index].start
            playhead = time
            self.edit = edit
            updateLayers()
            onEditChange?(edit, time)
            showTime(time, atX: geometry.x(for: time, in: index) - Self.handleWidth / 2)
        case .end(let id, let offset, _):
            guard let index = edit.index(of: id) else { return }
            var edit = edit
            edit.setEnd(geometry.time(for: x + offset, in: index), of: id)
            let time = edit.segments[index].end
            playhead = time
            self.edit = edit
            updateLayers()
            onEditChange?(edit, time)
            showTime(time, atX: geometry.x(for: time, in: index) + Self.handleWidth / 2)
        case .keyframe(let id, let offset, _):
            guard let segment = edit.visibleKeyframes.first(where: { $0.keyframe.id == id })?.segment else { return }
            var edit = edit
            edit.moveKeyframe(id, to: geometry.time(for: x + offset, in: segment))
            guard let time = edit.keyframes.first(where: { $0.id == id })?.time else { return }
            playhead = time
            self.edit = edit
            updateLayers()
            onEditChange?(edit, time)
            showTime(time, atX: geometry.x(for: time, in: segment))
        case .scrub:
            guard let index = geometry.segmentIndex(at: x) else { return }
            let segment = edit.segments[index]
            playhead = min(max(geometry.time(for: x, in: index), segment.start), segment.end)
            updatePlayhead()
            onScrub?(playhead)
            showTime(playhead, atX: geometry.x(for: playhead, in: index))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        hideTime()
        switch drag {
        case .start(_, _, let before), .end(_, _, let before):
            if before != edit { onEditCommit?(before, "Trim") }
        case .keyframe(_, _, let before):
            if before != edit { onEditCommit?(before, "Move Keyframe") }
        case .scrub:
            break
        }
        mouseMoved(with: event)
    }

    /// The keyframe diamond nearest `point`, if one is within reach.
    private func grabbedKeyframe(at point: CGPoint) -> (id: UUID, time: Double, center: CGPoint)? {
        guard edit.duration > 0 else { return nil }
        let geometry = geometry
        return edit.visibleKeyframes
            .map { entry in (entry.keyframe, keyframeCenter(entry.keyframe, in: entry.segment, geometry)) }
            .filter { hypot($0.1.x - point.x, $0.1.y - point.y) <= Self.keyframeReach }
            .min { hypot($0.1.x - point.x, $0.1.y - point.y) < hypot($1.1.x - point.x, $1.1.y - point.y) }
            .map { ($0.0.id, $0.0.time, $0.1) }
    }

    /// The trim handle nearest `point`, if any is within reach.
    private func grabbedHandle(at point: CGPoint) -> Drag? {
        guard edit.duration > 0, trackFrame.insetBy(dx: 0, dy: -2).contains(point) else { return nil }
        let x = point.x - trackFrame.minX
        let geometry = geometry
        let handle = Self.handleWidth
        let slop = Self.handleSlop
        var best: (drag: Drag, distance: CGFloat)?
        for (index, segment) in edit.segments.enumerated() {
            let startEdge = geometry.x(for: segment.start, in: index)
            let endEdge = geometry.x(for: segment.end, in: index)
            if x >= startEdge - handle - slop, x <= startEdge + slop {
                let distance = abs(x - (startEdge - handle / 2))
                if distance < best?.distance ?? .infinity {
                    best = (.start(segment.id, offset: startEdge - x, before: edit), distance)
                }
            }
            if x >= endEdge - slop, x <= endEdge + handle + slop {
                let distance = abs(x - (endEdge + handle / 2))
                if distance < best?.distance ?? .infinity {
                    best = (.end(segment.id, offset: endEdge - x, before: edit), distance)
                }
            }
        }
        return best?.drag
    }

    // MARK: Time bubble

    private func configureTimeBubble() {
        let container = NSView()
        timeLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(timeLabel)
        NSLayoutConstraint.activate([
            timeLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            timeLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            timeLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            timeLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        let controller = NSViewController()
        controller.view = container
        timeBubble.contentViewController = controller
        timeBubble.behavior = .applicationDefined
        timeBubble.animates = true
    }

    /// `x` is in the track's coordinates.
    private func showTime(_ time: Double, atX x: CGFloat) {
        guard window != nil else { return }
        timeLabel.stringValue = CaptureViewerVideoEdit.timeText(time)
        timeBubble.contentViewController?.preferredContentSize = timeBubble.contentViewController?.view.fittingSize ?? .zero
        let anchor = CGRect(x: trackFrame.minX + x - 1, y: trackFrame.minY, width: 2, height: trackFrame.height)
        if timeBubble.isShown {
            timeBubble.positioningRect = anchor
        } else {
            timeBubble.show(relativeTo: anchor, of: self, preferredEdge: .maxY)
        }
    }

    private func hideTime() {
        if timeBubble.isShown {
            timeBubble.close()
        }
    }
}
