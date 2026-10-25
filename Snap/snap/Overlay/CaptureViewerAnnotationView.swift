//
//  CaptureViewerAnnotationView.swift
//  snap
//
//  Transparent markup layer over the viewer's media.
//
//  Drawing tools: Draw draws freehand, Arrow drags out arrows and lines, Shape drags out
//  rectangles, rounded rectangles, ovals and triangles (⇧ for 45° lines and
//  even sides), and Text places a text box where you click (⏎ finishes, ⇧⏎
//  adds a line, and Esc or a click elsewhere also finishes); text can sit in
//  a rounded rectangle of colour. A drawing tool keeps what it just made
//  selected, and a click on existing markup of its kind selects it and
//  brings back the tool's options popover, so there is always something to
//  change. A click on markup of another kind switches to that markup's own
//  tool, with it selected and its options open. Picking up a single item makes its look the tool's settings.
//  Deleting what a drawing tool has selected closes its popover (nothing is
//  left to change); it comes back as soon as that tool starts drawing again.
//
//  Select: click to select (⇧ adds or removes), or drag across empty space
//  to select everything the box touches (⇧ adds). Dragging a selected item
//  moves the whole selection (⇧ keeps it straight across or up and down, and
//  ⇧-dragging an unselected item adds it first), and ⌥-dragging moves a copy
//  instead. The arrow keys nudge the selection an image pixel (⇧: ten), in
//  any tool that has it selected; holding one is a single undo. Strokes
//  reshape from their start and end handles and an arrow head resizes from
//  its base-corner handle. Shapes and text have corner handles (resize, and
//  for text, scale its size) and a handle in the middle of the top edge to
//  rotate them (it clicks onto every 45° when close; ⇧ snaps to 15°).
//  Double-click text to edit it. Clicking something (without dragging it),
//  or right-clicking anything, opens its tool's options popover to restyle it;
//  in Select that popover closes again once the selection moves off it. ⌫ deletes the
//  selection, ⌘D duplicates it, ⌘A selects everything, and every change is
//  undoable.
//
//  Holding Space hands the mouse to the media, so a zoomed image can be
//  dragged around whichever tool is chosen.
//
//  Highlight draws translucent highlighter strokes by hand (⇧ keeps one
//  straight).
//
//  On a video, markup shows for a stretch of it (see
//  CaptureViewerMarkupTiming): new markup starts at the playhead, only
//  what shows at the playhead is drawn and can be picked, and changing
//  markup that has keyframes sets its pose at the playhead.
//

import AppKit
import QuartzCore

@MainActor
final class CaptureViewerAnnotationView: NSView, NSTextViewDelegate {
    /// Smaller drags than this (in view points) are treated as clicks.
    private static let minimumDrawLength: CGFloat = 3
    private static let dragThreshold: CGFloat = 2
    private static let handleDiameter: CGFloat = 10
    /// Handles and strokes are easier to grab than they look.
    private static let handleHitRadius: CGFloat = 9
    private static let strokeHitSlop: CGFloat = 5
    private static let textOutlineInset: CGFloat = 4
    /// ⌘D copies land this far (in view points) down and right.
    private static let duplicateOffset: CGFloat = 12
    private static let rotationSnap: CGFloat = .pi / 12
    /// ⇧-arrows nudge this many image pixels (here and in the crop).
    static let largeNudge: CGFloat = 10
    /// Each arrow key's direction, by key code.
    static let arrowKeySteps: [UInt16: CGVector] = [
        123: CGVector(dx: -1, dy: 0), 124: CGVector(dx: 1, dy: 0),
        125: CGVector(dx: 0, dy: -1), 126: CGVector(dx: 0, dy: 1),
    ]

    private enum Handle: Equatable {
        case start
        case end
        case head
        /// Box corners, anticlockwise from bottom-left.
        case corner(Int)
        case rotate
    }

    private enum Interaction {
        /// Moving every selected item from where it was at mouse down.
        /// `duplicates` are copies made by ⌥-drag, kept only if moved.
        /// `clicked` is the item pressed when it was already selected: if the
        /// press turns out to be a click, its options open.
        case move(
            originals: [Int: CaptureViewerAnnotation],
            startPoint: CGPoint,
            duplicates: (copies: Set<Int>, previousSelection: Set<Int>)?,
            clicked: Int?
        )
        case handle(Handle, index: Int, original: CaptureViewerAnnotation, startPoint: CGPoint)
        /// A press on empty space: a click deselects, a drag draws a box.
        case marquee(startPoint: CGPoint, baseSelection: Set<Int>, isDragging: Bool)
        /// ⇧-click on an item toggles it once the mouse comes back up; a
        /// drag adds it and moves the selection.
        case toggle(index: Int, startPoint: CGPoint)
        /// A press on text with the Text tool: a drag moves it, a click edits.
        case pendingText(index: Int, startPoint: CGPoint)
    }

    private struct TextEditing {
        let editor: CaptureViewerTextEditor
        /// The annotation being edited, or `nil` for new text.
        let index: Int?
        var annotation: CaptureViewerAnnotation
    }

    var activeTool: CaptureViewerTool? {
        didSet {
            guard activeTool != oldValue else { return }
            finishTextEditing()
            cancelDraft()
            // A tool keeps whatever it can edit, so its popover can change it.
            setSelection(selectedIndices.filter { owns(annotations[$0].kind) })
            window?.invalidateCursorRects(for: self)
        }
    }

    /// While Space is held the media takes the mouse, e.g. to pan a zoom.
    var isPanOverrideActive = false {
        didSet {
            guard isPanOverrideActive != oldValue else { return }
            restoreCursor()
            window?.invalidateCursorRects(for: self)
        }
    }

    /// Receives scroll and pinch gestures while this view holds the mouse,
    /// so zooming and panning keep working mid-drawing.
    weak var gestureTarget: NSView?
    /// Where the media is drawn, in this view's coordinates.
    var contentFrameProvider: (() -> CGRect)?
    /// The part of the media markup may go (unit coordinates): the crop.
    var unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Asks the toolbar to switch to the Select tool.
    var onRequestSelectTool: (() -> Void)?
    /// Asks the toolbar for the tool that draws some markup, to restyle it.
    var onRequestTool: ((CaptureViewerTool) -> Void)?
    /// On a video, with no tool chosen (its own keys showing): a click on
    /// markup on screen still picks it up.
    var picksUpWithoutTool = false
    /// Asks for a tool's options popover: markup was clicked again or
    /// right-clicked, picked up by its own tool, or a tool starts drawing.
    var onRequestOptions: ((CaptureViewerTool) -> Void)?
    /// The tools whose options apply to what is now selected or being typed.
    var onSelectionChange: ((Set<CaptureViewerTool>) -> Void)?
    /// Asks to close the options popover: a drawing tool's selection was
    /// just deleted, so there is nothing left for it to change.
    var onDismissOptions: (() -> Void)?
    /// On a video: the timing new markup gets, starting at the playhead.
    /// `nil` on photos, where markup always shows.
    var newMarkupTiming: (() -> CaptureViewerMarkupTiming?)?
    /// The markup or what's selected changed (for the video's timeline).
    var onMarkupChange: (() -> Void)?
    /// A press is about to draw or change markup, so a video can pause.
    var onWillEdit: (() -> Void)?
    /// On a video: the playhead, in seconds of the source. `nil` on photos.
    private(set) var currentTime: Double?

    /// Image pixels per media point, so a nudge moves one pixel.
    var pixelScale: CGFloat = 1
    /// What markup is placed against; a video saved cropped changes it.
    var naturalMediaSize: CGSize {
        didSet { contentFrameDidChange() }
    }
    private let settings = CaptureViewerMarkupSettingsStore.shared
    private(set) var annotations: [CaptureViewerAnnotation] = []
    private var annotationLayers: [CALayer] = []
    /// What each layer was last drawn as (`nil`: hidden at this moment).
    private var layerStates: [CaptureViewerAnnotation?] = []
    /// The markup as it was when a drag began, for its undo.
    private var interactionStart: [CaptureViewerAnnotation] = []
    private var draft: CaptureViewerAnnotation?
    /// A drawing in progress, in unit coordinates of the media.
    private var draftPoints: [CGPoint] = []
    private let draftLayer = CAShapeLayer()
    private let marqueeLayer = CAShapeLayer()
    private(set) var selectedIndices: Set<Int> = []
    private var handleLayers: [CAShapeLayer] = []
    private var outlineLayers: [CAShapeLayer] = []
    private var interaction: Interaction?
    private var textEditing: TextEditing?
    private var hoverCursorActive = false
    /// The item under a mouse-down while drawing; if the press turns out to
    /// be a click rather than a drag, that item gets selected.
    private var clickedAnnotationIndex: Int?

