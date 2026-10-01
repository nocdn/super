//
//  CaptureViewerWindowController.swift
//  snap
//
//  Opens a clicked corner preview in a regular macOS window. The thumbnail
//  flies to the middle of the screen while the window grows around it, using
//  the same curve and duration as the capture-to-corner transition. Once the
//  motion has settled below half a point, the real window takes over and the
//  transition overlay fades away on top of it.
//

import AppKit
import AVFoundation
import AVKit
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

enum CaptureViewerMedia {
    /// `fileURL` is set once the capture has been saved to disk.
    case image(CGImage, title: String, fileURL: URL?)
    case video(URL, firstFrame: CGImage)
    case animatedImage(URL, firstFrame: CGImage)

    var posterImage: CGImage {
        switch self {
        case .image(let image, _, _): return image
        case .video(_, let firstFrame): return firstFrame
        case .animatedImage(_, let firstFrame): return firstFrame
        }
    }

    var title: String {
        switch self {
        case .image(_, let title, _): return title
        case .video(let url, _), .animatedImage(let url, _):
            return url.deletingPathExtension().lastPathComponent
        }
    }

    var fileURL: URL? {
        switch self {
        case .image(_, _, let url): return url
        case .video(let url, _), .animatedImage(let url, _): return url
        }
    }

    /// A photo or video on disk, or `nil` if it can't be shown.
    init?(file url: URL) async {
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .movie) == true || type?.conforms(to: .audiovisualContent) == true {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            guard let firstFrame = try? await generator.image(at: .zero).image else { return nil }
            self = .video(url, firstFrame: firstFrame)
            return
        }
        // Full size, turned the way the photo is meant to be seen.
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(width, height),
              ] as CFDictionary) else { return nil }
        self = .image(image, title: url.deletingPathExtension().lastPathComponent, fileURL: url)
    }

    var pixelSize: CGSize {
        CGSize(width: posterImage.width, height: posterImage.height)
    }

    var isVideo: Bool {
        if case .video = self { return true }
        return false
    }

    /// The bottom row: markup tools for images, video tools for videos
    /// (Volume only when there is sound).
    func tools(hasAudio: Bool) -> [CaptureViewerTool] {
        guard isVideo else { return CaptureViewerTool.photoTools }
        return CaptureViewerTool.videoTools.filter { $0 != .volume || hasAudio }
    }

    /// Whether a video has a sound track. Asked as the viewer opens, before
    /// its tool keys are laid out; a local file answers in moments.
    var hasAudio: Bool {
        guard case .video(let url, _) = self else { return false }
        let answer = CaptureViewerAudioCheck()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            answer.value = (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty == false) ?? false
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
        return answer.value
    }

    var byteCount: Int64? {
        guard let fileURL,
              let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            return nil
        }
        return Int64(size)
    }

    /// GIF length from its frame delays; videos load theirs asynchronously.
    var animatedImageDuration: TimeInterval? {
        guard case .animatedImage(let url, _) = self,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return (0..<CGImageSourceGetCount(source)).reduce(0.0) { total, index in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
                    as? [CFString: Any],
                  let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] else {
                return total
            }
            let delay = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)
                ?? (gif[kCGImagePropertyGIFDelayTime] as? NSNumber)
            return total + (delay?.doubleValue ?? 0)
        }
    }
}

@MainActor
final class CaptureViewerWindowController: NSObject, NSWindowDelegate {
    private static var openControllers: [CaptureViewerWindowController] = []

    /// Presents `media` in a new viewer window, animating it out of the
    /// thumbnail at `sourceFrame` (global coordinates). `hideSource` runs once
    /// the transition overlay covers the thumbnail.
    static func open(
        _ media: CaptureViewerMedia,
        from sourceFrame: CGRect,
        sourceCornerRadius: CGFloat,
        sourceTintOpacity: Float,
        on screen: NSScreen,
        hideSource: @escaping () -> Void
    ) {
        let controller = CaptureViewerWindowController(media: media, screen: screen)
        openControllers.append(controller)
        controller.present(
            from: sourceFrame,
            sourceCornerRadius: sourceCornerRadius,
            sourceTintOpacity: sourceTintOpacity,
            hideSource: hideSource
        )
    }

    /// Opens a photo or video file (from Finder's Markup item) in a plain
    /// window, as other apps open documents; one already open comes forward.
    static func open(file url: URL) async {
        let url = url.standardizedFileURL
        if let open = openControllers.first(where: { $0.currentFileURL?.standardizedFileURL == url || ($0.currentFileURL == nil && $0.media.fileURL?.standardizedFileURL == url) }) {
            open.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let media = await CaptureViewerMedia(file: url) else {
            SnapLog.error(.capture, "markup: couldn't open \(url.lastPathComponent)")
            NSSound.beep()
            return
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let controller = CaptureViewerWindowController(media: media, screen: screen)
        openControllers.append(controller)
        controller.presentPlainly()
    }

    private let media: CaptureViewerMedia
    private let tools: [CaptureViewerTool]
    private let screen: NSScreen
    private let window: CaptureViewerWindow
    private let viewerView: CaptureViewerContentView
    private let layout: CaptureViewerLayout
    private var transitionWindow: CaptureViewerTransitionWindow?
    private var pendingHideSource: (() -> Void)?
    private var focusRestoration: ApplicationFocusRestoration?
    private var activationObserver: NSObjectProtocol?
    private var handoffLink: CADisplayLink?
    private var handoffStart: CFTimeInterval = 0
    private var handoffDuration: CFTimeInterval = 0
    /// The applied crop and the media's length, for the top bar's details.
    private var cropRect = CaptureViewerCropGeometry.full
    private var duration: TimeInterval?
    /// Where the file is now: a rename or a saved trim can move it (to
    /// Downloads, when it wasn't saved yet).
    private var currentFileURL: URL?
    /// Keeps a clipboard that holds a capture's file pointing at it once
    /// the viewer renames it.
    static var onFileMoved: ((_ from: URL, _ to: URL) -> Void)?

    private init(media: CaptureViewerMedia, screen: NSScreen) {
        self.media = media
        self.screen = screen
        let hasAudio = media.hasAudio
        tools = media.tools(hasAudio: hasAudio)

        let window = CaptureViewerWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // An empty unified toolbar gives the native tall top bar, with the
        // traffic lights centred vertically and inset like other macOS apps.
        // Icon-only keeps AppKit from reserving a label row, so the bar
        // height is final before the window is first shown.
        let toolbar = NSToolbar(identifier: "CaptureViewerToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.allowsDisplayModeCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        let scale = max(1, screen.backingScaleFactor)
        let poster = media.posterImage
        let layout = CaptureViewerLayout(
            windowCornerRadius: window.systemCornerRadius,
            titlebarHeight: max(0, window.frame.height - window.contentLayoutRect.height),
            naturalMediaSize: CGSize(
                width: CGFloat(poster.width) / scale,
                height: CGFloat(poster.height) / scale
            ),
            timelineHeight: media.isVideo
                ? (hasAudio ? CaptureViewerLayout.timelineRowHeightWithAudio : CaptureViewerLayout.timelineRowHeight)
                : 0,
            // A video's rows swap, so the window fits the longest.
            toolCount: media.isVideo ? CaptureViewerTool.mostTools : tools.count
        )
        self.window = window
        self.layout = layout
        viewerView = CaptureViewerContentView(media: media, layout: layout, tools: tools, hasAudio: hasAudio, scale: scale)
        super.init()

        window.title = media.title
        window.titlebarSeparatorStyle = .none
        // Only the top bar moves the window; the media and bottom bar keep
        // their clicks and drags for zooming, panning and the tools.
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.minSize = layout.minimumWindowSize
        window.delegate = self
        window.onToolShortcut = { [weak viewerView] event in
            viewerView?.handleToolShortcut(event) ?? false
        }
        window.onSpace = { [weak viewerView] isDown in
            viewerView?.setPanOverride(isDown) ?? false
        }
        viewerView.onVideoChange = { [weak self] url, length in
            guard let self else { return }
            self.currentFileURL = url
            self.showInfo(duration: length)
        }
        viewerView.onFileChange = { [weak self] url in
            guard let self else { return }
            self.currentFileURL = url
            self.showInfo(duration: self.duration)
        }
        window.onSave = { [weak viewerView] in viewerView?.save() ?? false }
        viewerView.onCropChange = { [weak self] rect in
            guard let self else { return }
            self.cropRect = rect
            self.showInfo(duration: self.duration)
        }
        window.onEscape = { [weak viewerView, weak window] in
            guard viewerView?.clearToolSelection() != true else { return }
            window?.performClose(nil)
        }
        window.contentView = viewerView
        window.initialFirstResponder = viewerView.preferredFirstResponder
        if let zoomButton = window.standardWindowButton(.zoomButton) {
            viewerView.setTitlebarLeadingInset(
                zoomButton.convert(zoomButton.bounds, to: nil).maxX
            )
        }
        showInfo(duration: media.animatedImageDuration)
        if case .video(let url, _) = media {
            Task { @MainActor [weak self] in
                guard let duration = try? await AVURLAsset(url: url).load(.duration) else { return }
                self?.showInfo(duration: CMTimeGetSeconds(duration))
            }
        }

        let visibleFrame = screen.visibleFrame
        let size = layout.initialWindowSize(fitting: visibleFrame.size)
        window.setFrame(
            CGRect(
                x: (visibleFrame.midX - size.width / 2).rounded(),
                y: (visibleFrame.midY - size.height / 2).rounded(),
                width: size.width,
                height: size.height
            ),
            display: false
        )
    }

    // MARK: - Presentation

    /// No flight from a thumbnail: the window just opens, centred.
    private func presentPlainly() {
        focusRestoration = ApplicationFocusRestoration.capture()
        viewerView.layoutSubtreeIfNeeded()
        window.animationBehavior = .documentWindow
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        finishPresentation()
    }

    private func present(
        from sourceFrame: CGRect,
        sourceCornerRadius: CGFloat,
        sourceTintOpacity: Float,
        hideSource: @escaping () -> Void
    ) {
        pendingHideSource = hideSource
        focusRestoration = ApplicationFocusRestoration.capture()

        // The real window is ordered in up front, fully rendered but
        // invisible. The flight overlay sits directly beneath it, so landing
        // is a plain crossfade of the real window over an identical copy.
        window.animationBehavior = .none
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        viewerView.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let windowFrame = window.frame
        let mediaFrame = layout.mediaFrame(inWindowOfSize: windowFrame.size)
            .offsetBy(dx: windowFrame.minX, dy: windowFrame.minY)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            runPendingHideSource()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = ScreenshotFeedbackStyle.fadeDuration
                window.animator().alphaValue = 1
            }
            finishPresentation()
            return
        }

        let appearance = window.effectiveAppearance
        let windowShadow = CaptureViewerStyle.windowShadow(for: appearance)
        let start = CaptureViewerTransitionGeometry(
            backdropFrame: sourceFrame,
            backdropCornerRadius: sourceCornerRadius,
            mediaFrame: sourceFrame,
            mediaCornerRadius: sourceCornerRadius,
            backdropOpacity: 0,
            tintOpacity: sourceTintOpacity,
            shadow: MotionSettings.shared.hidesPreviewShadows
                ? CaptureViewerShadow(opacity: 0, radius: 0, offset: .zero)
                : CaptureViewerShadow(
                    opacity: ScreenshotFeedbackStyle.shadowOpacity,
                    radius: ScreenshotFeedbackStyle.shadowRadius,
                    offset: ScreenshotFeedbackStyle.shadowOffset
                )
        )
        let end = CaptureViewerTransitionGeometry(
            backdropFrame: windowFrame,
            backdropCornerRadius: layout.windowCornerRadius,
            mediaFrame: mediaFrame,
            mediaCornerRadius: layout.mediaCornerRadius(forMediaSize: mediaFrame.size),
            backdropOpacity: 1,
            tintOpacity: 0,
            shadow: windowShadow
        )
        let transitionWindow = CaptureViewerTransitionWindow(
            screen: screen,
            image: media.posterImage,
            layout: layout,
            tools: tools,
            timeline: viewerView.timelineSnapshot(),
            appearance: appearance,
            geometry: start
        )
        self.transitionWindow = transitionWindow
        refreshTransitionTrafficLights()
        transitionWindow.order(.below, relativeTo: window.windowNumber)
        CATransaction.flush()

        // Snap may still be activating; redraw the copied traffic lights once
        // the window shows them in their active colours.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTransitionTrafficLights() }
        }

        // Let the window server show the overlay before the thumbnail goes,
        // so there is never a frame with neither on screen.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + ScreenshotFeedbackStyle.flashLeadInDuration
        ) { [weak self, weak transitionWindow] in
            guard let self,
                  let transitionWindow,
                  self.transitionWindow === transitionWindow else { return }
            self.runPendingHideSource()
            self.refreshTransitionTrafficLights()
            let duration = ScreenshotFeedbackStyle.animationDuration
            transitionWindow.animate(
                from: start,
                to: end,
                duration: duration,
                timing: ScreenshotFeedbackStyle.animationTimingFunction()
            )
            let handoffDelay = Self.handoffDelay(from: start, to: end, duration: duration)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + handoffDelay
            ) { [weak self, weak transitionWindow] in
                guard let self,
                      let transitionWindow,
                      self.transitionWindow === transitionWindow else { return }
                self.handOff(from: transitionWindow)
            }
        }
    }

    /// Crossfades the real window in over the overlay. Only the shadows need
    /// care: the overlay's fades out as the window's own fades in, driven by
    /// one display-link clock so the two never stack into a darker shadow.
    private func handOff(from transitionWindow: CaptureViewerTransitionWindow) {
        removeActivationObserver()
        finishPresentation()
        handoffStart = CACurrentMediaTime()
        handoffDuration = ScreenshotFeedbackStyle.fadeDuration
        guard handoffDuration > 0, let view = transitionWindow.contentView else {
            completeHandoff()
            return
        }
        let link = view.displayLink(target: self, selector: #selector(handoffDisplayLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        handoffLink = link
    }

    @objc private func handoffDisplayLinkDidFire(_ link: CADisplayLink) {
        let progress = min(1, max(0, (link.targetTimestamp - handoffStart) / handoffDuration))
        let windowAlpha = CGFloat(progress)
        window.alphaValue = windowAlpha
        transitionWindow?.setShadowWeight(
            Self.overlayShadowWeight(
                forWindowAlpha: windowAlpha,
                peakDarkness: CaptureViewerStyle.windowShadowPeakDarkness(
                    for: window.effectiveAppearance
                )
            )
        )
        if progress >= 1 {
            completeHandoff()
        }
    }

    private func completeHandoff() {
        handoffLink?.invalidate()
        handoffLink = nil
        window.alphaValue = 1
        transitionWindow?.orderOut(nil)
        transitionWindow = nil
    }

    /// Shadows darken multiplicatively, so fading one out linearly while the
    /// other fades in would dip in the middle. Solve for the overlay weight
    /// that keeps the combined darkness at the shadow's peak constant.
    private static func overlayShadowWeight(
        forWindowAlpha alpha: CGFloat,
        peakDarkness darkness: CGFloat
    ) -> Float {
        guard darkness > 0 else { return Float(1 - alpha) }
        let weight = (1 - (1 - darkness) / (1 - alpha * darkness)) / darkness
        return Float(min(1, max(0, weight)))
    }

    private func finishPresentation() {
        window.ignoresMouseEvents = false
        window.animationBehavior = .default
        viewerView.didPresent()
    }

    private func showInfo(duration: TimeInterval?) {
        self.duration = duration
        let pixelSize = CGSize(
            width: (media.pixelSize.width * cropRect.width).rounded(),
            height: (media.pixelSize.height * cropRect.height).rounded()
        )
        let fileURL = currentFileURL ?? media.fileURL
        let title = currentFileURL?.deletingPathExtension().lastPathComponent ?? media.title
        window.title = title
        viewerView.setInfo(
            title: title,
            details: CaptureViewerInfo.details(
                pixelSize: pixelSize,
                duration: duration,
                format: fileURL?.pathExtension,
                byteCount: currentFileURL.flatMap { url in
                    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                } ?? media.byteCount
            )
        )
        refreshTransitionTrafficLights()
    }

    private func runPendingHideSource() {
        let hideSource = pendingHideSource
        pendingHideSource = nil
        hideSource?()
    }

    private func removeActivationObserver() {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        activationObserver = nil
    }

    /// Copies the real traffic lights, as currently drawn, into the overlay
    /// so they can fly in with the window's top-left corner.
    private func refreshTransitionTrafficLights() {
        guard let transitionWindow else { return }
        let windowHeight = window.frame.height
        var lights: [CaptureViewerTrafficLight] = [
            NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton,
        ].compactMap { type in
            guard let button = window.standardWindowButton(type),
                  let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds) else {
                return nil
            }
            button.cacheDisplay(in: button.bounds, to: rep)
            guard let image = rep.cgImage else { return nil }
            let frame = button.convert(button.bounds, to: nil)
            return CaptureViewerTrafficLight(
                image: image,
                frameFromTopLeft: CGRect(
                    x: frame.minX,
                    y: windowHeight - frame.maxY,
                    width: frame.width,
                    height: frame.height
                )
            )
        }
        viewerView.layoutSubtreeIfNeeded()
        let info = viewerView.titlebarSnapshots()
        lights += info.leading.map { item in
            CaptureViewerTrafficLight(
                image: item.image,
                frameFromTopLeft: CGRect(
                    x: item.frame.minX,
                    y: windowHeight - item.frame.maxY,
                    width: item.frame.width,
                    height: item.frame.height
                )
            )
        }
        let windowWidth = window.frame.width
        let trailing = info.trailing.map { item in
            CaptureViewerTrafficLight(
                image: item.image,
                frameFromTopLeft: CGRect(
                    x: item.frame.minX - windowWidth,
                    y: windowHeight - item.frame.maxY,
                    width: item.frame.width,
                    height: item.frame.height
                )
            )
        }
        transitionWindow.setTopBarItems(leading: lights, trailing: trailing)
    }

    /// Time at which every edge of the flight is within half a point of its
    /// destination, so swapping in the real window is invisible.
    private static func handoffDelay(
        from start: CaptureViewerTransitionGeometry,
        to end: CaptureViewerTransitionGeometry,
        duration: CFTimeInterval
    ) -> CFTimeInterval {
        func edgeDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
            max(
                abs(a.minX - b.minX),
                abs(a.maxX - b.maxX),
                abs(a.minY - b.minY),
                abs(a.maxY - b.maxY)
            )
        }
        let distance = max(
            edgeDistance(start.backdropFrame, end.backdropFrame),
            edgeDistance(start.mediaFrame, end.mediaFrame)
        )
        let tolerance: CGFloat = 0.5
        guard distance > tolerance else { return 0 }
        let curve = ScreenshotFeedbackStyle.animationCurve
        let steps = 240
        for step in 1...steps {
            let progress = CGFloat(step) / CGFloat(steps)
            if (1 - curve.transform(progress)) * distance <= tolerance {
                return duration * CFTimeInterval(progress)
            }
        }
        return duration
    }

    // MARK: - NSWindowDelegate

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !sender.styleMask.contains(.fullScreen) else { return frameSize }
        return viewerView.viewerLayout.constrainedWindowSize(from: sender.frame.size, proposed: frameSize)
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        let size = viewerView.viewerLayout.initialWindowSize(fitting: newFrame.size)
        let current = window.frame
        let origin = CGPoint(
            x: min(max(current.midX - size.width / 2, newFrame.minX), newFrame.maxX - size.width),
            y: min(max(current.midY - size.height / 2, newFrame.minY), newFrame.maxY - size.height)
        )
        return CGRect(origin: origin, size: size).integral
    }

    func windowDidBecomeKey(_ notification: Notification) {
        HotkeyManager.shared.setCaptureViewerKey(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        HotkeyManager.shared.setCaptureViewerKey(false)
        _ = viewerView.setPanOverride(false)
    }

    func windowWillClose(_ notification: Notification) {
        HotkeyManager.shared.setCaptureViewerKey(false)
        runPendingHideSource()
        removeActivationObserver()
        handoffLink?.invalidate()
        handoffLink = nil
        transitionWindow?.orderOut(nil)
        transitionWindow = nil
        viewerView.stopPlayback()
        window.delegate = nil

        // Release after AppKit finishes closing, then hand focus back to the
        // previously active app once the last viewer is gone.
        let focusRestoration = focusRestoration
        self.focusRestoration = nil
        DispatchQueue.main.async { [self] in
            Self.openControllers.removeAll { $0 === self }
            guard Self.openControllers.isEmpty else { return }
            focusRestoration?.restore()
        }
    }
}

