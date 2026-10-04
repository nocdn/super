import CoreGraphics
import Foundation

@main
private enum CaptureViewerLayoutTests {
    static func main() {
        // A capture that fits opens at its natural size plus the side padding
        // and equal top and bottom bars. Corner-inset parts stay concentric:
        // window radius = inner radius + padding; the media is a bit tighter.
        let layout = CaptureViewerLayout(
            windowCornerRadius: 16,
            titlebarHeight: 32,
            naturalMediaSize: CGSize(width: 600, height: 400)
        )
        let size = layout.initialWindowSize(fitting: CGSize(width: 1440, height: 900))
        precondition(size == CGSize(width: 616, height: 464))
        precondition(layout.mediaFrame(inWindowOfSize: size) == CGRect(x: 8, y: 32, width: 600, height: 400))
        precondition(layout.concentricInnerCornerRadius + layout.padding == layout.windowCornerRadius)
        precondition(layout.mediaCornerRadius < layout.concentricInnerCornerRadius)

        // A capture larger than the screen is scaled down and still fills its well.
        let large = CaptureViewerLayout(
            windowCornerRadius: 16,
            titlebarHeight: 32,
            naturalMediaSize: CGSize(width: 3000, height: 2000)
        )
        let visible = CGSize(width: 1440, height: 900)
        let largeSize = large.initialWindowSize(fitting: visible)
        precondition(largeSize.width <= visible.width - CaptureViewerLayout.screenMargin * 2)
        precondition(largeSize.height <= visible.height - CaptureViewerLayout.screenMargin * 2)
        let largeMedia = large.mediaFrame(inWindowOfSize: largeSize)
        precondition(abs(largeMedia.width / largeMedia.height - 1.5) < 0.01)
        precondition(abs(largeMedia.minX - 8) < 1 && abs(largeMedia.minY - 32) < 1)

        // Resizing keeps the media filling the padded well.
        let resized = layout.constrainedWindowSize(
            from: size,
            proposed: CGSize(width: 916, height: 464)
        )
        let resizedMedia = layout.mediaFrame(inWindowOfSize: resized)
        precondition(abs(resizedMedia.width - 900) < 1 && abs(resizedMedia.height - 600) < 1)
        precondition(abs(resizedMedia.minY - 32) < 1)

        // The first tool key's bottom-left corner is concentric with the
        // window's, and every key sits inside the padded bottom bar.
        let keys = layout.toolButtonFrames(inWindowOfWidth: size.width)
        precondition(keys.first?.origin == CGPoint(x: 8, y: 8))
        precondition(layout.toolButtonCornerRadii(at: 0).bottomLeft + layout.padding == layout.windowCornerRadius)
        precondition(keys.allSatisfy { $0.maxY + layout.padding <= layout.bottomBarHeight })
        // Selecting a key tightens its corners and the facing corners of its
        // neighbours only, and never the outer keys' window corners.
        let arrow = layout.toolButtonCornerRadii(at: 3, selectedIndex: 3)
        let draw = layout.toolButtonCornerRadii(at: 2, selectedIndex: 3)
        let text = layout.toolButtonCornerRadii(at: 4, selectedIndex: 3)
        precondition(arrow == .init(topLeft: 6, topRight: 6, bottomRight: 6, bottomLeft: 6))
        precondition(draw == .init(topLeft: 8, topRight: 6, bottomRight: 6, bottomLeft: 8))
        precondition(text == .init(topLeft: 6, topRight: 8, bottomRight: 8, bottomLeft: 6))
        precondition(layout.toolButtonCornerRadii(at: 5, selectedIndex: 3) == layout.toolButtonCornerRadii(at: 5))
        precondition(layout.toolButtonCornerRadii(at: 0, selectedIndex: 0).bottomLeft == layout.concentricInnerCornerRadius)
        let last = CaptureViewerLayout.toolButtonCount - 1
        precondition(layout.toolButtonCornerRadii(at: last).bottomRight == layout.concentricInnerCornerRadius)
        precondition(layout.toolButtonCornerRadii(at: last, selectedIndex: last).bottomRight == layout.concentricInnerCornerRadius)

        // Keys widen the closer they are to the selected one, keep their
        // height, and the row still fills the bar at every window width.
        let selectedRow = layout.toolButtonFrames(inWindowOfWidth: size.width, selectedIndex: 3)
        let widths = selectedRow.map(\.width)
        precondition(widths[3] > widths[2] && widths[2] > widths[1] && widths[1] > widths[0])
        precondition(abs(widths[2] - widths[4]) < 0.01 && abs(widths[0] - widths[6]) < 0.01)
        precondition(selectedRow.allSatisfy { $0.height == keys[0].height })
        precondition(abs(selectedRow.last!.maxX + layout.padding - size.width) < 0.01)
        // The selected key grows around the centre it has with nothing
        // selected; the end keys can only grow inwards.
        let home = layout.toolButtonFrames(inWindowOfWidth: size.width)
        for selected in 1..<(CaptureViewerLayout.toolButtonCount - 1) {
            let row = layout.toolButtonFrames(inWindowOfWidth: size.width, selectedIndex: selected)
            precondition(abs(row[selected].midX - home[selected].midX) < 0.01)
            precondition(abs(row.last!.maxX + layout.padding - size.width) < 0.01)
            precondition(zip(row, row.dropFirst()).allSatisfy { abs($1.minX - $0.maxX - CaptureViewerLayout.toolButtonSpacing) < 0.01 })
        }
        precondition(layout.toolButtonFrames(inWindowOfWidth: size.width, selectedIndex: 0)[0].minX == layout.padding)

        for selected in 0..<CaptureViewerLayout.toolButtonCount {
            let narrow = layout.toolButtonFrames(inWindowOfWidth: layout.minimumWindowSize.width, selectedIndex: selected)
            precondition(narrow.allSatisfy { $0.width >= CaptureViewerLayout.minimumToolButtonWidth - 0.01 })
            precondition(narrow.last!.maxX + layout.padding <= layout.minimumWindowSize.width + 0.01)
        }

        // The keys fill the bar: the last one ends `padding` from the right edge.
        precondition(abs(keys.last!.maxX + layout.padding - size.width) < 0.01)
        let narrowest = layout.toolButtonFrames(inWindowOfWidth: layout.minimumWindowSize.width)
        precondition(narrowest.allSatisfy { $0.width >= CaptureViewerLayout.minimumToolButtonWidth })
        precondition(layout.minimumWindowSize.width >= narrowest.last!.maxX + layout.padding)

        // Zooming keeps the image point under the pointer still, panning never
        // uncovers the view, and zooming back out re-centres the image.
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        var zoom = CaptureViewerZoom()
        let anchor = CGPoint(x: 450, y: 100)
        let before = zoom.imageFrame(in: bounds)
        zoom.zoom(to: 3, around: anchor, in: bounds)
        let after = zoom.imageFrame(in: bounds)
        precondition(abs((anchor.x - before.minX) / before.width - (anchor.x - after.minX) / after.width) < 0.0001)
        precondition(abs((anchor.y - before.minY) / before.height - (anchor.y - after.minY) / after.height) < 0.0001)
        zoom.pan(by: CGVector(dx: -10_000, dy: 10_000), in: bounds)
        let panned = zoom.imageFrame(in: bounds)
        precondition(panned.contains(bounds) && abs(panned.maxX - bounds.maxX) < 0.001 && abs(panned.minY) < 0.001)
        zoom.zoom(to: 0.2, around: anchor, in: bounds)
        precondition(zoom.scale == 1 && zoom.imageFrame(in: bounds) == bounds)

        // The top bar details list what is known, in order, and skip the rest.
        precondition(CaptureViewerInfo.details(pixelSize: CGSize(width: 1920, height: 1080), duration: 72.4, format: "mov", byteCount: nil)
            == "1920 × 1080  ·  1:12  ·  MOV")
        precondition(CaptureViewerInfo.details(pixelSize: CGSize(width: 600, height: 400), duration: nil, format: nil, byteCount: nil) == "600 × 400")
        precondition(CaptureViewerInfo.durationText(0.3) == "0:01" && CaptureViewerInfo.durationText(3723) == "1:02:03")

        // Shift-drag snaps to 45° steps, and an arrow's head lands on its end.
        let snappedFlat = CaptureViewerAnnotationGeometry.snapped(CGPoint(x: 10, y: 1), from: .zero)
        precondition(abs(snappedFlat.y) < 0.0001 && snappedFlat.x > 10)
        let snappedDiagonal = CaptureViewerAnnotationGeometry.snapped(CGPoint(x: 10, y: 9), from: .zero)
        precondition(abs(snappedDiagonal.x - snappedDiagonal.y) < 0.0001)
        let arrowBounds = CaptureViewerAnnotationGeometry.path(
            for: .arrow, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0),
            lineWidth: 4, headLength: 16, headHalfWidth: 9
        ).boundingBoxOfPath
        precondition(abs(arrowBounds.maxX + 2 - 100) < 0.001 && arrowBounds.minX == 0 && arrowBounds.height == 18)
        // The head handle sits on the base corner to the left of the arrow.
        let head = CaptureViewerAnnotationGeometry.arrowHead(
            from: .zero, to: CGPoint(x: 100, y: 0), lineWidth: 4, length: 16, halfWidth: 9
        )!
        precondition(head.leadingCorner == CGPoint(x: 82, y: 9) && head.trailingCorner == CGPoint(x: 82, y: -9))