    init(naturalMediaSize: CGSize) {
        self.naturalMediaSize = naturalMediaSize
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        configure(draftLayer)
        layer?.addSublayer(draftLayer)
        marqueeLayer.lineWidth = 1
        marqueeLayer.isHidden = true
        layer?.addSublayer(marqueeLayer)
        updateSelectionColors()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(markupSettingsDidChange(_:)),
            name: CaptureViewerMarkupSettingsStore.didChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var interactiveTool: CaptureViewerTool? {
        guard !isPanOverrideActive,
              let activeTool,
              [.select, .draw, .arrow, .shape, .text, .highlight].contains(activeTool) else { return nil }
        return activeTool
    }

    /// Which markup the chosen tool can select and restyle.
    private func owns(_ kind: CaptureViewerAnnotationKind) -> Bool {
        switch activeTool {
        case .select?: return true
        case .draw?, .arrow?, .shape?, .text?, .highlight?: return CaptureViewerTool.forMarkup(kind) == activeTool
        default: return false
        }
    }

    /// Tools whose options apply to the selection and any text being typed.
    private var focusedTools: Set<CaptureViewerTool> {
        var tools = Set(selectedIndices.map { CaptureViewerTool.forMarkup(annotations[$0].kind) })
        if textEditing != nil { tools.insert(.text) }
        return tools
    }

    var isEditingText: Bool { textEditing != nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        if let editor = textEditing?.editor, editor.frame.contains(local) {
            return editor.hitTest(local)
        }
        guard interactiveTool != nil || textEditing != nil || isSecondaryClick(on: local) || isPickUpClick(on: local) else {
            return nil
        }
        return self
    }

    private func isPickUpClick(on point: CGPoint) -> Bool {
        guard picksUpWithoutTool, activeTool == nil, NSApp.currentEvent?.type == .leftMouseDown else { return false }
        return annotationIndex(at: point) != nil
    }

    /// Selects markup and opens its options, switching to the tool that
    /// draws it first if another is chosen (Select keeps it).
    private func pickUp(_ index: Int) {
        guard annotations.indices.contains(index) else { return }
        let tool = CaptureViewerTool.forMarkup(annotations[index].kind)
        if activeTool != tool, activeTool != .select {
            onRequestTool?(tool)
        }
        setSelection([index])
        requestOptions(for: index)
    }

    /// A right-click (or ⌃-click) on markup is ours whatever the tool, so it
    /// can pick the markup up and open its options.
    private func isSecondaryClick(on point: CGPoint) -> Bool {
        guard !isPanOverrideActive, activeTool != .crop, let event = NSApp.currentEvent else { return false }
        let secondary = event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        return secondary && annotationIndex(at: point) != nil
    }

    override func resetCursorRects() {
        switch interactiveTool {
        case .draw?, .arrow?, .shape?, .highlight?: addCursorRect(bounds, cursor: .crosshair)
        case .text?: addCursorRect(bounds, cursor: .iBeam)
        default: break
        }
    }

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

    override func layout() {
        super.layout()
        contentFrameDidChange()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionColors()
    }

    func contentFrameDidChange() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for index in annotations.indices {
            renderLayer(at: index, force: true)
        }
        if let draft {
            render(draft, into: draftLayer)
        }
        updateSelectionDecorations()
        CATransaction.commit()
        layoutTextEditor()
    }

    // MARK: Keys

