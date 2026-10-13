//
//  CaptureViewerTimelineView.swift
//  snap
//
//  The video editor's timeline, a row between the video and its tool keys.
//  Each segment of the edit is a run of the video's frames with rounded
//  ends, framed in the accent colour; its handles drag in from either end
//  to trim it, with the cut-off parts dimmed. Clicking a segment selects it
//  (the others' frames fade back) and moves the playhead there; dragging
//  scrubs. Keyframes are diamonds on the frames' top edge: click one to
//  select it and jump there, drag it to move it within its segment. Once
//  any part plays at other than 1×, a line across the frames traces the
//  speed: 1× through the middle, faster higher.
//
//  A video with sound has a lane below for each sound track: each
//  segment's sound, framed in yellow and linked to its frames (trimming,
//  cutting and selecting take both; ⌥-dragging a handle trims just the
//  sound), drawn as the track's waveform, dimmed as far as the track is
//  turned down. A line across each is the volume: drag it up
//  or down to set the segment's volume, or drag a keyframe's dot on it to
//  set that keyframe's. While dragging, a popover above shows the time, or
//  the volume. Sound alone has no frames, just its lanes: the keyframes
//  sit on the first one's top edge, full volume a little lower, clear of
//  them, and the speed line runs across it in the accent colour.
//
//  A track laid in from another file has a lane of its own below, framed
//  just where it plays and empty elsewhere. Drag it sideways to move it
//  (its ends snap to the cuts and the playhead), drag either end to trim
//  it (a small handle shows at the end the pointer is near, easy to grab
//  even on a sliver of a clip), or right-click it to remove it. While audio is dragged over the window, a lane for each of
//  its tracks waits below, showing where and how long it would play.
//
//  Markup drawn on the video sits in a lane above the frames: a bar in its
//  own colour, with its icon and name, for the stretch it shows (stacked
//  in rows where they overlap). Click one to pick it: grips spring up at
//  its ends as its icon and name slide over for them. Drag it to move it
//  (popovers show when it starts and ends), or drag its ends to change
//  when it shows up and goes; its keyframes are diamonds on it, which
//  drag along it.
//
//  Scrubbing snaps the playhead to the cuts and to where markup starts and
//  ends, when close; hold ⌘ to scrub freely.
//

import AppKit
import QuartzCore