        // A selection box picks strokes it touches, not ones it only nears.
        let box = CGRect(x: 40, y: 40, width: 20, height: 20)
        precondition(CaptureViewerAnnotationGeometry.segment(from: CGPoint(x: 0, y: 50), to: CGPoint(x: 100, y: 50), intersects: box))
        precondition(!CaptureViewerAnnotationGeometry.segment(from: CGPoint(x: 0, y: 70), to: CGPoint(x: 100, y: 70), intersects: box))
        precondition(CaptureViewerAnnotationGeometry.triangle([CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0), CGPoint(x: 100, y: 200)], intersects: box))

        // Shift-drawn shapes are square, whichever way the drag goes.
        precondition(CaptureViewerAnnotationGeometry.squared(CGPoint(x: -30, y: 10), from: .zero) == CGPoint(x: -30, y: 30))
        precondition(CaptureViewerAnnotationGeometry.box(from: CGPoint(x: 5, y: 9), to: CGPoint(x: 1, y: 2)) == CGRect(x: 1, y: 2, width: 4, height: 7))

        // Rotated boxes turn about their centre, and still touch what they overlap.
        let turned = CaptureViewerAnnotationGeometry.rotatedCorners(of: CGRect(x: 0, y: 0, width: 20, height: 10), by: .pi / 2)
        precondition(abs(turned[0].x - 15) < 0.0001 && abs(turned[0].y + 5) < 0.0001)
        precondition(CaptureViewerAnnotationGeometry.polygon(turned, intersects: CGRect(x: 9, y: -4, width: 2, height: 2)))
        precondition(!CaptureViewerAnnotationGeometry.polygon(turned, intersects: CGRect(x: 0, y: 8, width: 2, height: 2)))

        // Rotation clicks onto 45° steps when close, and is free otherwise.
        let degree = CGFloat.pi / 180
        precondition(CaptureViewerAnnotationGeometry.snappedRotation(88 * degree) == 90 * degree)
        precondition(CaptureViewerAnnotationGeometry.snappedRotation(-137 * degree) == -135 * degree)
        precondition(CaptureViewerAnnotationGeometry.snappedRotation(70 * degree) == 70 * degree)
        precondition(CaptureViewerAnnotationGeometry.shapePath(.triangle, in: CGRect(x: 0, y: 0, width: 10, height: 8)).boundingBoxOfPath == CGRect(x: 0, y: 0, width: 10, height: 8))

        // Crop: aspect fitting, resizing within the image, and moving.
        let media = CGSize(width: 200, height: 100)
        let square = CaptureViewerCropGeometry.fitted(ratio: 1, inside: CaptureViewerCropGeometry.full, mediaSize: media)
        precondition(square == CGRect(x: 0.25, y: 0, width: 0.5, height: 1))
        let dragged = CaptureViewerCropGeometry.resized(
            CaptureViewerCropGeometry.full,
            handle: CaptureViewerCropHandle(x: 1, y: 1),
            to: CGPoint(x: 1.4, y: 0.5),
            ratio: nil,
            minimumSize: 10,
            mediaSize: media
        )
        precondition(dragged == CGRect(x: 0, y: 0, width: 1, height: 0.5))
        let tiny = CaptureViewerCropGeometry.resized(
            CaptureViewerCropGeometry.full,
            handle: CaptureViewerCropHandle(x: -1, y: 0),
            to: CGPoint(x: 1, y: 0.5),
            ratio: nil,
            minimumSize: 10,
            mediaSize: media
        )
        precondition(abs(tiny.width - 0.05) < 0.0001 && abs(tiny.maxX - 1) < 0.0001)
        let squareCorner = CaptureViewerCropGeometry.corner(
            from: .zero,
            to: CGPoint(x: 80, y: 30),
            ratio: 1,
            minimumSize: 10,
            bounds: CGRect(origin: .zero, size: media)
        )
        precondition(squareCorner == CGRect(x: 0, y: 0, width: 80, height: 80))
        precondition(CaptureViewerCropGeometry.moved(square, by: CGPoint(x: 0.5, y: 0.2)) == CGRect(x: 0.5, y: 0, width: 0.5, height: 1))

        // Drawings keep their points inside their box.
        let freehand = CaptureViewerAnnotationGeometry.freehandBox(for: [CGPoint(x: 2, y: 4), CGPoint(x: 6, y: 4), CGPoint(x: 4, y: 8)])
        precondition(freehand.box == CGRect(x: 2, y: 4, width: 4, height: 4))
        precondition(freehand.local == [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0.5, y: 1)])

        // Typed file names: cleaned up, or nothing when nothing is left.
        precondition(CaptureViewerInfo.fileStem(from: "  ..Trip/Day:1 ") == "Trip-Day-1")
        precondition(CaptureViewerInfo.fileStem(from: " . ") == nil)

        // ⇧ on a crop handle takes as much off the opposite side, and stops
        // where either side meets the image's edge.
        let symmetric = CaptureViewerCropGeometry.resizedSymmetrically(
            CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            handle: CaptureViewerCropHandle(x: 1, y: 0),
            to: CGPoint(x: 0.7, y: 0.5),
            ratio: nil,
            minimumSize: 10,
            mediaSize: CGSize(width: 100, height: 100)
        )
        precondition(abs(symmetric.minX - 0.3) < 0.0001 && abs(symmetric.maxX - 0.7) < 0.0001 && symmetric.height == 0.6)
        let corner = CaptureViewerCropGeometry.resizedSymmetrically(
            CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            handle: CaptureViewerCropHandle(x: 1, y: 1),
            to: CGPoint(x: 1, y: 0.9),
            ratio: nil,
            minimumSize: 10,
            mediaSize: CGSize(width: 100, height: 100)
        )
        precondition(abs(corner.minX) < 0.0001 && abs(corner.maxX - 1) < 0.0001 && abs(corner.minY - 0.1) < 0.0001)

        // The last crop comes back as saved, keeping its aspect only on an
        // image where it still has that shape.
        let defaults = UserDefaults(suiteName: "snap-last-crop-tests")!
        defaults.removePersistentDomain(forName: "snap-last-crop-tests")
        precondition(CaptureViewerLastCrop.load(from: defaults) == nil)
        let lastCrop = CaptureViewerLastCrop(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), aspect: .square)
        lastCrop.save(to: defaults)
        precondition(CaptureViewerLastCrop.load(from: defaults) == lastCrop)
        precondition(lastCrop.aspect(onMediaOfSize: CGSize(width: 100, height: 100)) == .square)
        precondition(lastCrop.aspect(onMediaOfSize: CGSize(width: 160, height: 90)) == .free)
        defaults.removePersistentDomain(forName: "snap-last-crop-tests")

        // Markup on a video: shows for its stretch, fades at its ends, and
        // eases between keyframed poses. Editing it where it has keyframes
        // adds one there; without any, it just moves.
        var markup = CaptureViewerAnnotation(kind: .arrow, color: .red, thickness: 4, start: .zero, end: CGPoint(x: 0.2, y: 0.2))
        markup.timing = CaptureViewerMarkupTiming(start: 1, end: 3)
        markup.timing?.fadesIn = true
        precondition(markup.shown(at: 0.5) == nil && markup.shown(at: 3.5) == nil)
        precondition(abs(markup.shown(at: 1.15)!.opacity - 0.5) < 0.001 && markup.shown(at: 2)!.opacity == 1)
        var moved = markup.shown(at: 2)!
        moved.start = CGPoint(x: 0.5, y: 0.5)
        precondition(markup.applying(shown: moved, at: 2).start == CGPoint(x: 0.5, y: 0.5))
        let pose = markup.pose
        markup.timing?.setPose(pose, at: 1)
        markup = markup.applying(shown: moved, at: 3)
        precondition(markup.timing?.keyframes.count == 2 && markup.start == .zero)
        let halfway = markup.shown(at: 2)!.start
        precondition(abs(halfway.x - 0.25) < 0.001 && abs(halfway.y - 0.25) < 0.001)
        precondition(markup.shown(at: 1)!.start == .zero && markup.shown(at: 3)!.start == CGPoint(x: 0.5, y: 0.5))
        markup.timing?.move(to: 4, duration: 5)
        precondition(markup.timing?.start == 3 && markup.timing?.keyframes.map(\.time) == [3, 5])

        // Markup bars stack in rows only where they overlap.
        let bars = [(0.0, 2.0), (1.0, 3.0), (2.0, 4.0), (0.5, 5.0), (0.6, 1.0)].map { CaptureViewerMarkupTiming(start: $0.0, end: $0.1) }
        precondition(CaptureViewerMarkupTiming.rows(for: bars, maximum: 3) == [0, 2, 0, 1, 2])

        // Video edits: cutting, trimming within a slot, deleting, and where
        // segments sit on the track.
        var edit = CaptureViewerVideoEdit(duration: 10)
        precondition(!edit.isEdited && !edit.cut(at: 0.1))
        precondition(edit.cut(at: 3) && edit.segments.count == 2)
        let first = edit.segments[0].id
        edit.setStart(-1, of: first)
        edit.setEnd(9, of: first)
        precondition(edit.segments[0].start == 0 && edit.segments[0].end == 3)
        precondition(edit.remove(first) && !edit.remove(edit.segments[0].id))
        precondition(edit.isEdited && edit.length == 7 && edit.clamped(1) == 3)
        edit.setEnd(8, of: edit.segments[0].id)
        precondition(edit.applyTrims() && edit.segments[0].slot == 3...8 && !edit.applyTrims())
        // Keyframes: toggled at a time, moved within their segment, hidden
        // outside what is kept, and mapped into the saved video.
        let keyframe = edit.toggleKeyframe(at: 5)!
        precondition(edit.toggleKeyframe(at: 1) == nil && edit.keyframes.count == 1)
        edit.moveKeyframe(keyframe, to: 9)
        precondition(edit.keyframes[0].time == 8 && edit.outputTime(of: 8) == 5)
        edit.setEnd(6, of: edit.segments[0].id)
        precondition(edit.visibleKeyframes.isEmpty && edit.keyframes.count == 1)
        edit.setEnd(8, of: edit.segments[0].id)
        precondition(edit.toggleKeyframe(at: 8.02) == nil && edit.keyframes.isEmpty)

        // Speed: the whole video multiplies; keyframes hold or ramp, and the
        // saved length and times follow.
        var timed = CaptureViewerVideoEdit(duration: 8)
        timed.setSpeed(2)
        precondition(abs(timed.length - 4) < 0.0001 && timed.isEdited && timed.outputTime(of: 6) == 3)
        timed.setSpeed(1)
        let slow = timed.insertKeyframe(at: 2)!
        let fast = timed.insertKeyframe(at: 6)!
        precondition(!timed.isEdited && timed.keyframes[0].speed == 1)
        timed.setSpeed(1, keyframe: slow)
        timed.setSpeed(4, keyframe: fast)
        precondition(timed.playbackSpeed(at: 1) == 1 && timed.playbackSpeed(at: 7) == 4)
        precondition(abs(timed.playbackSpeed(at: 4) - 2) < 0.0001)
        timed.setRamps(false, keyframe: slow)
        precondition(timed.playbackSpeed(at: 5.9) == 1 && abs(timed.length - 6.5) < 0.0001)

        // One segment sped up; and a fast stretch from two keyframes, 1×
        // before the first.
        var parts = CaptureViewerVideoEdit(duration: 6)
        parts.cut(at: 2)
        parts.cut(at: 4)
        parts.setSpeed(4, segment: parts.segments[1].id)
        precondition(parts.playbackSpeed(at: 1) == 1 && parts.playbackSpeed(at: 3) == 4 && abs(parts.length - 4.5) < 0.0001)
        var stretch = CaptureViewerVideoEdit(duration: 6)
        let rise = stretch.insertKeyframe(at: 2)!
        stretch.insertKeyframe(at: 4)
        stretch.setSpeed(4, keyframe: rise)
        stretch.setRamps(false, keyframe: rise)
        precondition(stretch.playbackSpeed(at: 1) == 1 && stretch.playbackSpeed(at: 3) == 4 && stretch.playbackSpeed(at: 5) == 1)
        precondition(stretch.insertKeyframe(at: 1) != nil && !stretch.keyframes[0].ramps && abs(stretch.length - 4.5) < 0.0001)

        // Volume: segments multiply, keyframes set it, and fades shape the ends.
        var sound = CaptureViewerVideoEdit(duration: 4)
        sound.cut(at: 2)
        sound.setVolume(0.5, segment: sound.segments[1].id)
        sound.setFades(in: true, segment: sound.segments[0].id)
        precondition(sound.isEdited && sound.playbackVolume(at: 0.25) == 0.5 && sound.playbackVolume(at: 1) == 1)
        precondition(sound.playbackVolume(at: 3) == 0.5)
        let quiet = sound.insertKeyframe(at: 2.5)!
        sound.setVolume(0, keyframe: quiet)
        precondition(sound.playbackVolume(at: 3) == 0 && sound.playbackVolume(at: 1) == 1)
        let chunks = sound.speedChunks
        precondition(abs(chunks.first!.volumeStart) < 0.001 && abs(chunks.first!.volumeEnd - 1) < 0.001 && abs(chunks.last!.volumeEnd) < 0.001)

        // Sound trimmed on its own: silent where cut, moves with the frames
        // when they're trimmed together, stays put when they're trimmed alone.
        var linked = CaptureViewerVideoEdit(duration: 6)
        let clip = linked.segments[0].id
        linked.setAudioStart(1, of: clip)
        precondition(linked.playbackVolume(at: 0.5) == 0 && linked.playbackVolume(at: 1.5) == 1 && linked.isEdited)
        linked.setStart(0.5, of: clip)
        precondition(linked.segments[0].audioStart == 1.5)
        linked.setStart(0, of: clip, keepingAudio: true)
        precondition(linked.segments[0].audioStart == 1.5 && linked.segments[0].audioLead == 1.5)
        linked.setAudioEnd(9, of: clip)
        precondition(linked.segments[0].audioEnd == 6)
        linked.cut(at: 1)
        precondition(linked.segments[0].audioStart == 1 && linked.segments[1].audioStart == 1.5)
        precondition(CaptureViewerVideoEdit.timeText(63.25) == "1:03.3")
        let track = CaptureViewerTimelineGeometry(width: 143, handleWidth: 10, slots: [0...4, 4...10])
        precondition(track.x(for: 0, in: 0) == 10 && track.x(for: 4, in: 0) == 50)
        precondition(track.x(for: 4, in: 1) == 73 && track.time(for: 103, in: 1) == 7)
        precondition(track.segmentIndex(at: 60) == 0 && track.segmentIndex(at: 65) == 1)

        let locked = CaptureViewerCropGeometry.axisLocked(CGPoint(x: 2, y: -6), axis: nil, distance: 4)
        precondition(locked.axis == false && locked.delta == CGPoint(x: 0, y: -6))
        precondition(CaptureViewerCropGeometry.axisLocked(CGPoint(x: 30, y: 1), axis: false, distance: 4).delta == CGPoint(x: 0, y: 1))
        precondition(CaptureViewerCropGeometry.axisLocked(CGPoint(x: 1, y: 1), axis: nil, distance: 4).axis == nil)
        let near = CaptureViewerCropGeometry.snappedToMiddle(CGRect(x: 0.27, y: 0.1, width: 0.5, height: 0.2), reach: CGSize(width: 0.03, height: 0.03), axes: (true, true))
        precondition(near.x && !near.y && near.rect.minX == 0.25 && near.rect.minY == 0.1)
        precondition(!CaptureViewerCropGeometry.snappedToMiddle(near.rect.offsetBy(dx: 0.01, dy: 0), reach: CGSize(width: 0.03, height: 0.03), axes: (false, true)).x)

        // ⌥-move: about the middle, at least the measured size, inside the image.
        let grown = CaptureViewerCropGeometry.expanded(center: CGPoint(x: 0.5, y: 0.5), baseHalf: CGSize(width: 0.1, height: 0.1), by: CGSize(width: 0.05, height: -0.2), minimumHalf: CGSize(width: 0.1, height: 0.08), ratio: nil, mediaSize: CGSize(width: 100, height: 100))
        precondition(abs(grown.width - 0.3) < 1e-9 && abs(grown.height - 0.16) < 1e-9 && abs(grown.midX - 0.5) < 1e-9 && abs(grown.midY - 0.5) < 1e-9)
        let edge = CaptureViewerCropGeometry.expanded(center: CGPoint(x: 0.2, y: 0.5), baseHalf: CGSize(width: 0.1, height: 0.1), by: CGSize(width: 0.5, height: 0), minimumHalf: .zero, ratio: nil, mediaSize: CGSize(width: 100, height: 100))
        precondition(abs(edge.minX) < 1e-9 && abs(edge.width - 0.4) < 1e-9)
        let held: CGRect = CaptureViewerCropGeometry.expanded(center: CGPoint(x: 0.5, y: 0.5), baseHalf: CGSize(width: 0.1, height: 0.2), by: CGSize(width: 0.1, height: 0), minimumHalf: .zero, ratio: 1, mediaSize: CGSize(width: 200, height: 100))
        let heldWidth: CGFloat = held.width * 200
        let heldHeight: CGFloat = held.height * 100
        precondition(abs(heldWidth - heldHeight) < 1e-9)

        // Video crop: the video's own before the first keyframe, keyframes
        // ease (or hold) between theirs, all in the video's shape.
        var framed = CaptureViewerVideoEdit(duration: 10)
        framed.setCrop(CGRect(x: 0, y: 0, width: 1, height: 0.5))
        let zoomStart = framed.insertKeyframe(at: 2)!
        let zoomEnd = framed.insertKeyframe(at: 4)!
        precondition(framed.isCropped && !framed.hasCropKeyframes && framed.crop(at: 3) == framed.crop)
        framed.setCrop(CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), keyframe: zoomEnd)
        let zoomed = framed.keyframes[1].crop!
        precondition(abs(zoomed.width / zoomed.height - 2) < 1e-9 && zoomed.maxX <= 1 && zoomed.maxY <= 1)
        precondition(framed.crop(at: 1) == framed.crop && framed.crop(at: 9) == zoomed)
        let midZoom = framed.crop(at: 3)
        precondition(abs(midZoom.width - (1 + zoomed.width) / 2) < 1e-9)
        framed.setRamps(false, keyframe: zoomStart)
        precondition(framed.crop(at: 3.9) == framed.crop)
        framed.setCrop(CaptureViewerCropGeometry.full)
        precondition(abs(framed.keyframes[1].crop!.width / framed.keyframes[1].crop!.height - 1) < 1e-9)
        precondition(framed.renderSize(forVideoOfSize: CGSize(width: 1001, height: 500)) == CGSize(width: 1002, height: 500))

        print("Capture viewer layout tests passed")
    }
}