    /// ⌫ deletes the selection, ⌘D duplicates it, ⌘A selects everything,
    /// and the arrows nudge it (⇧: further).
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let showing = Set(annotations.indices.filter { display($0) != nil })
        if modifiers == .command, key == "a", !showing.isEmpty {
            if activeTool != .select {
                onRequestSelectTool?()
            }
            setSelection(showing)
            return true
        }
        if modifiers == .command, key == "d", !selectedIndices.isEmpty {
            duplicateSelectionInPlace()
            return true
        }
        if modifiers.isEmpty || modifiers == .shift, let step = Self.arrowKeySteps[event.keyCode] {
            return nudgeSelection(
                by: step,
                pixels: modifiers == .shift ? Self.largeNudge : 1,
                continuing: event.isARepeat
            )
        }
        guard modifiers.isEmpty,
              event.keyCode == 51 || event.keyCode == 117,
              !selectedIndices.isEmpty else { return false }
        remove(selectedIndices)
        return true
    }

    /// Finishes any typing and picks nothing.
    func clearSelection() {
        finishTextEditing()
        setSelection([])
    }

    /// Escape finishes typing, then clears the selection, before anything else.
    func deselect() -> Bool {
        if textEditing != nil {
            finishTextEditing()
            return true
        }
        guard !selectedIndices.isEmpty else { return false }
        setSelection([])
        return true
    }

    // MARK: Gestures pass through

    override func scrollWheel(with event: NSEvent) { gestureTarget?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { gestureTarget?.magnify(with: event) }
    override func smartMagnify(with event: NSEvent) { gestureTarget?.smartMagnify(with: event) }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) {
        guard interactiveTool != nil, interaction == nil, draft == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if handle(at: point) != nil {
            NSCursor.crosshair.set()
            hoverCursorActive = true
        } else if let index = annotationIndex(at: point),
                  activeTool == .select || selectedIndices.contains(index) {
            NSCursor.openHand.set()
            hoverCursorActive = true
        } else {
            restoreCursor()
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard interaction == nil else { return }
        restoreCursor()
    }

    /// Picks the markup up (keeping a selection it is part of) and opens
    /// its tool's options; markup the tool doesn't own switches to its tool.
    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if textEditing != nil {
            finishTextEditing()
        }
        guard !isPanOverrideActive, activeTool != .crop, let index = annotationIndex(at: point) else {
            super.rightMouseDown(with: event)
            return
        }
        guard owns(annotations[index].kind) else {
            pickUp(index)
            return
        }
        if !selectedIndices.contains(index) {
            setSelection([index])
        }
        requestOptions(for: index)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        // A click away from the text being typed just finishes it.
        if textEditing != nil {
            finishTextEditing()
            return
        }
        guard let tool = interactiveTool else {
            // A video's own keys showing: a click on markup picks it up.
            if !isPanOverrideActive, picksUpWithoutTool, activeTool == nil, let index = annotationIndex(at: point) {
                onWillEdit?()
                pickUp(index)
            }
            return
        }
        onWillEdit?()
        let extending = event.modifierFlags.contains(.shift)
        let duplicating = event.modifierFlags.contains(.option)

        // Handles win over ⇧, which then constrains the drag instead.
        if !duplicating, let hit = handle(at: point), let original = display(hit.index) {
            interactionStart = annotations
            interaction = .handle(hit.handle, index: hit.index, original: original, startPoint: point)
            return
        }
        let index = annotationIndex(at: point)

        // Any tool moves (or ⌥-copies) what is already selected.
        // (A double-click on text edits it instead.)
        if let index, selectedIndices.contains(index), !extending,
           tool != .select || event.clickCount < 2 || annotations[index].kind != .text {
            if tool == .text, annotations[index].kind == .text, !duplicating {
                interaction = .pendingText(index: index, startPoint: point)
                return
            }
            beginMove(from: point, duplicating: duplicating, clicked: duplicating ? nil : index)
            return
        }

        switch tool {
        case .select:
            guard let index else {
                interaction = .marquee(
                    startPoint: point,
                    baseSelection: extending ? selectedIndices : [],
                    isDragging: false
                )
                return
            }
            if extending {
                interaction = .toggle(index: index, startPoint: point)
                return
            }
            if event.clickCount == 2, annotations[index].kind == .text {
                requestOptions(for: index)
                beginTextEditing(editing: index)
                return
            }
            setSelection([index])
            // A click (not a drag) opens its options too.
            beginMove(from: point, duplicating: duplicating, clicked: duplicating ? nil : index)
        case .text:
            if let index, annotations[index].kind == .text {
                setSelection([index])
                interaction = .pendingText(index: index, startPoint: point)
            } else if let index {
                pickUp(index)
            } else {
                setSelection([])
                beginTextEditing(at: point)
            }
        default:
            clickedAnnotationIndex = index
            beginDraft(at: point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let shift = event.modifierFlags.contains(.shift)
        if draft != nil {
            continueDraft(to: point, constrained: shift)
            return
        }
        guard let interaction else { return }
        switch interaction {
        case .move(let originals, let startPoint, _, _):
            var delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
            // ⇧ keeps the move straight across or up and down.
            if shift {
                if abs(delta.x) >= abs(delta.y) { delta.y = 0 } else { delta.x = 0 }
            }
            let moved = move(originals, by: delta)
            moved.forEach { setShown($0.value, at: $0.key) }
        case .handle(let handle, let index, let original, let startPoint):
            setShown(
                reshaped(original, dragging: handle, from: startPoint, to: point, constrained: shift),
                at: index
            )
        case .marquee(let startPoint, let baseSelection, let isDragging):
            guard isDragging || distance(point, startPoint) >= Self.dragThreshold else { return }
            self.interaction = .marquee(startPoint: startPoint, baseSelection: baseSelection, isDragging: true)
            let box = CaptureViewerAnnotationGeometry.box(from: startPoint, to: point)
            showMarquee(box)
            setSelection(baseSelection.union(annotationIndices(touching: box)))
        case .pendingText(let index, let startPoint):
            guard distance(point, startPoint) >= Self.dragThreshold else { return }
            setSelection([index])
            beginMove(from: startPoint, duplicating: false)
            mouseDragged(with: event)
        case .toggle(let index, let startPoint):
            guard distance(point, startPoint) >= Self.dragThreshold else { return }
            setSelection(selectedIndices.union([index]))
            beginMove(from: startPoint, duplicating: event.modifierFlags.contains(.option))
            mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let draft {
            let clickedIndex = clickedAnnotationIndex
            clickedAnnotationIndex = nil
            if !finishDraft(draft), let clickedIndex {
                // A click, not a drag: pick the item up (in its own tool)
                // rather than drawing.
                pickUp(clickedIndex)
                mouseMoved(with: event)
            }
            return
        }
        guard let interaction else { return }
        self.interaction = nil
        switch interaction {
        case .move(let originals, _, let duplicates, let clicked):
            let changed = changes(since: interactionStart, among: Set(originals.keys))
            if let duplicates {
                if changed.isEmpty {
                    // ⌥-click without a drag: no copy after all.
                    remove(duplicates.copies, registersUndo: false)
                    setSelection(duplicates.previousSelection)
                } else {
                    let copies = duplicates.copies
                    undoManager?.registerUndo(withTarget: self) { $0.remove(copies) }
                    undoManager?.setActionName("Duplicate")
                }
            } else if !changed.isEmpty {
                // The live edit already applied; record how to put it back.
                registerUndoRestoring(changed, actionName: "Move")
            } else if let clicked {
                // A second click on something already selected.
                requestOptions(for: clicked)
            }
        case .handle(_, let index, let original, _):
            let changed = changes(since: interactionStart, among: [index])
            if !changed.isEmpty {
                registerUndoRestoring(changed, actionName: "Edit \(original.kind.title)")
            }
        case .marquee(_, let baseSelection, let isDragging):
            hideMarquee()
            if !isDragging {
                setSelection(baseSelection)
            }
        case .toggle(let index, _):
            setSelection(selectedIndices.symmetricDifference([index]))
        case .pendingText(let index, _):
            beginTextEditing(editing: index)
            onRequestOptions?(.text)
        }
        mouseMoved(with: event)
    }

    /// Makes the item's look its tool's settings, then asks for its options.
    private func requestOptions(for index: Int) {
        guard annotations.indices.contains(index) else { return }
        adoptStyle(of: annotations[index])
        onRequestOptions?(CaptureViewerTool.forMarkup(annotations[index].kind))
    }

    private func beginMove(from point: CGPoint, duplicating: Bool, clicked: Int? = nil) {
        var duplicates: (copies: Set<Int>, previousSelection: Set<Int>)?
        if duplicating {
            let previous = selectedIndices
            let copies = selectedIndices.sorted().map { annotations[$0] }
            let firstCopy = annotations.count
            insert(
                copies.enumerated().map { (firstCopy + $0.offset, $0.element) },
                registersUndo: false
            )
            let copyIndices = Set(firstCopy..<annotations.count)
            setSelection(copyIndices)
            duplicates = (copyIndices, previous)
        }
        interactionStart = annotations
        interaction = .move(
            originals: Dictionary(uniqueKeysWithValues: selectedIndices.compactMap { index in
                display(index).map { (index, $0) }
            }),
            startPoint: point,
            duplicates: duplicates,
            clicked: clicked
        )
        NSCursor.closedHand.set()
        hoverCursorActive = true
    }

    /// Moves what's selected by whole image pixels, as a group within the
    /// crop. A held key's repeats join its first press's undo.
    private func nudgeSelection(by step: CGVector, pixels: CGFloat, continuing: Bool) -> Bool {
        guard interaction == nil, draft == nil, textEditing == nil else { return false }
        let originals = Dictionary(uniqueKeysWithValues: selectedIndices.compactMap { index in
            display(index).map { (index, $0) }
        })
        guard !originals.isEmpty else { return false }
        let length = pixels / max(pixelScale, .ulpOfOne) * displayScale
        let before = annotations
        move(originals, by: CGPoint(x: step.dx * length, y: step.dy * length))
            .forEach { setShown($0.value, at: $0.key) }
        let changed = changes(since: before, among: Set(originals.keys))
        if !changed.isEmpty, !continuing {
            registerUndoRestoring(changed, actionName: "Move")
        }
        return true
    }

    private func duplicateSelectionInPlace() {
        let frame = contentFrame
        guard frame.width > 0, frame.height > 0 else { return }
        let offset = CGPoint(x: Self.duplicateOffset / frame.width, y: -Self.duplicateOffset / frame.height)
        let copies = selectedIndices.sorted().compactMap { index in display(index).map { (annotations[index], $0) } }
        let moved = move(
            Dictionary(uniqueKeysWithValues: copies.enumerated().map { ($0.offset, $0.element.1) }),
            by: CGPoint(x: offset.x * frame.width, y: offset.y * frame.height)
        )
        let firstCopy = annotations.count
        // Keyframed copies move along every keyframe.
        insert(moved.sorted { $0.key < $1.key }.map { key, shown in
            let original = copies[key]
            let delta = CGPoint(x: shown.start.x - original.1.start.x, y: shown.start.y - original.1.start.y)
            return (firstCopy + key, original.0.offset(by: delta))
        })
        undoManager?.setActionName("Duplicate")
        setSelection(Set(firstCopy..<annotations.count))
    }

    // MARK: Reshaping

    private func reshaped(
        _ original: CaptureViewerAnnotation,
        dragging handle: Handle,
        from startPoint: CGPoint,
        to point: CGPoint,
        constrained: Bool
    ) -> CaptureViewerAnnotation {
        var annotation = original
        switch handle {
        case .start:
            annotation.start = endpoint(at: point, other: annotation.end, kind: annotation.kind, constrained: constrained)
        case .end:
            annotation.end = endpoint(at: point, other: annotation.start, kind: annotation.kind, constrained: constrained)
        case .head:
            resizeHead(of: &annotation, to: point, keepingProportions: constrained)
        case .rotate:
            let center = boxCenter(of: original)
            let turn = atan2(point.y - center.y, point.x - center.x)
                - atan2(startPoint.y - center.y, startPoint.x - center.x)
            annotation.rotation = CaptureViewerAnnotationGeometry.snappedRotation(
                original.rotation + turn,
                step: constrained ? Self.rotationSnap : nil
            )
        case .corner(let corner):
            if original.kind == .text {
                scaleText(&annotation, corner: corner, from: startPoint, to: point)
            } else {
                resizeShape(&annotation, corner: corner, to: point, constrained: constrained)
            }
        }
        return annotation
    }

    /// The dragged corner follows the pointer and the opposite corner stays
    /// put, measured along the shape's own (possibly rotated) axes. With ⇧
    /// shapes go square and drawings keep their proportions. A drawing's
    /// handles sit `pad` outside its box, which the new box leaves out.
    private func resizeShape(
        _ annotation: inout CaptureViewerAnnotation,
        corner: Int,
        to point: CGPoint,
        constrained: Bool
    ) {
        let pad = handlePad(of: annotation)
        let box = viewBox(of: annotation)
        let corners = CaptureViewerAnnotationGeometry.rotatedCorners(
            of: box.insetBy(dx: -pad, dy: -pad),
            by: annotation.rotation
        )
        let fixed = corners[(corner + 2) % 4]
        var local = CaptureViewerAnnotationGeometry.rotate(
            CGPoint(x: point.x - fixed.x, y: point.y - fixed.y),
            around: .zero,
            by: -annotation.rotation
        )
        if constrained, annotation.kind.isFreehand, box.width > 0, box.height > 0 {
            let outer = CGSize(width: box.width + pad * 2, height: box.height + pad * 2)
            let factor = max(abs(local.x) / outer.width, abs(local.y) / outer.height)
            local = CGPoint(
                x: (local.x < 0 ? -1 : 1) * outer.width * factor,
                y: (local.y < 0 ? -1 : 1) * outer.height * factor
            )
        } else if constrained {
            let side = max(abs(local.x), abs(local.y))
            local = CGPoint(x: local.x < 0 ? -side : side, y: local.y < 0 ? -side : side)
        }
        let halfDiagonal = CaptureViewerAnnotationGeometry.rotate(
            CGPoint(x: local.x / 2, y: local.y / 2),
            around: .zero,
            by: annotation.rotation
        )
        let center = CGPoint(x: fixed.x + halfDiagonal.x, y: fixed.y + halfDiagonal.y)
        let size = CGSize(width: max(0, abs(local.x) - pad * 2), height: max(0, abs(local.y) - pad * 2))
        annotation.start = unitPoint(for: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
        annotation.end = unitPoint(for: CGPoint(x: center.x + size.width / 2, y: center.y + size.height / 2))
    }

    /// How far a drawing's handles and outline sit outside its box: past
    /// the stroke, so a flat line still has room for them.
    private func handlePad(of annotation: CaptureViewerAnnotation) -> CGFloat {
        annotation.kind.isFreehand ? annotation.thickness * displayScale / 2 + Self.textOutlineInset : 0
    }

    /// Dragging a text corner scales its size, keeping the opposite corner of
    /// its outline in place.
    private func scaleText(
        _ annotation: inout CaptureViewerAnnotation,
        corner: Int,
        from startPoint: CGPoint,
        to point: CGPoint
    ) {
        let original = annotation
        let outline = textOutline(of: original)
        let fixed = CaptureViewerAnnotationGeometry.rotatedCorners(of: outline, by: original.rotation)[(corner + 2) % 4]
        let reach = CGPoint(x: startPoint.x - fixed.x, y: startPoint.y - fixed.y)
        let reachSquared = reach.x * reach.x + reach.y * reach.y
        guard reachSquared > 0 else { return }
        let factor = ((point.x - fixed.x) * reach.x + (point.y - fixed.y) * reach.y) / reachSquared
        annotation.fontSize = min(max(original.fontSize * factor, 6), 400)
        // Rebuild the box around the fixed corner at the new size; the text,
        // its background and its outline all share a centre.
        let size = textFrame(for: annotation).size
        let outlineSize = textOutline(of: annotation).size
        let signs = CGPoint(x: corner == 1 || corner == 2 ? 1 : -1, y: corner >= 2 ? 1 : -1)
        let halfOutline = CaptureViewerAnnotationGeometry.rotate(
            CGPoint(x: signs.x * outlineSize.width / 2, y: signs.y * outlineSize.height / 2),
            around: .zero,
            by: original.rotation
        )
        let center = CGPoint(x: fixed.x + halfOutline.x, y: fixed.y + halfOutline.y)
        annotation.start = unitPoint(for: CGPoint(x: center.x - size.width / 2, y: center.y + size.height / 2))
        annotation.end = annotation.start
    }

    // MARK: Drawing strokes and shapes

    private func beginDraft(at point: CGPoint) {
        let start = unitPoint(for: point)
        var draft: CaptureViewerAnnotation
        if activeTool == .draw || activeTool == .highlight {
            draftPoints = [start]
            let isHighlight = activeTool == .highlight
            draft = CaptureViewerAnnotation(
                kind: isHighlight ? .highlight : .freehand,
                color: isHighlight ? settings.highlight.color : settings.draw.color,
                thickness: isHighlight ? settings.highlight.thickness : settings.draw.thickness,
                start: start,
                end: start
            )
            draft.points = [CGPoint(x: 0.5, y: 0.5)]
        } else if activeTool == .shape {
            let shape = settings.shape
            draft = CaptureViewerAnnotation(
                kind: CaptureViewerAnnotationKind(shape.kind),
                color: shape.color,
                thickness: shape.thickness,
                start: start,
                end: start
            )
            draft.isFilled = shape.isFilled
        } else {
            let arrow = settings.arrow
            draft = CaptureViewerAnnotation(
                kind: CaptureViewerAnnotationKind(arrow.style),
                color: arrow.color,
                thickness: arrow.thickness,
                start: start,
                end: start
            )
        }
        self.draft = draft
        updateDraftLayer()
    }

    private func continueDraft(to point: CGPoint, constrained: Bool) {
        guard var draft else { return }
        if draft.kind.isFreehand {
            let unit = unitPoint(for: point)
            if draft.kind == .highlight, constrained, let first = draftPoints.first {
                // ⇧: one straight stroke, at 45° steps.
                let end = endpoint(at: point, other: first, kind: .line, constrained: true)
                draftPoints = [first, end]
            } else {
                // Skip jitter closer than a point and a half to the last sample.
                guard let last = draftPoints.last,
                      distance(viewPoint(for: last), viewPoint(for: unit)) >= 1.5 else { return }
                draftPoints.append(unit)
            }
            let layout = CaptureViewerAnnotationGeometry.freehandBox(for: draftPoints)
            draft.start = layout.box.origin
            draft.end = CGPoint(x: layout.box.maxX, y: layout.box.maxY)
            draft.points = layout.local
        } else {
            draft.end = endpoint(at: point, other: draft.start, kind: draft.kind, constrained: constrained)
        }
        self.draft = draft
        updateDraftLayer()
        // Once it is really a drag, not a click that may pick something up.
        if isDeliberate(draft), let activeTool {
            onRequestOptions?(activeTool)
        }
    }

    /// Big enough to have been drawn on purpose rather than a click.
    private func isDeliberate(_ draft: CaptureViewerAnnotation) -> Bool {
        distance(viewPoint(for: draft.start), viewPoint(for: draft.end)) >= Self.minimumDrawLength
    }

    /// Adds the draft, selected, unless it was too small to be on purpose.
    @discardableResult
    private func finishDraft(_ draft: CaptureViewerAnnotation) -> Bool {
        cancelDraft()
        guard isDeliberate(draft) else { return false }
        var draft = draft
        draft.timing = newMarkupTiming?()
        insert([(annotations.count, draft)])
        setSelection([annotations.count - 1])
        return true
    }

    private func cancelDraft() {
        draft = nil
        draftPoints = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        draftLayer.path = nil
        CATransaction.commit()
    }

    private func updateDraftLayer() {
        guard let draft else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        render(draft, into: draftLayer)
        CATransaction.commit()
    }

    // MARK: Text

    /// New text whose first line is centred on the click.
    private func beginTextEditing(at point: CGPoint) {
        let text = settings.text
        var annotation = CaptureViewerAnnotation(
            kind: .text,
            color: text.color,
            thickness: 0,
            start: .zero,
            end: .zero
        )
        annotation.fontSize = text.fontSize
        annotation.isBold = text.isBold
        annotation.textBackground = text.background
        let lineHeight = textFont(for: annotation).boundingRectForFont.height
        let top = unitPoint(for: CGPoint(x: point.x, y: point.y + lineHeight / 2))
        annotation.start = top
        annotation.end = top
        startEditor(for: annotation, index: nil)
        onRequestOptions?(.text)
    }

    private func beginTextEditing(editing index: Int) {
        guard annotations.indices.contains(index), let shown = display(index) else { return }
        annotationLayers[index].isHidden = true
        startEditor(for: shown, index: index)
        // After the editor, so the text still counts as in focus.
        setSelection([])
    }

    private func startEditor(for annotation: CaptureViewerAnnotation, index: Int?) {
        let editor = CaptureViewerTextEditor()
        editor.delegate = self
        editor.string = annotation.text
        addSubview(editor)
        textEditing = TextEditing(editor: editor, index: index, annotation: annotation)
        layoutTextEditor()
        window?.makeFirstResponder(editor)
        editor.selectAll(nil)
        restoreCursor()
    }

    /// Keeps the editor on top of where the finished text will render.
    private func layoutTextEditor() {
        guard var editing = textEditing else { return }
        editing.annotation.text = editing.editor.string
        textEditing = editing
        let annotation = editing.annotation
        let editor = editing.editor
        editor.font = textFont(for: annotation)
        editor.textColor = textColor(for: annotation)
        editor.insertionPointColor = textColor(for: annotation)
        // The editor spans the background too, drawing it behind the text.
        let padding = textPadding(for: annotation)
        editor.textContainerInset = padding
        editor.plate = annotation.textBackground.map { ($0.nsColor, textPlateRadius(for: annotation)) }
        var frame = textPlate(for: annotation)
        frame.size.width += 2
        editor.frameCenterRotation = 0
        editor.frame = frame
        editor.frameCenterRotation = annotation.rotation * 180 / .pi
    }

    /// Commits typed text: new text is added, edited text is updated, and
    /// emptied text is removed. Each is one undo step. The text stays
    /// selected, so its tool's options can keep restyling it.
    private func finishTextEditing() {
        guard let editing = textEditing else { return }
        textEditing = nil
        var annotation = editing.annotation
        annotation.text = editing.editor.string.trimmingCharacters(in: .newlines)
        editing.editor.delegate = nil
        if window?.firstResponder === editing.editor {
            window?.makeFirstResponder(nil)
        }
        editing.editor.removeFromSuperview()
        let isEmpty = annotation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let index = editing.index, annotations.indices.contains(index) {
            renderLayer(at: index, force: true)
            if isEmpty {
                remove([index])
                return
            }
            let edited = annotations[index].applying(shown: annotation, at: currentTime)
            if edited != annotations[index] {
                replace([index: edited], actionName: "Edit Text")
            }
            setSelection([index])
        } else if !isEmpty {
            annotation.opacity = 1
            annotation.timing = newMarkupTiming?()
            insert([(annotations.count, annotation)])
            setSelection([annotations.count - 1])
        }
    }

    func textDidChange(_ notification: Notification) {
        layoutTextEditor()
    }

    /// ⏎ finishes, ⇧⏎ adds a line, and Esc finishes.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                finishTextEditing()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finishTextEditing()
            return true
        default:
            return false
        }
    }

    // MARK: Options popovers

    /// A tool's popover restyles what that tool has selected (and the text
    /// being typed), changing only the option that was touched.
    /// Only the frontmost viewer follows, as the settings are shared (a
    /// popover only shows on it, and it stays main while the popover is key).
    @objc private func markupSettingsDidChange(_ notification: Notification) {
        guard NSApp.mainWindow == nil || window?.isMainWindow == true,
              notification.userInfo?[CaptureViewerMarkupSettingsStore.adoptedKey] as? Bool != true,
              let changes = notification.userInfo?[CaptureViewerMarkupSettingsStore.changesKey]
                as? [CaptureViewerMarkupChange] else { return }
        if var editing = textEditing {
            changes.forEach { apply($0, to: &editing.annotation) }
            textEditing = editing
            layoutTextEditor()
        }
        var updates: [Int: CaptureViewerAnnotation] = [:]
        for index in selectedIndices {
            var annotation = annotations[index]
            changes.forEach { apply($0, to: &annotation) }
            if annotation != annotations[index] {
                updates[index] = annotation
            }
        }
        guard !updates.isEmpty else { return }
        replace(updates, actionName: "Change Style")
    }

    private func apply(_ change: CaptureViewerMarkupChange, to annotation: inout CaptureViewerAnnotation) {
        let kind = annotation.kind
        switch change {
        case .arrowStyle(let style) where kind.isStroke:
            annotation.kind = CaptureViewerAnnotationKind(style)
        case .arrowColor(let color) where kind.isStroke,
             .shapeColor(let color) where kind.isShape,
             .textColor(let color) where kind == .text:
            annotation.color = color
        case .arrowThickness(let thickness) where kind.isStroke,
             .shapeThickness(let thickness) where kind.isShape:
            annotation.thickness = thickness
        case .shapeKind(let shape) where kind.isShape:
            annotation.kind = CaptureViewerAnnotationKind(shape)
        case .shapeFilled(let filled) where kind.isShape:
            annotation.isFilled = filled
        case .textSize(let size) where kind == .text:
            annotation.fontSize = size
            annotation.timing?.setFontSize(size)
        case .textBold(let bold) where kind == .text:
            annotation.isBold = bold
        case .textBackground(let background) where kind == .text:
            annotation.textBackground = background
        case .drawColor(let color) where kind == .freehand:
            annotation.color = color
        case .drawThickness(let thickness) where kind == .freehand:
            annotation.thickness = thickness
        case .highlightColor(let color) where kind == .highlight:
            annotation.color = color
        case .highlightThickness(let thickness) where kind == .highlight:
            annotation.thickness = thickness
        default:
            break
        }
    }

    /// Makes one picked-up item's look its tool's settings, so the popover
    /// shows what it is about to change.
    private func adoptStyle(of annotation: CaptureViewerAnnotation) {
        settings.adopt { store in
            if annotation.kind == .freehand {
                store.draw = CaptureViewerDrawSettings(color: annotation.color, thickness: annotation.thickness)
            } else if annotation.kind == .highlight {
                store.highlight = CaptureViewerHighlightSettings(color: annotation.color, thickness: annotation.thickness)
            } else if annotation.kind.isStroke {
                store.arrow = CaptureViewerArrowSettings(
                    style: annotation.kind.lineStyle,
                    color: annotation.color,
                    thickness: annotation.thickness
                )
            } else if let kind = CaptureViewerShapeKind(annotation.kind) {
                store.shape = CaptureViewerShapeSettings(
                    kind: kind,
                    color: annotation.color,
                    thickness: annotation.thickness,
                    isFilled: annotation.isFilled
                )
            } else if annotation.kind == .text {
                store.text = CaptureViewerTextSettings(
                    color: annotation.color,
                    fontSize: annotation.fontSize,
                    isBold: annotation.isBold,
                    background: annotation.textBackground
                )
            }
        }
    }

    // MARK: Editing

    /// Moves every item by the same amount, stopping as a group at the
    /// media's edges so their layout never distorts.
    private func move(
        _ originals: [Int: CaptureViewerAnnotation],
        by delta: CGPoint
    ) -> [Int: CaptureViewerAnnotation] {
        let frame = contentFrame
        guard frame.width > 0, frame.height > 0, !originals.isEmpty else { return originals }
        let points = originals.values.flatMap { [$0.start, $0.end] }
        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 1
        let minY = points.map(\.y).min() ?? 0
        let maxY = points.map(\.y).max() ?? 1
        let limits = unitBounds
        // Markup already reaching past the crop can move, just not further out.
        let dx = min(max(delta.x / frame.width, min(0, limits.minX - minX)), max(0, limits.maxX - maxX))
        let dy = min(max(delta.y / frame.height, min(0, limits.minY - minY)), max(0, limits.maxY - maxY))
        return originals.mapValues { annotation in
            var annotation = annotation
            annotation.start = CGPoint(x: annotation.start.x + dx, y: annotation.start.y + dy)
            annotation.end = CGPoint(x: annotation.end.x + dx, y: annotation.end.y + dy)
            return annotation
        }
    }

    /// The unit point under `point`. With Shift, strokes snap to 45° and
    /// shapes become square, measured in media points so either is true to
    /// the image whatever its aspect ratio.
    private func endpoint(
        at point: CGPoint,
        other: CGPoint,
        kind: CaptureViewerAnnotationKind,
        constrained: Bool
    ) -> CGPoint {
        let unit = unitPoint(for: point)
        guard constrained else { return unit }
        let from = mediaPoint(for: other)
        let to = mediaPoint(for: unit)
        let result = kind.isShape
            ? CaptureViewerAnnotationGeometry.squared(to, from: from)
            : CaptureViewerAnnotationGeometry.snapped(to, from: from)
        return clampedUnit(CGPoint(
            x: result.x / naturalMediaSize.width,
            y: result.y / naturalMediaSize.height
        ))
    }

    /// Dragging the head's corner sets how far back the base sits from the
    /// tip (length) and how far the corner sits from the shaft (width).
    /// With Shift, both scale together from the original shape.
    private func resizeHead(
        of annotation: inout CaptureViewerAnnotation,
        to point: CGPoint,
        keepingProportions: Bool
    ) {
        let scale = displayScale
        guard scale > 0 else { return }
        let start = viewPoint(for: annotation.start)
        let end = viewPoint(for: annotation.end)
        let lineWidth = annotation.thickness * scale
        let shaftLength = distance(start, end)
        guard shaftLength > 0 else { return }
        let direction = CGPoint(x: (end.x - start.x) / shaftLength, y: (end.y - start.y) / shaftLength)
        let normal = CGPoint(x: -direction.y, y: direction.x)
        let tip = CGPoint(x: end.x - direction.x * lineWidth / 2, y: end.y - direction.y * lineWidth / 2)
        let offset = CGPoint(x: point.x - tip.x, y: point.y - tip.y)
        let current = annotation.resolvedHead
        var length = -(offset.x * direction.x + offset.y * direction.y)
        var halfWidth = abs(offset.x * normal.x + offset.y * normal.y)
        if keepingProportions {
            let corner = CGPoint(
                x: -direction.x * current.length * scale + normal.x * current.halfWidth * scale,
                y: -direction.y * current.length * scale + normal.y * current.halfWidth * scale
            )
            let cornerLengthSquared = corner.x * corner.x + corner.y * corner.y
            guard cornerLengthSquared > 0 else { return }
            let factor = (offset.x * corner.x + offset.y * corner.y) / cornerLengthSquared
            length = current.length * scale * factor
            halfWidth = current.halfWidth * scale * factor
        }
        length = min(max(length, lineWidth * 1.2), shaftLength)
        halfWidth = max(halfWidth, lineWidth * 0.6)
        annotation.headLength = length / scale
        annotation.headHalfWidth = halfWidth / scale
    }

    // MARK: Model changes

    /// Inserts items at their indices (ascending).
    private func insert(
        _ items: [(index: Int, annotation: CaptureViewerAnnotation)],
        registersUndo: Bool = true
    ) {
        guard !items.isEmpty else { return }
        var selection = selectedIndices
        for (index, annotation) in items.sorted(by: { $0.index < $1.index }) {
            let annotationLayer = makeLayer(for: annotation.kind)
            // Markup layers sit first, below the draft and the decorations.
            layer?.insertSublayer(annotationLayer, at: UInt32(index))
            annotations.insert(annotation, at: index)
            annotationLayers.insert(annotationLayer, at: index)
            layerStates.insert(nil, at: index)
            renderLayer(at: index, force: true)
            selection = Set(selection.map { $0 >= index ? $0 + 1 : $0 })
        }
        if registersUndo {
            let indices = Set(items.map(\.index))
            undoManager?.registerUndo(withTarget: self) { $0.remove(indices) }
            undoManager?.setActionName(items.count == 1 ? items[0].annotation.kind.title : "Markup")
        }
        setSelection(selection)
        onMarkupChange?()
    }

    private func remove(_ indices: Set<Int>, registersUndo: Bool = true) {
        let indices = indices.filter { annotations.indices.contains($0) }
        guard !indices.isEmpty else { return }
        var removed: [(index: Int, annotation: CaptureViewerAnnotation)] = []
        for index in indices.sorted(by: >) {
            removed.append((index, annotations.remove(at: index)))
            annotationLayers.remove(at: index).removeFromSuperlayer()
            layerStates.remove(at: index)
        }
        let selection = Set(selectedIndices.subtracting(indices).map { selected in
            selected - indices.filter { $0 < selected }.count
        })
        let deletedSelection = !selectedIndices.isEmpty && selection.isEmpty
        if registersUndo {
            undoManager?.registerUndo(withTarget: self) { $0.insert(removed) }
            undoManager?.setActionName(
                removed.count == 1 ? "Delete \(removed[0].annotation.kind.title)" : "Delete Markup"
            )
        }
        setSelection(selection)
        // ⌫ (or undoing the drawing) left the tool nothing to restyle. Not
        // for the silent removals of an ⌥-click that made no copy.
        if registersUndo, deletedSelection, activeTool != .select {
            onDismissOptions?()
        }
        onMarkupChange?()
    }

    /// Records putting `previous` back; that undo records its own redo.
    private func registerUndoRestoring(_ previous: [Int: CaptureViewerAnnotation], actionName: String) {
        undoManager?.registerUndo(withTarget: self) { $0.replace(previous, actionName: actionName) }
        undoManager?.setActionName(actionName)
    }

    private func replace(_ replacements: [Int: CaptureViewerAnnotation], actionName: String) {
        var previous: [Int: CaptureViewerAnnotation] = [:]
        for (index, annotation) in replacements where annotations.indices.contains(index) {
            previous[index] = annotations[index]
            setStored(annotation, at: index)
        }
        registerUndoRestoring(previous, actionName: actionName)
    }

    /// Applies an edit without recording it, for live dragging.
    private func setStored(_ annotation: CaptureViewerAnnotation, at index: Int) {
        guard annotations.indices.contains(index) else { return }
        let kindChanged = (annotations[index].kind == .text) != (annotation.kind == .text)
        annotations[index] = annotation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if kindChanged {
            let replacement = makeLayer(for: annotation.kind)
            layer?.replaceSublayer(annotationLayers[index], with: replacement)
            annotationLayers[index] = replacement
        }
        renderLayer(at: index, force: true)
        updateSelectionDecorations()
        CATransaction.commit()
        onMarkupChange?()
    }

    /// Applies what markup should now look like at the playhead (a drag's
    /// latest step); with keyframes, that sets its pose there.
    private func setShown(_ shown: CaptureViewerAnnotation, at index: Int) {
        guard annotations.indices.contains(index) else { return }
        setStored(annotations[index].applying(shown: shown, at: currentTime), at: index)
    }

    /// How markup shows at the playhead, or `nil` when it doesn't show then.
    private func display(_ index: Int) -> CaptureViewerAnnotation? {
        annotations.indices.contains(index) ? annotations[index].shown(at: currentTime) : nil
    }

    /// Draws markup as it shows now, if that changed (or `force`); hidden
    /// when it doesn't show, or while its text is being edited.
    private func renderLayer(at index: Int, force: Bool = false) {
        guard annotations.indices.contains(index) else { return }
        let shown = display(index)
        guard force || shown != layerStates[index] else { return }
        layerStates[index] = shown
        let annotationLayer = annotationLayers[index]
        annotationLayer.isHidden = shown == nil || textEditing?.index == index
        if let shown {
            render(shown, into: annotationLayer)
        }
    }

    /// Items among `indices` changed since `before`, as they were then.
    private func changes(since before: [CaptureViewerAnnotation], among indices: Set<Int>) -> [Int: CaptureViewerAnnotation] {
        Dictionary(uniqueKeysWithValues: indices.compactMap { index in
            guard before.indices.contains(index), annotations.indices.contains(index),
                  annotations[index] != before[index] else { return nil }
            return (index, before[index])
        })
    }

    private func setSelection(_ indices: Set<Int>) {
        let indices = indices.filter { annotations.indices.contains($0) }
        guard selectedIndices != indices else { return }
        selectedIndices = indices
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateSelectionDecorations()
        CATransaction.commit()
        if indices.count == 1, let index = indices.first {
            adoptStyle(of: annotations[index])
        }
        onSelectionChange?(focusedTools)
        onMarkupChange?()
    }

    // MARK: Hit testing

    /// The handle under `point`, checking the topmost selected item first.
    private func handle(at point: CGPoint) -> (handle: Handle, index: Int)? {
        for index in selectedIndices.sorted(by: >) {
            guard let annotation = display(index) else { continue }
            for (handle, center) in handles(of: annotation).reversed()
            where distance(point, center) <= Self.handleHitRadius {
                return (handle, index)
            }
        }
        return nil
    }

    /// The topmost item under `point`.
    private func annotationIndex(at point: CGPoint) -> Int? {
        annotations.indices.reversed().first { index in
            guard let annotation = display(index) else { return false }
            let slop = max(annotation.thickness * displayScale / 2 + Self.strokeHitSlop, 6)
            switch annotation.kind {
            case .arrow, .line:
                let start = viewPoint(for: annotation.start)
                let end = viewPoint(for: annotation.end)
                if CaptureViewerAnnotationGeometry.distance(from: point, toSegmentFrom: start, to: end) <= slop {
                    return true
                }
                guard annotation.kind == .arrow, let head = head(of: annotation) else { return false }
                return triangle(head).contains(point)
            case .rectangle, .roundedRectangle, .oval, .triangle:
                // Test in the shape's own, unrotated frame.
                let box = viewBox(of: annotation)
                let local = unrotated(point, for: annotation)
                let outer = CaptureViewerAnnotationGeometry.shapePath(annotation.kind, in: box.insetBy(dx: -slop, dy: -slop))
                guard outer.contains(local) else { return false }
                guard !annotation.isFilled,
                      box.width > slop * 2, box.height > slop * 2 else { return true }
                let inner = CaptureViewerAnnotationGeometry.shapePath(annotation.kind, in: box.insetBy(dx: slop, dy: slop))
                return !inner.contains(local)
            case .text:
                return textOutline(of: annotation).contains(unrotated(point, for: annotation))
            case .freehand, .highlight:
                let points = freehandViewPoints(of: annotation)
                guard points.count > 1 else {
                    return points.first.map { distance($0, point) <= slop } ?? false
                }
                return zip(points, points.dropFirst()).contains { segment in
                    CaptureViewerAnnotationGeometry.distance(from: point, toSegmentFrom: segment.0, to: segment.1) <= slop
                }
            }
        }
    }

    /// Every item the selection box touches, counting its stroke width.
    private func annotationIndices(touching box: CGRect) -> Set<Int> {
        Set(annotations.indices.filter { index in
            guard let annotation = display(index) else { return false }
            let reach = annotation.thickness * displayScale / 2
            let area = box.insetBy(dx: -reach, dy: -reach)
            switch annotation.kind {
            case .arrow, .line:
                if CaptureViewerAnnotationGeometry.segment(
                    from: viewPoint(for: annotation.start),
                    to: viewPoint(for: annotation.end),
                    intersects: area
                ) {
                    return true
                }
                guard annotation.kind == .arrow, let head = head(of: annotation) else { return false }
                return CaptureViewerAnnotationGeometry.triangle(
                    [head.tip, head.leadingCorner, head.trailingCorner],
                    intersects: area
                )
            case .rectangle, .roundedRectangle, .oval, .triangle:
                let outline = outlinePoints(of: annotation)
                if annotation.isFilled {
                    return CaptureViewerAnnotationGeometry.polygon(outline, intersects: area)
                }
                return outline.indices.contains { index in
                    CaptureViewerAnnotationGeometry.segment(
                        from: outline[index],
                        to: outline[(index + 1) % outline.count],
                        intersects: area
                    )
                }
            case .text:
                return CaptureViewerAnnotationGeometry.polygon(
                    CaptureViewerAnnotationGeometry.rotatedCorners(of: textPlate(for: annotation), by: annotation.rotation),
                    intersects: area
                )
            case .freehand, .highlight:
                let points = freehandViewPoints(of: annotation)
                guard points.count > 1 else { return points.first.map(area.contains) ?? false }
                return zip(points, points.dropFirst()).contains { segment in
                    CaptureViewerAnnotationGeometry.segment(from: segment.0, to: segment.1, intersects: area)
                }
            }
        })
    }

    /// Corners, or points around an oval, turned with the shape. A rounded
    /// rectangle counts as square-cornered, which is close enough to touch.
    private func outlinePoints(of annotation: CaptureViewerAnnotation) -> [CGPoint] {
        let box = viewBox(of: annotation)
        let center = CGPoint(x: box.midX, y: box.midY)
        let points: [CGPoint]
        switch annotation.kind {
        case .oval:
            points = (0..<36).map { step in
                let angle = CGFloat(step) / 36 * 2 * .pi
                return CGPoint(x: box.midX + cos(angle) * box.width / 2, y: box.midY + sin(angle) * box.height / 2)
            }
        case .triangle:
            points = [
                CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.midX, y: box.maxY),
            ]
        default:
            return CaptureViewerAnnotationGeometry.rotatedCorners(of: box, by: annotation.rotation)
        }
        return points.map { CaptureViewerAnnotationGeometry.rotate($0, around: center, by: annotation.rotation) }
    }

    /// A drawing's points in view coordinates, turned with it.
    private func freehandViewPoints(of annotation: CaptureViewerAnnotation) -> [CGPoint] {
        renderer.freehandViewPoints(of: annotation)
    }

    /// `point` expressed in the item's unrotated frame.
    private func unrotated(_ point: CGPoint, for annotation: CaptureViewerAnnotation) -> CGPoint {
        CaptureViewerAnnotationGeometry.rotate(point, around: boxCenter(of: annotation), by: -annotation.rotation)
    }

    // MARK: Rendering

    private func makeLayer(for kind: CaptureViewerAnnotationKind) -> CALayer {
        CaptureViewerMarkupRenderer.makeLayer(for: kind, scale: window?.backingScaleFactor ?? 2)
    }

    private func configure(_ shapeLayer: CAShapeLayer) {
        CaptureViewerMarkupRenderer.configure(shapeLayer, scale: window?.backingScaleFactor ?? 2)
    }

    private func render(_ annotation: CaptureViewerAnnotation, into annotationLayer: CALayer) {
        renderer.render(annotation, into: annotationLayer, layerBounds: bounds)
    }

    private func head(of annotation: CaptureViewerAnnotation) -> CaptureViewerArrowHead? {
        let scale = displayScale
        let head = annotation.resolvedHead
        return CaptureViewerAnnotationGeometry.arrowHead(
            from: viewPoint(for: annotation.start),
            to: viewPoint(for: annotation.end),
            lineWidth: annotation.thickness * scale,
            length: head.length * scale,
            halfWidth: head.halfWidth * scale
        )
    }

    private func triangle(_ head: CaptureViewerArrowHead) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: [head.tip, head.leadingCorner, head.trailingCorner])
        path.closeSubpath()
        return path
    }

    private func viewBox(of annotation: CaptureViewerAnnotation) -> CGRect {
        renderer.viewBox(of: annotation)
    }

    /// What shapes and text rotate about.
    private func boxCenter(of annotation: CaptureViewerAnnotation) -> CGPoint {
        let box = annotation.kind == .text ? textFrame(for: annotation) : viewBox(of: annotation)
        return CGPoint(x: box.midX, y: box.midY)
    }

    /// The grab points for a selected item, in view coordinates.
    private func handles(of annotation: CaptureViewerAnnotation) -> [(Handle, CGPoint)] {
        switch annotation.kind {
        case .arrow, .line:
            var handles: [(Handle, CGPoint)] = [
                (.start, viewPoint(for: annotation.start)),
                (.end, viewPoint(for: annotation.end)),
            ]
            if annotation.kind == .arrow, let head = head(of: annotation) {
                handles.append((.head, head.leadingCorner))
            }
            return handles
        case .rectangle, .roundedRectangle, .oval, .triangle, .text, .freehand, .highlight:
            let box = outlineBox(of: annotation)
            let corners = CaptureViewerAnnotationGeometry.rotatedCorners(of: box, by: annotation.rotation)
            let topMiddle = CaptureViewerAnnotationGeometry.rotate(
                CGPoint(x: box.midX, y: box.maxY),
                around: CGPoint(x: box.midX, y: box.midY),
                by: annotation.rotation
            )
            return corners.enumerated().map { (.corner($0.offset), $0.element) } + [(.rotate, topMiddle)]
        }
    }

    /// The unrotated box carrying an item's corner handles.
    private func outlineBox(of annotation: CaptureViewerAnnotation) -> CGRect {
        switch annotation.kind {
        case .text: return textOutline(of: annotation)
        case .freehand, .highlight:
            let pad = handlePad(of: annotation)
            return viewBox(of: annotation).insetBy(dx: -pad, dy: -pad)
        default: return viewBox(of: annotation)
        }
    }

    // MARK: Text layout

    private func textFont(for annotation: CaptureViewerAnnotation) -> NSFont { renderer.textFont(for: annotation) }
    private func textColor(for annotation: CaptureViewerAnnotation) -> NSColor { renderer.textColor(for: annotation) }
    private func textPadding(for annotation: CaptureViewerAnnotation) -> CGSize { renderer.textPadding(for: annotation) }
    private func textPlateRadius(for annotation: CaptureViewerAnnotation) -> CGFloat { renderer.textPlateRadius(for: annotation) }
    private func textPlate(for annotation: CaptureViewerAnnotation) -> CGRect { renderer.textPlate(for: annotation) }
    private func textFrame(for annotation: CaptureViewerAnnotation) -> CGRect { renderer.textFrame(for: annotation) }

    /// The text's selection box, which also carries its handles.
    private func textOutline(of annotation: CaptureViewerAnnotation) -> CGRect {
        textPlate(for: annotation).insetBy(dx: -Self.textOutlineInset, dy: -Self.textOutlineInset)
    }

    // MARK: Selection decorations

    /// Handles for everything selected, plus a thin outline around text.
    private func updateSelectionDecorations() {
        // Markup not showing at the playhead keeps its selection, unmarked.
        let selected = selectedIndices.sorted().compactMap { display($0) }
        let centers = selected.flatMap { handles(of: $0).map(\.1) }
        // Text and drawings have no edge of their own to show their box.
        let outlines = selected.filter { $0.kind == .text || $0.kind.isFreehand }.map {
            CaptureViewerAnnotationGeometry.rotatedCorners(of: outlineBox(of: $0), by: $0.rotation)
        }
        while handleLayers.count < centers.count {
            let handleLayer = CAShapeLayer()
            handleLayer.lineWidth = 1.5
            handleLayer.shadowColor = NSColor.black.cgColor
            handleLayer.shadowOpacity = 0.22
            handleLayer.shadowRadius = 1.5
            handleLayer.shadowOffset = CGSize(width: 0, height: -0.5)
            layer?.insertSublayer(handleLayer, below: marqueeLayer)
            handleLayers.append(handleLayer)
        }
        while outlineLayers.count < outlines.count {
            let outlineLayer = CAShapeLayer()
            outlineLayer.lineWidth = 1
            outlineLayer.fillColor = nil
            // Below the handles, so the dots sit on top of the outline.
            if let firstHandle = handleLayers.first {
                layer?.insertSublayer(outlineLayer, below: firstHandle)
            } else {
                layer?.insertSublayer(outlineLayer, below: marqueeLayer)
            }
            outlineLayers.append(outlineLayer)
        }
        updateSelectionColors()
        let diameter = Self.handleDiameter
        for (index, handleLayer) in handleLayers.enumerated() {
            guard index < centers.count else {
                handleLayer.isHidden = true
                continue
            }
            let center = centers[index]
            handleLayer.isHidden = false
            handleLayer.frame = bounds
            handleLayer.path = CGPath(
                ellipseIn: CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter),
                transform: nil
            )
        }
        for (index, outlineLayer) in outlineLayers.enumerated() {
            guard index < outlines.count else {
                outlineLayer.isHidden = true
                continue
            }
            let path = CGMutablePath()
            path.addLines(between: outlines[index])
            path.closeSubpath()
            outlineLayer.isHidden = false
            outlineLayer.frame = bounds
            outlineLayer.path = path
        }
    }

    private func showMarquee(_ box: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.isHidden = false
        marqueeLayer.frame = bounds
        marqueeLayer.path = CGPath(
            roundedRect: box.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: min(3, box.width / 2),
            cornerHeight: min(3, box.height / 2),
            transform: nil
        )
        CATransaction.commit()
    }

    private func hideMarquee() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        marqueeLayer.isHidden = true
        marqueeLayer.path = nil
        CATransaction.commit()
    }

    /// Handles are white dots ringed in the accent colour, text gets an
    /// accent outline, and the selection box is a faint accent wash: the
    /// viewer's selection colour throughout.
    private func updateSelectionColors() {
        let palette = CaptureViewerToolKeyPalette(appearance: effectiveAppearance)
        for handleLayer in handleLayers {
            handleLayer.fillColor = NSColor.white.cgColor
            handleLayer.strokeColor = palette.accent.cgColor
        }
        for outlineLayer in outlineLayers {
            outlineLayer.strokeColor = palette.accent.cgColor
        }
        marqueeLayer.fillColor = palette.accent.withAlphaComponent(0.1).cgColor
        marqueeLayer.strokeColor = palette.accent.withAlphaComponent(0.7).cgColor
    }

    private func restoreCursor() {
        guard hoverCursorActive else { return }
        hoverCursorActive = false
        NSCursor.arrow.set()
        // Let the media below (e.g. the zoomed image's hand) take over again.
        if let gestureTarget {
            window?.invalidateCursorRects(for: gestureTarget)
        }
    }

    // MARK: Coordinates

    private var contentFrame: CGRect { contentFrameProvider?() ?? bounds }

    private var renderer: CaptureViewerMarkupRenderer {
        CaptureViewerMarkupRenderer(
            contentFrame: contentFrame,
            naturalMediaSize: naturalMediaSize,
            backingScale: window?.backingScaleFactor ?? 2
        )
    }

    /// View points per media point at the current zoom.
    private var displayScale: CGFloat { contentFrame.width / max(1, naturalMediaSize.width) }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    private func unitPoint(for point: CGPoint) -> CGPoint {
        let frame = contentFrame
        guard frame.width > 0, frame.height > 0 else { return .zero }
        return clampedUnit(CGPoint(
            x: (point.x - frame.minX) / frame.width,
            y: (point.y - frame.minY) / frame.height
        ))
    }

    private func viewPoint(for unit: CGPoint) -> CGPoint {
        renderer.viewPoint(for: unit)
    }

    private func mediaPoint(for unit: CGPoint) -> CGPoint {
        CGPoint(x: unit.x * naturalMediaSize.width, y: unit.y * naturalMediaSize.height)
    }

    private func clampedUnit(_ point: CGPoint) -> CGPoint {
        let limits = unitBounds
        return CGPoint(x: min(max(point.x, limits.minX), limits.maxX), y: min(max(point.y, limits.minY), limits.maxY))
    }

    // MARK: Video

    /// Shows the markup as it is at `time` (seconds of the source video).
    /// Moving away from text being typed finishes it first, where it was
    /// typed (not the moment's drift as a click pauses the video).
    func setCurrentTime(_ time: Double?) {
        guard time != currentTime else { return }
        if textEditing != nil, let time, let currentTime, abs(time - currentTime) > 0.1 {
            finishTextEditing()
        }
        currentTime = time
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for index in annotations.indices {
            renderLayer(at: index)
        }
        updateSelectionDecorations()
        CATransaction.commit()
    }

    /// Picks markup from the timeline: its own tool is chosen, with it
    /// selected and its options open.
    func selectMarkup(_ index: Int) {
        guard annotations.indices.contains(index) else { return }
        if textEditing != nil {
            finishTextEditing()
        }
        let tool = CaptureViewerTool.forMarkup(annotations[index].kind)
        if activeTool != tool {
            onRequestTool?(tool)
        }
        setSelection([index])
        requestOptions(for: index)
    }

    /// A live change to when markup shows (dragging its bar), not recorded.
    func setTiming(_ timing: CaptureViewerMarkupTiming, at index: Int) {
        guard annotations.indices.contains(index), annotations[index].timing != timing else { return }
        var annotation = annotations[index]
        annotation.timing = timing
        setStored(annotation, at: index)
    }

    /// Records a finished timing drag as one undo step.
    func commitTiming(restoring before: CaptureViewerAnnotation, at index: Int, actionName: String) {
        guard annotations.indices.contains(index), annotations[index] != before else { return }
        registerUndoRestoring([index: before], actionName: actionName)
    }

    /// F: pins the selected markup's pose at `time` with a keyframe, or
    /// removes the keyframe already there. Returns whether anything showing
    /// then was selected.
    @discardableResult
    func toggleKeyframes(at time: Double) -> Bool {
        var updates: [Int: CaptureViewerAnnotation] = [:]
        var added = false
        for index in selectedIndices where annotations.indices.contains(index) {
            var annotation = annotations[index]
            guard var timing = annotation.timing, let shown = annotation.shown(at: time) else { continue }
            if timing.toggleKeyframe(at: time, pose: shown.pose) != nil {
                added = true
            } else if timing.keyframes.isEmpty {
                // Without keyframes it stays as it was here.
                annotation.pose = shown.pose
            }
            annotation.timing = timing
            updates[index] = annotation
        }
        guard !updates.isEmpty else { return false }
        replace(updates, actionName: added ? "Add Keyframe" : "Delete Keyframe")
        return true
    }

    func removeKeyframe(_ id: UUID, at index: Int) {
        guard annotations.indices.contains(index), var timing = annotations[index].timing,
              let keyframe = timing.keyframes.first(where: { $0.id == id }) else { return }
        var annotation = annotations[index]
        timing.removeKeyframe(id)
        if timing.keyframes.isEmpty {
            annotation.pose = keyframe.pose
        }
        annotation.timing = timing
        replace([index: annotation], actionName: "Delete Keyframe")
    }

    /// Whether the selected markup fades in and out (the first one's).
    var selectionFades: (in: Bool, out: Bool)? {
        guard let timing = selectedIndices.sorted().lazy.compactMap({ self.annotations[$0].timing }).first else { return nil }
        return (timing.fadesIn, timing.fadesOut)
    }

    func setFade(fadeIn: Bool, on: Bool) {
        var updates: [Int: CaptureViewerAnnotation] = [:]
        for index in selectedIndices where annotations[index].timing != nil {
            var annotation = annotations[index]
            if fadeIn {
                annotation.timing?.fadesIn = on
            } else {
                annotation.timing?.fadesOut = on
            }
            if annotation != annotations[index] {
                updates[index] = annotation
            }
        }
        guard !updates.isEmpty else { return }
        replace(updates, actionName: fadeIn ? "Fade In" : "Fade Out")
    }

    /// Clears everything without undo, once a save draws it into the video.
    func removeAllMarkup() {
        finishTextEditing()
        cancelDraft()
        interaction = nil
        remove(Set(annotations.indices), registersUndo: false)
    }
}