/// One piece of markup on the timeline.
struct CaptureViewerTimelineMarkup: Equatable {
    /// Its place among the viewer's markup.
    let index: Int
    let kind: CaptureViewerAnnotationKind
    let color: CaptureViewerAnnotationColor
    /// Its text, or what kind of markup it is.
    let label: String
    let timing: CaptureViewerMarkupTiming
    let isSelected: Bool
    /// Which row of the markup lane it sits in, from the frames up.
    let row: Int
}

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
    /// The gap between lanes.
    private static let laneGap = CaptureViewerTimelineMetrics.laneGap
    private static let markupRowHeight = CaptureViewerTimelineMetrics.markupRowHeight
    private static let markupRowGap = CaptureViewerTimelineMetrics.markupRowGap
    /// How near a markup bar's end the pointer must be to trim it.
    private static let markupEdgeReach: CGFloat = 8
    private static let markupKeyframeSide: CGFloat = 7
    /// How far a picked bar's icon and name move over for its grips.
    private static let markupGripRoom: CGFloat = 5
    /// How far in from a bar's end its grip sits.
    private static let markupGripInset: CGFloat = 4
    private static let markupSelectionDuration: CFTimeInterval = 0.2
    /// A track laid in: how far outside its ends (and inside, up to a
    /// third of the clip) the pointer can grab them, and how wide the
    /// handle showing there is.
    private static let trackEdgeReach: CGFloat = 8
    private static let trackHandleWidth: CGFloat = 5
    /// How near (in points) the playhead snaps to a cut or a markup's end.
    private static let snapReach: CGFloat = 6
    /// Wide enough apart for a moving bar's start and end to have a
    /// popover each; closer, one shows both.
    private static let separateBubblesWidth: CGFloat = 120
    /// How near the volume line (or a dot on it) the pointer must be.
    private static let volumeReach: CGFloat = 6
    private static let volumeDotDiameter: CGFloat = 7
    /// Sound alone: how far below a lane's top edge full volume sits, so
    /// its dots stay clear of the keyframes on the edge.
    private static let keyframeClearance: CGFloat = 15
    /// How much of each end of a snapshot keeps its shape while the
    /// opening flight stretches the middle: the padding, the handle and the
    /// rounded corners.
    static let flightCapWidth: CGFloat = 36

    private enum Lane {
        case video, audio
    }

    private enum Drag {
        /// A handle in `lane`: `alone` (⌥ held when grabbed) trims just that
        /// lane, otherwise frames and sound move together. `offset` keeps
        /// the handle where it was grabbed rather than jumping its edge to
        /// the pointer; `before` is what undo restores.
        case start(UUID, lane: Lane, alone: Bool, offset: CGFloat, before: CaptureViewerVideoEdit)
        case end(UUID, lane: Lane, alone: Bool, offset: CGFloat, before: CaptureViewerVideoEdit)
        case keyframe(UUID, offset: CGFloat, before: CaptureViewerVideoEdit)
        /// The volume line of a segment, grabbed at `time` in a sound
        /// track's lane.
        case segmentVolume(UUID, time: Double, track: Int, before: CaptureViewerVideoEdit)
        case keyframeVolume(UUID, track: Int, before: CaptureViewerVideoEdit)
        /// An added track, grabbed at `grabTime` (in `before`'s timeline).
        case trackMove(UUID, grabTime: Double, before: CaptureViewerVideoEdit)
        /// An added track's start or end, trimming it.
        case trackEdge(UUID, isStart: Bool, offset: CGFloat, before: CaptureViewerVideoEdit)
        case scrub
        /// A markup bar (its markup's index), grabbed at `grabTime`.
        case markupMove(Int, grabTime: Double, before: CaptureViewerMarkupTiming)
        case markupStart(Int, offset: CGFloat, before: CaptureViewerMarkupTiming)
        case markupEnd(Int, offset: CGFloat, before: CaptureViewerMarkupTiming)
        case markupKeyframe(Int, UUID, offset: CGFloat, before: CaptureViewerMarkupTiming)
    }

    /// The playhead was clicked or dragged to a time.
    var onScrub: ((Double) -> Void)?
    /// A handle moved; the time is the handle's, to show that frame.
    var onEditChange: ((CaptureViewerVideoEdit, Double) -> Void)?
    /// A volume changed while dragging; nothing to seek to.
    var onVolumeChange: ((CaptureViewerVideoEdit) -> Void)?
    /// The selected keyframe or segment changed.
    var onSelectionChange: (() -> Void)?
    /// A drag finished having changed the edit from `before`.
    var onEditCommit: ((_ before: CaptureViewerVideoEdit, _ actionName: String) -> Void)?
    /// An added track was let go moved or trimmed (dragging it just redraws).
    var onTrackMove: ((CaptureViewerVideoEdit) -> Void)?
    /// An added track's lane was right-clicked, and Remove chosen.
    var onRemoveTrack: ((UUID) -> Void)?
    /// A markup bar was clicked (its markup's index), or empty space in
    /// the markup lane (`nil`).
    var onMarkupSelect: ((Int?) -> Void)?
    /// A markup bar is being dragged: when that markup now shows.
    var onMarkupTimingChange: ((Int, CaptureViewerMarkupTiming) -> Void)?
    /// A markup bar drag finished, having changed its timing from `before`.
    var onMarkupTimingCommit: ((Int, _ before: CaptureViewerMarkupTiming, _ actionName: String) -> Void)?

    private let viewerLayout: CaptureViewerLayout
    /// A lane of the video's frames (none for sound alone), and one below
    /// it for each sound track: the source's own, then those laid in.
    private let showsFrames: Bool
    private(set) var audioTrackCount: Int
    private var trackCount: Int { audioTrackCount + edit.addedTracks.count }
    /// The tracks', then a lane for each track of sound dragged over.
    private var laneCount: Int { trackCount + (dropPreview?.lengths.count ?? 0) }
    /// Sound dragged over the window: how long each of its tracks is, where
    /// they'd start, and how far in from that the pointer holds them.
    private var dropPreview: (lengths: [Double], start: Double, grabOffset: Double)?
    /// Until the video's length is known, one whole clip filled with its
    /// first frame stands in, so the timeline is there from the start (and
    /// flies in with the window). It takes no clicks.
    private(set) var edit = CaptureViewerVideoEdit(duration: 1)
    private var isPlaceholder = true
    private let posterFrame: CGImage?
    private(set) var selectedSegmentID: UUID?
    /// A keyframe or a segment is selected, never both.
    private(set) var selectedKeyframeID: UUID?
    private var playhead: Double = 0
    private var thumbnails: [CGImage] = []
    /// One for each of the source's sound tracks, and each added one's.
    private var waveforms: [[Float]] = []
    private var addedWaveforms: [UUID: [Float]] = [:]
    private var drag: Drag?
    private(set) var markups: [CaptureViewerTimelineMarkup] = []
    /// Rows of the markup lane; none hides it.
    private var markupRows = 0
    /// A markup keyframe picked on its bar (its markup's index and id).
    private(set) var selectedMarkupKeyframe: (index: Int, id: UUID)?
    private let markupLayer = CALayer()
    private let markupHintLayer = CATextLayer()
    private var markupIcons: [String: CGImage] = [:]
    /// The bar end the pointer is near (or dragging), showing its grip.
    /// Bars are rebuilt on every change, so each grip's coming and going is
    /// kept here, and each rebuild carries it on.
    private struct MarkupEdge: Hashable {
        let index: Int
        let isStart: Bool
    }
    private var hoveredMarkupEdge: MarkupEdge?
    private var markupEdgeTransitions: [MarkupEdge: (appearing: Bool, start: CFTimeInterval)] = [:]
    /// Likewise the end of a track laid in the pointer is near, showing
    /// its handle.
    private struct TrackEdge: Hashable {
        let id: UUID
        let isStart: Bool
    }
    private var hoveredTrackEdge: TrackEdge?
    private var trackEdgeTransitions: [TrackEdge: (appearing: Bool, start: CFTimeInterval)] = [:]
    /// While a bar moves, where the playhead sits in it.
    private var markupPlayheadOffset: Double = 0
    /// Two-finger scrubbing: where the pointer would be, unsnapped.
    private var scrollX: CGFloat?
    private var scrollEnd: DispatchWorkItem?

    private let trackLayer = CALayer()
    private let trackMask = CAShapeLayer()
    /// One per segment and lane: its frames or waveform, rounded, with the
    /// dimming inside.
    private var stripLayers: [CALayer] = []
    private var dimLayers: [CAShapeLayer] = []
    /// Each sound track's, by the segment each piece of it is in.
    private var audioDimLayers: [[Int: CAShapeLayer]] = []
    /// What the strips were built for, so trimming doesn't rebuild them.
    private var builtStrips: (
        slots: [ClosedRange<Double>],
        size: CGSize,
        lanes: Int,
        thumbnails: Int,
        waveforms: [Int],
        trackVolumes: [Double],
        addedTracks: [CaptureViewerAddedTrack]
    )?
    private let mutedFrameLayer = CAShapeLayer()
    private let frameLayer = CAShapeLayer()
    private let mutedAudioFrameLayer = CAShapeLayer()
    private let audioFrameLayer = CAShapeLayer()
    private let gripLayer = CAShapeLayer()
    /// The handles at the ends of tracks laid in.
    private let trackHandleLayer = CALayer()
    private let playheadLayer = CAShapeLayer()
    private let speedLayer = CAShapeLayer()
    private let volumeLayer = CAShapeLayer()
    private let volumeDotLayer = CAShapeLayer()
    /// Above the track rather than in it, so the diamonds can sit across
    /// the frames' top edge.
    private let keyframeLayer = CAShapeLayer()
    private let selectedKeyframeLayer = CAShapeLayer()
    /// Where sound dragged over the window would play, in its lanes.
    private let dropLayer = CAShapeLayer()
    private let timeBubble = CaptureViewerTimeBubble()
    /// A moving markup bar's end.
    private let endTimeBubble = CaptureViewerTimeBubble()

    init(layout: CaptureViewerLayout, audioTracks: Int, showsFrames: Bool = true, posterFrame: CGImage?) {
        viewerLayout = layout
        audioTrackCount = audioTracks
        self.showsFrames = showsFrames
        self.posterFrame = posterFrame
        super.init(frame: .zero)
        wantsLayer = true
        trackLayer.mask = trackMask
        layer?.addSublayer(trackLayer)
        for shape in [mutedFrameLayer, frameLayer, mutedAudioFrameLayer, audioFrameLayer] {
            shape.fillRule = .evenOdd
            trackLayer.addSublayer(shape)
        }
        gripLayer.fillColor = NSColor.white.cgColor
        trackLayer.addSublayer(gripLayer)
        trackLayer.addSublayer(trackHandleLayer)
        trackLayer.addSublayer(markupLayer)
        markupHintLayer.string = "Markup you draw on the video shows here"
        markupHintLayer.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        markupHintLayer.fontSize = NSFont.smallSystemFontSize
        markupHintLayer.alignmentMode = .center
        markupHintLayer.truncationMode = .end
        markupHintLayer.isHidden = true
        trackLayer.addSublayer(markupHintLayer)
        for line in [speedLayer, volumeLayer] {
            line.fillColor = nil
            line.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
            line.lineWidth = 1.5
            line.lineJoin = .round
            line.lineCap = .round
            line.shadowColor = NSColor.black.cgColor
            line.shadowOpacity = 0.35
            line.shadowRadius = 1
            line.shadowOffset = .zero
            trackLayer.addSublayer(line)
        }
        volumeDotLayer.fillColor = NSColor.white.cgColor
        volumeDotLayer.lineWidth = 1.5
        trackLayer.addSublayer(volumeDotLayer)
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
        dropLayer.lineWidth = 2
        trackLayer.addSublayer(dropLayer)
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
        if isPlaceholder, edit.duration > 0 {
            isPlaceholder = false
            builtStrips = nil
        }
        self.edit = edit
        if let selectedSegmentID, edit.index(of: selectedSegmentID) == nil {
            self.selectedSegmentID = nil
        }
        if let selectedKeyframeID, !edit.visibleKeyframes.contains(where: { $0.keyframe.id == selectedKeyframeID }) {
            self.selectedKeyframeID = nil
            onSelectionChange?()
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
        onSelectionChange?()
        return true
    }

    /// Returns whether the selection changed.
    @discardableResult
    func setSelectedKeyframe(_ id: UUID?) -> Bool {
        guard selectedKeyframeID != id else { return false }
        selectedKeyframeID = id
        if id != nil { selectedSegmentID = nil }
        updateLayers()
        onSelectionChange?()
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

    func setWaveforms(_ peaks: [[Float]]) {
        waveforms = peaks
        builtStrips = nil
        updateLayers()
    }

    func setAddedWaveform(_ peaks: [Float], for id: UUID) {
        addedWaveforms[id] = peaks
        builtStrips = nil
        updateLayers()
    }

    /// Sound dragged over the window, its tracks `lengths` long (a lane
    /// each, below the rest), with the pointer at `point` (this view's
    /// coordinates); `nil` once it's gone.
    func setDropPreview(_ lengths: [Double]?, at point: CGPoint, free: Bool) {
        if let lengths, !lengths.isEmpty {
            let grabOffset = Self.dropGrabOffset(lengths, at: time(atX: point.x - trackFrame.minX))
            dropPreview = (lengths, dropStart(lengths, grabOffset: grabOffset, at: point, free: free), grabOffset)
        } else {
            guard dropPreview != nil else { return }
            dropPreview = nil
        }
        updateLayers()
    }

    /// The pointer moved, dragging sound over: where it's held follows.
    func moveDropPreview(to point: CGPoint, free: Bool) {
        guard var preview = dropPreview else { return }
        preview.start = dropStart(preview.lengths, grabOffset: preview.grabOffset, at: point, free: free)
        guard preview.start != dropPreview?.start else { return }
        dropPreview = preview
        updateLayers()
    }

    /// Where the sound dragged over starts, if let go now.
    var dropPreviewStart: Double? { dropPreview?.start }

    /// Where sound let go at `point` before its lanes showed starts: where
    /// they would have shown it.
    func dropStart(_ lengths: [Double], at point: CGPoint, free: Bool) -> Double {
        let grabOffset = Self.dropGrabOffset(lengths, at: time(atX: point.x - trackFrame.minX))
        return dropStart(lengths, grabOffset: grabOffset, at: point, free: free)
    }

    private static func dropGrabOffset(_ lengths: [Double], at time: Double) -> Double {
        CaptureViewerVideoEdit.dropGrabOffset(length: lengths.max() ?? 0, pointerAt: time)
    }

    /// The pointer's time, less where it holds the sound; its ends snap
    /// like a moving track's (unless `free`).
    private func dropStart(_ lengths: [Double], grabOffset: Double, at point: CGPoint, free: Bool) -> Double {
        var start = edit.dropStart(pointerAt: time(atX: point.x - trackFrame.minX), grabOffset: grabOffset)
        if !free, let snap = trackSnap(start: start, length: lengths.max() ?? 0, in: edit, geometry) {
            start = edit.dropStart(pointerAt: start + snap)
        }
        return start
    }

    /// The source's sound tracks came or went (a save mixes them into
    /// one): a lane each.
    func setAudioTrackCount(_ count: Int) {
        guard count != audioTrackCount else { return }
        audioTrackCount = count
        waveforms = []
        builtStrips = nil
        updateLayers()
    }

    /// The markup to show, in a lane of `rows` rows above the frames (no
    /// rows hides the lane; rows but no markup shows a hint).
    func setMarkups(_ markups: [CaptureViewerTimelineMarkup], rows: Int) {
        guard markups != self.markups || rows != markupRows else { return }
        self.markups = markups
        markupRows = rows
        if let selected = selectedMarkupKeyframe, !markups.contains(where: { markup in
            markup.index == selected.index && markup.timing.keyframes.contains { $0.id == selected.id }
        }) {
            selectedMarkupKeyframe = nil
        }
        updateLayers()
    }

    /// Returns whether the selection changed.
    @discardableResult
    func setSelectedMarkupKeyframe(_ keyframe: (index: Int, id: UUID)?) -> Bool {
        guard selectedMarkupKeyframe?.id != keyframe?.id else { return false }
        selectedMarkupKeyframe = keyframe
        updateLayers()
        return true
    }

    /// While a markup bar is being dragged; its row stays put meanwhile.
    var isDraggingMarkup: Bool {
        switch drag {
        case .markupMove?, .markupStart?, .markupEnd?, .markupKeyframe?: return true
        default: return false
        }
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

    /// The frames' lane, in the track's coordinates: at the bottom, or
    /// above the sound. None for sound alone.
    private var videoLane: CGRect? {
        guard showsFrames else { return nil }
        let track = trackFrame
        let minY = audioLanes.first.map { $0.maxY + Self.laneGap } ?? 0
        let height = CaptureViewerTimelineMetrics.videoLaneHeight
        return CGRect(x: 0, y: minY, width: track.width, height: max(0, min(height, track.height - minY)))
    }

    /// The frames' lane, or for sound alone the first track's: keyframes
    /// sit on its top edge, and the speed line runs across it.
    private var topLane: CGRect {
        videoLane ?? audioLanes.first ?? .zero
    }

    /// Above the frames, while there are markup rows.
    private var markupLane: CGRect? {
        guard markupRows > 0 else { return nil }
        let minY = topLane.maxY + Self.laneGap
        return CGRect(x: 0, y: minY, width: trackFrame.width, height: max(0, trackFrame.height - minY))
    }

    /// Row `row` of the markup lane, counting up from the frames.
    private func markupRowFrame(_ row: Int) -> CGRect? {
        guard let lane = markupLane else { return nil }
        let y = lane.minY + CGFloat(row) * (Self.markupRowHeight + Self.markupRowGap)
        return CGRect(x: 0, y: y, width: lane.width, height: Self.markupRowHeight)
    }

    /// A lane for each sound track, from the first (top) down; taller
    /// without frames above.
    private var audioLanes: [CGRect] {
        let height = showsFrames ? CaptureViewerTimelineMetrics.audioLaneHeight : CaptureViewerTimelineMetrics.audioOnlyLaneHeight
        let count = laneCount
        return (0..<count).map { track in
            CGRect(x: 0, y: CGFloat(count - 1 - track) * (height + Self.laneGap), width: trackFrame.width, height: height)
        }
    }

    /// The sound track whose lane holds `y` (the track's coordinates).
    private func audioTrack(atY y: CGFloat) -> Int? {
        audioLanes.prefix(trackCount).firstIndex { $0.insetBy(dx: 0, dy: -2).contains(CGPoint(x: $0.midX, y: y)) }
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
        for sublayer in [
            mutedFrameLayer, frameLayer, mutedAudioFrameLayer, audioFrameLayer, gripLayer, trackHandleLayer,
            playheadLayer, speedLayer, volumeLayer, volumeDotLayer, markupLayer, dropLayer,
        ] {
            sublayer.frame = CGRect(origin: .zero, size: track.size)
        }
        keyframeLayer.frame = bounds
        selectedKeyframeLayer.frame = bounds
        CATransaction.commit()
        refreshAppearance()
        updateLayers()
    }

    /// Rebuilds each segment's frames (and waveform) when the segments or
    /// the size change. Frames tile at the video's aspect ratio, each
    /// showing the thumbnail nearest its time.
    private func rebuildStripsIfNeeded(_ geometry: CaptureViewerTimelineGeometry) {
        let size = trackFrame.size
        let slots = edit.segments.map(\.slot)
        let waveformCounts = waveforms.map(\.count) + edit.addedTracks.map { addedWaveforms[$0.id]?.count ?? 0 }
        if let built = builtStrips, built.slots == slots, built.size == size, built.lanes == laneCount,
           built.thumbnails == thumbnails.count, built.waveforms == waveformCounts,
           built.trackVolumes == edit.trackVolumes, built.addedTracks == edit.addedTracks {
            return
        }
        // The first frame fills in until the real thumbnails arrive.
        let thumbnails = self.thumbnails.isEmpty ? (posterFrame.map { [$0] } ?? []) : self.thumbnails
        builtStrips = (slots, size, laneCount, thumbnails.count, waveformCounts, edit.trackVolumes, edit.addedTracks)
        stripLayers.forEach { $0.removeFromSuperlayer() }
        stripLayers = []
        dimLayers = []
        let scale = window?.backingScaleFactor ?? 2
        let aspect = thumbnails.first.map { CGFloat($0.width) / CGFloat(max(1, $0.height)) } ?? 16 / 9
        // A sound track's waveform where it plays, in each segment.
        audioDimLayers = audioLanes.prefix(trackCount).enumerated().map { track, lane in
            var dims: [Int: CAShapeLayer] = [:]
            for piece in edit.pieces(ofTrack: track) {
                let minX = geometry.x(for: piece.from, in: piece.segment)
                let maxX = geometry.x(for: piece.to, in: piece.segment)
                let audioStrip = makeStripLayer(CGRect(x: minX, y: lane.minY, width: maxX - minX, height: lane.height))
                audioStrip.addSublayer(makeWaveformLayer(slot: piece.from...piece.to, size: audioStrip.bounds.size, track: track))
                dims[piece.segment] = addDimLayer(to: audioStrip)
            }
            return dims
        }
        for (slot, strip) in zip(slots, geometry.strips) {
            guard let lane = videoLane else { continue }
            let tileWidth = max(8, lane.height * aspect)
            let stripLayer = makeStripLayer(CGRect(x: strip.minX, y: lane.minY, width: strip.width, height: lane.height))
            if !thumbnails.isEmpty, strip.width > 0, edit.duration > 0 {
                let count = Int((strip.width / tileWidth).rounded(.up))
                for index in 0..<count {
                    // The middle of the part of the tile that shows, so the
                    // last one never shows a frame past the segment's end.
                    let tileMinX = CGFloat(index) * tileWidth
                    let fraction = (tileMinX + min(tileMinX + tileWidth, strip.width)) / 2 / strip.width
                    let time = slot.lowerBound + Double(fraction) * (slot.upperBound - slot.lowerBound)
                    let nearest = max(0, min(thumbnails.count - 1, Int(time / edit.duration * Double(thumbnails.count))))
                    let tile = CALayer()
                    tile.contentsGravity = .resizeAspectFill
                    tile.masksToBounds = true
                    tile.contents = thumbnails[nearest]
                    tile.contentsScale = scale
                    // Whole points, overlapping a little, so no hairline
                    // shows between neighbouring frames.
                    tile.frame = CGRect(x: tileMinX.rounded(.down), y: 0, width: tileWidth.rounded(.up) + 1, height: lane.height)
                    stripLayer.addSublayer(tile)
                }
            }
            dimLayers.append(addDimLayer(to: stripLayer))
        }
    }

    private func makeStripLayer(_ frame: CGRect) -> CALayer {
        let stripLayer = CALayer()
        stripLayer.masksToBounds = true
        stripLayer.cornerRadius = Self.stripCornerRadius
        stripLayer.cornerCurve = .continuous
        stripLayer.frame = frame
        trackLayer.insertSublayer(stripLayer, below: mutedFrameLayer)
        stripLayers.append(stripLayer)
        return stripLayer
    }

    /// The dimming of cut-off parts sits inside the rounded ends.
    private func addDimLayer(to stripLayer: CALayer) -> CAShapeLayer {
        let dim = CAShapeLayer()
        dim.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
        dim.frame = stripLayer.bounds
        stripLayer.addSublayer(dim)
        return dim
    }

    /// What a sound track's lane draws: its waveform, and the stretch of
    /// the source it spans (all of the source, for its own tracks; for one
    /// laid in, all of its file, though just what it keeps shows).
    private func waveform(forTrack track: Int) -> (peaks: [Float], start: Double, length: Double) {
        if let added = edit.addedTrack(at: track) {
            return (addedWaveforms[added.id] ?? [], added.offset - added.inset, added.available)
        }
        return (waveforms.indices.contains(track) ? waveforms[track] : [], 0, edit.sourceDuration)
    }

    /// A track's loudness across a stretch of a slot as bright yellow bars
    /// mirrored about the middle, on a deep amber ground the white volume
    /// line stands out on. The bars fade as the track is turned down.
    private func makeWaveformLayer(slot: ClosedRange<Double>, size: CGSize, track: Int) -> CALayer {
        let ground = CALayer()
        ground.frame = CGRect(origin: .zero, size: size)
        let yellow = NSColor.systemYellow.usingColorSpace(.sRGB) ?? .systemYellow
        ground.backgroundColor = (yellow.blended(withFraction: 0.62, of: .black) ?? yellow).cgColor
        let (waveform, start, length) = self.waveform(forTrack: track)
        let span = slot.upperBound - slot.lowerBound
        let bars = CAShapeLayer()
        bars.frame = ground.bounds
        bars.fillColor = yellow.withAlphaComponent(0.9 * (0.25 + 0.75 * edit.trackVolume(track))).cgColor
        ground.addSublayer(bars)
        guard !waveform.isEmpty, length > 0, size.width > 0 else { return ground }
        let path = CGMutablePath()
        let barWidth: CGFloat = 1.5
        let pitch: CGFloat = 2.5
        let reach = size.height / 2 - 3
        var x: CGFloat = 0
        while x < size.width {
            let from = slot.lowerBound + Double(x / size.width) * span - start
            let to = slot.lowerBound + Double(min(size.width, x + pitch) / size.width) * span - start
            guard to > 0, from < length else {
                x += pitch
                continue
            }
            let first = max(0, min(waveform.count - 1, Int(from / length * Double(waveform.count))))
            let last = max(first, min(waveform.count - 1, Int(to / length * Double(waveform.count))))
            let peak = CGFloat(waveform[first...last].max() ?? 0)
            let height = max(1, peak * reach * 2)
            path.addRect(CGRect(x: x, y: (size.height - height) / 2, width: barWidth, height: height))
            x += pitch
        }
        bars.path = path
        return ground
    }

    private func updateLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let geometry = geometry
        rebuildStripsIfNeeded(geometry)
        let hasVideo = edit.duration > 0
        for sublayer in [mutedFrameLayer, frameLayer, mutedAudioFrameLayer, audioFrameLayer, gripLayer, trackHandleLayer, dropLayer] {
            sublayer.isHidden = !hasVideo
        }
        guard hasVideo else { return }
        let frames = CGMutablePath()
        let mutedFrames = CGMutablePath()
        let audioFrames = CGMutablePath()
        let mutedAudioFrames = CGMutablePath()
        let grips = CGMutablePath()
        let video = videoLane
        let audioLanes = audioLanes
        func dimming(outside startX: CGFloat, _ endX: CGFloat, in strip: (minX: CGFloat, width: CGFloat), height: CGFloat) -> CGPath {
            let dim = CGMutablePath()
            dim.addRect(CGRect(x: 0, y: 0, width: max(0, startX - strip.minX), height: height))
            dim.addRect(CGRect(x: endX - strip.minX, y: 0, width: max(0, strip.minX + strip.width - endX), height: height))
            return dim
        }
        for (index, segment) in edit.segments.enumerated() {
            let strip = geometry.strips[index]
            let startX = geometry.x(for: segment.start, in: index)
            let endX = geometry.x(for: segment.end, in: index)
            // Everyone's frame is full colour until one is selected.
            let isActive = selectedSegmentID == nil || selectedSegmentID == segment.id
            if let video {
                if dimLayers.indices.contains(index) {
                    dimLayers[index].path = dimming(outside: startX, endX, in: strip, height: video.height)
                }
                addFrame(to: isActive ? frames : mutedFrames, grips: grips, from: startX, to: endX, in: video)
            }
        }
        // The sound's own edges, which may sit inside the frames'; a track
        // laid in is framed just where it plays, with handles only at the
        // edges it reaches (its own ends have handles of their own).
        for (track, audioLane) in audioLanes.prefix(trackCount).enumerated() {
            for piece in edit.pieces(ofTrack: track) {
                let isActive = selectedSegmentID == nil || selectedSegmentID == edit.segments[piece.segment].id
                let minX = geometry.x(for: piece.from, in: piece.segment)
                let maxX = geometry.x(for: piece.to, in: piece.segment)
                let startX = piece.kept.map { geometry.x(for: $0.lowerBound, in: piece.segment) } ?? maxX
                let endX = piece.kept.map { geometry.x(for: $0.upperBound, in: piece.segment) } ?? maxX
                if audioDimLayers.indices.contains(track), let dim = audioDimLayers[track][piece.segment] {
                    dim.path = dimming(outside: startX, endX, in: (minX, maxX - minX), height: audioLane.height)
                }
                guard piece.kept != nil else { continue }
                addFrame(
                    to: isActive ? audioFrames : mutedAudioFrames, grips: grips, from: startX, to: endX, in: audioLane,
                    handles: segmentHandles(piece, track: track)
                )
            }
        }
        updateTrackHandles(geometry)
        updateDropPreview(geometry)
        frameLayer.path = frames
        mutedFrameLayer.path = mutedFrames
        audioFrameLayer.path = audioFrames
        mutedAudioFrameLayer.path = mutedAudioFrames
        gripLayer.path = grips
        updateKeyframes(geometry)
        updateSpeedLine(geometry)
        updateVolumeLine(geometry)
        updateMarkupLayers(geometry)
        updatePlayhead()
    }

    /// A segment's frame in a lane: a rounded outline around what it
    /// keeps, wide at the ends for its handles, each with a grip. An end
    /// without one is as thin as the rest.
    private func addFrame(
        to path: CGMutablePath,
        grips: CGMutablePath,
        from startX: CGFloat,
        to endX: CGFloat,
        in lane: CGRect,
        handles: (start: Bool, end: Bool) = (true, true)
    ) {
        let border = Self.borderWidth
        let handle = Self.handleWidth
        let lead = handles.start ? handle : border
        let trail = handles.end ? handle : border
        path.addPath(CGPath(
            roundedRect: CGRect(x: startX - lead, y: lane.minY, width: endX - startX + lead + trail, height: lane.height),
            cornerWidth: handles.start && handles.end ? Self.trackCornerRadius : Self.stripCornerRadius,
            cornerHeight: handles.start && handles.end ? Self.trackCornerRadius : Self.stripCornerRadius,
            transform: nil
        ))
        path.addPath(CGPath(
            roundedRect: CGRect(x: startX, y: lane.minY + border, width: max(0, endX - startX), height: max(0, lane.height - border * 2)),
            cornerWidth: min(2, (endX - startX) / 2),
            cornerHeight: 2,
            transform: nil
        ))
        let gripHeight = min(14, lane.height * 0.4)
        for (centerX, shows) in [(startX - handle / 2, handles.start), (endX + handle / 2, handles.end)] where shows {
            grips.addPath(CGPath(
                roundedRect: CGRect(x: centerX - 1.25, y: lane.midY - gripHeight / 2, width: 2.5, height: gripHeight),
                cornerWidth: 1.25,
                cornerHeight: 1.25,
                transform: nil
            ))
        }
    }

    /// Which of a segment's sound handles a piece of a track shows: those
    /// at the edges it reaches, but not where a track laid in starts or
    /// ends there, which its own handle trims instead.
    private func segmentHandles(_ piece: CaptureViewerTrackPiece, track: Int) -> (start: Bool, end: Bool) {
        guard let added = edit.addedTrack(at: track), let kept = piece.kept else { return (piece.holdsStart, piece.holdsEnd) }
        return (
            piece.holdsStart && abs(kept.lowerBound - added.offset) > 0.000_001,
            piece.holdsEnd && abs(kept.upperBound - added.end) > 0.000_001
        )
    }

    /// Where a track laid in starts and ends on the timeline (the track's
    /// coordinates), if they show, with how wide the piece of it there is.
    private func trackEdges(
        _ track: Int,
        _ geometry: CaptureViewerTimelineGeometry
    ) -> (start: (x: CGFloat, width: CGFloat)?, end: (x: CGFloat, width: CGFloat)?) {
        guard let added = edit.addedTrack(at: track) else { return (nil, nil) }
        var edges: (start: (x: CGFloat, width: CGFloat)?, end: (x: CGFloat, width: CGFloat)?)
        for piece in edit.pieces(ofTrack: track) {
            let minX = geometry.x(for: piece.from, in: piece.segment)
            let maxX = geometry.x(for: piece.to, in: piece.segment)
            if abs(piece.from - added.offset) < 0.000_001 { edges.start = (minX, maxX - minX) }
            if abs(piece.to - added.end) < 0.000_001 { edges.end = (maxX, maxX - minX) }
        }
        return edges
    }

    /// A small tab on the outside of a track laid in, at the end the
    /// pointer is near (or drags), growing in and fading away as a markup
    /// bar's grips do.
    private func updateTrackHandles(_ geometry: CaptureViewerTimelineGeometry) {
        trackHandleLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        let lanes = audioLanes
        let now = CACurrentMediaTime()
        for (index, added) in edit.addedTracks.enumerated() {
            let track = edit.sourceTrackCount + index
            guard lanes.indices.contains(track) else { continue }
            let lane = lanes[track]
            let edges = trackEdges(track, geometry)
            for (isStart, edge) in [(true, edges.start), (false, edges.end)] {
                guard let edge else { continue }
                let key = TrackEdge(id: added.id, isStart: isStart)
                let transition = trackEdgeTransitions[key].flatMap { now - $0.start < Self.markupSelectionDuration + 0.05 ? $0 : nil }
                guard hoveredTrackEdge == key || transition?.appearing == false else { continue }
                let segment = edit.segmentIndex(at: isStart ? added.offset : added.end).map { edit.segments[$0].id }
                let isActive = selectedSegmentID == nil || selectedSegmentID == segment
                // Just past the frame's thin edge, overlapping it a little.
                let width = Self.trackHandleWidth
                let height = min(24, lane.height * 0.55)
                let outer = Self.borderWidth - 1
                let handle = CAShapeLayer()
                handle.frame = CGRect(
                    x: isStart ? edge.x - outer - width : edge.x + outer,
                    y: lane.midY - height / 2,
                    width: width,
                    height: height
                )
                handle.path = CGPath(roundedRect: handle.bounds, cornerWidth: 2, cornerHeight: 2, transform: nil)
                handle.fillColor = (isActive ? audioFrameLayer : mutedAudioFrameLayer).fillColor
                let grip = CAShapeLayer()
                grip.frame = handle.bounds
                let gripHeight = min(10, height * 0.45)
                grip.path = CGPath(
                    roundedRect: CGRect(x: (width - 1.5) / 2, y: (height - gripHeight) / 2, width: 1.5, height: gripHeight),
                    cornerWidth: 0.75,
                    cornerHeight: 0.75,
                    transform: nil
                )
                grip.fillColor = NSColor.white.cgColor
                handle.addSublayer(grip)
                trackHandleLayer.addSublayer(handle)
                if let transition {
                    animateGrip(handle, contents: nil, appearing: transition.appearing, since: transition.start)
                }
            }
        }
    }

    /// Sound dragged over: in each of its lanes, an outline where it would
    /// play, as wide as it will be, cut off at the timeline's end.
    private func updateDropPreview(_ geometry: CaptureViewerTimelineGeometry) {
        guard let preview = dropPreview else {
            dropLayer.path = nil
            return
        }
        let path = CGMutablePath()
        let lanes = audioLanes
        for (index, length) in preview.lengths.enumerated() where lanes.indices.contains(trackCount + index) {
            let lane = lanes[trackCount + index]
            for piece in edit.pieces(from: preview.start, to: preview.start + length) {
                let minX = geometry.x(for: piece.from, in: piece.segment)
                let maxX = max(geometry.x(for: piece.to, in: piece.segment), minX + 4)
                path.addPath(CGPath(
                    roundedRect: CGRect(x: minX, y: lane.minY, width: maxX - minX, height: lane.height).insetBy(dx: 1, dy: 1),
                    cornerWidth: Self.stripCornerRadius,
                    cornerHeight: Self.stripCornerRadius,
                    transform: nil
                ))
            }
        }
        dropLayer.path = path
    }

    /// The speed across each segment's kept frames, on a scale where each
    /// doubling rises the same: 1× in the middle, 8× and ⅛× at the edges.
    private func updateSpeedLine(_ geometry: CaptureViewerTimelineGeometry) {
        guard edit.isRetimed else {
            speedLayer.path = nil
            return
        }
        let lane = topLane
        let reach = lane.height / 2 - Self.borderWidth - 3
        speedLayer.path = line(geometry) { time, segment in
            let level = min(max(log2(self.edit.playbackSpeed(at: time, segment: segment)) / 3, -1), 1)
            return lane.midY + CGFloat(level) * reach
        }
    }

    /// Where silence and full volume sit in a sound track's lane.
    private func volumeRange(track: Int) -> (silent: CGFloat, full: CGFloat)? {
        let lanes = audioLanes
        guard lanes.indices.contains(track) else { return nil }
        let lane = lanes[track]
        let inset = Self.borderWidth + 3
        return (lane.minY + inset, lane.maxY - (showsFrames ? inset : Self.keyframeClearance))
    }

    /// Where a volume (0 to 1) sits in a sound track's lane.
    private func volumeY(_ volume: Double, track: Int) -> CGFloat {
        guard let range = volumeRange(track: track) else { return 0 }
        return range.silent + CGFloat(volume) * (range.full - range.silent)
    }

    private func volume(atY y: CGFloat, track: Int) -> Double {
        guard let range = volumeRange(track: track), range.full > range.silent else { return 1 }
        return Double(min(max((y - range.silent) / (range.full - range.silent), 0), 1))
    }

    /// The volume across each segment's kept sound, in every sound track's
    /// lane (it's every track's) as far as the track plays, with a dot for
    /// each keyframe on it.
    private func updateVolumeLine(_ geometry: CaptureViewerTimelineGeometry) {
        let lines = CGMutablePath()
        let dots = CGMutablePath()
        for track in 0..<trackCount {
            let spans = edit.pieces(ofTrack: track).compactMap { piece in
                piece.kept.map { (segment: piece.segment, from: $0.lowerBound, to: $0.upperBound) }
            }
            lines.addPath(line(geometry, spans: spans) { time, segment in
                self.volumeY(self.edit.playbackVolume(at: time, segment: segment), track: track)
            })
            for (_, _, center) in volumeDots(geometry, track: track) {
                let diameter = Self.volumeDotDiameter
                dots.addEllipse(in: CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter))
            }
        }
        volumeLayer.path = lines
        volumeDotLayer.path = dots
    }

    /// Keyframes' dots on the volume line in a track's lane, in the
    /// track's coordinates.
    private func volumeDots(_ geometry: CaptureViewerTimelineGeometry, track: Int) -> [(CaptureViewerVideoKeyframe, Int, CGPoint)] {
        guard track < trackCount else { return [] }
        let pieces = edit.pieces(ofTrack: track)
        return edit.visibleKeyframes.filter { keyframe, segment in
            pieces.contains { $0.segment == segment && $0.kept?.contains(keyframe.time) == true }
        }.map { keyframe, segment in
            let id = edit.segments[segment].id
            let point = CGPoint(
                x: geometry.x(for: keyframe.time, in: segment),
                y: volumeY(edit.playbackVolume(at: keyframe.time, segment: id), track: track)
            )
            return (keyframe, segment, point)
        }
    }

    /// A line across each segment's kept part, `y` given for each time.
    private func line(_ geometry: CaptureViewerTimelineGeometry, y: (Double, UUID) -> CGFloat) -> CGPath {
        line(geometry, spans: edit.segments.enumerated().map { ($0.offset, $0.element.start, $0.element.end) }, y: y)
    }

    /// A line across stretches of segments (by their index).
    private func line(
        _ geometry: CaptureViewerTimelineGeometry,
        spans: [(segment: Int, from: Double, to: Double)],
        y: (Double, UUID) -> CGFloat
    ) -> CGPath {
        let path = CGMutablePath()
        for (index, from, to) in spans where edit.segments.indices.contains(index) {
            let segment = edit.segments[index]
            guard to > from else { continue }
            let startX = geometry.x(for: from, in: index)
            let endX = geometry.x(for: to, in: index)
            let steps = max(2, Int((endX - startX) / 2))
            for step in 0...steps {
                // Just inside the ends, where the sound is still playing.
                let time = min(max(from + (to - from) * Double(step) / Double(steps), from + 0.000_01), to - 0.000_01)
                let point = CGPoint(x: startX + (endX - startX) * CGFloat(step) / CGFloat(steps), y: y(time, segment.id))
                step == 0 ? path.move(to: point) : path.addLine(to: point)
            }
        }
        return path
    }

    /// Where a keyframe's diamond is centred, in this view: on the top
    /// edge of the frames (or the first sound track's) at its time.
    private func keyframeCenter(_ keyframe: CaptureViewerVideoKeyframe, in segment: Int, _ geometry: CaptureViewerTimelineGeometry) -> CGPoint {
        CGPoint(
            x: trackFrame.minX + geometry.x(for: keyframe.time, in: segment),
            y: trackFrame.minY + topLane.maxY - Self.borderWidth / 2
        )
    }

    // MARK: Markup lane

    /// Where a markup's bar shows: a piece for each segment keeping part of
    /// its stretch, in the track's coordinates, noting which pieces hold
    /// its start and its end.
    private struct MarkupPiece {
        let rect: CGRect
        let segment: Int
        let from: Double
        let to: Double
        let holdsStart: Bool
        let holdsEnd: Bool
    }

    private func markupPieces(_ markup: CaptureViewerTimelineMarkup, _ geometry: CaptureViewerTimelineGeometry) -> [MarkupPiece] {
        guard let row = markupRowFrame(markup.row) else { return [] }
        let timing = markup.timing
        var pieces: [MarkupPiece] = []
        for (index, segment) in edit.segments.enumerated() {
            let from = max(timing.start, segment.start)
            let to = min(timing.end, segment.end)
            guard to >= from else { continue }
            let minX = geometry.x(for: from, in: index)
            let maxX = max(geometry.x(for: to, in: index), minX + 4)
            pieces.append(MarkupPiece(
                rect: CGRect(x: minX, y: row.minY, width: maxX - minX, height: row.height),
                segment: index,
                from: from,
                to: to,
                holdsStart: abs(from - timing.start) < 0.000_1,
                holdsEnd: abs(to - timing.end) < 0.000_1
            ))
        }
        return pieces
    }

    /// Black or white, whichever reads on the markup's colour.
    private static func ink(on color: CaptureViewerAnnotationColor) -> NSColor {
        let rgb = color.components
        let luminance = 0.299 * rgb.red + 0.587 * rgb.green + 0.114 * rgb.blue
        return luminance > 0.6 ? NSColor.black.withAlphaComponent(0.82) : .white
    }

    /// Bars in each markup's colour, with its icon and name; while one is
    /// picked the rest fade back, and it shows grips at the ends it trims
    /// from. Keyframes are small diamonds along it.
    private func updateMarkupLayers(_ geometry: CaptureViewerTimelineGeometry) {
        markupLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        guard markupLane != nil, edit.duration > 0, !isPlaceholder else {
            markupHintLayer.isHidden = true
            return
        }
        let scale = window?.backingScaleFactor ?? 2
        if markups.isEmpty, let row = markupRowFrame(0) {
            markupHintLayer.isHidden = false
            markupHintLayer.contentsScale = scale
            markupHintLayer.foregroundColor = NSColor.secondaryLabelColor.cgColor
            let lineHeight: CGFloat = 15
            markupHintLayer.frame = CGRect(x: 8, y: row.midY - lineHeight / 2, width: max(0, row.width - 16), height: lineHeight)
        } else {
            markupHintLayer.isHidden = true
        }
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        let anySelected = markups.contains(where: \.isSelected)
        let now = CACurrentMediaTime()
        for markup in markups {
            let ink = Self.ink(on: markup.color)
            for piece in markupPieces(markup, geometry) {
                let rect = piece.rect
                let bar = CALayer()
                bar.frame = rect
                bar.cornerRadius = min(Self.stripCornerRadius, rect.height / 2, rect.width / 2)
                bar.cornerCurve = .continuous
                // Unclipped, so a keyframe right at an end shows whole.
                bar.masksToBounds = false
                // Solid; only white needs an edge to stand out from the window.
                bar.backgroundColor = markup.color.nsColor.cgColor
                bar.borderColor = NSColor.black.withAlphaComponent(0.1).cgColor
                bar.borderWidth = markup.color == .white ? 1 : 0
                bar.opacity = anySelected && !markup.isSelected ? 0.55 : 1
                markupLayer.addSublayer(bar)
                // A grip shows at an end while the pointer is near it (or
                // drags it); the icon and name move over for the start's.
                let startEdge = MarkupEdge(index: markup.index, isStart: true)
                let endEdge = MarkupEdge(index: markup.index, isStart: false)
                let startShown = piece.holdsStart && hoveredMarkupEdge == startEdge
                let endShown = piece.holdsEnd && hoveredMarkupEdge == endEdge
                let contents = CALayer()
                contents.frame = bar.bounds
                bar.addSublayer(contents)
                let room = startShown ? Self.markupGripRoom : 0
                var textX = 5 + room
                if rect.width >= 18 + room, let icon = markupIcon(markup.kind.symbolName, ink: ink, scale: scale) {
                    let size = CGSize(width: CGFloat(icon.width) / scale, height: CGFloat(icon.height) / scale)
                    let iconLayer = CALayer()
                    iconLayer.contents = icon
                    iconLayer.contentsScale = scale
                    iconLayer.frame = CGRect(x: textX, y: ((rect.height - size.height) / 2).rounded(), width: size.width, height: size.height)
                    contents.addSublayer(iconLayer)
                    textX = iconLayer.frame.maxX + 4
                }
                let trailing = 6 + (endShown ? Self.markupGripRoom : 0)
                if rect.width - textX - trailing >= 14 {
                    let label = CATextLayer()
                    label.string = markup.label
                    label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
                    label.fontSize = 11
                    label.foregroundColor = ink.cgColor
                    label.truncationMode = .end
                    label.contentsScale = scale
                    label.frame = CGRect(x: textX, y: ((rect.height - 14) / 2).rounded(), width: rect.width - textX - trailing, height: 14)
                    contents.addSublayer(label)
                }
                let gripHeight = min(12, rect.height - 10)
                for (edge, holds, shown, gripX) in [
                    (startEdge, piece.holdsStart, startShown, Self.markupGripInset),
                    (endEdge, piece.holdsEnd, endShown, rect.width - Self.markupGripInset - 2),
                ] where holds {
                    let transition = markupEdgeTransitions[edge].flatMap { now - $0.start < Self.markupSelectionDuration + 0.05 ? $0 : nil }
                    guard shown || transition?.appearing == false else { continue }
                    let grip = CAShapeLayer()
                    grip.frame = bar.bounds
                    grip.path = CGPath(
                        roundedRect: CGRect(x: gripX, y: (rect.height - gripHeight) / 2, width: 2, height: gripHeight),
                        cornerWidth: 1,
                        cornerHeight: 1,
                        transform: nil
                    )
                    grip.fillColor = ink.withAlphaComponent(0.6).cgColor
                    bar.addSublayer(grip)
                    if let transition {
                        animateGrip(grip, contents: edge.isStart ? contents : nil, appearing: transition.appearing, since: transition.start)
                    }
                }
                let diamonds = CAShapeLayer()
                let selectedDiamonds = CAShapeLayer()
                let normal = CGMutablePath()
                let picked = CGMutablePath()
                for keyframe in markup.timing.keyframes where keyframe.time >= piece.from - 0.000_1 && keyframe.time <= piece.to + 0.000_1 {
                    let center = CGPoint(x: geometry.x(for: keyframe.time, in: piece.segment) - rect.minX, y: rect.height / 2)
                    let isPicked = selectedMarkupKeyframe?.id == keyframe.id
                    (isPicked ? picked : normal).addPath(Self.diamond(at: center, side: Self.markupKeyframeSide))
                }
                for (shape, path, fill) in [(diamonds, normal, NSColor.white), (selectedDiamonds, picked, palette.accent)] {
                    shape.path = path
                    shape.fillColor = fill.cgColor
                    shape.strokeColor = NSColor.black.withAlphaComponent(0.45).cgColor
                    shape.lineWidth = 1
                    bar.addSublayer(shape)
                }
            }
        }
    }

    /// A grip grows in (or shrinks away) at a bar's end, quick and soft,
    /// from `start` on; at the start, the icon and name slide over for it.
    private func animateGrip(_ grip: CAShapeLayer, contents: CALayer?, appearing: Bool, since start: CFTimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if !appearing { grip.removeFromSuperlayer() }
            return
        }
        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
        func animation(_ keyPath: String, from: Any, to: Any) -> CABasicAnimation {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.beginTime = start
            animation.duration = Self.markupSelectionDuration
            animation.timingFunction = timing
            animation.fillMode = .both
            return animation
        }
        let room = Self.markupGripRoom
        contents?.add(animation("transform.translation.x", from: appearing ? -room : room, to: 0), forKey: "markup-slide")
        if !appearing {
            // Only here to fade out; gone once it has.
            grip.opacity = 0
        }
        grip.add(animation(#keyPath(CALayer.opacity), from: appearing ? 0 : 1, to: appearing ? 1 : 0), forKey: "markup-grip-fade")
        grip.add(animation("transform.scale.y", from: appearing ? 0.3 : 1, to: appearing ? 1 : 0.3), forKey: "markup-grip-grow")
    }

    private static func diamond(at center: CGPoint, side: CGFloat) -> CGPath {
        var turn = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: .pi / 4)
        return CGPath(
            roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side),
            cornerWidth: 1.5,
            cornerHeight: 1.5,
            transform: &turn
        )
    }

    private func markupIcon(_ symbolName: String, ink: NSColor, scale: CGFloat) -> CGImage? {
        let key = "\(symbolName)-\(ink == .white ? "light" : "dark")-\(scale)"
        if let cached = markupIcons[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [ink]))
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) else { return nil }
        let size = symbol.size
        guard let rep = NSBitmapImageRep(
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
        symbol.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        markupIcons[key] = rep.cgImage
        return rep.cgImage
    }

    /// The markup bar under `point` (this view's coordinates), topmost first.
    private func markupHit(at point: CGPoint) -> (markup: CaptureViewerTimelineMarkup, piece: MarkupPiece)? {
        guard markupLane != nil, edit.duration > 0 else { return nil }
        let local = CGPoint(x: point.x - trackFrame.minX, y: point.y - trackFrame.minY)
        let geometry = geometry
        for markup in markups.reversed() {
            if let piece = markupPieces(markup, geometry).first(where: { $0.rect.insetBy(dx: -2, dy: -1).contains(local) }) {
                return (markup, piece)
            }
        }
        return nil
    }

    /// What pressing a markup bar at `point` grabs: a keyframe on it, an
    /// end that holds its start or end, or the bar itself.
    private func markupGrab(at point: CGPoint) -> Drag? {
        guard let hit = markupHit(at: point) else { return nil }
        let x = point.x - trackFrame.minX
        let rect = hit.piece.rect
        let markup = hit.markup
        let geometry = geometry
        if let keyframe = markup.timing.keyframes
            .filter({ $0.time >= hit.piece.from - 0.000_1 && $0.time <= hit.piece.to + 0.000_1 })
            .map({ ($0, geometry.x(for: $0.time, in: hit.piece.segment)) })
            .filter({ abs($0.1 - x) <= Self.markupKeyframeSide })
            .min(by: { abs($0.1 - x) < abs($1.1 - x) }) {
            return .markupKeyframe(markup.index, keyframe.0.id, offset: keyframe.1 - x, before: markup.timing)
        }
        let reach = min(Self.markupEdgeReach, rect.width / 4)
        if hit.piece.holdsStart, x - rect.minX <= reach {
            return .markupStart(markup.index, offset: rect.minX - x, before: markup.timing)
        }
        if hit.piece.holdsEnd, rect.maxX - x <= reach {
            return .markupEnd(markup.index, offset: rect.maxX - x, before: markup.timing)
        }
        return .markupMove(markup.index, grabTime: time(atX: x), before: markup.timing)
    }

    /// The source time under `x` (the track's coordinates).
    private func time(atX x: CGFloat) -> Double {
        let geometry = geometry
        return geometry.time(for: x, in: geometry.segmentIndex(at: x) ?? 0)
    }

    /// Where `time` sits on the track, in the segment keeping it.
    private func x(forTime time: Double) -> CGFloat {
        geometry.x(for: time, in: edit.segmentIndex(at: time) ?? 0)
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
        guard !isPlaceholder, edit.duration > 0, let index = edit.segmentIndex(at: edit.clamped(playhead)) else {
            playheadLayer.isHidden = true
            return
        }
        let segment = edit.segments[index]
        let time = min(max(playhead, segment.start), segment.end)
        let x = geometry.x(for: time, in: index)
        let inset = Self.borderWidth + 1
        // One in each lane, moving together with the lanes' gap between.
        let path = CGMutablePath()
        for lane in [markupLane, videoLane].compactMap({ $0 }) + audioLanes {
            path.addPath(CGPath(
                roundedRect: CGRect(x: x - 1.25, y: lane.minY + inset, width: 2.5, height: max(0, lane.height - inset * 2)),
                cornerWidth: 1.25,
                cornerHeight: 1.25,
                transform: nil
            ))
        }
        playheadLayer.isHidden = false
        playheadLayer.path = path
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
        // No ground behind the lanes: the gaps between them show the window.
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        var yellow = NSColor.systemYellow
        effectiveAppearance.performAsCurrentDrawingAppearance {
            yellow = NSColor.systemYellow.usingColorSpace(.sRGB) ?? .systemYellow
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameLayer.fillColor = palette.accent.cgColor
        mutedFrameLayer.fillColor = palette.accent.withAlphaComponent(0.4).cgColor
        audioFrameLayer.fillColor = yellow.cgColor
        mutedAudioFrameLayer.fillColor = yellow.withAlphaComponent(0.4).cgColor
        volumeDotLayer.strokeColor = yellow.cgColor
        // Over sound alone it shares a lane with the white volume line.
        speedLayer.strokeColor = showsFrames ? NSColor.white.withAlphaComponent(0.85).cgColor : palette.accent.cgColor
        // White with an accent edge, or the other way round when selected.
        keyframeLayer.fillColor = NSColor.white.cgColor
        keyframeLayer.strokeColor = palette.accent.cgColor
        selectedKeyframeLayer.fillColor = palette.accent.cgColor
        selectedKeyframeLayer.strokeColor = NSColor.white.cgColor
        dropLayer.strokeColor = palette.accent.cgColor
        dropLayer.fillColor = palette.accent.withAlphaComponent(0.12).cgColor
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
        guard let superview, !isPlaceholder else { return nil }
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
        let grab = markupGrab(at: point)
        switch grab {
        case .markupStart(let index, _, _)?: setHoveredMarkupEdge(MarkupEdge(index: index, isStart: true))
        case .markupEnd(let index, _, _)?: setHoveredMarkupEdge(MarkupEdge(index: index, isStart: false))
        default: setHoveredMarkupEdge(nil)
        }
        let trackEdge = grab == nil ? grabbedTrackEdge(at: point) : nil
        setHoveredTrackEdge(trackEdge.map { TrackEdge(id: $0.id, isStart: $0.isStart) })
        switch grab {
        case .markupKeyframe?: NSCursor.pointingHand.set(); return
        case .markupStart?: NSCursor.frameResize(position: .left, directions: .all).set(); return
        case .markupEnd?: NSCursor.frameResize(position: .right, directions: .all).set(); return
        case .markupMove?: NSCursor.openHand.set(); return
        default: break
        }
        if let trackEdge {
            NSCursor.frameResize(position: trackEdge.isStart ? .left : .right, directions: .all).set()
            return
        }
        switch grabbedHandle(at: point) {
        case .start?: NSCursor.frameResize(position: .left, directions: .all).set()
        case .end?: NSCursor.frameResize(position: .right, directions: .all).set()
        default:
            switch grabbedVolume(at: point) {
            case .keyframeVolume?: NSCursor.pointingHand.set()
            case .segmentVolume?: NSCursor.rowResize.set()
            default: (grabbedTrack(at: point) == nil ? NSCursor.arrow : NSCursor.openHand).set()
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil else { return }
        setHoveredMarkupEdge(nil)
        setHoveredTrackEdge(nil)
        NSCursor.arrow.set()
    }

    private func setHoveredMarkupEdge(_ edge: MarkupEdge?) {
        guard edge != hoveredMarkupEdge else { return }
        let now = CACurrentMediaTime()
        if let old = hoveredMarkupEdge { markupEdgeTransitions[old] = (false, now) }
        if let edge { markupEdgeTransitions[edge] = (true, now) }
        hoveredMarkupEdge = edge
        updateLayers()
    }

    private func setHoveredTrackEdge(_ edge: TrackEdge?) {
        guard edge != hoveredTrackEdge else { return }
        let now = CACurrentMediaTime()
        if let old = hoveredTrackEdge { trackEdgeTransitions[old] = (false, now) }
        if let edge { trackEdgeTransitions[edge] = (true, now) }
        hoveredTrackEdge = edge
        updateLayers()
    }

    /// ⌘ or ⌃ held: the playhead and bars move freely, never snapping.
    private static func movesFreely(_ event: NSEvent) -> Bool {
        !event.modifierFlags.intersection([.command, .control]).isEmpty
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
        if let grab = markupGrab(at: point), let hit = markupHit(at: point) {
            drag = grab
            onMarkupSelect?(hit.markup.index)
            switch grab {
            case .markupKeyframe(let index, let id, _, let before):
                setSelectedMarkupKeyframe((index, id))
                if let time = before.keyframes.first(where: { $0.id == id })?.time {
                    playhead = time
                    updatePlayhead()
                    onScrub?(time)
                }
            case .markupMove:
                setSelectedMarkupKeyframe(nil)
                NSCursor.closedHand.set()
                // Shows a frame where it's on screen, and moves with it.
                let timing = hit.markup.timing
                markupPlayheadOffset = timing.contains(playhead) ? playhead - timing.start : 0
                if !timing.contains(playhead) {
                    playhead = timing.start
                    updatePlayhead()
                    onScrub?(playhead)
                }
            default:
                setSelectedMarkupKeyframe(nil)
            }
            return
        }
        if let lane = markupLane, lane.insetBy(dx: 0, dy: -Self.laneGap / 2).contains(CGPoint(x: point.x - trackFrame.minX, y: point.y - trackFrame.minY)) {
            // Empty space above the frames: nothing picked, just scrubbing.
            onMarkupSelect?(nil)
            setSelectedMarkupKeyframe(nil)
            drag = .scrub
            mouseDragged(with: event)
            return
        }
        if let edge = grabbedTrackEdge(at: point) {
            setHoveredTrackEdge(TrackEdge(id: edge.id, isStart: edge.isStart))
            drag = .trackEdge(edge.id, isStart: edge.isStart, offset: edge.x - (point.x - trackFrame.minX), before: edit)
            NSCursor.frameResize(position: edge.isStart ? .left : .right, directions: .all).set()
            return
        } else if let handle = grabbedHandle(at: point, alone: event.modifierFlags.contains(.option)) {
            drag = handle
        } else if let volume = grabbedVolume(at: point) {
            switch volume {
            case .keyframeVolume(let id, _, _): setSelectedKeyframe(id)
            case .segmentVolume(let id, _, _, _): setSelectedSegment(id)
            default: break
            }
            drag = volume
        } else if let track = grabbedTrack(at: point) {
            drag = .trackMove(track.id, grabTime: time(atX: point.x - trackFrame.minX), before: edit)
            NSCursor.closedHand.set()
            return
        } else {
            // An empty stretch of a lane laid in just scrubs.
            if addedTrack(at: point) == nil, let index = geometry.segmentIndex(at: point.x - trackFrame.minX) {
                setSelectedSegment(edit.segments[index].id)
            }
            drag = .scrub
        }
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let x = point.x - trackFrame.minX
        let y = point.y - trackFrame.minY
        let geometry = geometry
        switch drag {
        case .start(let id, let lane, let alone, let offset, _):
            guard let index = edit.index(of: id) else { return }
            var edit = edit
            let target = geometry.time(for: x + offset, in: index)
            switch (lane, alone) {
            case (.video, false): edit.setStart(target, of: id)
            case (.video, true): edit.setStart(target, of: id, keepingAudio: true)
            // The sound's handle, together: the frames move by as much.
            case (.audio, false): edit.setStart(target - edit.segments[index].audioLead, of: id)
            case (.audio, true): edit.setAudioStart(target, of: id)
            }
            let time = lane == .video ? edit.segments[index].start : edit.segments[index].audioStart
            playhead = time
            self.edit = edit
            updateLayers()
            onEditChange?(edit, time)
            showTime(time, atX: geometry.x(for: time, in: index) - Self.handleWidth / 2)
        case .end(let id, let lane, let alone, let offset, _):
            guard let index = edit.index(of: id) else { return }
            var edit = edit
            let target = geometry.time(for: x + offset, in: index)
            switch (lane, alone) {
            case (.video, false): edit.setEnd(target, of: id)
            case (.video, true): edit.setEnd(target, of: id, keepingAudio: true)
            case (.audio, false): edit.setEnd(target + edit.segments[index].audioTail, of: id)
            case (.audio, true): edit.setAudioEnd(target, of: id)
            }
            let time = lane == .video ? edit.segments[index].end : edit.segments[index].audioEnd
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
            let speed = edit.keyframes.first { $0.id == id }?.speed ?? 1
            showTime(time, atX: geometry.x(for: time, in: segment), speed: speed)
        case .segmentVolume(let id, let time, let track, let before):
            // What the line shows is the segment's volume times the rest;
            // set the segment's so the line meets the pointer.
            guard let index = before.index(of: id) else { return }
            let others = before.playbackVolume(at: time, segment: id) / max(before.segments[index].volume, 0.0001)
            var edit = before
            let target = volume(atY: y, track: track)
            edit.setVolume(others > 0.0001 ? target / others : target, segment: id)
            self.edit = edit
            updateLayers()
            onVolumeChange?(edit)
            showVolume(edit.playbackVolume(at: time, segment: id), atX: geometry.x(for: time, in: index))
        case .keyframeVolume(let id, let track, let before):
            guard let entry = before.visibleKeyframes.first(where: { $0.keyframe.id == id }) else { return }
            let segmentID = before.segments[entry.segment].id
            let shown = before.playbackVolume(at: entry.keyframe.time, segment: segmentID)
            let others = shown / max(entry.keyframe.volume, 0.0001)
            var edit = before
            let target = volume(atY: y, track: track)
            edit.setVolume(others > 0.0001 ? target / others : target, keyframe: id)
            self.edit = edit
            updateLayers()
            onVolumeChange?(edit)
            showVolume(edit.playbackVolume(at: entry.keyframe.time, segment: segmentID), atX: geometry.x(for: entry.keyframe.time, in: entry.segment))
        case .trackMove(let id, let grabTime, let before):
            guard let track = before.addedTracks.first(where: { $0.id == id }) else { return }
            // Measured along the timeline as it was when grabbed, which
            // grows and shrinks with the track for sound alone.
            let grabbed = CaptureViewerTimelineGeometry(width: trackFrame.width, handleWidth: Self.handleWidth, slots: before.segments.map(\.slot))
            var offset = track.offset + grabbed.time(for: x, in: grabbed.segmentIndex(at: x) ?? 0) - grabTime
            if !Self.movesFreely(event), let snap = trackSnap(start: offset, length: track.length, in: before, grabbed) {
                offset += snap
            }
            var edit = before
            edit.moveTrack(id, to: offset)
            self.edit = edit
            updateLayers()
            let start = edit.addedTracks.first { $0.id == id }?.offset ?? offset
            showTime(start, atX: self.x(forTime: start))
        case .trackEdge(let id, let isStart, let offset, let before):
            // Measured along the timeline as it was, as a move is, and on
            // past its end, where sound alone can run on.
            let grabbed = CaptureViewerTimelineGeometry(width: trackFrame.width, handleWidth: Self.handleWidth, slots: before.segments.map(\.slot))
            var target = Self.time(atX: x + offset, runningOnAlong: grabbed)
            if !Self.movesFreely(event), let snap = trackSnap(near: target, in: before, grabbed, trimming: true) {
                target = snap.time
            }
            var edit = before
            if isStart {
                edit.trimTrack(id, start: target)
            } else {
                edit.trimTrack(id, end: target)
            }
            self.edit = edit
            updateLayers()
            guard let track = edit.addedTracks.first(where: { $0.id == id }) else { return }
            let edge = isStart ? track.offset : track.end
            showTime(edge, atX: self.x(forTime: edge))
        case .scrub:
            scrub(toX: x, free: Self.movesFreely(event))
        case .markupMove(let index, let grabTime, let before):
            var timing = before
            timing.move(to: before.start + time(atX: x) - grabTime, duration: edit.duration)
            // Its start or end lands on a cut or another markup's end when
            // close (⌘ or ⌃: never).
            if !Self.movesFreely(event) {
                let snaps = [timing.start, timing.end].compactMap { edge in
                    markupSnap(near: edge, excluding: index).map { ($0 - edge, abs(self.x(forTime: $0) - self.x(forTime: edge))) }
                }
                if let best = snaps.min(by: { $0.1 < $1.1 }) {
                    timing.move(to: timing.start + best.0, duration: edit.duration)
                }
            }
            onMarkupTimingChange?(index, timing)
            // The playhead moves with it, showing the same moment of it.
            playhead = min(max(timing.start + markupPlayheadOffset, timing.start), timing.end)
            updatePlayhead()
            onScrub?(playhead)
            showRange(timing.start, timing.end)
        case .markupStart(let index, let offset, let before):
            var timing = before
            let target = time(atX: x + offset)
            timing.setStart(Self.movesFreely(event) ? target : markupSnap(near: target, excluding: index) ?? target)
            onMarkupTimingChange?(index, timing)
            scrubMarkupEdge(to: timing.start)
        case .markupEnd(let index, let offset, let before):
            var timing = before
            let target = time(atX: x + offset)
            timing.setEnd(Self.movesFreely(event) ? target : markupSnap(near: target, excluding: index) ?? target, duration: edit.duration)
            onMarkupTimingChange?(index, timing)
            scrubMarkupEdge(to: timing.end)
        case .markupKeyframe(let index, let id, let offset, let before):
            var timing = before
            timing.moveKeyframe(id, to: time(atX: x + offset))
            onMarkupTimingChange?(index, timing)
            if let time = timing.keyframes.first(where: { $0.id == id })?.time {
                scrubMarkupEdge(to: time)
            }
        }
    }

    /// Moves the playhead to `x` (the track's coordinates), snapping to a
    /// cut or a markup's end when close unless `free`.
    private func scrub(toX x: CGFloat, free: Bool) {
        let geometry = geometry
        guard var index = geometry.segmentIndex(at: x) else { return }
        let segment = edit.segments[index]
        playhead = min(max(geometry.time(for: x, in: index), segment.start), segment.end)
        if !free, let snap = snapTarget(nearX: x, geometry) {
            playhead = snap.time
            index = snap.segment
        }
        updatePlayhead()
        onScrub?(playhead)
        showTime(playhead, atX: geometry.x(for: playhead, in: index))
    }

    /// A cut, or another markup's start or end, within reach of `time`
    /// for a markup bar's end being dragged.
    private func markupSnap(near time: Double, excluding index: Int) -> Double? {
        var targets: [Double] = []
        for segment in edit.segments {
            targets += [segment.start, segment.end]
        }
        for markup in markups where markup.index != index {
            targets += [markup.timing.start, markup.timing.end]
        }
        let x = self.x(forTime: time)
        return targets
            .map { ($0, abs(self.x(forTime: $0) - x)) }
            .filter { $0.1 <= Self.snapReach }
            .min { $0.1 < $1.1 }?.0
    }

    /// How far to shift a track starting at `start` so its start or end
    /// lands on a cut, the playhead or the source's end, when one is in
    /// reach. Ends at the very start or end of the timeline stay put.
    private func trackSnap(start: Double, length: Double, in edit: CaptureViewerVideoEdit, _ geometry: CaptureViewerTimelineGeometry) -> Double? {
        var best: (shift: Double, distance: CGFloat)?
        for edge in [start, start + length] where edge > 0.000_1 && edge < edit.duration - 0.000_1 {
            if let snap = trackSnap(near: edge, in: edit, geometry), snap.distance < best?.distance ?? .infinity {
                best = (snap.time - edge, snap.distance)
            }
        }
        return best?.shift
    }

    /// The cut, the playhead or the source's end nearest a track's edge at
    /// `edge`, if in reach. `trimming`, sound alone's end doesn't count
    /// where it's only the tracks' own end.
    private func trackSnap(
        near edge: Double,
        in edit: CaptureViewerVideoEdit,
        _ geometry: CaptureViewerTimelineGeometry,
        trimming: Bool = false
    ) -> (time: Double, distance: CGFloat)? {
        func x(_ time: Double) -> CGFloat { geometry.x(for: time, in: edit.segmentIndex(at: time) ?? 0) }
        var targets: [Double] = edit.segments.flatMap { [$0.start, $0.end] } + [playhead, edit.sourceDuration]
        if trimming, edit.growsWithAddedTracks, edit.duration > edit.sourceDuration + 0.000_1 {
            targets.removeAll { abs($0 - edit.duration) < 0.000_1 }
        }
        let edgeX = x(edge)
        return targets
            .map { ($0, abs(x($0) - edgeX)) }
            .filter { $0.1 <= Self.snapReach }
            .min { $0.1 < $1.1 }
    }

    /// The time under `x` along `geometry`, running on past its end at the
    /// last segment's scale.
    private static func time(atX x: CGFloat, runningOnAlong geometry: CaptureViewerTimelineGeometry) -> Double {
        if let last = geometry.strips.indices.last, geometry.strips[last].width > 0 {
            let strip = geometry.strips[last]
            let slot = geometry.slots[last]
            let past = x - (strip.minX + strip.width)
            if past > 0 {
                return slot.upperBound + Double(past / strip.width) * (slot.upperBound - slot.lowerBound)
            }
        }
        return geometry.time(for: x, in: geometry.segmentIndex(at: x) ?? 0)
    }

    // MARK: Two-finger scrubbing

    /// Sideways scrolling moves the playhead (all its lanes) the way the
    /// fingers go, snapping like a drag (⌘ or ⌃: freely); up and down
    /// scrolling passes on.
    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        guard !isPlaceholder, edit.duration > 0, drag == nil,
              scrollX != nil ? dx != 0 || dy == 0 : abs(dx) > abs(dy) else {
            super.scrollWheel(with: event)
            return
        }
        guard dx != 0 else { return }
        if event.phase == .began || scrollX == nil {
            let index = edit.segmentIndex(at: edit.clamped(playhead)) ?? 0
            scrollX = geometry.x(for: playhead, in: index)
        }
        let fingers = event.isDirectionInvertedFromDevice ? dx : -dx
        let step = fingers * (event.hasPreciseScrollingDeltas ? 1 : 8)
        let x = min(max((scrollX ?? 0) + step, 0), trackFrame.width)
        scrollX = x
        scrub(toX: x, free: Self.movesFreely(event))
        // Done once the fingers (and any glide after) stop.
        scrollEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            self?.scrollX = nil
            self?.hideTime()
        }
        scrollEnd = end
        let finished = event.momentumPhase == .ended || (event.phase == .ended && event.momentumPhase == [])
        DispatchQueue.main.asyncAfter(deadline: .now() + (finished ? 0.35 : 0.6), execute: end)
    }

    /// The cut or markup end within reach of `x` (the track's
    /// coordinates), nearest first: the ends of what each segment keeps,
    /// and where each piece of markup shows up and goes.
    private func snapTarget(nearX x: CGFloat, _ geometry: CaptureViewerTimelineGeometry) -> (time: Double, segment: Int)? {
        var targets: [(time: Double, segment: Int)] = []
        for (index, segment) in edit.segments.enumerated() {
            targets.append((segment.start, index))
            targets.append((segment.end, index))
        }
        for markup in markups {
            for piece in markupPieces(markup, geometry) {
                if piece.holdsStart { targets.append((piece.from, piece.segment)) }
                if piece.holdsEnd { targets.append((piece.to, piece.segment)) }
            }
        }
        return targets
            .map { ($0, abs(geometry.x(for: $0.time, in: $0.segment) - x)) }
            .filter { $0.1 <= Self.snapReach }
            .min { $0.1 < $1.1 }?.0
    }

    /// Shows the frame where a markup bar's end (or keyframe) now is.
    private func scrubMarkupEdge(to time: Double) {
        playhead = time
        updatePlayhead()
        onScrub?(time)
        showTime(time, atX: x(forTime: time))
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        hideTime()
        switch drag {
        case .start(_, _, let alone, _, let before), .end(_, _, let alone, _, let before):
            if before != edit { onEditCommit?(before, alone ? "Trim Separately" : "Trim") }
        case .keyframe(_, _, let before):
            if before != edit { onEditCommit?(before, "Move Keyframe") }
        case .segmentVolume(_, _, _, let before), .keyframeVolume(_, _, let before):
            if before != edit { onEditCommit?(before, "Change Volume") }
        case .trackMove(_, _, let before), .trackEdge(_, _, _, let before):
            if before != edit {
                var actionName = "Move Track"
                if case .trackEdge = drag { actionName = "Trim Track" }
                onTrackMove?(edit)
                onEditCommit?(before, actionName)
            } else {
                // Just a click: the playhead goes there, as anywhere else.
                playhead = edit.clamped(time(atX: convert(event.locationInWindow, from: nil).x - trackFrame.minX))
                updatePlayhead()
                onScrub?(playhead)
            }
        case .scrub:
            break
        case .markupMove(let index, _, let before), .markupStart(let index, _, let before),
             .markupEnd(let index, _, let before), .markupKeyframe(let index, _, _, let before):
            guard let timing = markups.first(where: { $0.index == index })?.timing, timing != before else { break }
            let actionName: String
            switch drag {
            case .markupMove: actionName = "Move Markup"
            case .markupKeyframe: actionName = "Move Keyframe"
            default: actionName = "Change Markup Timing"
            }
            onMarkupTimingCommit?(index, before, actionName)
        }
        mouseMoved(with: event)
    }

    /// The added track whose lane holds `point` (this view's coordinates).
    private func addedTrack(at point: CGPoint) -> CaptureViewerAddedTrack? {
        guard edit.duration > 0, trackFrame.contains(point), let lane = audioTrack(atY: point.y - trackFrame.minY) else { return nil }
        return edit.addedTrack(at: lane)
    }

    /// The end of a track laid in that `point` grabs, in its lane, with
    /// where that end is.
    private func grabbedTrackEdge(at point: CGPoint) -> (id: UUID, isStart: Bool, x: CGFloat)? {
        guard let track = addedTrack(at: point), let lane = audioTrack(atY: point.y - trackFrame.minY) else { return nil }
        let edges = trackEdges(lane, geometry)
        let isStart = CaptureViewerTimelineGeometry.trackEdge(
            at: point.x - trackFrame.minX, start: edges.start, end: edges.end, reach: Self.trackEdgeReach
        )
        guard let isStart, let edge = isStart ? edges.start : edges.end else { return nil }
        return (track.id, isStart, edge.x)
    }

    /// The added track drawn under `point`, to move it.
    private func grabbedTrack(at point: CGPoint) -> CaptureViewerAddedTrack? {
        guard let track = addedTrack(at: point), let lane = audioTrack(atY: point.y - trackFrame.minY) else { return nil }
        let x = point.x - trackFrame.minX
        let geometry = geometry
        let isOver = edit.pieces(ofTrack: lane).contains { piece in
            x >= geometry.x(for: piece.from, in: piece.segment) - 1 && x <= geometry.x(for: piece.to, in: piece.segment) + 1
        }
        return isOver ? track : nil
    }

    /// Right-clicking a track laid in offers to remove it.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard drag == nil, let track = grabbedTrack(at: convert(event.locationInWindow, from: nil)) else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: "Remove “\(track.name)”", action: #selector(removeTrack(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = track.id
        menu.addItem(item)
        return menu
    }

    @objc private func removeTrack(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        onRemoveTrack?(id)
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

    /// A keyframe's dot on the volume line, or the line itself, near
    /// `point` in a sound track's lane.
    private func grabbedVolume(at point: CGPoint) -> Drag? {
        guard edit.duration > 0 else { return nil }
        let local = CGPoint(x: point.x - trackFrame.minX, y: point.y - trackFrame.minY)
        guard local.x >= 0, local.x <= trackFrame.width, let track = audioTrack(atY: local.y) else { return nil }
        let geometry = geometry
        if let dot = volumeDots(geometry, track: track)
            .filter({ hypot($0.2.x - local.x, $0.2.y - local.y) <= Self.volumeReach + 1 })
            .min(by: { hypot($0.2.x - local.x, $0.2.y - local.y) < hypot($1.2.x - local.x, $1.2.y - local.y) }) {
            return .keyframeVolume(dot.0.id, track: track, before: edit)
        }
        guard let index = geometry.segmentIndex(at: local.x) else { return nil }
        let segment = edit.segments[index]
        // As far as the track plays there.
        guard let kept = edit.pieces(ofTrack: track).first(where: { $0.segment == index })?.kept,
              local.x >= geometry.x(for: kept.lowerBound, in: index),
              local.x <= geometry.x(for: kept.upperBound, in: index) else { return nil }
        let time = geometry.time(for: local.x, in: index)
        guard abs(volumeY(edit.playbackVolume(at: time, segment: segment.id), track: track) - local.y) <= Self.volumeReach else { return nil }
        return .segmentVolume(segment.id, time: time, track: track, before: edit)
    }

    /// The trim handle nearest `point`, if any is within reach, in the
    /// lane the pointer is over (any sound track's trims the sound);
    /// `alone` trims just the frames or just the sound.
    private func grabbedHandle(at point: CGPoint, alone: Bool = false) -> Drag? {
        guard edit.duration > 0, trackFrame.insetBy(dx: 0, dy: -2).contains(point) else { return nil }
        let x = point.x - trackFrame.minX
        let lane: Lane
        if let top = audioLanes.first, !showsFrames || point.y - trackFrame.minY < top.maxY + Self.laneGap / 2 {
            lane = .audio
        } else {
            lane = .video
        }
        // Sound alone has no frames to trim apart from.
        let alone = alone && showsFrames
        let geometry = geometry
        let handle = Self.handleWidth
        let slop = Self.handleSlop
        // A lane laid in has handles only at the edges it reaches.
        let pieces = lane == .audio ? audioTrack(atY: point.y - trackFrame.minY).map { edit.pieces(ofTrack: $0) } : nil
        var best: (drag: Drag, distance: CGFloat)?
        for (index, segment) in edit.segments.enumerated() {
            let startEdge = geometry.x(for: lane == .video ? segment.start : segment.audioStart, in: index)
            let endEdge = geometry.x(for: lane == .video ? segment.end : segment.audioEnd, in: index)
            var holds = (start: true, end: true)
            if let pieces, let track = audioTrack(atY: point.y - trackFrame.minY) {
                holds = pieces.first { $0.segment == index && $0.kept != nil }.map { segmentHandles($0, track: track) } ?? (false, false)
            }
            if holds.start, x >= startEdge - handle - slop, x <= startEdge + slop {
                let distance = abs(x - (startEdge - handle / 2))
                if distance < best?.distance ?? .infinity {
                    best = (.start(segment.id, lane: lane, alone: alone, offset: startEdge - x, before: edit), distance)
                }
            }
            if holds.end, x >= endEdge - slop, x <= endEdge + handle + slop {
                let distance = abs(x - (endEdge + handle / 2))
                if distance < best?.distance ?? .infinity {
                    best = (.end(segment.id, lane: lane, alone: alone, offset: endEdge - x, before: edit), distance)
                }
            }
        }
        return best?.drag
    }

    // MARK: Time bubble

    /// `x` is in the track's coordinates.
    private func showTime(_ time: Double, atX x: CGFloat, speed: Double? = nil) {
        showBubble(
            CaptureViewerVideoEdit.timeText(time)
                + (speed.map { "  " + $0.formatted(.number.precision(.fractionLength(0...2))) + "×" } ?? ""),
            atX: x
        )
    }

    private func showVolume(_ volume: Double, atX x: CGFloat) {
        showBubble(volume <= 0.001 ? "Muted" : "\(Int((volume * 100).rounded()))%", atX: x)
    }

    private func showBubble(_ text: String, atX x: CGFloat, bubble: CaptureViewerTimeBubble? = nil) {
        guard window != nil else { return }
        let bubble = bubble ?? timeBubble
        if bubble === timeBubble {
            endTimeBubble.hide()
        }
        bubble.show(text, at: CGRect(x: trackFrame.minX + x - 1, y: trackFrame.minY, width: 2, height: trackFrame.height), of: self)
    }

    /// A moving markup bar: when it starts over its start, and when it ends
    /// over its end, or both over its middle when they're close.
    private func showRange(_ start: Double, _ end: Double) {
        guard window != nil else { return }
        let startX = x(forTime: start)
        let endX = x(forTime: end)
        guard endX - startX >= Self.separateBubblesWidth else {
            showBubble(CaptureViewerVideoEdit.timeText(start) + " – " + CaptureViewerVideoEdit.timeText(end), atX: (startX + endX) / 2)
            return
        }
        timeBubble.show(CaptureViewerVideoEdit.timeText(start), at: CGRect(x: trackFrame.minX + startX - 1, y: trackFrame.minY, width: 2, height: trackFrame.height), of: self)
        endTimeBubble.show(CaptureViewerVideoEdit.timeText(end), at: CGRect(x: trackFrame.minX + endX - 1, y: trackFrame.minY, width: 2, height: trackFrame.height), of: self)
    }

    private func hideTime() {
        timeBubble.hide()
        endTimeBubble.hide()
    }
}