/// The answer to an audio check, filled in by a background task while the
/// asking thread waits for it.
private nonisolated final class CaptureViewerAudioCheck: @unchecked Sendable {
    var value = false
}

// MARK: - Window

@MainActor
private final class CaptureViewerWindow: NSWindow {
    /// The system's own corner radius for this window style, so the media's
    /// inner radius can be derived from what macOS actually draws.
    var systemCornerRadius: CGFloat {
        let key = "_cornerRadius"
        if responds(to: NSSelectorFromString(key)),
           let value = value(forKey: key) as? NSNumber,
           value.doubleValue > 0 {
            return CGFloat(value.doubleValue)
        }
        return 16
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// Tool shortcuts are plain letters, so they are caught here before any
    /// view (such as the video player) can claim them.
    var onToolShortcut: ((NSEvent) -> Bool)?
    /// Escape deselects, then clears the chosen tool, then closes the window.
    var onEscape: (() -> Void)?
    /// Space held or released; returns whether it was used.
    var onSpace: ((Bool) -> Bool)?
    /// ⌘S; returns whether there was anything to save.
    var onSave: (() -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !(firstResponder is NSTextView) {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 53, modifiers.isEmpty, let onEscape {
                if !event.isARepeat { onEscape() }
                return
            }
            if event.keyCode == 49, modifiers.isEmpty, onSpace?(true) == true {
                return
            }
            if onToolShortcut?(event) == true { return }
        }
        if event.type == .keyUp, event.keyCode == 49, onSpace?(false) == true {
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // While typing, the text editor handles its own editing shortcuts.
        if let editor = firstResponder as? NSTextView,
           ["x", "c", "v", "a", "z"].contains(event.charactersIgnoringModifiers?.lowercased() ?? ""),
           editor.performKeyEquivalent(with: event) {
            return true
        }
        // Snap has no Edit menu, so undo and redo for markup live here.
        if event.charactersIgnoringModifiers?.lowercased() == "z",
           let undoManager,
           modifiers.subtracting([.capsLock, .numericPad, .function]) == .command
            || modifiers.subtracting([.capsLock, .numericPad, .function]) == [.command, .shift] {
            if modifiers.contains(.shift) {
                if undoManager.canRedo { undoManager.redo() }
            } else if undoManager.canUndo {
                undoManager.undo()
            }
            return true
        }
        if modifiers == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                performClose(nil)
                return true
            case "m":
                performMiniaturize(nil)
                return true
            case "s":
                if onSave?() == true { return true }
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Content

@MainActor
private final class CaptureViewerContentView: NSView {
    /// Follows the crop: the window keeps the shape of what it shows.
    private(set) var viewerLayout: CaptureViewerLayout
    private let fullMediaSize: CGSize
    /// Clips the media to the rounded well, and to the crop for media that
    /// can't show part of itself (animated images).
    private let mediaClipView = NSView()
    private let mediaView: NSView
    private let cropView = CaptureViewerCropView()
    /// The applied crop, what it was when the Crop tool opened, and the part
    /// of the image the well shows right now (all of it while cropping).
    private var appliedCrop = CaptureViewerCropGeometry.full
    private var cropAtToolStart = CaptureViewerCropGeometry.full
    private var shownRect = CaptureViewerCropGeometry.full
    private var cropAspect = CaptureViewerCropAspect.free
    /// Owns the undo steps made while cropping (each drag, aspect and
    /// Reset), so they can all go once the crop is applied or abandoned.
    private let cropStepUndoTarget = NSObject()
    private var shownRectTransition: (
        link: CADisplayLink,
        startTime: CFTimeInterval?,
        fromRect: CGRect,
        toRect: CGRect,
        fromFrame: CGRect?,
        toFrame: CGRect?
    )?
    /// Options asked for while the window animates to a new size, shown
    /// once it lands (a popover opening mid-resize holds the window back).
    private var deferredOptionsTool: CaptureViewerTool?
    var onCropChange: ((CGRect) -> Void)?
    /// Videos get a timeline in place of the tools. Every capture gets a
    /// Save button in the top bar, for a new name typed into the title and
    /// (for videos) the edits.
    private let videoEditor: CaptureViewerVideoEditor?
    private let timelineView: CaptureViewerTimelineView?
    private let saveButton: CaptureViewerOptionTile
    private var saveState = SaveState.idle
    private var saveStateReset: DispatchWorkItem?
    /// The capture's file, if it has one yet, and the image to save when
    /// it doesn't (a screenshot that was never saved).
    private var fileURL: URL?
    private let unsavedImage: CGImage?
    /// The file shown and the length to show for it (the kept range while
    /// trimming), for the top bar.
    var onVideoChange: ((URL, TimeInterval) -> Void)?
    /// The capture was renamed, or saved somewhere for the first time.
    var onFileChange: ((URL) -> Void)?
    /// A video's own row of keys, and whether the markup tools have taken
    /// its place.
    private let videoRowTools: [CaptureViewerTool]
    private var isMarkingUp = false
    /// The timeline's height without markup, the markup lane's rows, and
    /// each markup's row (kept while a bar is dragged).
    private var baseTimelineHeight: CGFloat
    private var markupLaneRows = 0
    private var markupRowAssignment: [Int] = []
    private var timelineHeightTransition: (
        link: CADisplayLink,
        startTime: CFTimeInterval?,
        fromHeight: CGFloat,
        toHeight: CGFloat,
        fromFrame: CGRect?,
        toFrame: CGRect?
    )?

    private enum SaveState {
        case idle, saving, saved

        var title: String {
            switch self {
            case .idle: return "Save"
            case .saving: return "Saving…"
            case .saved: return "Saved"
            }
        }
    }
    private let toolbarView: CaptureViewerToolbarView
    private let titlebarDragView = CaptureViewerTitlebarDragView()
    private let annotationView: CaptureViewerAnnotationView
    /// On a video, the markup tools' popovers also fade what's selected.
    private lazy var markupFades: CaptureViewerMarkupFadeControl? = videoEditor == nil ? nil : CaptureViewerMarkupFadeControl(
        current: { [weak self] in self?.annotationView.selectionFades },
        set: { [weak self] fadeIn, on in self?.annotationView.setFade(fadeIn: fadeIn, on: on) }
    )
    private lazy var toolOptions: [CaptureViewerTool: CaptureViewerOptionsController] = [
        .draw: .draw(fades: markupFades),
        .arrow: .arrow(fades: markupFades),
        .shape: .shape(fades: markupFades),
        .text: .text(fades: markupFades),
        .highlight: .highlight(fades: markupFades),
        .crop: .crop(
            aspect: { [weak self] in self?.cropAspect ?? .free },
            setAspect: { [weak self] in self?.setCropAspect($0) },
            canUseLast: { [weak self] in
                guard let self, let last = CaptureViewerLastCrop.load() else { return false }
                return self.cropView.cropRect != last.rect
            },
            useLast: { [weak self] in self?.useLastCrop() },
            canReset: { [weak self] in self?.cropView.cropRect != CaptureViewerCropGeometry.full },
            reset: { [weak self] in self?.resetCrop() },
            done: { [weak self] in self?.toolbarView.selectTool(.select) }
        ),
        .volume: .volume(
            target: { [weak self] in self?.speedTargetTitle ?? "Whole Video" },
            current: { [weak self] in self?.volumeTarget ?? 1 },
            select: { [weak self] volume in self?.setVolume(volume) },
            fades: { [weak self] in self?.fadeTarget },
            setFade: { [weak self] fadeIn, on in self?.setFade(fadeIn: fadeIn, on: on) }
        ),
        .speed: .speed(
            target: { [weak self] in self?.speedTargetTitle ?? "Whole Video" },
            current: { [weak self] in self?.speedTarget.speed ?? 1 },
            select: { [weak self] speed in self?.setSpeed(speed) },
            ramps: { [weak self] in self?.speedTarget.keyframe?.ramps },
            setRamps: { [weak self] ramps in self?.setRamps(ramps) }
        ),
    ]
    private let player: AVPlayer?
    private let playerCoverView: NSImageView?
    private var playerStatusObservation: NSKeyValueObservation?

    var preferredFirstResponder: NSView { mediaView }

    init(media: CaptureViewerMedia, layout: CaptureViewerLayout, tools: [CaptureViewerTool], hasAudio: Bool, scale: CGFloat) {
        self.viewerLayout = layout
        videoRowTools = tools
        baseTimelineHeight = layout.timelineHeight
        fullMediaSize = layout.naturalMediaSize
        toolbarView = CaptureViewerToolbarView(layout: layout, tools: tools, scale: scale)
        annotationView = CaptureViewerAnnotationView(naturalMediaSize: layout.naturalMediaSize)
        switch media {
        case .image(let image, _, _):
            mediaView = CaptureViewerImageView(image: image)
            player = nil
            playerCoverView = nil

        case .animatedImage(let url, let firstFrame):
            let imageView = CaptureViewerAnimatedImageView()
            imageView.image = NSImage(contentsOf: url)
                ?? NSImage(cgImage: firstFrame, size: .zero)
            imageView.imageScaling = .scaleAxesIndependently
            imageView.animates = true
            imageView.isEditable = false
            mediaView = imageView
            player = nil
            playerCoverView = nil

        case .video(let url, let firstFrame):
            let player = AVPlayer(url: url)
            let playerView = AVPlayerView()
            playerView.player = player
            // The timeline below is the controls.
            playerView.controlsStyle = .none
            playerView.showsFullScreenToggleButton = false
            playerView.videoGravity = .resize
            // The first frame covers the player until it is actually playing,
            // so the handoff never flashes the player's empty black surface.
            let coverView = NSImageView(image: NSImage(cgImage: firstFrame, size: .zero))
            coverView.imageScaling = .scaleAxesIndependently
            coverView.autoresizingMask = [.width, .height]
            if let overlay = playerView.contentOverlayView {
                coverView.frame = overlay.bounds
                overlay.addSubview(coverView)
            }
            mediaView = playerView
            self.player = player
            playerCoverView = coverView
        }
        if case .video(let url, _) = media, let player {
            videoEditor = CaptureViewerVideoEditor(player: player, url: url)
            timelineView = CaptureViewerTimelineView(layout: layout, hasAudio: hasAudio, posterFrame: media.posterImage)
        } else {
            videoEditor = nil
            timelineView = nil
        }
        saveButton = CaptureViewerOptionTile(
            accessibilityLabel: SaveState.idle.title,
            cornerRadius: .greatestFiniteMagnitude,
            makeGlyph: Self.saveGlyph(for: .idle)
        )
        fileURL = media.fileURL
        if case .image(let image, _, nil) = media {
            unsavedImage = image
        } else {
            unsavedImage = nil
        }
        super.init(frame: .zero)

        mediaView.wantsLayer = true
        mediaView.layer?.masksToBounds = true
        mediaClipView.wantsLayer = true
        mediaClipView.layer?.masksToBounds = true
        mediaClipView.layer?.borderWidth = 1
        mediaClipView.addSubview(mediaView)
        addSubview(mediaClipView)
        addSubview(annotationView)
        cropView.isHidden = true
        cropView.alphaValue = 0
        addSubview(cropView)
        addSubview(toolbarView)
        if let timelineView {
            addSubview(timelineView)
        }
        addSubview(titlebarDragView)
        updateMediaBorderColor()
        observePlayback()
        configureSaving()
        configureVideoEditing()

        annotationView.gestureTarget = mediaView
        annotationView.contentFrameProvider = { [weak self] in self?.imageFrame ?? .zero }
        (mediaView as? CaptureViewerImageView)?.onImageFrameChange = { [weak self] in
            self?.annotationView.contentFrameDidChange()
            self?.cropView.imageFrameDidChange()
        }
        cropView.gestureTarget = mediaView
        cropView.mediaSize = fullMediaSize
        cropView.imageFrameProvider = { [weak self] in self?.imageFrame ?? .zero }
        cropView.onChange = { [weak self] _ in self?.toolOptions[.crop]?.refresh() }
        cropView.onEdit = { [weak self] before in
            guard let self else { return }
            self.registerCropStep(restoring: before, aspect: self.cropAspect, actionName: "Crop")
        }
        cropView.onCommit = { [weak self] in self?.toolbarView.selectTool(.select) }
        annotationView.onSelectionChange = { [weak self] tools in
            self?.selectionFocusDidChange(tools)
        }
        // Videos have no markup tools, just the timeline.
        annotationView.activeTool = videoEditor == nil ? toolbarView.selectedTool : nil
        annotationView.picksUpWithoutTool = videoEditor != nil
        annotationView.onRequestTool = { [weak self] tool in
            guard let self else { return }
            // On a video showing its own keys, the markup tools come up first.
            if self.videoEditor != nil, !self.isMarkingUp {
                self.setMarkingUp(true)
            }
            self.toolbarView.selectTool(tool)
        }
        annotationView.onRequestSelectTool = { [weak toolbarView] in
            toolbarView?.selectTool(.select)
        }
        annotationView.onRequestOptions = { [weak self] tool in
            // Markup on a video, right-clicked: its tools come up to restyle it.
            if self?.videoEditor != nil, self?.isMarkingUp == false {
                self?.setMarkingUp(true)
            }
            self?.showOptions(for: tool)
        }
        annotationView.onDismissOptions = { [weak toolbarView] in
            toolbarView?.closeOptions()
        }
        toolbarView.toolsWithOptions = videoEditor == nil ? [.crop, .draw, .arrow, .shape, .text, .highlight] : [.speed, .volume]
        toolbarView.onSelectionChange = { [weak self] tool in
            self?.toolSelectionDidChange(tool)
        }
    }

    // MARK: Video

    private func configureSaving() {
        saveButton.setSelected(true, animated: false)
        saveButton.onPress = { [weak self] in self?.save() }
        sizeSaveButton()
        titlebarDragView.accessoryView = saveButton
        titlebarDragView.focusAfterEditing = mediaView
        titlebarDragView.onTitleEdit = { [weak self] in self?.updateSaveButton() }
        updateSaveButton()
    }

    private func configureVideoEditing() {
        guard let videoEditor, let timelineView else { return }
        videoEditor.onLoad = { [weak self] _, edit in
            guard let self else { return }
            // A new file (on open, or once saved): earlier edits no longer apply.
            self.undoManager?.removeAllActions(withTarget: self)
            self.showVideoEdit(edit)
            self.annotationView.setCurrentTime(self.videoEditor?.currentTime ?? 0)
        }
        videoEditor.onTimeChange = { [weak timelineView, weak annotationView] time in
            timelineView?.setPlayhead(time)
            annotationView?.setCurrentTime(time)
        }
        annotationView.newMarkupTiming = { [weak self] in self?.newMarkupTiming() }
        // Drawing pauses the video, so markup lands on the frame it's drawn on.
        annotationView.onWillEdit = { [weak videoEditor] in videoEditor?.pause() }
        annotationView.onMarkupChange = { [weak self] in self?.markupDidChange() }
        timelineView.onMarkupSelect = { [weak self] index in
            guard let self else { return }
            guard let index else {
                self.annotationView.clearSelection()
                return
            }
            self.setMarkingUp(true)
            self.annotationView.selectMarkup(index)
        }
        timelineView.onMarkupTimingChange = { [weak self] index, timing in
            self?.annotationView.setTiming(timing, at: index)
        }
        timelineView.onMarkupTimingCommit = { [weak self] index, before, actionName in
            guard let self, self.annotationView.annotations.indices.contains(index) else { return }
            var previous = self.annotationView.annotations[index]
            previous.timing = before
            self.annotationView.commitTiming(restoring: previous, at: index, actionName: actionName)
            // Rows settle once the bar is let go.
            self.markupDidChange()
        }
        videoEditor.onPlayingChange = { [weak toolbarView] playing in
            toolbarView?.setSymbolName(playing ? "pause.fill" : "play.fill", for: .playPause)
        }
        toolbarView.onAction = { [weak self] tool in
            switch tool {
            case .playPause: self?.videoEditor?.togglePlay()
            case .cut: self?.cutAtPlayhead()
            case .keyframe: self?.toggleKeyframeAtPlayhead()
            case .markup: self?.setMarkingUp(true)
            case .markupDone: self?.setMarkingUp(false)
            default: break
            }
        }
        videoEditor.onThumbnails = { [weak timelineView] images in timelineView?.setThumbnails(images) }
        videoEditor.onWaveform = { [weak timelineView] peaks in timelineView?.setWaveform(peaks) }
        // Dragging a volume line changes the sound as it goes, no seeking.
        timelineView.onVolumeChange = { [weak self] edit in
            guard let self else { return }
            self.videoEditor?.setEdit(edit)
            self.updateSaveButton()
            self.reportVideo()
            self.toolOptions[.volume]?.refresh()
        }
        timelineView.onScrub = { [weak videoEditor, weak annotationView] time in
            videoEditor?.pause()
            videoEditor?.seek(to: time)
            annotationView?.setCurrentTime(time)
        }
        // Trimming shows the handle's frame as it goes, and is one undo
        // step once let go.
        timelineView.onEditChange = { [weak self] edit, time in
            guard let self, let videoEditor = self.videoEditor else { return }
            videoEditor.pause()
            videoEditor.setEdit(edit)
            videoEditor.seek(to: time)
            self.updateSaveButton()
            self.reportVideo()
        }
        timelineView.onEditCommit = { [weak self] before, actionName in
            self?.registerVideoUndo(restoring: before, actionName: actionName)
        }
        timelineView.onSelectionChange = { [weak self] in
            self?.toolOptions[.speed]?.refresh()
            self?.toolOptions[.volume]?.refresh()
        }
    }

    // MARK: Markup on a video

    /// Markup: the video's keys make way for the markup tools (Select
    /// chosen), and markup on the video can be picked and drawn. Back: the
    /// video's keys return and nothing is picked.
    private func setMarkingUp(_ on: Bool) {
        guard let videoEditor, on != isMarkingUp else { return }
        isMarkingUp = on
        if on {
            timelineView?.setSelectedKeyframe(nil)
            timelineView?.setSelectedSegment(nil)
            toolbarView.toolsWithOptions = [.draw, .arrow, .shape, .text, .highlight]
            toolbarView.setTools(CaptureViewerTool.videoMarkupTools)
            annotationView.activeTool = toolbarView.selectedTool
        } else {
            annotationView.clearSelection()
            annotationView.activeTool = nil
            timelineView?.setSelectedMarkupKeyframe(nil)
            toolbarView.toolsWithOptions = [.speed, .volume]
            toolbarView.setTools(videoRowTools)
            toolbarView.setSymbolName(videoEditor.isPlaying ? "pause.fill" : "play.fill", for: .playPause)
        }
        window?.invalidateCursorRects(for: annotationView)
        markupDidChange()
    }

    /// New markup shows from the playhead for a few seconds, or to the end
    /// of the segment it's in.
    private func newMarkupTiming() -> CaptureViewerMarkupTiming? {
        guard let videoEditor, videoEditor.edit.duration > 0 else { return nil }
        let edit = videoEditor.edit
        let now = edit.clamped(videoEditor.currentTime)
        let segmentEnd = edit.segments.first { now >= $0.start && now <= $0.end }?.end ?? edit.duration
        let end = min(now + CaptureViewerMarkupTiming.defaultLength, segmentEnd)
        let start = min(now, max(0, end - CaptureViewerMarkupTiming.minimumLength))
        return CaptureViewerMarkupTiming(start: start, end: max(end, start + CaptureViewerMarkupTiming.minimumLength))
    }

    /// Markup or what's picked changed: the timeline's bars follow, the
    /// lane gains or loses rows, and Save and the open popover catch up.
    private func markupDidChange() {
        guard let timelineView, videoEditor != nil else { return }
        let annotations = annotationView.annotations
        if !timelineView.isDraggingMarkup || markupRowAssignment.count != annotations.count {
            markupRowAssignment = CaptureViewerMarkupTiming.rows(
                for: annotations.map { $0.timing ?? CaptureViewerMarkupTiming(start: 0, end: 0) },
                maximum: CaptureViewerTimelineMetrics.maximumMarkupRows
            )
        }
        let selected = annotationView.selectedIndices
        let markups = annotations.enumerated().compactMap { index, annotation -> CaptureViewerTimelineMarkup? in
            guard let timing = annotation.timing else { return nil }
            return CaptureViewerTimelineMarkup(
                index: index,
                kind: annotation.kind,
                color: annotation.color,
                label: Self.markupLabel(annotation),
                timing: timing,
                isSelected: selected.contains(index),
                row: markupRowAssignment[index]
            )
        }
        // An empty row while drawing says where markup will go.
        let rows = markups.isEmpty ? (isMarkingUp ? 1 : 0) : (markupRowAssignment.max() ?? 0) + 1
        setMarkupLaneRows(rows)
        timelineView.setMarkups(markups, rows: rows)
        updateSaveButton()
        if let shown = toolbarView.shownOptionsTool {
            toolOptions[shown]?.refresh()
        }
    }

    private static func markupLabel(_ annotation: CaptureViewerAnnotation) -> String {
        guard annotation.kind == .text else { return annotation.kind.title }
        let line = annotation.text.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? annotation.kind.title : line
    }

    /// The timeline grows (or shrinks) for the markup lane's rows, and the
    /// window with it, from its bottom edge up, so the keys and the
    /// timeline stay where they are and the video keeps its size.
    private func setMarkupLaneRows(_ rows: Int) {
        guard rows != markupLaneRows else { return }
        markupLaneRows = rows
        let target = baseTimelineHeight + CaptureViewerLayout.markupLaneHeight(rows: rows)
        let from = viewerLayout.timelineHeight
        stopTimelineHeightTransition()
        guard let window, target != from else { return }
        var toFrame: CGRect?
        if !window.styleMask.contains(.fullScreen) {
            var frame = window.frame
            frame.size.height += target - from
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                frame.size.height = min(frame.height, visible.height)
                frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
            }
            toFrame = frame.integral
        }
        // Small enough for either height while it moves.
        window.minSize = viewerLayout.withTimelineHeight(min(from, target)).minimumWindowSize
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            applyTimelineHeight(target, windowFrame: toFrame)
            window.minSize = viewerLayout.minimumWindowSize
            return
        }
        let link = displayLink(target: self, selector: #selector(timelineHeightLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        timelineHeightTransition = (link, nil, from, target, window.frame, toFrame)
    }

    @objc private func timelineHeightLinkDidFire(_ link: CADisplayLink) {
        guard var transition = timelineHeightTransition else { return }
        let startTime = transition.startTime ?? link.timestamp
        transition.startTime = startTime
        timelineHeightTransition = transition
        let progress = min(1, (link.timestamp - startTime) / 0.3)
        let eased = CGFloat(1 - pow(1 - progress, 4))
        var frame: CGRect?
        if let from = transition.fromFrame, let to = transition.toFrame {
            let step = CaptureViewerCropGeometry.interpolate(from, to, eased)
            frame = CGRect(x: step.minX.rounded(), y: step.minY.rounded(), width: step.width.rounded(), height: step.height.rounded())
        }
        let height = transition.fromHeight + (transition.toHeight - transition.fromHeight) * eased
        if progress >= 1 {
            stopTimelineHeightTransition()
            applyTimelineHeight(transition.toHeight, windowFrame: transition.toFrame)
            window?.minSize = viewerLayout.minimumWindowSize
        } else {
            applyTimelineHeight(height.rounded(), windowFrame: frame)
        }
    }

    private func stopTimelineHeightTransition() {
        timelineHeightTransition?.link.invalidate()
        timelineHeightTransition = nil
    }

    private func applyTimelineHeight(_ height: CGFloat, windowFrame: CGRect?) {
        viewerLayout = viewerLayout.withTimelineHeight(height)
        if let windowFrame, let window {
            window.setFrame(windowFrame, display: true)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        annotationView.contentFrameDidChange()
    }

    /// Speed changes the selected keyframe, else the selected segment,
    /// else the whole video.
    private var speedTarget: (keyframe: CaptureViewerVideoKeyframe?, segment: Int?, speed: Double) {
        guard let videoEditor else { return (nil, nil, 1) }
        let edit = videoEditor.edit
        if let id = timelineView?.selectedKeyframeID, let keyframe = edit.keyframes.first(where: { $0.id == id }) {
            return (keyframe, nil, keyframe.speed)
        }
        if let id = timelineView?.selectedSegmentID, let index = edit.index(of: id) {
            return (nil, index, edit.segments[index].speed)
        }
        return (nil, nil, edit.speed)
    }

    private var speedTargetTitle: String {
        let target = speedTarget
        if let keyframe = target.keyframe {
            return "Keyframe at " + CaptureViewerVideoEdit.timeText(keyframe.time)
        }
        if let segment = target.segment, let count = videoEditor?.edit.segments.count {
            return "Segment \(segment + 1) of \(count)"
        }
        return "Whole Video"
    }

    private func setSpeed(_ speed: Double) {
        guard let videoEditor else { return }
        let target = speedTarget
        var edit = videoEditor.edit
        edit.setSpeed(
            speed,
            keyframe: target.keyframe?.id,
            segment: target.segment.map { edit.segments[$0].id }
        )
        setVideoEdit(edit, actionName: "Change Speed")
    }

    /// The volume of what Volume changes: the selected keyframe, else the
    /// selected segment, else the whole video.
    private var volumeTarget: Double {
        guard let videoEditor else { return 1 }
        let target = speedTarget
        if let keyframe = target.keyframe { return keyframe.volume }
        if let segment = target.segment { return videoEditor.edit.segments[segment].volume }
        return videoEditor.edit.volume
    }

    /// Fades at the selected segment's edges, or at the whole video's start
    /// and end (its first and last segments); a keyframe has none.
    private var fadeTarget: (in: Bool, out: Bool)? {
        guard let videoEditor, speedTarget.keyframe == nil else { return nil }
        let segments = videoEditor.edit.segments
        if let segment = speedTarget.segment {
            return (segments[segment].fadesIn, segments[segment].fadesOut)
        }
        guard let first = segments.first, let last = segments.last else { return nil }
        return (first.fadesIn, last.fadesOut)
    }

    private func setVolume(_ volume: Double) {
        guard let videoEditor else { return }
        let target = speedTarget
        var edit = videoEditor.edit
        edit.setVolume(volume, keyframe: target.keyframe?.id, segment: target.segment.map { edit.segments[$0].id })
        setVideoEdit(edit, actionName: volume == 0 ? "Mute" : "Change Volume")
    }

    private func setFade(fadeIn: Bool, on: Bool) {
        guard let videoEditor, speedTarget.keyframe == nil else { return }
        var edit = videoEditor.edit
        let segments = edit.segments
        let segment = speedTarget.segment.map { segments[$0] } ?? (fadeIn ? segments.first : segments.last)
        guard let segment else { return }
        if fadeIn {
            edit.setFades(in: on, segment: segment.id)
        } else {
            edit.setFades(out: on, segment: segment.id)
        }
        setVideoEdit(edit, actionName: fadeIn ? "Fade In" : "Fade Out")
    }

    private func setRamps(_ ramps: Bool) {
        guard let videoEditor, let keyframe = speedTarget.keyframe else { return }
        var edit = videoEditor.edit
        edit.setRamps(ramps, keyframe: keyframe.id)
        setVideoEdit(edit, actionName: ramps ? "Ramp Speed" : "Jump Speed")
    }

    /// Cut, or B: splits the segment under the playhead in two there.
    private func cutAtPlayhead() {
        guard let videoEditor else { return }
        var edit = videoEditor.edit
        guard edit.cut(at: videoEditor.currentTime) else {
            NSSound.beep()
            return
        }
        setVideoEdit(edit, actionName: "Cut")
    }

    /// Return: segments drop what is trimmed off and close up, the same as
    /// cutting those parts out and deleting them.
    private func applyTrims() {
        guard let videoEditor else { return }
        var edit = videoEditor.edit
        guard edit.applyTrims() else {
            NSSound.beep()
            return
        }
        setVideoEdit(edit, actionName: "Apply Trim")
    }

    /// Keyframe, or F: adds a keyframe at the playhead, selected, or removes
    /// the one already there.
    private func toggleKeyframeAtPlayhead() {
        guard let videoEditor else { return }
        var edit = videoEditor.edit
        let added = edit.toggleKeyframe(at: videoEditor.currentTime)
        guard added != nil || edit != videoEditor.edit else {
            NSSound.beep()
            return
        }
        setVideoEdit(edit, actionName: added == nil ? "Delete Keyframe" : "Add Keyframe")
        if let added {
            timelineView?.setSelectedKeyframe(added)
        }
    }

    /// ⌫ deletes the selected keyframe, or the selected segment (the rest
    /// close up; the last one stays).
    private func deleteSelection() -> Bool {
        guard let videoEditor, let timelineView else { return false }
        if let keyframe = timelineView.selectedKeyframeID {
            var edit = videoEditor.edit
            edit.removeKeyframe(keyframe)
            setVideoEdit(edit, actionName: "Delete Keyframe")
            return true
        }
        guard let id = timelineView.selectedSegmentID else { return false }
        var edit = videoEditor.edit
        guard edit.remove(id) else {
            NSSound.beep()
            return true
        }
        setVideoEdit(edit, actionName: "Delete Segment")
        return true
    }

    /// Applies an edit as one undoable step; its undo records its own redo.
    private func setVideoEdit(_ edit: CaptureViewerVideoEdit, actionName: String) {
        guard let videoEditor, edit != videoEditor.edit else { return }
        registerVideoUndo(restoring: videoEditor.edit, actionName: actionName)
        showVideoEdit(edit)
    }

    private func registerVideoUndo(restoring previous: CaptureViewerVideoEdit, actionName: String) {
        undoManager?.registerUndo(withTarget: self) { view in
            view.setVideoEdit(previous, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    private func showVideoEdit(_ edit: CaptureViewerVideoEdit) {
        guard let videoEditor else { return }
        videoEditor.setEdit(edit)
        timelineView?.setEdit(edit)
        // A playhead left on a part that is gone moves to what comes next.
        let now = videoEditor.currentTime
        if !videoEditor.isPlaying, edit.clamped(now) != now {
            videoEditor.seek(to: edit.clamped(now))
            timelineView?.setPlayhead(edit.clamped(now))
        }
        updateSaveButton()
        reportVideo()
        toolOptions[.speed]?.refresh()
        toolOptions[.volume]?.refresh()
    }

    private func reportVideo() {
        guard let videoEditor, videoEditor.edit.duration > 0 else { return }
        onVideoChange?(videoEditor.url, videoEditor.edit.length)
    }

    /// Wide enough for its longest label, so it never jumps between states.
    private func sizeSaveButton() {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = [SaveState.idle, .saving, .saved].map { state in
            NSAttributedString(string: state.title, attributes: [.font: font]).size().width
                + (state == .saved ? 20 : 0)
        }.max() ?? 40
        saveButton.frame.size = CGSize(width: ceil(widest) + 28, height: 28)
    }

    /// Anything Save would write: a new name, or edits to the video
    /// (markup drawn on it included).
    private var hasChangesToSave: Bool {
        titlebarDragView.pendingTitle != nil || videoEditor?.edit.isEdited == true || hasVideoMarkup
    }

    private var hasVideoMarkup: Bool {
        videoEditor != nil && !annotationView.annotations.isEmpty
    }

    /// Save lights up once something changes, and while it saves.
    private func updateSaveButton() {
        saveButton.setGlyph(accessibilityLabel: saveState.title, Self.saveGlyph(for: saveState))
        saveButton.setEnabled(saveState == .saved || (saveState == .idle && hasChangesToSave), animated: true)
    }

    private static func saveGlyph(for state: SaveState) -> (NSColor, CGFloat) -> CGImage? {
        switch state {
        case .saved:
            return { CaptureViewerOptionGlyphs.label(state.title, symbol: "checkmark", color: $0, scale: $1) }
        case .idle, .saving:
            return {
                CaptureViewerOptionGlyphs.text(state.title, pointSize: NSFont.systemFontSize, bold: false, color: $0, scale: $1)
            }
        }
    }

    /// ⌘S or the Save button: saves the video's edits and a new name typed
    /// into the title, showing Saving… then Saved, or explains what went
    /// wrong. A saved file is renamed where it is; a capture not saved yet
    /// goes to Downloads under the new name. Markup on a video is drawn into
    /// it (and, being part of the frames now, no longer editable); a
    /// photo's markup isn't part of the file.
    @discardableResult
    func save() -> Bool {
        // A name still being typed counts, as if Return was pressed.
        titlebarDragView.endEditingTitle()
        // Straight after a save ("Saved" still showing) is fine too.
        guard saveState != .saving, hasChangesToSave else { return false }
        let stem = titlebarDragView.pendingTitle
        let markup = hasVideoMarkup ? annotationView.annotations : []
        let isVideoEdit = videoEditor?.edit.isEdited == true || !markup.isEmpty
        let naturalMediaSize = fullMediaSize
        let source = videoEditor?.url ?? fileURL
        let image = unsavedImage
        saveStateReset?.cancel()
        saveState = .saving
        updateSaveButton()
        Task { @MainActor [weak self] in
            do {
                let saved: URL
                if isVideoEdit, let videoEditor = self?.videoEditor {
                    saved = try await videoEditor.save(renamingTo: stem, markup: markup, naturalMediaSize: naturalMediaSize)
                } else if let stem {
                    saved = try await Task.detached(priority: .userInitiated) {
                        if let source {
                            return MediaFileStore.isUnsavedRecording(source)
                                ? try MediaFileStore.copyRecordingToDownloads(source, stem: stem)
                                : try MediaFileStore.renameFile(source, toStem: stem)
                        }
                        guard let image else { throw CocoaError(.fileNoSuchFile) }
                        return try MediaFileStore.writePNGToDownloads(image, fileNameStem: stem)
                    }.value
                } else {
                    return
                }
                if let source, source != saved, !FileManager.default.fileExists(atPath: source.path) {
                    CaptureViewerWindowController.onFileMoved?(source, saved)
                }
                guard let self else { return }
                if !markup.isEmpty {
                    self.annotationView.removeAllMarkup()
                    self.undoManager?.removeAllActions(withTarget: self.annotationView)
                }
                self.fileURL = saved
                self.videoEditor?.fileDidMove(to: saved)
                self.titlebarDragView.clearPendingTitle(ifEqualTo: stem)
                self.onFileChange?(saved)
                self.saveState = .saved
                self.updateSaveButton()
                let reset = DispatchWorkItem { [weak self] in
                    self?.saveState = .idle
                    self?.updateSaveButton()
                }
                self.saveStateReset = reset
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: reset)
            } catch {
                guard let self else { return }
                self.saveState = .idle
                self.updateSaveButton()
                let alert = NSAlert()
                alert.messageText = isVideoEdit ? "Couldn't Save the Video" : "Couldn't Save the New Name"
                alert.informativeText = error.localizedDescription
                if let window = self.window {
                    alert.beginSheetModal(for: window) { _ in }
                } else {
                    alert.runModal()
                }
            }
        }
        return true
    }

    /// Opens a tool's options (if not already open), for markup picked up
    /// or clicked again, or a tool starting to draw.
    private func showOptions(for tool: CaptureViewerTool) {
        guard let options = toolOptions[tool], !toolbarView.isShowingOptions(for: tool) else { return }
        guard !isResizingWindow else {
            deferredOptionsTool = tool
            return
        }
        toolbarView.showOptions(options, for: tool)
    }

    private var isResizingWindow: Bool {
        guard let transition = shownRectTransition, let toFrame = transition.toFrame else { return false }
        return toFrame != transition.fromFrame
    }

    /// In Select (or no tool), options opened for picked-up markup close
    /// once nothing they style is selected.
    private func selectionFocusDidChange(_ tools: Set<CaptureViewerTool>) {
        guard toolbarView.selectedTool == .select || toolbarView.selectedTool == nil,
              let shown = toolbarView.shownOptionsTool,
              !tools.contains(shown) else { return }
        toolbarView.closeOptions()
    }

    private func toolSelectionDidChange(_ tool: CaptureViewerTool?) {
        // Video tools with options show them; the rest are chosen ahead of
        // doing anything.
        guard videoEditor == nil || isMarkingUp else {
            if let tool, CaptureViewerTool.videoTools.contains(tool), toolOptions[tool] != nil {
                showOptions(for: tool)
            } else {
                toolbarView.closeOptions()
            }
            return
        }
        let wasCropping = annotationView.activeTool == .crop
        annotationView.activeTool = tool
        if tool == .crop, !wasCropping {
            beginCropping()
        } else if tool != .crop, wasCropping {
            finishCropping()
        }
        if let tool, toolOptions[tool] != nil {
            showOptions(for: tool)
        } else {
            deferredOptionsTool = nil
            toolbarView.closeOptions()
        }
    }

    // MARK: Crop

    /// Where the whole image is drawn, in the media well's coordinates.
    private var imageFrame: CGRect {
        if let imageView = mediaView as? CaptureViewerImageView {
            return imageView.imageFrame
        }
        return CaptureViewerCropGeometry.imageFrame(showing: shownRect, in: mediaClipView.bounds)
    }

    /// One step back while cropping: the frame (and aspect) as they were.
    /// Its undo records its own redo.
    private func registerCropStep(restoring rect: CGRect, aspect: CaptureViewerCropAspect, actionName: String) {
        undoManager?.registerUndo(withTarget: cropStepUndoTarget) { [weak self] _ in
            self?.restoreCropStep(rect, aspect: aspect, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    private func restoreCropStep(_ rect: CGRect, aspect: CaptureViewerCropAspect, actionName: String) {
        guard annotationView.activeTool == .crop else { return }
        registerCropStep(restoring: cropView.cropRect, aspect: cropAspect, actionName: actionName)
        cropAspect = aspect
        cropView.aspectRatio = aspect.ratio(mediaSize: fullMediaSize, current: rect)
        cropView.setCropRect(rect, animated: true)
        toolOptions[.crop]?.refresh()
    }

    /// The steps made while cropping mean nothing once it's over.
    private func clearCropSteps() {
        undoManager?.removeAllActions(withTarget: cropStepUndoTarget)
    }

    /// Shows the whole image under the crop frame.
    private func beginCropping() {
        clearCropSteps()
        cropAtToolStart = appliedCrop
        cropView.setCropRect(appliedCrop, animated: false)
        cropView.aspectRatio = cropAspect.ratio(mediaSize: fullMediaSize, current: appliedCrop)
        annotationView.unitBounds = CaptureViewerCropGeometry.full
        setCropViewVisible(true)
        transition(to: CaptureViewerCropGeometry.full)
        toolOptions[.crop]?.refresh()
    }

    /// Leaving the tool applies the crop.
    private func finishCropping() {
        clearCropSteps()
        setCropViewVisible(false)
        let crop = cropView.cropRect
        if crop != appliedCrop {
            // Remembered for the next image (not a crop back to the whole one).
            if crop != CaptureViewerCropGeometry.full {
                CaptureViewerLastCrop(rect: crop, aspect: cropAspect).save()
            }
            applyCrop(crop)
        } else {
            annotationView.unitBounds = appliedCrop
            transition(to: appliedCrop)
        }
    }

    /// Sets the crop as one undoable step. While cropping it just moves the
    /// frame; otherwise the window reshapes around the new crop.
    private func applyCrop(_ crop: CGRect) {
        let previous = appliedCrop
        appliedCrop = crop
        undoManager?.registerUndo(withTarget: self) { $0.applyCrop(previous) }
        undoManager?.setActionName("Crop")
        onCropChange?(crop)
        if annotationView.activeTool == .crop {
            cropView.setCropRect(crop, animated: true)
            toolOptions[.crop]?.refresh()
        } else {
            annotationView.unitBounds = crop
            transition(to: crop)
        }
    }

    /// Escape while cropping puts the crop back as the tool found it.
    private func cancelCropping() {
        clearCropSteps()
        cropView.setCropRect(cropAtToolStart, animated: false)
    }

    private func setCropAspect(_ aspect: CaptureViewerCropAspect) {
        let before = (cropView.cropRect, cropAspect)
        defer {
            if before.0 != cropView.cropRect || before.1 != cropAspect {
                registerCropStep(restoring: before.0, aspect: before.1, actionName: "Change Aspect")
            }
        }
        cropAspect = aspect
        let ratio = aspect.ratio(mediaSize: fullMediaSize, current: cropView.cropRect)
        cropView.aspectRatio = ratio
        if let ratio {
            cropView.setCropRect(
                CaptureViewerCropGeometry.fitted(ratio: ratio, inside: cropView.cropRect, mediaSize: fullMediaSize),
                animated: true
            )
        }
        toolOptions[.crop]?.refresh()
    }

    /// Last Crop: the frame goes where the last applied crop was.
    private func useLastCrop() {
        guard let last = CaptureViewerLastCrop.load(), cropView.cropRect != last.rect else { return }
        registerCropStep(restoring: cropView.cropRect, aspect: cropAspect, actionName: "Last Crop")
        cropAspect = last.aspect(onMediaOfSize: fullMediaSize)
        cropView.aspectRatio = cropAspect.ratio(mediaSize: fullMediaSize, current: last.rect)
        cropView.setCropRect(last.rect, animated: true)
        toolOptions[.crop]?.refresh()
    }

    private func resetCrop() {
        if cropView.cropRect != CaptureViewerCropGeometry.full || cropAspect != .free {
            registerCropStep(restoring: cropView.cropRect, aspect: cropAspect, actionName: "Reset Crop")
        }
        cropAspect = .free
        cropView.aspectRatio = nil
        cropView.setCropRect(CaptureViewerCropGeometry.full, animated: true)
        toolOptions[.crop]?.refresh()
    }

    private func setCropViewVisible(_ visible: Bool) {
        if visible {
            cropView.isHidden = false
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0 : (visible ? 0.22 : 0.18)
            cropView.animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            guard let self, !visible, self.annotationView.activeTool != .crop else { return }
            self.cropView.isHidden = true
        }
    }

    /// Glides the well to show `target` (unit rect of the image). The window
    /// reshapes to fit, placed so the image stays where it is on screen, as
    /// far as the screen allows.
    private func transition(to target: CGRect) {
        stopTransition()
        // Nothing to reshape when the well already shows `target`.
        guard target != shownRect else { return }
        let fromFrame = window?.frame
        let toFrame = targetWindowFrame(showing: target)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil else {
            applyShownRect(target, windowFrame: toFrame)
            return
        }
        if let toFrame, toFrame != fromFrame {
            toolbarView.dismissPopoversImmediately()
        }
        let link = displayLink(target: self, selector: #selector(transitionLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        shownRectTransition = (link, nil, shownRect, target, fromFrame, toFrame)
    }

    @objc private func transitionLinkDidFire(_ link: CADisplayLink) {
        guard var transition = shownRectTransition else { return }
        let startTime = transition.startTime ?? link.timestamp
        transition.startTime = startTime
        shownRectTransition = transition
        let duration: CFTimeInterval = 0.42
        let progress = min(1, (link.timestamp - startTime) / duration)
        // Quick to start, settling gently.
        let eased = CGFloat(1 - pow(1 - progress, 4))
        var frame: CGRect?
        if let from = transition.fromFrame, let to = transition.toFrame {
            let step = CaptureViewerCropGeometry.interpolate(from, to, eased)
            frame = CGRect(
                x: step.minX.rounded(),
                y: step.minY.rounded(),
                width: step.width.rounded(),
                height: step.height.rounded()
            )
        }
        applyShownRect(
            CaptureViewerCropGeometry.interpolate(transition.fromRect, transition.toRect, eased),
            windowFrame: frame
        )
        if progress >= 1 {
            stopTransition()
            applyShownRect(transition.toRect, windowFrame: transition.toFrame)
            if let tool = deferredOptionsTool {
                deferredOptionsTool = nil
                if tool == toolbarView.selectedTool || toolbarView.selectedTool == .select {
                    showOptions(for: tool)
                }
            }
        }
    }

    private func stopTransition() {
        shownRectTransition?.link.invalidate()
        shownRectTransition = nil
    }

    private func applyShownRect(_ rect: CGRect, windowFrame: CGRect?) {
        shownRect = rect
        viewerLayout = viewerLayout.withNaturalMediaSize(CGSize(
            width: fullMediaSize.width * rect.width,
            height: fullMediaSize.height * rect.height
        ))
        (mediaView as? CaptureViewerImageView)?.setShownRect(rect)
        if let windowFrame, let window {
            window.setFrame(windowFrame, display: true)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        annotationView.contentFrameDidChange()
        cropView.imageFrameDidChange()
    }

    /// The window frame that shows `target` with the image at its current
    /// size and place, shrunk to fit the screen and grown to the minimum
    /// well. `nil` in full screen, where only the well changes.
    private func targetWindowFrame(showing target: CGRect) -> CGRect? {
        guard let window, !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? NSScreen.main else { return nil }
        let current = window.frame
        let well = viewerLayout.mediaFrame(inWindowOfSize: current.size)
            .offsetBy(dx: current.minX, dy: current.minY)
        let scale = well.width / max(1, shownRect.width * fullMediaSize.width)
        var media = CGRect(
            x: well.minX + (target.minX - shownRect.minX) * fullMediaSize.width * scale,
            y: well.minY + (target.minY - shownRect.minY) * fullMediaSize.height * scale,
            width: target.width * fullMediaSize.width * scale,
            height: target.height * fullMediaSize.height * scale
        )
        let visible = screen.visibleFrame
        let layout = viewerLayout.withNaturalMediaSize(CGSize(
            width: fullMediaSize.width * target.width,
            height: fullMediaSize.height * target.height
        ))
        let maximumArea = CGSize(
            width: visible.width - layout.padding * 2,
            height: visible.height - layout.titlebarHeight - layout.bottomBarHeight - layout.timelineHeight
        )
        let fit = min(1, maximumArea.width / max(1, media.width), maximumArea.height / max(1, media.height))
        if fit < 1 {
            media = CGRect(
                x: media.midX - media.width * fit / 2,
                y: media.midY - media.height * fit / 2,
                width: media.width * fit,
                height: media.height * fit
            )
        }
        let area = CGSize(
            width: max(layout.minimumAreaSize.width, media.width.rounded()),
            height: max(layout.minimumAreaSize.height, media.height.rounded())
        )
        let size = layout.windowSize(forMediaAreaSize: area)
        var frame = CGRect(
            x: (media.midX - size.width / 2).rounded(),
            y: (media.midY - layout.bottomBarHeight - layout.timelineHeight - area.height / 2).rounded(),
            width: size.width,
            height: size.height
        )
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return frame
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        playerStatusObservation?.invalidate()
    }

    override var mouseDownCanMoveWindow: Bool { false }

    func handleToolShortcut(_ event: NSEvent) -> Bool {
        if let videoEditor {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let isDelete = modifiers.isEmpty && (event.keyCode == 51 || event.keyCode == 117)
            // A markup keyframe picked on its bar goes before its markup.
            if isDelete, let keyframe = timelineView?.selectedMarkupKeyframe {
                annotationView.removeKeyframe(keyframe.id, at: keyframe.index)
                return true
            }
            if isMarkingUp {
                if annotationView.handleKeyDown(event) { return true }
                // The video's keys still work while drawing: F keyframes
                // the selected markup (or the video), K plays, B cuts.
                if modifiers.isEmpty, !event.isARepeat {
                    switch event.charactersIgnoringModifiers?.lowercased() {
                    case "f":
                        if annotationView.selectedIndices.isEmpty {
                            toggleKeyframeAtPlayhead()
                        } else if !annotationView.toggleKeyframes(at: videoEditor.currentTime) {
                            NSSound.beep()
                        }
                        return true
                    case "k":
                        videoEditor.togglePlay()
                        return true
                    case "b":
                        cutAtPlayhead()
                        return true
                    default:
                        break
                    }
                }
            }
            if isDelete {
                return deleteSelection()
            }
            if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
                applyTrims()
                return true
            }
            return toolbarView.handleToolShortcut(event)
        }
        // Return applies the crop.
        if annotationView.activeTool == .crop, event.keyCode == 36 || event.keyCode == 76 {
            toolbarView.selectTool(.select)
            return true
        }
        return annotationView.handleKeyDown(event) || toolbarView.handleToolShortcut(event)
    }

    /// Holding Space lets a drag pan a zoomed image whatever tool is chosen.
    /// Videos keep Space for play and pause.
    func setPanOverride(_ active: Bool) -> Bool {
        // For videos, Space plays and pauses the kept range.
        if let videoEditor {
            if active { videoEditor.togglePlay() }
            return true
        }
        guard mediaView is CaptureViewerImageView else { return false }
        annotationView.isPanOverrideActive = active
        return true
    }

    /// Escape steps back one level: a selected stroke, then the tool.
    func clearToolSelection() -> Bool {
        // Escape: the selected keyframe or segment, then the chosen tool.
        // Drawing, it's the markup keyframe, the markup, the tool, and then
        // back to the video's keys.
        if isMarkingUp {
            if timelineView?.setSelectedMarkupKeyframe(nil) == true || annotationView.deselect() {
                return true
            }
            if toolbarView.selectedTool != .select {
                toolbarView.selectTool(.select)
                return true
            }
            setMarkingUp(false)
            return true
        }
        guard videoEditor == nil else {
            return timelineView?.setSelectedKeyframe(nil) == true
                || timelineView?.setSelectedSegment(nil) == true
                || toolbarView.clearSelection()
        }
        if annotationView.activeTool == .crop {
            cancelCropping()
        }
        return annotationView.deselect() || toolbarView.clearSelection()
    }

    func setInfo(title: String, details: String) {
        titlebarDragView.setInfo(title: title, details: details)
    }

    func setTitlebarLeadingInset(_ inset: CGFloat) {
        titlebarDragView.leadingInset = inset + CaptureViewerTitlebarDragView.gapAfterTrafficLights
    }

    /// The timeline as it looks now (a whole clip of its first frame, until
    /// the video loads), for the opening flight.
    func timelineSnapshot() -> CaptureViewerTimelineSnapshot? {
        guard let timelineView, let layer = timelineView.layer,
              timelineView.bounds.width > 0, timelineView.bounds.height > 0 else { return nil }
        let scale = window?.backingScaleFactor ?? 2
        let size = timelineView.bounds.size
        guard let context = CGContext(
            data: nil,
            width: Int((size.width * scale).rounded(.up)),
            height: Int((size.height * scale).rounded(.up)),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        layer.render(in: context)
        return context.makeImage().map {
            CaptureViewerTimelineSnapshot(image: $0, size: size, capWidth: CaptureViewerTimelineView.flightCapWidth)
        }
    }

    func titlebarSnapshots() -> (leading: [CaptureViewerSnapshot], trailing: [CaptureViewerSnapshot]) {
        titlebarDragView.snapshots()
    }

    override func layout() {
        super.layout()
        let frame = viewerLayout.mediaFrame(inWindowOfSize: bounds.size)
        let radius = viewerLayout.mediaCornerRadius(forMediaSize: frame.size)
        mediaClipView.frame = frame
        mediaClipView.layer?.cornerRadius = radius
        mediaView.frame = mediaView is CaptureViewerImageView
            ? mediaClipView.bounds
            : CaptureViewerCropGeometry.imageFrame(showing: shownRect, in: mediaClipView.bounds)
        annotationView.frame = frame
        annotationView.layer?.cornerRadius = radius
        cropView.frame = frame
        cropView.cornerRadius = radius
        let scale = window?.backingScaleFactor ?? 2
        mediaClipView.layer?.borderWidth = 1 / max(1, scale)
        toolbarView.frame = CGRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: viewerLayout.bottomBarHeight
        )
        // Its own row between the video and the tool keys.
        timelineView?.frame = CGRect(
            x: 0,
            y: viewerLayout.bottomBarHeight,
            width: bounds.width,
            height: viewerLayout.timelineHeight
        )
        titlebarDragView.frame = CGRect(
            x: 0,
            y: bounds.height - viewerLayout.titlebarHeight,
            width: bounds.width,
            height: viewerLayout.titlebarHeight
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMediaBorderColor()
    }

    func didPresent() {
        if let videoEditor {
            videoEditor.play()
        } else {
            player?.play()
        }
    }

    func stopPlayback() {
        videoEditor?.invalidate()
        playerStatusObservation?.invalidate()
        playerStatusObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
    }

    private func observePlayback() {
        guard let player else { return }
        playerStatusObservation = player.observe(
            \.timeControlStatus,
            options: [.new]
        ) { [weak self] player, _ in
            let isPlaying = player.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard isPlaying else { return }
                self?.revealPlayer()
            }
        }
    }

    private func revealPlayer() {
        guard let playerCoverView, !playerCoverView.isHidden else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionSpec.videoReveal
            playerCoverView.animator().alphaValue = 0
        } completionHandler: {
            playerCoverView.isHidden = true
        }
    }

    private func updateMediaBorderColor() {
        mediaClipView.layer?.borderColor = CaptureViewerStyle.mediaBorderColor(for: effectiveAppearance)
    }
}

/// Static image with zoom and pan. A mouse wheel zooms around the pointer,
/// eased so each notch glides rather than jumps; pinching zooms directly;
/// two-finger scrolling pans, following the system scroll direction. While
/// zoomed, dragging with the mouse pans too and double-clicking zooms back
/// out. The view itself clips the image to its rounded corners.
@MainActor
private final class CaptureViewerImageView: NSView {
    /// Zoom per wheel notch, as a fraction of the current scale.
    private static let wheelZoomPerLine: CGFloat = 0.1
    private static let wheelZoomResponseTime: CFTimeInterval = 0.07
    private static let smartZoomScale: CGFloat = 2.5
    /// Past this many screen pixels per image pixel, draw pixels crisply.
    private static let pixelatedMagnification: CGFloat = 3

    private let image: CGImage
    private let imageLayer = CALayer()
    private var zoom = CaptureViewerZoom()
    private var targetScale: CGFloat = 1
    private var zoomAnchor = CGPoint.zero
    private var zoomLink: CADisplayLink?
    private var lastZoomTimestamp: CFTimeInterval?
    private var dragLocation: CGPoint?
    private var showsPanCursor = false

    /// The part of the image that fills the view unzoomed: all of it, or
    /// the crop. Zoom and pan stay within it.
    private(set) var shownRect = CaptureViewerCropGeometry.full

    /// Where the whole image is drawn at the current zoom, in this view's space.
    var imageFrame: CGRect {
        CaptureViewerCropGeometry.imageFrame(showing: shownRect, in: zoom.imageFrame(in: bounds))
    }
    var onImageFrameChange: (() -> Void)?

    /// Shows another part of the image, back at the unzoomed fit.
    func setShownRect(_ rect: CGRect) {
        guard rect != shownRect else { return }
        shownRect = rect
        if zoom.isZoomed || zoomLink != nil {
            stopZoomAnimation()
            zoom = CaptureViewerZoom()
            targetScale = 1
        }
        applyZoom()
    }

    init(image: CGImage) {
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
        imageLayer.contents = image
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        layer?.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        applyZoom()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopZoomAnimation()
        }
        applyZoom()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyZoom()
    }

    override func resetCursorRects() {
        if zoom.isZoomed {
            addCursorRect(bounds, cursor: dragLocation == nil ? .openHand : .closedHand)
        }
    }

    // MARK: Input

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas {
            // Trackpad (or Magic Mouse): pan like any scroll view would.
            settleZoomAnimation()
            pan(by: CGVector(dx: event.scrollingDeltaX, dy: -event.scrollingDeltaY))
            return
        }
        // A wheel notch away from you zooms in, whatever the scroll setting.
        var lines = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice { lines = -lines }
        guard lines != 0 else { return }
        lines = min(max(lines, -5), 5)
        if zoomLink == nil {
            targetScale = zoom.scale
        }
        let scale = targetScale * exp(lines * Self.wheelZoomPerLine)
        animateZoom(to: scale, around: convert(event.locationInWindow, from: nil))
    }

    override func magnify(with event: NSEvent) {
        settleZoomAnimation()
        setZoom(
            zoom.scale * (1 + event.magnification),
            around: convert(event.locationInWindow, from: nil)
        )
    }

    /// Two-finger double-tap toggles between fitted and zoomed in.
    override func smartMagnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        animateZoom(to: zoom.isZoomed ? 1 : Self.smartZoomScale, around: point)
    }

    override func mouseDown(with event: NSEvent) {
        guard zoom.isZoomed else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            animateZoom(to: 1, around: CGPoint(x: bounds.midX, y: bounds.midY))
            return
        }
        settleZoomAnimation()
        dragLocation = convert(event.locationInWindow, from: nil)
        window?.invalidateCursorRects(for: self)
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragLocation else {
            super.mouseDragged(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        pan(by: CGVector(dx: point.x - dragLocation.x, dy: point.y - dragLocation.y))
        self.dragLocation = point
    }

    override func mouseUp(with event: NSEvent) {
        guard dragLocation != nil else {
            super.mouseUp(with: event)
            return
        }
        dragLocation = nil
        window?.invalidateCursorRects(for: self)
    }

    // MARK: Zoom

    private func pan(by delta: CGVector) {
        guard zoom.isZoomed else { return }
        zoom.pan(by: delta, in: bounds)
        applyZoom()
    }

    private func setZoom(_ scale: CGFloat, around anchor: CGPoint) {
        zoom.zoom(to: scale, around: anchor, in: bounds)
        targetScale = zoom.scale
        applyZoom()
    }

    /// Eases toward `scale` over a few frames, anchored at `anchor`.
    private func animateZoom(to scale: CGFloat, around anchor: CGPoint) {
        targetScale = min(max(scale, 1), CaptureViewerZoom.maximumScale)
        zoomAnchor = anchor
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            setZoom(targetScale, around: anchor)
            return
        }
        guard zoomLink == nil else { return }
        lastZoomTimestamp = nil
        let link = displayLink(target: self, selector: #selector(zoomLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        zoomLink = link
    }

    @objc private func zoomLinkDidFire(_ link: CADisplayLink) {
        let elapsed = lastZoomTimestamp.map { min(1.0 / 30.0, link.timestamp - $0) } ?? (1.0 / 120.0)
        lastZoomTimestamp = link.timestamp
        let response = CGFloat(1 - exp(-elapsed / Self.wheelZoomResponseTime))
        // Ease in log space so zooming in and out feel equally even.
        let current = log(zoom.scale)
        let target = log(targetScale)
        let next = abs(target - current) < 0.002 ? target : current + (target - current) * response
        zoom.zoom(to: exp(next), around: zoomAnchor, in: bounds)
        applyZoom()
        if next == target {
            stopZoomAnimation()
        }
    }

    /// Jumps to the wheel's target so direct gestures start from it.
    private func settleZoomAnimation() {
        guard zoomLink != nil else { return }
        stopZoomAnimation()
        setZoom(targetScale, around: zoomAnchor)
    }

    private func stopZoomAnimation() {
        zoomLink?.invalidate()
        zoomLink = nil
        lastZoomTimestamp = nil
    }

    private func applyZoom() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = imageFrame
        imageLayer.frame = frame
        let backingScale = window?.backingScaleFactor ?? 2
        imageLayer.contentsScale = backingScale
        let screenPixelsPerImagePixel = frame.width * backingScale / CGFloat(max(1, image.width))
        imageLayer.magnificationFilter = screenPixelsPerImagePixel >= Self.pixelatedMagnification
            ? .nearest
            : .linear
        CATransaction.commit()
        onImageFrameChange?()
        if showsPanCursor != zoom.isZoomed {
            showsPanCursor = zoom.isZoomed
            window?.invalidateCursorRects(for: self)
        }
    }
}

/// The top bar is the only place that moves the window. The content view
/// fills the titlebar area, so this strip starts the system window drag
/// itself, and a double-click does what System Settings asks for.
/// The timeline as the window opens, for the flight to carry in with it.
private struct CaptureViewerTimelineSnapshot {
    let image: CGImage
    let size: CGSize
    /// Kept whole at each end while the middle stretches.
    let capWidth: CGFloat
}

private struct CaptureViewerSnapshot {
    let image: CGImage
    /// Frame in window coordinates (origin bottom-left).
    let frame: CGRect
}

@MainActor
private final class CaptureViewerTitlebarDragView: NSView, NSTextFieldDelegate {
    static let gapAfterTrafficLights: CGFloat = 14
    /// Mirrors the traffic lights' inset from the left edge.
    private static let trailingInset: CGFloat = 19
    private static let titleDetailsGap: CGFloat = 16
    private static let minimumTitleWidth: CGFloat = 60

    var leadingInset: CGFloat = 92 { didSet { needsLayout = true } }
    /// A control at the trailing end (the video editor's Save button),
    /// sized by its owner and inset to sit concentric with the window corner.
    var accessoryView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let accessoryView { addSubview(accessoryView) }
            needsLayout = true
        }
    }
    private static let accessoryGap: CGFloat = 12
    private let titleLabel = CaptureViewerTitlebarDragView.makeLabel(
        color: .labelColor,
        truncation: .byTruncatingMiddle
    )
    private let detailsLabel = CaptureViewerTitlebarDragView.makeLabel(
        color: .secondaryLabelColor,
        truncation: .byTruncatingTail
    )
    /// The file's own name, and a different one typed into the title and
    /// not saved yet.
    private var fileTitle = ""
    private(set) var pendingTitle: String?
    /// A new name was typed (or the old one put back).
    var onTitleEdit: (() -> Void)?
    /// Where typing goes once the name is done.
    weak var focusAfterEditing: NSView?
    private var isEditingTitle = false
    private var cancelsEdit = false
    private var editingClickMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.delegate = self
        titleLabel.focusRingType = .none
        addSubview(titleLabel)
        addSubview(detailsLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { true }

    /// The labels are part of the bar: clicks on them drag the window too
    /// (a click on the title without dragging edits it), except the title
    /// while it's being edited.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        if let accessoryView, !accessoryView.isHidden,
           let hit = accessoryView.hitTest(local) {
            return hit
        }
        if isEditingTitle, titleLabel.frame.contains(local) {
            return titleLabel.hitTest(local) ?? titleLabel
        }
        return self
    }

    func setInfo(title: String, details: String) {
        fileTitle = title
        if pendingTitle == title { pendingTitle = nil }
        if !isEditingTitle {
            titleLabel.stringValue = pendingTitle ?? title
        }
        titleLabel.toolTip = pendingTitle ?? title
        detailsLabel.stringValue = details
        needsLayout = true
    }

    /// Once `stem` is saved it's the file's own name (a suffix may have
    /// been added to it); a newer name typed meanwhile stays.
    func clearPendingTitle(ifEqualTo stem: String?) {
        guard pendingTitle == stem else { return }
        pendingTitle = nil
        if !isEditingTitle { titleLabel.stringValue = fileTitle }
        titleLabel.toolTip = fileTitle
        onTitleEdit?()
    }

    // MARK: Editing the name

    /// The title becomes editable where it is, looking just the same, with
    /// the name selected.
    private func beginEditingTitle() {
        guard let window, !isEditingTitle, !titleLabel.isHidden else { return }
        isEditingTitle = true
        cancelsEdit = false
        titleLabel.isEditable = true
        titleLabel.isSelectable = true
        titleLabel.lineBreakMode = .byClipping
        titleLabel.cell?.truncatesLastVisibleLine = false
        titleLabel.cell?.isScrollable = true
        needsLayout = true
        layoutSubtreeIfNeeded()
        guard window.makeFirstResponder(titleLabel) else {
            finishEditingTitle()
            return
        }
        titleLabel.currentEditor()?.selectedRange = NSRange(location: 0, length: (titleLabel.stringValue as NSString).length)
        // A click anywhere else is done with the name.
        editingClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.isEditingTitle else { return event }
            let inTitle = event.window === self.window
                && self.titleLabel.frame.contains(self.convert(event.locationInWindow, from: nil))
            if !inTitle { self.endEditingTitle() }
            return event
        }
    }

    /// Keeps what was typed, as Return does.
    func endEditingTitle() {
        guard isEditingTitle, let window else { return }
        if let focus = focusAfterEditing, window.makeFirstResponder(focus) { return }
        if !window.makeFirstResponder(nil) { finishEditingTitle() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertBacktab(_:)):
            endEditingTitle()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelsEdit = true
            endEditingTitle()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        finishEditingTitle()
    }

    /// Takes a usable new name, or puts back what was there, and the title
    /// goes back to being a label.
    private func finishEditingTitle() {
        guard isEditingTitle else { return }
        isEditingTitle = false
        if let editingClickMonitor { NSEvent.removeMonitor(editingClickMonitor) }
        editingClickMonitor = nil
        if !cancelsEdit, let stem = CaptureViewerInfo.fileStem(from: titleLabel.stringValue) {
            pendingTitle = stem == fileTitle ? nil : stem
        }
        cancelsEdit = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.cell?.isScrollable = false
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.stringValue = pendingTitle ?? fileTitle
        titleLabel.toolTip = pendingTitle ?? fileTitle
        needsLayout = true
        onTitleEdit?()
    }

    /// Title and details share one font, like the tool popovers; the
    /// details are only quieter in colour. The details stay whole and the
    /// title truncates in the middle, and when even that runs out of room
    /// the details step aside for the title.
    override func layout() {
        super.layout()
        var right = bounds.maxX - Self.trailingInset
        if let accessoryView, !accessoryView.isHidden {
            let size = accessoryView.frame.size
            let inset = ((bounds.height - size.height) / 2).rounded()
            accessoryView.frame.origin = CGPoint(x: bounds.maxX - inset - size.width, y: inset)
            right = accessoryView.frame.minX - Self.accessoryGap
        }
        // Fitting size includes the cell's own padding; the bare intrinsic
        // width makes truncating labels clip their last few points.
        let details = detailsLabel.stringValue.isEmpty ? .zero : detailsLabel.fittingSize
        let title = titleLabel.fittingSize
        func centered(_ x: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            CGRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
        }
        let detailsX = right - details.width
        let fitsDetails = details.width > 0
            && detailsX - Self.titleDetailsGap - leadingInset >= Self.minimumTitleWidth
        detailsLabel.isHidden = !fitsDetails
        if fitsDetails {
            detailsLabel.frame = centered(detailsX, details.width, details.height)
        }
        let titleLimit = (fitsDetails ? detailsX - Self.titleDetailsGap : right) - leadingInset
        titleLabel.isHidden = titleLimit < 24 && !isEditingTitle
        // While editing, the name has all the room there is to grow into.
        let titleWidth = isEditingTitle ? titleLimit : min(title.width, titleLimit)
        titleLabel.frame = centered(leadingInset, max(0, titleWidth), title.height)
    }

    func snapshots() -> (leading: [CaptureViewerSnapshot], trailing: [CaptureViewerSnapshot]) {
        func snapshot(_ label: NSTextField) -> [CaptureViewerSnapshot] {
            guard !label.isHidden,
                  label.bounds.width > 0,
                  let rep = label.bitmapImageRepForCachingDisplay(in: label.bounds) else { return [] }
            label.cacheDisplay(in: label.bounds, to: rep)
            guard let image = rep.cgImage else { return [] }
            return [CaptureViewerSnapshot(image: image, frame: label.convert(label.bounds, to: nil))]
        }
        return (snapshot(titleLabel), snapshot(detailsLabel))
    }

    private static func makeLabel(
        color: NSColor,
        truncation: NSLineBreakMode
    ) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = color
        label.lineBreakMode = truncation
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        // On the title: a click edits the name, a drag still moves the window.
        if event.clickCount == 1, !titleLabel.isHidden,
           titleLabel.frame.contains(convert(event.locationInWindow, from: nil)) {
            let start = event.locationInWindow
            while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
                if next.type == .leftMouseUp {
                    beginEditingTitle()
                    return
                }
                if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) > 3 {
                    window.performDrag(with: event)
                    return
                }
            }
            return
        }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize":
                window.performMiniaturize(nil)
            case "None":
                break
            default:
                window.performZoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }
}