/// Draws markup into layers for media shown in `contentFrame`: the viewer
/// uses it live, and saving a video uses it to draw the markup into the
/// frames, so both look the same.
@MainActor
struct CaptureViewerMarkupRenderer {
    let contentFrame: CGRect
    let naturalMediaSize: CGSize
    /// Pixels per point of the layers' contents.
    let backingScale: CGFloat

    /// Highlighter strokes let what's under them show through.
    static let highlightAlpha: CGFloat = 0.45

    /// Points of `contentFrame` per media point.
    var displayScale: CGFloat { contentFrame.width / max(1, naturalMediaSize.width) }

    func viewPoint(for unit: CGPoint) -> CGPoint {
        CGPoint(x: contentFrame.minX + unit.x * contentFrame.width, y: contentFrame.minY + unit.y * contentFrame.height)
    }

    func viewBox(of annotation: CaptureViewerAnnotation) -> CGRect {
        CaptureViewerAnnotationGeometry.box(from: viewPoint(for: annotation.start), to: viewPoint(for: annotation.end))
    }

    /// A drawing's points, turned with it.
    func freehandViewPoints(of annotation: CaptureViewerAnnotation) -> [CGPoint] {
        let box = viewBox(of: annotation)
        let center = CGPoint(x: box.midX, y: box.midY)
        return annotation.points.map { local in
            CaptureViewerAnnotationGeometry.rotate(
                CGPoint(x: box.minX + local.x * box.width, y: box.minY + local.y * box.height),
                around: center,
                by: annotation.rotation
            )
        }
    }

