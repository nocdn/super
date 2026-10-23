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
        // The format is left to the name's extension.
        precondition(CaptureViewerInfo.details(pixelSize: CGSize(width: 1920, height: 1080), duration: 72.4, byteCount: nil)
            == "1920 × 1080  ·  1:12")
        precondition(CaptureViewerInfo.details(pixelSize: CGSize(width: 600, height: 400), duration: nil, byteCount: nil) == "600 × 400")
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

        // The name shows its extension; typed without one, it keeps it.
        precondition(CaptureViewerInfo.fileName(stem: "Trip", pathExtension: "mp4") == "Trip.mp4")
        precondition(CaptureViewerInfo.fileName(stem: "Trip", pathExtension: "") == "Trip")
        precondition(CaptureViewerInfo.fileName(from: " Trip/Day.v2.MOV ", currentExtension: "mp4")! == ("Trip-Day.v2", "MOV"))
        for typed in ["Trip", "Trip."] {
            precondition(CaptureViewerInfo.fileName(from: typed, currentExtension: "mp4")! == ("Trip", "mp4"))
        }
        precondition(CaptureViewerInfo.fileName(from: ".mp4", currentExtension: "mp4") == nil)
        // A last part that doesn't look like an extension is all name, and
        // isn't shown red.
        precondition(CaptureViewerInfo.fileName(from: "v2.0 notes", currentExtension: "mp4")! == ("v2.0 notes", "mp4"))
        precondition(CaptureViewerInfo.fileName(from: "Take 1.2", currentExtension: "wav")! == ("Take 1.2", "wav"))
        precondition(CaptureViewerInfo.fileName(from: "v2.0 notes.MP3", currentExtension: "wav")! == ("v2.0 notes", "MP3"))
        precondition(PreviewSaveRequest.unsupportedExtensionRange(in: "v2.0 notes", supportedExtensions: ["mp4"]) == nil)
        precondition(PreviewSaveRequest.unsupportedExtensionRange(in: "v2.0 notes.xyz", supportedExtensions: ["mp4"]) == NSRange(location: 11, length: 3))

        // Saving as: videos only as what the player opens again, sound as
        // .mp3 only with FFmpeg, and GIFs stay GIFs.
        let video = CaptureViewerInfo.savableExtensions(for: .video, imageExtensions: [], convertsToMP3: true)
        precondition(video == ["mp4", "mov", "m4v", "gif"])
        precondition(!CaptureViewerInfo.savableExtensions(for: .audio, imageExtensions: [], convertsToMP3: false).contains("mp3"))
        precondition(CaptureViewerInfo.savableExtensions(for: .audio, imageExtensions: [], convertsToMP3: true).isSuperset(of: ["mp3", "wav", "m4a"]))
        precondition(CaptureViewerInfo.savableExtensions(for: .animatedImage, imageExtensions: ["png"], convertsToMP3: true) == ["gif"])

        // Saving: a video goes into the container its extension names; sound
        // is copied, rendered uncompressed or encoded by format, and a
        // format Snap can't write has no plan, rather than another format.
        func plan(_ isAudio: Bool, _ source: String, _ target: String, reencodes: Bool = false, ffmpeg: Bool = false) -> CaptureViewerSavePlan? {
            CaptureViewerSavePlan.make(isAudio: isAudio, sourceExtension: source, targetExtension: target, reencodesSound: reencodes, hasFFmpeg: ffmpeg)
        }
        precondition(plan(false, "mp4", "MOV") == .video(.mov) && plan(false, "mov", "mp4") == .video(.mp4) && plan(false, "mov", "m4v") == .video(.m4v) && plan(false, "mp4", "gif") == .video(.gif))
        precondition(plan(true, "wav", "wav") == .audio(.pcm(.wav, triesCopy: true)))
        precondition(plan(true, "wav", "wav", reencodes: true) == .audio(.pcm(.wav, triesCopy: false)))
        precondition(plan(true, "mp3", "aiff", reencodes: true) == .audio(.pcm(.aiff, triesCopy: false)))
        precondition(plan(true, "flac", "flac", reencodes: true) == .audio(.converted("flac")))
        precondition(plan(true, "m4b", "m4b") == .audio(.aac(triesCopy: true)))
        precondition(plan(true, "mp3", "mp3") == nil && plan(true, "mp3", "mp3", ffmpeg: true) == .audio(.converted("mp3")))
        precondition(plan(true, "mov", "mov") == .audio(.copy(.mov)) && plan(true, "mov", "mov", reencodes: true) == nil)
        precondition(plan(true, "au", "au") == nil && plan(true, "3gp", "3gp") == nil)
        precondition(CaptureViewerSavePlan.savedExtension(isAudio: true, sourceExtension: "mp3", requestedExtension: nil, reencodesSound: false, hasFFmpeg: false) == nil)
        precondition(CaptureViewerSavePlan.savedExtension(isAudio: true, sourceExtension: "mp3", requestedExtension: "m4a", reencodesSound: true, hasFFmpeg: false) == "m4a")
        precondition(CaptureViewerSavePlan.savedExtension(isAudio: true, sourceExtension: "aif", requestedExtension: "aiff", reencodesSound: true, hasFFmpeg: false) == "aiff")
        // Tracks laid in are mixed: never copied, so not into a movie file.
        let mixed = CaptureViewerSavePlan.make(isAudio: true, sourceExtension: "m4a", targetExtension: "m4a", reencodesSound: false, mixesTracks: true, hasFFmpeg: false)
        precondition(mixed == .audio(.aac(triesCopy: false)))
        precondition(CaptureViewerSavePlan.make(isAudio: true, sourceExtension: "wav", targetExtension: "wav", reencodesSound: false, mixesTracks: true, hasFFmpeg: false) == .audio(.pcm(.wav, triesCopy: false)))
        precondition(CaptureViewerSavePlan.savedExtension(isAudio: true, sourceExtension: "mov", requestedExtension: nil, reencodesSound: false, mixesTracks: true, hasFFmpeg: false) == nil)
        // Every sound format offered can be written, whatever the edits.
        for pathExtension in CaptureViewerInfo.savableExtensions(for: .audio, imageExtensions: [], convertsToMP3: false) {
            precondition(plan(true, "wav", pathExtension, reencodes: true) != nil)
        }

        // Another spelling of a format renames; another format converts.
        precondition(!PreviewSaveRequest.changesFormat(from: "JPG", to: "jpeg") && !PreviewSaveRequest.changesFormat(from: "aif", to: "aiff"))
        precondition(PreviewSaveRequest.changesFormat(from: "mp4", to: "mov") && PreviewSaveRequest.changesFormat(from: "png", to: "heic"))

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

        // Each sound track has its own volume, full to begin with; changing
        // one counts as an edit and leaves the shared volume alone.
        var tracks = CaptureViewerVideoEdit(duration: 10, audioTracks: 2)
        precondition(tracks.trackVolumes == [1, 1] && !tracks.isEdited && !tracks.isVolumeEdited)
        tracks.setTrackVolume(0.25, track: 1)
        tracks.setTrackVolume(0.5, track: 2)
        precondition(tracks.trackVolumes == [1, 0.25] && tracks.isVolumeEdited && tracks.isEdited)
        precondition(tracks.trackVolume(1) == 0.25 && tracks.trackVolume(5) == 1 && tracks.playbackVolume(at: 3) == 1)
        tracks.setTrackVolume(-1, track: 0)
        precondition(tracks.trackVolume(0) == 0)
        tracks.setTrackVolume(1, track: 0)
        tracks.setTrackVolume(1, track: 1)
        precondition(!tracks.isEdited)

        // The timeline: frames, then a lane per sound track; sound alone
        // has no frames and taller lanes.
        precondition(CaptureViewerLayout.timelineRowHeight == 56 && CaptureViewerLayout.timelineRowHeightWithAudio == 98)
        precondition(CaptureViewerLayout.timelineRowHeight(audioTracks: 2) == 140)
        // Sound alone has no frames and taller lanes, just the usual gap
        // above them (its keyframes sit on the first lane's edge).
        precondition(CaptureViewerLayout.timelineRowHeight(audioTracks: 1, showsFrames: false) == 88)
        precondition(CaptureViewerLayout.timelineRowHeight(audioTracks: 2, showsFrames: false) == 172)
        precondition(CaptureViewerLayout.timelineRowHeight(audioTracks: 0, showsFrames: false) == 0)
        // Lanes waiting for a drop grow it by just what the tracks will take.
        precondition(CaptureViewerLayout.soundLanesHeight(2, showsFrames: false) == 168 && CaptureViewerLayout.soundLanesHeight(1) == 42)
        precondition(CaptureViewerLayout.timelineRowHeight(audioTracks: 1, showsFrames: false) + CaptureViewerLayout.soundLanesHeight(2, showsFrames: false)
            == CaptureViewerLayout.timelineRowHeight(audioTracks: 3, showsFrames: false))
        precondition(CaptureViewerLayout.timelineRowHeight(audioTracks: 0) + CaptureViewerLayout.soundLanesHeight(1) == CaptureViewerLayout.timelineRowHeightWithAudio)

        // Sound alone has no well: its window opens 760pt wide (narrower on
        // a small screen, never narrower than its keys), as tall as its bars
        // and timeline, and resizing only widens it.
        let soundLayout = CaptureViewerLayout(windowCornerRadius: 16, titlebarHeight: 32, naturalMediaSize: CGSize(width: 1, height: 1), timelineHeight: 88, toolCount: 5, showsMedia: false)
        let soundSize = soundLayout.initialWindowSize(fitting: CGSize(width: 1440, height: 900))
        precondition(soundSize == CGSize(width: 760, height: 152))
        precondition(soundLayout.minimumWindowSize.height == 152 && soundLayout.minimumWindowSize.width > CaptureViewerLayout.toolStripWidth(count: 5))
        precondition(soundLayout.initialWindowSize(fitting: CGSize(width: 400, height: 900)) == soundLayout.minimumWindowSize)
        precondition(soundLayout.constrainedWindowSize(from: soundSize, proposed: CGSize(width: 1000, height: 600)) == CGSize(width: 1000, height: 152))
        let narrowestSound = soundLayout.constrainedWindowSize(from: soundSize, proposed: CGSize(width: 50, height: 50))
        precondition(abs(narrowestSound.width - soundLayout.minimumWindowSize.width) < 1 && narrowestSound.height == 152)
        precondition(soundLayout.mediaFrame(inWindowOfSize: soundSize).size == .zero)
        precondition(soundLayout.withTimelineHeight(172).initialWindowSize(fitting: CGSize(width: 1440, height: 900)).height == 236)

        // Tracks laid in come after the source's, each with its own volume.
        // A video keeps its length: a track starts no later than just
        // before its end, and runs past it unheard.
        let voice = URL(fileURLWithPath: "/tmp/voice.m4a")
        var dubbed = CaptureViewerVideoEdit(duration: 10, audioTracks: 1)
        let voiceID = dubbed.addTrack(url: voice, track: 0, name: "voice", length: 30, at: 4)!
        precondition(dubbed.duration == 10 && dubbed.segments[0].slotEnd == 10 && dubbed.isEdited && !dubbed.isVolumeEdited)
        precondition(dubbed.sourceTrackCount == 1 && dubbed.trackVolumes == [1, 1] && dubbed.addedTrack(at: 1)?.offset == 4 && dubbed.addedTrack(at: 0) == nil)
        dubbed.moveTrack(voiceID, to: 50)
        precondition(abs(dubbed.addedTracks[0].offset - 9.8) < 1e-9 && dubbed.duration == 10)
        dubbed.setTrackVolume(0.5, track: 1)
        precondition(dubbed.trackVolume(1) == 0.5 && dubbed.isVolumeEdited)
        dubbed.removeTrack(voiceID)
        precondition(dubbed.addedTracks.isEmpty && dubbed.trackVolumes == [1] && !dubbed.isEdited)

        // Sound alone runs on for a longer track: the last segment's slot
        // (and what it keeps, if it kept the end) grows with it, and
        // shrinks back as the track moves or goes; a trimmed end holds.
        var music = CaptureViewerVideoEdit(duration: 10, audioTracks: 1, growsWithAddedTracks: true)
        music.cut(at: 4)
        let longID = music.addTrack(url: voice, track: 0, name: "voice", length: 8, at: 6)!
        precondition(music.duration == 14 && music.segments.count == 2 && music.segments[1].slotEnd == 14 && music.segments[1].end == 14)
        precondition(music.segments[0].slot == 0...4 && abs(music.length - 14) < 1e-9 && music.sourceDuration == 10)
        music.moveTrack(longID, to: 1)
        precondition(music.duration == 10 && music.segments[1].slotEnd == 10 && music.segments[1].end == 10)
        music.moveTrack(longID, to: 7)
        music.setEnd(13, of: music.segments[1].id)
        music.moveTrack(longID, to: 8)
        precondition(music.duration == 16 && music.segments[1].slotEnd == 16 && music.segments[1].end == 13)
        music.removeTrack(longID)
        precondition(music.duration == 10 && music.segments[1].slotEnd == 10 && music.segments[1].end == 10)
        // With the end cut away, a segment comes for the new part, and goes
        // again with it.
        music.remove(music.segments[1].id)
        let tailID = music.addTrack(url: voice, track: 0, name: "voice", length: 10, at: 2)!
        precondition(music.duration == 12 && music.segments.count == 2 && music.segments[1].slot == 10...12)
        music.removeTrack(tailID)
        precondition(music.duration == 10 && music.segments.count == 1 && music.segments[0].slot == 0...4)

        // A track laid in shows just where it plays, a piece per segment,
        // with handles only at the sound's edges it reaches; the source's
        // own tracks run the whole timeline.
        var laid = CaptureViewerVideoEdit(duration: 10, audioTracks: 1)
        laid.cut(at: 4)
        laid.setAudioEnd(3, of: laid.segments[0].id)
        laid.addTrack(url: voice, track: 0, name: "voice", length: 4, at: 2)
        let laidPieces = laid.pieces(ofTrack: 1)
        precondition(laidPieces.count == 2 && laidPieces.map(\.segment) == [0, 1])
        precondition(laidPieces[0].from == 2 && laidPieces[0].to == 4 && laidPieces[0].kept == 2...3 && !laidPieces[0].holdsStart && laidPieces[0].holdsEnd)
        precondition(laidPieces[1].from == 4 && laidPieces[1].to == 6 && laidPieces[1].kept == 4...6 && laidPieces[1].holdsStart && !laidPieces[1].holdsEnd)
        let ownPieces = laid.pieces(ofTrack: 0)
        precondition(ownPieces.map(\.from) == [0, 4] && ownPieces.map(\.to) == [4, 10] && ownPieces.allSatisfy { $0.holdsStart && $0.holdsEnd })
        // In a trimmed-off part it shows, but nothing of it is kept.
        precondition(laid.pieces(from: 3.2, to: 3.8) == [CaptureViewerTrackPiece(segment: 0, from: 3.2, to: 3.8, kept: nil, holdsStart: false, holdsEnd: true)])
        let geometry = CaptureViewerTimelineGeometry(width: 103, handleWidth: 0, slots: laid.segments.map(\.slot))
        precondition(geometry.x(for: laidPieces[0].from, in: 0) == 20 && geometry.x(for: laidPieces[1].to, in: 1) == 63)

        // Its ends trim a track laid in: a later start plays its file from
        // further in, its end holding. Neither end runs past the file's
        // sound, before the timeline's start, nor closer than the shortest
        // a segment can be; in a video, the end stops at the video's.
        func roughly(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
        var trimmed = CaptureViewerVideoEdit(duration: 10, audioTracks: 1)
        let clipID = trimmed.addTrack(url: voice, track: 0, name: "voice", length: 5, at: 2)!
        trimmed.trimTrack(clipID, start: 3.5)
        var laidClip = trimmed.addedTracks[0]
        precondition(roughly(laidClip.offset, 3.5) && roughly(laidClip.inset, 1.5) && roughly(laidClip.length, 3.5) && roughly(laidClip.end, 7) && laidClip.available == 5)
        trimmed.trimTrack(clipID, end: 20)
        precondition(roughly(trimmed.addedTracks[0].end, 7))
        trimmed.trimTrack(clipID, end: 3.6)
        precondition(roughly(trimmed.addedTracks[0].length, 0.2) && roughly(trimmed.addedTracks[0].inset, 1.5))
        trimmed.trimTrack(clipID, end: 20)
        trimmed.trimTrack(clipID, start: 6.95)
        precondition(roughly(trimmed.addedTracks[0].offset, 6.8) && roughly(trimmed.addedTracks[0].end, 7))
        trimmed.trimTrack(clipID, start: 0)
        laidClip = trimmed.addedTracks[0]
        precondition(roughly(laidClip.offset, 2) && roughly(laidClip.inset, 0) && roughly(laidClip.length, 5))
        // Moving keeps what's trimmed.
        trimmed.trimTrack(clipID, start: 3)
        trimmed.moveTrack(clipID, to: 0.5)
        laidClip = trimmed.addedTracks[0]
        precondition(roughly(laidClip.offset, 0.5) && roughly(laidClip.inset, 1) && roughly(laidClip.length, 4))
        trimmed.trimTrack(clipID, start: -3)
        laidClip = trimmed.addedTracks[0]
        precondition(laidClip.offset == 0 && roughly(laidClip.inset, 0.5) && roughly(laidClip.length, 4.5))
        trimmed.trimTrack(clipID, start: 1)
        trimmed.moveTrack(clipID, to: 8)
        trimmed.trimTrack(clipID, end: 11)
        laidClip = trimmed.addedTracks[0]
        precondition(roughly(laidClip.offset, 8) && roughly(laidClip.inset, 1.5) && roughly(laidClip.end, 10) && trimmed.duration == 10)
        trimmed.trimTrack(clipID, start: 9.95)
        precondition(roughly(trimmed.addedTracks[0].offset, 9.8) && roughly(trimmed.addedTracks[0].inset, 3.3))
        // Its ends are grabbed from just outside them, or inside a clip
        // with room to keep its middle for moving it; on a sliver, by the
        // nearer end, or the side of its middle.
        let wide = (start: (x: CGFloat(100), width: CGFloat(60)), end: (x: CGFloat(160), width: CGFloat(60)))
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 93, start: wide.start, end: wide.end, reach: 8) == true)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 107, start: wide.start, end: wide.end, reach: 8) == true)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 130, start: wide.start, end: wide.end, reach: 8) == nil)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 167, start: wide.start, end: wide.end, reach: 8) == false)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 91, start: wide.start, end: wide.end, reach: 8) == nil)
        let sliver = (start: (x: CGFloat(100), width: CGFloat(3)), end: (x: CGFloat(103), width: CGFloat(3)))
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 94, start: sliver.start, end: sliver.end, reach: 8) == true)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 100.8, start: sliver.start, end: sliver.end, reach: 8) == true)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 101.5, start: sliver.start, end: sliver.end, reach: 8) == nil)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 102.2, start: sliver.start, end: sliver.end, reach: 8) == false)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 110, start: sliver.start, end: sliver.end, reach: 8) == false)
        let point = (x: CGFloat(100), width: CGFloat(0))
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 99.5, start: point, end: point, reach: 8) == true)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 100, start: point, end: point, reach: 8) == false)
        // An end that doesn't show can't be grabbed.
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 99, start: nil, end: sliver.end, reach: 8) == nil)
        precondition(CaptureViewerTimelineGeometry.trackEdge(at: 104, start: nil, end: sliver.end, reach: 8) == false)

        // Sound alone runs as long as its longest track, trimmed or not.
        var song = CaptureViewerVideoEdit(duration: 10, audioTracks: 1, growsWithAddedTracks: true)
        let songID = song.addTrack(url: voice, track: 0, name: "voice", length: 8, at: 6)!
        song.trimTrack(songID, end: 12)
        precondition(roughly(song.duration, 12) && roughly(song.segments[0].end, 12))
        song.trimTrack(songID, end: 30)
        precondition(roughly(song.duration, 14))
        song.trimTrack(songID, start: 9)
        precondition(roughly(song.duration, 14) && roughly(song.addedTracks[0].inset, 3) && roughly(song.addedTracks[0].length, 5))
        song.moveTrack(songID, to: 2)
        precondition(roughly(song.duration, 10) && roughly(song.addedTracks[0].end, 7) && roughly(song.addedTracks[0].inset, 3))

        // Sound dragged in is held by its middle, or nearer its start near
        // the timeline's; it starts anywhere a track can (a video's last
        // moment at the latest), and sound alone can run on past the end.
        precondition(CaptureViewerVideoEdit.dropGrabOffset(length: 4, pointerAt: 5) == 2)
        precondition(CaptureViewerVideoEdit.dropGrabOffset(length: 30, pointerAt: 3) == 3)
        precondition(laid.dropStart(pointerAt: 5, grabOffset: 2) == 3 && laid.dropStart(pointerAt: 1, grabOffset: 2) == 0)
        precondition(abs(laid.dropStart(pointerAt: 10, grabOffset: 0) - 9.8) < 1e-9)
        precondition(laid.pieces(from: 9, to: 13).last?.to == 10)

        print("Capture viewer layout tests passed")
    }
}