@MainActor
private final class CaptureViewerAnimatedImageView: NSImageView {
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

private struct CaptureViewerShadow {
    var opacity: Float
    var radius: CGFloat
    var offset: CGSize
}

private struct CaptureViewerTrafficLight {
    let image: CGImage
    /// Button frame measured from the window's top-left corner.
    let frameFromTopLeft: CGRect
}

@MainActor
private enum CaptureViewerStyle {
    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func mediaBorderColor(for appearance: NSAppearance) -> CGColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.1).cgColor
            : NSColor.black.withAlphaComponent(0.08).cgColor
    }

    /// Fitted to screenshots of an active macOS 26 window with a unified
    /// toolbar, so the overlay's shadow lands on the system's own.
    static func windowShadow(for appearance: NSAppearance) -> CaptureViewerShadow {
        CaptureViewerShadow(
            opacity: isDark(appearance) ? 0.71 : 0.395,
            radius: 20,
            offset: CGSize(width: 0, height: -18)
        )
    }

    /// Darkness measured right under the window's bottom edge.
    static func windowShadowPeakDarkness(for appearance: NSAppearance) -> CGFloat {
        isDark(appearance) ? 0.46 : 0.26
    }

    /// The system's one-pixel line just outside the window edge.
    static func windowOuterOutlineColor(for appearance: NSAppearance) -> CGColor {
        NSColor.black.withAlphaComponent(isDark(appearance) ? 0.9 : 0.19).cgColor
    }

    /// Dark windows also draw a faint light edge just inside the frame.
    static func windowInnerHighlightColor(for appearance: NSAppearance) -> CGColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.25).cgColor
            : NSColor.clear.cgColor
    }

    static func windowBackgroundColor(for appearance: NSAppearance) -> CGColor {
        var color = NSColor.windowBackgroundColor.cgColor
        appearance.performAsCurrentDrawingAppearance {
            color = NSColor.windowBackgroundColor.cgColor
        }
        return color
    }
}