    static func makeLayer(for kind: CaptureViewerAnnotationKind, scale: CGFloat) -> CALayer {
        guard kind != .text else {
            let textLayer = CALayer()
            textLayer.contentsGravity = .resize
            return textLayer
        }
        let shapeLayer = CAShapeLayer()
        configure(shapeLayer, scale: scale)
        return shapeLayer
    }

    static func configure(_ shapeLayer: CAShapeLayer, scale: CGFloat) {
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        shapeLayer.contentsScale = scale
    }

    /// Shape layers span `layerBounds`, the space `contentFrame` is in.
    func render(_ annotation: CaptureViewerAnnotation, into annotationLayer: CALayer, layerBounds: CGRect) {
        annotationLayer.opacity = Float(annotation.opacity)
        let color = annotation.color.nsColor.cgColor
        let scale = displayScale
        if annotation.kind == .text {
            let frame = textPlate(for: annotation)
            annotationLayer.transform = CATransform3DIdentity
            annotationLayer.bounds = CGRect(origin: .zero, size: frame.size)
            annotationLayer.position = CGPoint(x: frame.midX, y: frame.midY)
            annotationLayer.transform = CATransform3DMakeRotation(annotation.rotation, 0, 0, 1)
            annotationLayer.contentsScale = backingScale
            annotationLayer.contents = textImage(for: annotation, scale: backingScale)
            return
        }
        guard let shapeLayer = annotationLayer as? CAShapeLayer else { return }
        let lineWidth = annotation.thickness * scale
        shapeLayer.frame = layerBounds
        shapeLayer.lineWidth = lineWidth
        shapeLayer.strokeColor = color
        if annotation.kind.isShape {
            let box = viewBox(of: annotation)
            var turn = CGAffineTransform(translationX: box.midX, y: box.midY)
                .rotated(by: annotation.rotation)
                .translatedBy(x: -box.midX, y: -box.midY)
            shapeLayer.path = CaptureViewerAnnotationGeometry.shapePath(annotation.kind, in: box)
                .copy(using: &turn)
            shapeLayer.fillColor = annotation.isFilled ? color : nil
            return
        }
        if annotation.kind.isFreehand {
            shapeLayer.path = CaptureViewerAnnotationGeometry.smoothPath(through: freehandViewPoints(of: annotation))
            shapeLayer.fillColor = nil
            if annotation.kind == .highlight {
                shapeLayer.strokeColor = annotation.color.nsColor.withAlphaComponent(Self.highlightAlpha).cgColor
            }
            return
        }
        let head = annotation.resolvedHead
        shapeLayer.path = CaptureViewerAnnotationGeometry.path(
            for: annotation.kind.lineStyle,
            from: viewPoint(for: annotation.start),
            to: viewPoint(for: annotation.end),
            lineWidth: lineWidth,
            headLength: head.length * scale,
            headHalfWidth: head.halfWidth * scale
        )
        shapeLayer.fillColor = annotation.kind == .arrow ? color : nil
    }