/// A small popover above the timeline naming a time (or a volume).
@MainActor
private final class CaptureViewerTimeBubble {
    private let popover = NSPopover()
    private let label = NSTextField(labelWithString: "")

    init() {
        let container = NSView()
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        let controller = NSViewController()
        controller.view = container
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = true
    }

    /// Counts hides, so a fade-out that's overtaken (shown again) stops.
    private var hideGeneration = 0

    func show(_ text: String, at anchor: CGRect, of view: NSView) {
        hideGeneration += 1
        label.stringValue = text
        popover.contentViewController?.preferredContentSize = popover.contentViewController?.view.fittingSize ?? .zero
        if popover.isShown {
            if let window = popover.contentViewController?.view.window, window.alphaValue < 1 {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    window.animator().alphaValue = 1
                }
            }
            popover.positioningRect = anchor
        } else {
            popover.show(relativeTo: anchor, of: view, preferredEdge: .maxY)
        }
    }

    /// Fades out itself rather than leaving it to the popover, so two
    /// closing together (a moving bar's start and end) fade alike.
    func hide() {
        guard popover.isShown else { return }
        hideGeneration += 1
        let generation = hideGeneration
        guard let window = popover.contentViewController?.view.window,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            popover.close()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.hideGeneration == generation else { return }
            self.popover.animates = false
            self.popover.close()
            self.popover.animates = true
            window.alphaValue = 1
        }
    }
}