// MARK: - Transition overlay

private struct CaptureViewerTransitionGeometry {
    var backdropFrame: CGRect
    var backdropCornerRadius: CGFloat
    var mediaFrame: CGRect
    var mediaCornerRadius: CGFloat
    var backdropOpacity: Float
    var tintOpacity: Float
    /// Starts as the thumbnail's shadow and becomes the window's.
    var shadow: CaptureViewerShadow

    func offsetBy(dx: CGFloat, dy: CGFloat) -> CaptureViewerTransitionGeometry {
        var geometry = self
        geometry.backdropFrame = backdropFrame.offsetBy(dx: dx, dy: dy)
        geometry.mediaFrame = mediaFrame.offsetBy(dx: dx, dy: dy)
        return geometry
    }
}

@MainActor
private final class CaptureViewerTransitionWindow: NSPanel {
    private let transitionView: CaptureViewerTransitionView

    init(
        screen: NSScreen,
        image: CGImage,
        layout: CaptureViewerLayout,
        tools: [CaptureViewerTool],
        timeline: CaptureViewerTimelineSnapshot?,
        appearance: NSAppearance,
        geometry: CaptureViewerTransitionGeometry
    ) {
        transitionView = CaptureViewerTransitionView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            image: image,
            layout: layout,
            tools: tools,
            timeline: timeline,
            scale: screen.backingScaleFactor,
            appearance: appearance
        )
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: false)
        contentView = transitionView
        WindowConfiguration.apply(.passive, to: self, captureRole: .previewVisual)
        // A normal-level window ordered right below the real viewer window,
        // so the viewer can simply fade in on top of it.
        isFloatingPanel = false
        level = .normal
        transitionView.apply(local(geometry))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setTopBarItems(
        leading: [CaptureViewerTrafficLight],
        trailing: [CaptureViewerTrafficLight]
    ) {
        transitionView.setTopBarItems(leading: leading, trailing: trailing)
    }

    func animate(
        from start: CaptureViewerTransitionGeometry,
        to end: CaptureViewerTransitionGeometry,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        transitionView.animate(
            from: local(start),
            to: local(end),
            duration: duration,
            timing: timing
        )
    }

    func setShadowWeight(_ weight: Float) {
        transitionView.setShadowWeight(weight)
    }

    private func local(_ geometry: CaptureViewerTransitionGeometry) -> CaptureViewerTransitionGeometry {
        geometry.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }
}