    // MARK: Text

    func textFont(for annotation: CaptureViewerAnnotation) -> NSFont {
        .systemFont(
            ofSize: max(1, annotation.fontSize * displayScale),
            weight: annotation.isBold ? .bold : .regular
        )
    }

    func textAttributes(for annotation: CaptureViewerAnnotation) -> [NSAttributedString.Key: Any] {
        [.font: textFont(for: annotation), .foregroundColor: textColor(for: annotation)]
    }

    /// Text on a background of its own colour turns black or white, so
    /// picking either never makes it vanish.
    func textColor(for annotation: CaptureViewerAnnotation) -> NSColor {
        guard annotation.textBackground == annotation.color else { return annotation.color.nsColor }
        let rgb = annotation.color.components
        let luminance = 0.299 * rgb.red + 0.587 * rgb.green + 0.114 * rgb.blue
        return (luminance > 0.6 ? CaptureViewerAnnotationColor.black : .white).nsColor
    }

    /// Room around text inside its background, in proportion to its size.
    func textPadding(for annotation: CaptureViewerAnnotation) -> CGSize {
        guard annotation.textBackground != nil else { return .zero }
        let size = annotation.fontSize * displayScale
        return CGSize(width: ceil(size * 0.45), height: ceil(size * 0.2))
    }

    func textPlateRadius(for annotation: CaptureViewerAnnotation) -> CGFloat {
        annotation.fontSize * displayScale * 0.4
    }

    /// The text with its background, if it has one.
    func textPlate(for annotation: CaptureViewerAnnotation) -> CGRect {
        let padding = textPadding(for: annotation)
        return textFrame(for: annotation).insetBy(dx: -padding.width, dy: -padding.height)
    }

    /// Unrotated text box; `start` is its top-left corner. Measured with the
    /// same text system the editor uses, so finishing never shifts it.
    func textFrame(for annotation: CaptureViewerAnnotation) -> CGRect {
        let string = annotation.text.isEmpty ? " " : annotation.text
        let measured = NSAttributedString(string: string, attributes: textAttributes(for: annotation))
            .boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
        let lineHeight = NSLayoutManager().defaultLineHeight(for: textFont(for: annotation))
        let lineCount = CGFloat(max(1, string.components(separatedBy: "\n").count))
        let size = CGSize(
            width: ceil(measured.width),
            height: ceil(max(measured.height, lineHeight * lineCount))
        )
        let topLeft = viewPoint(for: annotation.start)
        return CGRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
    }

    func textImage(for annotation: CaptureViewerAnnotation, scale: CGFloat) -> CGImage? {
        let frame = textPlate(for: annotation)
        let padding = textPadding(for: annotation)
        guard frame.width > 0, frame.height > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: Int((frame.width * scale).rounded(.up)),
                  pixelsHigh: Int((frame.height * scale).rounded(.up)),
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else { return nil }
        rep.size = frame.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let plate = CGRect(origin: .zero, size: frame.size)
        if let background = annotation.textBackground {
            let radius = min(textPlateRadius(for: annotation), plate.height / 2)
            background.nsColor.setFill()
            NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius).fill()
        }
        NSAttributedString(string: annotation.text, attributes: textAttributes(for: annotation)).draw(
            with: plate.insetBy(dx: padding.width, dy: padding.height),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}

/// In-place text editing: transparent, unpadded, and laid out exactly like
/// the finished text. Snap has no Edit menu, so it maps the standard editing
/// shortcuts itself, with its own undo history for the typing session.
@MainActor
final class CaptureViewerTextEditor: NSTextView {
    private let typingUndoManager = UndoManager()
    /// The layout manager only holds its storage weakly.
    private var ownedStorage: NSTextStorage?
    /// The text's background and its corner radius, drawn behind the text.
    var plate: (color: NSColor, radius: CGFloat)? {
        didSet { needsDisplay = true }
    }

    init() {
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: container)
        ownedStorage = storage
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isHorizontallyResizable = false
        isVerticallyResizable = false
        textContainerInset = .zero
        focusRingType = .none
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var undoManager: UndoManager? { typingUndoManager }
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        if let plate {
            // The frame runs 2pt wide for the caret; the plate doesn't.
            let rect = CGRect(x: 0, y: 0, width: max(0, bounds.width - 2), height: bounds.height)
            let radius = min(plate.radius, rect.height / 2)
            plate.color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        super.draw(dirtyRect)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (modifiers, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "x"): cut(nil)
        case (.command, "c"): copy(nil)
        case (.command, "v"): pasteAsPlainText(nil)
        case (.command, "a"): selectAll(nil)
        case (.command, "z"): typingUndoManager.undo()
        case ([.command, .shift], "z"): typingUndoManager.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}