@MainActor
private final class CaptureViewerTransitionView: NSView {
    private let shadowLayer = CALayer()
    private let backdropLayer = CALayer()
    private let outlineLayer = CALayer()
    private let trafficLightsLayer = CALayer()
    /// Pinned to the window's top-right corner, for the details line.
    private let trailingTopBarLayer = CALayer()
    private let toolbarLayer: CaptureViewerToolbarLayer
    private let timelineLayer = CALayer()
    private let timelineHeight: CGFloat
    private let timelineOffset: CGFloat
    private let mediaLayer = CALayer()
    private let tintLayer = CALayer()
    private let scale: CGFloat
    private var hairline: CGFloat { 1 / max(1, scale) }

    init(
        frame frameRect: NSRect,
        image: CGImage,
        layout: CaptureViewerLayout,
        tools: [CaptureViewerTool],
        timeline: CaptureViewerTimelineSnapshot?,
        scale: CGFloat,
        appearance: NSAppearance
    ) {
        self.scale = scale
        timelineHeight = timeline?.size.height ?? 0
        timelineOffset = layout.bottomBarHeight
        toolbarLayer = CaptureViewerToolbarLayer(
            layout: layout,
            tools: tools,
            appearance: appearance,
            scale: scale
        )
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        shadowLayer.frame = bounds
        shadowLayer.shadowColor = NSColor.black.cgColor
        layer?.addSublayer(shadowLayer)

        backdropLayer.backgroundColor = CaptureViewerStyle.windowBackgroundColor(for: appearance)
        backdropLayer.borderColor = CaptureViewerStyle.windowInnerHighlightColor(for: appearance)
        backdropLayer.borderWidth = 1
        backdropLayer.masksToBounds = true
        layer?.addSublayer(backdropLayer)

        outlineLayer.borderColor = CaptureViewerStyle.windowOuterOutlineColor(for: appearance)
        outlineLayer.borderWidth = 1 / max(1, scale)
        layer?.addSublayer(outlineLayer)

        // Below the media, so the lights are uncovered as the top bar opens.
        trafficLightsLayer.anchorPoint = CGPoint(x: 0, y: 1)
        layer?.addSublayer(trafficLightsLayer)
        trailingTopBarLayer.anchorPoint = CGPoint(x: 1, y: 1)
        layer?.addSublayer(trailingTopBarLayer)
        // Same for the tool keys, pinned to the window's bottom-left corner.
        toolbarLayer.anchorPoint = .zero
        layer?.addSublayer(toolbarLayer)
        // And a video's timeline just above them. Its ends keep their shape
        // while the middle stretches with the window.
        if let timeline {
            timelineLayer.anchorPoint = .zero
            timelineLayer.contents = timeline.image
            timelineLayer.contentsScale = scale
            timelineLayer.contentsGravity = .resize
            let cap = min(timeline.capWidth / max(1, timeline.size.width), 0.45)
            timelineLayer.contentsCenter = CGRect(x: cap, y: 0, width: 1 - cap * 2, height: 1)
            layer?.addSublayer(timelineLayer)
        }

        mediaLayer.contents = image
        mediaLayer.contentsGravity = .resize
        mediaLayer.contentsScale = scale
        mediaLayer.minificationFilter = .trilinear
        mediaLayer.magnificationFilter = .linear
        mediaLayer.masksToBounds = true
        mediaLayer.borderColor = CaptureViewerStyle.mediaBorderColor(for: appearance)
        mediaLayer.borderWidth = 1 / max(1, scale)
        layer?.addSublayer(mediaLayer)

        tintLayer.backgroundColor = NSColor.black.cgColor
        tintLayer.masksToBounds = true
        layer?.addSublayer(tintLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// `leading` frames are measured from the window's top-left corner and
    /// `trailing` ones from its top-right (so their x is negative).
    func setTopBarItems(
        leading: [CaptureViewerTrafficLight],
        trailing: [CaptureViewerTrafficLight]
    ) {
        fill(trafficLightsLayer, with: leading, anchoredRight: false)
        fill(trailingTopBarLayer, with: trailing, anchoredRight: true)
    }

    private func fill(
        _ container: CALayer,
        with lights: [CaptureViewerTrafficLight],
        anchoredRight: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let height = lights.map(\.frameFromTopLeft.maxY).max() ?? 0
        let minX = anchoredRight ? (lights.map(\.frameFromTopLeft.minX).min() ?? 0) : 0
        let maxX = anchoredRight ? 0 : (lights.map(\.frameFromTopLeft.maxX).max() ?? 0)
        container.bounds = CGRect(x: minX, y: 0, width: maxX - minX, height: height)
        container.sublayers?.forEach { $0.removeFromSuperlayer() }
        for light in lights {
            let lightLayer = CALayer()
            lightLayer.contents = light.image
            lightLayer.contentsScale = scale
            lightLayer.contentsGravity = .resize
            lightLayer.frame = CGRect(
                x: light.frameFromTopLeft.minX,
                y: height - light.frameFromTopLeft.maxY,
                width: light.frameFromTopLeft.width,
                height: light.frameFromTopLeft.height
            )
            container.addSublayer(lightLayer)
        }
        CATransaction.commit()
    }

    func apply(_ geometry: CaptureViewerTransitionGeometry) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = geometry.backdropFrame
        backdropLayer.cornerRadius = geometry.backdropCornerRadius
        backdropLayer.opacity = geometry.backdropOpacity
        outlineLayer.frame = outlineFrame(for: geometry)
        outlineLayer.cornerRadius = geometry.backdropCornerRadius + hairline
        outlineLayer.opacity = geometry.backdropOpacity
        trafficLightsLayer.position = topLeft(of: geometry.backdropFrame)
        trafficLightsLayer.opacity = geometry.backdropOpacity
        trailingTopBarLayer.position = topRight(of: geometry.backdropFrame)
        trailingTopBarLayer.opacity = geometry.backdropOpacity
        toolbarLayer.position = geometry.backdropFrame.origin
        toolbarLayer.opacity = geometry.backdropOpacity
        toolbarLayer.layoutKeys(
            forWindowWidth: geometry.backdropFrame.width,
            allowsCompression: true
        )
        timelineLayer.frame = timelineFrame(for: geometry.backdropFrame)
        timelineLayer.opacity = geometry.backdropOpacity
        shadowLayer.shadowPath = Self.roundedPath(
            geometry.backdropFrame,
            radius: geometry.backdropCornerRadius
        )
        shadowLayer.shadowOpacity = geometry.shadow.opacity
        shadowLayer.shadowRadius = geometry.shadow.radius
        shadowLayer.shadowOffset = geometry.shadow.offset
        for layer in [mediaLayer, tintLayer] {
            layer.frame = geometry.mediaFrame
            layer.cornerRadius = geometry.mediaCornerRadius
        }
        tintLayer.opacity = geometry.tintOpacity
        CATransaction.commit()
    }

    func animate(
        from start: CaptureViewerTransitionGeometry,
        to end: CaptureViewerTransitionGeometry,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        apply(end)

        backdropLayer.add(
            Self.frameAnimation(
                from: start.backdropFrame,
                to: end.backdropFrame,
                fromRadius: start.backdropCornerRadius,
                toRadius: end.backdropCornerRadius,
                fromOpacity: start.backdropOpacity,
                toOpacity: end.backdropOpacity,
                duration: duration,
                timing: timing
            ),
            forKey: "viewer-backdrop"
        )
        outlineLayer.add(
            Self.frameAnimation(
                from: outlineFrame(for: start),
                to: outlineFrame(for: end),
                fromRadius: start.backdropCornerRadius + hairline,
                toRadius: end.backdropCornerRadius + hairline,
                fromOpacity: start.backdropOpacity,
                toOpacity: end.backdropOpacity,
                duration: duration,
                timing: timing
            ),
            forKey: "viewer-outline"
        )

        let lightsPosition = CABasicAnimation(keyPath: #keyPath(CALayer.position))
        lightsPosition.fromValue = NSValue(point: topLeft(of: start.backdropFrame))
        lightsPosition.toValue = NSValue(point: topLeft(of: end.backdropFrame))
        let lightsOpacity = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        lightsOpacity.fromValue = start.backdropOpacity
        lightsOpacity.toValue = end.backdropOpacity
        let lights = CAAnimationGroup()
        lights.animations = [lightsPosition, lightsOpacity]
        lights.duration = duration
        lights.timingFunction = timing
        trafficLightsLayer.add(lights, forKey: "viewer-traffic-lights")
        let trailingPosition = CABasicAnimation(keyPath: #keyPath(CALayer.position))
        trailingPosition.fromValue = NSValue(point: topRight(of: start.backdropFrame))
        trailingPosition.toValue = NSValue(point: topRight(of: end.backdropFrame))
        let trailing = CAAnimationGroup()
        trailing.animations = [trailingPosition, lightsOpacity]
        trailing.duration = duration
        trailing.timingFunction = timing
        trailingTopBarLayer.add(trailing, forKey: "viewer-top-bar-trailing")

        let toolbarPosition = CABasicAnimation(keyPath: #keyPath(CALayer.position))
        toolbarPosition.fromValue = NSValue(point: start.backdropFrame.origin)
        toolbarPosition.toValue = NSValue(point: end.backdropFrame.origin)
        let toolbarOpacity = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        toolbarOpacity.fromValue = start.backdropOpacity
        toolbarOpacity.toValue = end.backdropOpacity
        let toolbar = CAAnimationGroup()
        toolbar.animations = [toolbarPosition, toolbarOpacity]
        toolbar.duration = duration
        toolbar.timingFunction = timing
        toolbarLayer.add(toolbar, forKey: "viewer-toolbar")
        toolbarLayer.animateKeys(
            fromWindowWidth: start.backdropFrame.width,
            toWindowWidth: end.backdropFrame.width,
            duration: duration,
            timing: timing
        )
        if timelineHeight > 0 {
            let from = timelineFrame(for: start.backdropFrame)
            let to = timelineFrame(for: end.backdropFrame)
            let position = CABasicAnimation(keyPath: #keyPath(CALayer.position))
            position.fromValue = NSValue(point: from.origin)
            position.toValue = NSValue(point: to.origin)
            let bounds = CABasicAnimation(keyPath: #keyPath(CALayer.bounds))
            bounds.fromValue = NSValue(rect: CGRect(origin: .zero, size: from.size))
            bounds.toValue = NSValue(rect: CGRect(origin: .zero, size: to.size))
            let timeline = CAAnimationGroup()
            timeline.animations = [position, bounds, toolbarOpacity]
            timeline.duration = duration
            timeline.timingFunction = timing
            timelineLayer.add(timeline, forKey: "viewer-timeline")
        }

        mediaLayer.add(
            Self.frameAnimation(
                from: start.mediaFrame,
                to: end.mediaFrame,
                fromRadius: start.mediaCornerRadius,
                toRadius: end.mediaCornerRadius,
                duration: duration,
                timing: timing
            ),
            forKey: "viewer-media"
        )
        // The thumbnail's light hairline becomes the viewer's media outline.
        let border = CABasicAnimation(keyPath: #keyPath(CALayer.borderColor))
        border.fromValue = NSColor.white.withAlphaComponent(
            ScreenshotFeedbackStyle.thumbnailBorderOpacity
        ).cgColor
        border.toValue = mediaLayer.borderColor
        border.duration = duration
        border.timingFunction = timing
        mediaLayer.add(border, forKey: "viewer-media-border")
        tintLayer.add(
            Self.frameAnimation(
                from: start.mediaFrame,
                to: end.mediaFrame,
                fromRadius: start.mediaCornerRadius,
                toRadius: end.mediaCornerRadius,
                fromOpacity: start.tintOpacity,
                toOpacity: end.tintOpacity,
                duration: duration,
                timing: timing
            ),
            forKey: "viewer-tint"
        )

        let shadowPath = CABasicAnimation(keyPath: #keyPath(CALayer.shadowPath))
        shadowPath.fromValue = Self.roundedPath(
            start.backdropFrame,
            radius: start.backdropCornerRadius
        )
        shadowPath.toValue = Self.roundedPath(
            end.backdropFrame,
            radius: end.backdropCornerRadius
        )
        let shadowOpacity = CABasicAnimation(keyPath: #keyPath(CALayer.shadowOpacity))
        shadowOpacity.fromValue = start.shadow.opacity
        shadowOpacity.toValue = end.shadow.opacity
        let shadowRadius = CABasicAnimation(keyPath: #keyPath(CALayer.shadowRadius))
        shadowRadius.fromValue = start.shadow.radius
        shadowRadius.toValue = end.shadow.radius
        let shadowOffset = CABasicAnimation(keyPath: #keyPath(CALayer.shadowOffset))
        shadowOffset.fromValue = NSValue(size: start.shadow.offset)
        shadowOffset.toValue = NSValue(size: end.shadow.offset)
        let shadowGroup = CAAnimationGroup()
        shadowGroup.animations = [shadowPath, shadowOpacity, shadowRadius, shadowOffset]
        shadowGroup.duration = duration
        shadowGroup.timingFunction = timing
        shadowLayer.add(shadowGroup, forKey: "viewer-shadow")
    }

    /// Scales only the overlay's shadow; everything else stays opaque until
    /// the real window fully covers it.
    func setShadowWeight(_ weight: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.opacity = weight
        CATransaction.commit()
    }

    private func outlineFrame(for geometry: CaptureViewerTransitionGeometry) -> CGRect {
        geometry.backdropFrame.insetBy(dx: -hairline, dy: -hairline)
    }

    /// The timeline's row: the window's width, just above the tool keys.
    private func timelineFrame(for backdrop: CGRect) -> CGRect {
        CGRect(x: backdrop.minX, y: backdrop.minY + timelineOffset, width: backdrop.width, height: timelineHeight)
    }

    private func topLeft(of rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX, y: rect.maxY)
    }

    private func topRight(of rect: CGRect) -> CGPoint {
        CGPoint(x: rect.maxX, y: rect.maxY)
    }

    private static func frameAnimation(
        from startFrame: CGRect,
        to endFrame: CGRect,
        fromRadius: CGFloat,
        toRadius: CGFloat,
        fromOpacity: Float? = nil,
        toOpacity: Float? = nil,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) -> CAAnimation {
        let bounds = CABasicAnimation(keyPath: #keyPath(CALayer.bounds))
        bounds.fromValue = NSValue(rect: CGRect(origin: .zero, size: startFrame.size))
        bounds.toValue = NSValue(rect: CGRect(origin: .zero, size: endFrame.size))

        let position = CABasicAnimation(keyPath: #keyPath(CALayer.position))
        position.fromValue = NSValue(point: CGPoint(x: startFrame.midX, y: startFrame.midY))
        position.toValue = NSValue(point: CGPoint(x: endFrame.midX, y: endFrame.midY))

        let corner = CABasicAnimation(keyPath: #keyPath(CALayer.cornerRadius))
        corner.fromValue = fromRadius
        corner.toValue = toRadius

        var animations: [CAAnimation] = [bounds, position, corner]
        if let fromOpacity, let toOpacity {
            let opacity = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
            opacity.fromValue = fromOpacity
            opacity.toValue = toOpacity
            animations.append(opacity)
        }

        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        group.timingFunction = timing
        return group
    }

    private static func roundedPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let radius = max(0, min(radius, min(rect.width, rect.height) / 2))
        return CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
    }
}

