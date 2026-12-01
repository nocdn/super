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
import SwiftUI
import UniformTypeIdentifiers

enum CaptureViewerMedia {
    /// `fileURL` is set once the capture has been saved to disk.
    case image(CGImage, title: String, fileURL: URL?)
    case video(URL, firstFrame: CGImage)
    case animatedImage(URL, firstFrame: CGImage)
    /// Sound alone, with how many sound tracks it has. It shows no media,
    /// just its timeline (see CaptureViewerLayout.showsMedia).
    case audio(URL, audioTracks: Int)

    /// Sound has nothing to show; a clear pixel stands in for flights.
    var posterImage: CGImage {
        switch self {
        case .image(let image, _, _): return image
        case .video(_, let firstFrame): return firstFrame
        case .animatedImage(_, let firstFrame): return firstFrame
        case .audio: return Self.blankPoster
        }
    }

    private static let blankPoster: CGImage = {
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        return context!.makeImage()!
    }()

    var title: String {
        switch self {
        case .image(_, let title, _): return title
        case .video(let url, _), .animatedImage(let url, _), .audio(let url, _):
            return url.deletingPathExtension().lastPathComponent
        }
    }

    var fileURL: URL? {
        switch self {
        case .image(_, _, let url): return url
        case .video(let url, _), .animatedImage(let url, _), .audio(let url, _): return url
        }
    }

    /// A photo, video or sound file on disk, with an error if it cannot be read.
    init(file url: URL) async throws {
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .audio) == true {
            guard let audio = await Self.audio(at: url) else { throw MediaOpenError.unreadable }
            self = audio
            return
        }
        if type?.conforms(to: .movie) == true || type?.conforms(to: .audiovisualContent) == true {
            let asset = AVURLAsset(url: url)
            // Some movie containers carry sound alone. Check tracks before
            // asking for a frame, so decoder failures retain their real error.
            if try await asset.loadTracks(withMediaType: .video).isEmpty {
                guard let audio = await Self.audio(at: url) else { throw MediaOpenError.unreadable }
                self = audio
                return
            }
            let firstFrame = try await VideoFrameService.image(from: asset)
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
              ] as CFDictionary) else { throw MediaOpenError.unreadable }
        // A GIF of more than one frame plays, as one from a corner preview does.
        if type?.conforms(to: .gif) == true, CGImageSourceGetCount(source) > 1 {
            self = .animatedImage(url, firstFrame: image)
            return
        }
        self = .image(image, title: url.deletingPathExtension().lastPathComponent, fileURL: url)
    }

    private enum MediaOpenError: LocalizedError {
        case unreadable

        var errorDescription: String? {
            "Snap couldn't read this file. It may be damaged or use an unsupported format."
        }
    }

    /// Sound on disk, or `nil` without a sound track AVFoundation can play.
    private static func audio(at url: URL) async -> CaptureViewerMedia? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
              (try? await asset.load(.isPlayable)) == true
        else { return nil }
        return .audio(url, audioTracks: tracks.count)
    }

    var pixelSize: CGSize {
        CGSize(width: posterImage.width, height: posterImage.height)
    }

    var isVideo: Bool {
        if case .video = self { return true }
        return false
    }

    var isAudio: Bool {
        if case .audio = self { return true }
        return false
    }

    /// The bottom row: markup tools for images, video tools for videos
    /// (Volume only when there is sound), and the few that apply to sound.
    func tools(audioTracks: Int) -> [CaptureViewerTool] {
        if isAudio { return CaptureViewerTool.audioTools }
        guard isVideo else { return CaptureViewerTool.photoTools }
        return CaptureViewerTool.videoTools.filter { $0 != .volume || audioTracks > 0 }
    }

    /// How many sound tracks a video (or sound file) has. Asked of a video
    /// as the viewer opens, before its tool keys are laid out; a local file
    /// answers in moments.
    var audioTrackCount: Int {
        if case .audio(_, let count) = self { return count }
        guard case .video(let url, _) = self else { return 0 }
        let answer = CaptureViewerAudioCheck()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            answer.value = (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count) ?? 0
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

/// One capture in a viewer window: its editor, and what the top bar says
/// about it.
@MainActor
private final class CaptureViewerTab {
    let id = UUID()
    let media: CaptureViewerMedia
    let tools: [CaptureViewerTool]
    let viewerView: CaptureViewerContentView
    var cropRect = CaptureViewerCropGeometry.full
    var duration: TimeInterval?
    /// Where its file is now: a rename or a saved trim can move it.
    var currentFileURL: URL?
    /// How big its media showed when it was last in front.
    var mediaAreaSize: CGSize?

    init(media: CaptureViewerMedia, tools: [CaptureViewerTool], viewerView: CaptureViewerContentView) {
        self.media = media
        self.tools = tools
        self.viewerView = viewerView
    }

    /// Its file's own name, once it has one: a title passed in can be
    /// stale (the preview renamed since).
    var title: String { fileURL?.deletingPathExtension().lastPathComponent ?? media.title }
    var fileURL: URL? { currentFileURL ?? media.fileURL }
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
        // A viewer already open takes it as a new tab, flying in there.
        if let open = frontmostController {
            open.addTab(media, flyingFrom: (sourceFrame, sourceCornerRadius, sourceTintOpacity, hideSource))
            return
        }
        let controller = CaptureViewerWindowController(media: media, screen: screen)
        openControllers.append(controller)
        controller.present(
            from: sourceFrame,
            sourceCornerRadius: sourceCornerRadius,
            sourceTintOpacity: sourceTintOpacity,
            hideSource: hideSource
        )
    }

    /// A capture to open from its corner preview: what it is, where its
    /// thumbnail is (global coordinates), and how to hide the thumbnail
    /// once the flight covers it.
    struct Opening {
        let media: CaptureViewerMedia
        let sourceFrame: CGRect
        let sourceCornerRadius: CGFloat
        let sourceTintOpacity: Float
        let screen: NSScreen
        let hideSource: () -> Void
    }

    /// Several captures at once (oldest first), each in its own tab of one
    /// window: the newest flies in from its thumbnail and shows, the others
    /// wait in the tabs before it. Every thumbnail goes as the flight starts.
    static func open(_ openings: [Opening]) {
        guard let newest = openings.last else { return }
        let others = openings.dropLast()
        let hideAll = {
            others.forEach { $0.hideSource() }
            newest.hideSource()
        }
        if let open = frontmostController {
            for opening in others {
                open.addTab(opening.media, flyingFrom: nil)
            }
            open.addTab(newest.media, flyingFrom: (newest.sourceFrame, newest.sourceCornerRadius, newest.sourceTintOpacity, hideAll))
            return
        }
        let controller = CaptureViewerWindowController(media: newest.media, screen: newest.screen)
        openControllers.append(controller)
        controller.insertTabsBeforeFirst(others.map(\.media))
        controller.present(
            from: newest.sourceFrame,
            sourceCornerRadius: newest.sourceCornerRadius,
            sourceTintOpacity: newest.sourceTintOpacity,
            hideSource: hideAll
        )
    }

    /// Opens a photo or video file (from Finder's Markup item) in a plain
    /// window, as other apps open documents; one already open comes forward.
    static func open(file url: URL) async {
        await open(files: [url])
    }

    /// Opens photo, video and sound files (selected in Finder) as tabs, in order,
    /// the last one showing: joining the viewer in front, or in a new plain
    /// window, as other apps open documents. Ones already open come forward.
    static func open(files urls: [URL]) async {
        var seen: Set<URL> = []
        let urls = urls.map(\.standardizedFileURL).filter { seen.insert($0).inserted }
        var alreadyOpen: (CaptureViewerWindowController, CaptureViewerTab)?
        var media: [CaptureViewerMedia] = []
        for url in urls {
            if let found = openControllers.lazy.compactMap({ controller in
                controller.tabs.first { $0.fileURL?.standardizedFileURL == url }.map { (controller, $0) }
            }).first {
                alreadyOpen = found
            } else if let item = await loadMedia(file: url) {
                media.append(item)
            }
        }
        guard let newest = media.last else {
            guard let (controller, tab) = alreadyOpen else { return }
            controller.select(tab, animated: true)
            controller.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let open = frontmostController {
            for item in media {
                open.addTab(item, flyingFrom: nil, isFile: true)
            }
            return
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let controller = CaptureViewerWindowController(media: newest, screen: screen)
        openControllers.append(controller)
        controller.insertTabsBeforeFirst(Array(media.dropLast()))
        controller.tabs.forEach { $0.viewerView.markNeverCopied() }
        controller.presentPlainly()
    }

    /// All file-opening routes report the underlying error instead of only
    /// beeping (Finder Markup, the shortcut, Open, and media replacement).
    private static func loadMedia(file url: URL) async -> CaptureViewerMedia? {
        do {
            let media = try await CaptureViewerMedia(file: url)
            SnapLog.info(.capture, "editor opened \(url.lastPathComponent)")
            return media
        } catch {
            SnapLog.error(.capture, "editor open failed; source=\(url.lastPathComponent); error=\((error as NSError).description)")
            let alert = NSAlert()
            alert.messageText = "Couldn't Open \(url.lastPathComponent)"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.keyWindow {
                alert.beginSheetModal(for: window) { _ in }
            } else {
                alert.runModal()
            }
            return nil
        }
    }

    /// The viewer most recently in front, which new captures join as tabs.
    private static var frontmostController: CaptureViewerWindowController? {
        let visible = openControllers.filter { $0.window.isVisible && !$0.isClosing }
        let ordered = NSApp.orderedWindows
        return visible.min { a, b in
            (ordered.firstIndex(of: a.window) ?? .max) < (ordered.firstIndex(of: b.window) ?? .max)
        }
    }

    /// Something a viewer shows: a capture with its own editor, file and
    /// undo history. A window holds one or more, as tabs.
    private var tabs: [CaptureViewerTab]
    private var selectedTab: CaptureViewerTab
    private let tabBar = CaptureViewerTabBarView()
    private var isClosing = false
    private let scale: CGFloat
    private var media: CaptureViewerMedia { selectedTab.media }
    private var tools: [CaptureViewerTool] { selectedTab.tools }
    private var viewerView: CaptureViewerContentView { selectedTab.viewerView }
    private var layout: CaptureViewerLayout { selectedTab.viewerView.viewerLayout }
    private let screen: NSScreen
    private let window: CaptureViewerWindow
    /// The capture flying into a new tab, and the media it lands on.
    private var tabFlight: (window: NSWindow, tab: CaptureViewerTab)?
    private var transitionWindow: CaptureViewerTransitionWindow?
    private var pendingHideSource: (() -> Void)?
    private var focusRestoration: ApplicationFocusRestoration?
    private var activationObserver: NSObjectProtocol?
    private var handoffLink: CADisplayLink?
    private var handoffStart: CFTimeInterval = 0
    private var handoffDuration: CFTimeInterval = 0
    /// The showing tab's applied crop and length, for the top bar's
    /// details, and where its file is now.
    private var cropRect: CGRect {
        get { selectedTab.cropRect }
        set { selectedTab.cropRect = newValue }
    }
    private var duration: TimeInterval? {
        get { selectedTab.duration }
        set { selectedTab.duration = newValue }
    }
    private var currentFileURL: URL? {
        get { selectedTab.currentFileURL }
        set { selectedTab.currentFileURL = newValue }
    }
    /// Copies a cropped part of a capture as a new capture: the flash and
    /// the flight into a corner preview, as if that area had been captured.
    /// `sourceFrame` is where it is on screen; `title` names what it's from.
    static var onCapture: ((_ image: CGImage, _ sourceFrame: CGRect, _ title: String) -> Void)?
    /// Keeps a clipboard that holds a capture's file pointing at it once
    /// the viewer renames it.
    static var onFileMoved: ((_ from: URL, _ to: URL) -> Void)?
    /// Measure mode's tightening for a crop drawn while measuring: the unit
    /// rect (y up) drawn on `image`, closed in around the edges inside it,
    /// or `nil` if there are none.
    static var measureCrop: ((_ image: CGImage, _ unitRect: CGRect) async -> CGRect?)?

    private init(media: CaptureViewerMedia, screen: NSScreen) {
        self.screen = screen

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
        self.scale = scale
        self.window = window
        let tab = Self.makeTab(media, in: window, scale: scale)
        tabs = [tab]
        selectedTab = tab
        let layout = tab.viewerView.viewerLayout
        let viewerView = tab.viewerView
        super.init()

        window.title = tab.title
        window.titlebarSeparatorStyle = .none
        // Only the top bar moves the window; the media and bottom bar keep
        // their clicks and drags for zooming, panning and the tools.
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.minSize = layout.minimumWindowSize
        window.delegate = self
        // The keys go to whichever tab is showing.
        window.onToolShortcut = { [weak self] event in
            self?.viewerView.handleToolShortcut(event) ?? false
        }
        window.onSpace = { [weak self] isDown in
            self?.viewerView.setPanOverride(isDown) ?? false
        }
        window.onSave = { [weak self] in self?.viewerView.save() ?? false }
        window.onSaveCopy = { [weak self] in self?.viewerView.saveCopy() ?? false }
        window.onCopy = { [weak self] in self?.viewerView.copy() ?? false }
        window.onRename = { [weak self] in self?.viewerView.beginRenaming() ?? false }
        window.onAirDrop = { [weak self] in self?.viewerView.airDrop() ?? false }
        // Copy what's there (or the crop being drawn) and go, without saving:
        // the tab closes, or the window with its last.
        window.onCopyAndClose = { [weak self] in
            guard let self, self.viewerView.copy() else { return false }
            if !self.closeSelectedTab() {
                self.window.performClose(nil)
            }
            return true
        }
        window.onEscape = { [weak self, weak window] in
            guard self?.viewerView.clearToolSelection() != true else { return }
            window?.performClose(nil)
        }
        window.onCloseTab = { [weak self] in self?.closeSelectedTab() ?? false }
        window.onOpenFile = { [weak self] in self?.chooseFiles() }
        window.onSwitchTab = { [weak self] step in self?.selectTab(offsetBy: step) ?? false }
        tabBar.onSelect = { [weak self] id in
            guard let self, let tab = self.tabs.first(where: { $0.id == id }) else { return }
            self.select(tab, animated: true)
        }
        tabBar.onClose = { [weak self] id in
            guard let self, let tab = self.tabs.first(where: { $0.id == id }) else { return }
            self.close(tab)
        }
        tabBar.onAdd = { [weak self] in self?.chooseFiles() }
        window.contentView = viewerView
        window.initialFirstResponder = viewerView.preferredFirstResponder
        configure(tab)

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
        // Save and Copy fly in with the top bar, not after it.
        if let controls = viewerView.saveControlsForFlight() {
            let size = window.frame.size
            transitionWindow.setTrailingAccessory(controls.view, frameFromTopRight: CGRect(
                x: controls.frameInWindow.minX - size.width,
                y: size.height - controls.frameInWindow.maxY,
                width: controls.frameInWindow.width,
                height: controls.frameInWindow.height
            ))
        }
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
        Self.publishEditorWindows()
    }

    /// The editor windows on screen. To captures they're like any app's
    /// windows (picked colours, Capture Window), unlike Snap's overlays.
    static var editorWindowNumbers: Set<Int> {
        Set(openControllers.filter { !$0.isClosing && $0.window.isVisible && $0.window.windowNumber > 0 }.map(\.window.windowNumber))
    }

    /// Told when editor windows open or close.
    static var onEditorWindowsChange: ((Set<Int>) -> Void)?

    private static func publishEditorWindows() {
        onEditorWindowsChange?(editorWindowNumbers)
    }

    private func showInfo(duration: TimeInterval?) {
        showInfo(for: selectedTab, duration: duration)
    }

    /// A tab's name and details in its top bar (and on its tab).
    private func showInfo(for tab: CaptureViewerTab, duration: TimeInterval?) {
        tab.duration = duration
        let media = tab.media
        let pixelSize = CGSize(
            width: (media.pixelSize.width * tab.cropRect.width).rounded(),
            height: (media.pixelSize.height * tab.cropRect.height).rounded()
        )
        tab.viewerView.setInfo(
            title: tab.title,
            // A capture not saved yet saves as a PNG.
            pathExtension: tab.fileURL?.pathExtension ?? "png",
            details: CaptureViewerInfo.details(
                // Sound has no pixels.
                pixelSize: media.isAudio ? nil : pixelSize,
                duration: duration,
                byteCount: tab.currentFileURL.flatMap { url in
                    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                } ?? media.byteCount
            )
        )
        if tab === selectedTab {
            window.title = tab.title
            refreshTransitionTrafficLights()
        }
        updateTabBar(animated: false)
    }

    // MARK: - Tabs

    /// A capture's editor, sized for the window's chrome.
    private static func makeTab(_ media: CaptureViewerMedia, in window: CaptureViewerWindow, scale: CGFloat) -> CaptureViewerTab {
        let audioTracks = media.audioTrackCount
        let tools = media.tools(audioTracks: audioTracks)
        let layout = CaptureViewerLayout(
            windowCornerRadius: window.systemCornerRadius,
            titlebarHeight: max(0, window.frame.height - window.contentLayoutRect.height),
            naturalMediaSize: CGSize(
                width: CGFloat(media.posterImage.width) / scale,
                height: CGFloat(media.posterImage.height) / scale
            ),
            timelineHeight: media.isVideo || media.isAudio
                ? CaptureViewerLayout.timelineRowHeight(audioTracks: audioTracks, showsFrames: media.isVideo)
                : 0,
            // A video's rows swap, so the window fits the longest.
            toolCount: media.isVideo ? CaptureViewerTool.mostTools : tools.count,
            showsMedia: !media.isAudio
        )
        let view = CaptureViewerContentView(media: media, layout: layout, tools: tools, audioTracks: audioTracks, scale: scale)
        return CaptureViewerTab(media: media, tools: tools, viewerView: view)
    }

    /// Hooks a tab's editor up to its top bar.
    private func configure(_ tab: CaptureViewerTab) {
        let view = tab.viewerView
        view.onVideoChange = { [weak self, weak tab] url, length in
            guard let self, let tab else { return }
            tab.currentFileURL = url
            self.showInfo(for: tab, duration: length)
        }
        view.onFileChange = { [weak self, weak tab] url in
            guard let self, let tab else { return }
            tab.currentFileURL = url
            self.showInfo(for: tab, duration: tab.duration)
        }
        view.onSavedAsAnimation = { [weak self, weak tab] url, replacesTab in
            Task { @MainActor [weak self, weak tab] in
                guard let self, let media = await Self.loadMedia(file: url) else { return }
                self.addTab(media, flyingFrom: nil, isFile: true)
                if replacesTab, let tab { self.close(tab) }
            }
        }
        view.onCropChange = { [weak self, weak tab] rect in
            guard let self, let tab else { return }
            tab.cropRect = rect
            self.showInfo(for: tab, duration: tab.duration)
        }
        if let zoomButton = window.standardWindowButton(.zoomButton) {
            view.setTitlebarLeadingInset(zoomButton.convert(zoomButton.bounds, to: nil).maxX)
        }
        showInfo(for: tab, duration: tab.media.animatedImageDuration)
        if let url = tab.media.fileURL, tab.media.isVideo || tab.media.isAudio {
            Task { @MainActor [weak self, weak tab] in
                guard let duration = try? await AVURLAsset(url: url).load(.duration), let tab else { return }
                self?.showInfo(for: tab, duration: CMTimeGetSeconds(duration))
            }
        }
    }

    private var tabBarHeight: CGFloat { tabs.count > 1 ? CaptureViewerLayout.tabBarRowHeight : 0 }

    private func updateTabBar(animated: Bool) {
        tabBar.setTabs(
            tabs.map { CaptureViewerTabBarView.Tab(id: $0.id, title: $0.title) },
            selectedID: selectedTab.id,
            animated: animated
        )
    }

    /// Shows `tab`: its editor takes the window, which reshapes around it
    /// (keeping its top edge and middle where they are), with the tabs
    /// along its top while there are several.
    private func select(_ tab: CaptureViewerTab, animated: Bool, deferringPlayback: Bool = false) {
        let previous = selectedTab
        let windowFrame = window.frame
        if previous !== tab {
            previous.mediaAreaSize = previous.viewerView.viewerLayout.mediaArea(inWindowOfSize: windowFrame.size).size
            previous.viewerView.willHideTab()
        }
        selectedTab = tab
        let view = tab.viewerView
        view.setTabBarHeight(tabBarHeight)
        view.tabBarView = tabs.count > 1 ? tabBar : nil
        if window.contentView !== view {
            window.contentView = view
        }
        let layout = view.viewerLayout
        window.minSize = layout.minimumWindowSize
        if !window.styleMask.contains(.fullScreen) {
            let target = frame(for: tab, keepingTopOf: windowFrame)
            if target != windowFrame {
                if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.28
                        context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                        window.animator().setFrame(target, display: true)
                    }
                } else {
                    window.setFrame(target, display: true)
                }
            }
        }
        window.title = tab.title
        window.makeFirstResponder(view.preferredFirstResponder)
        updateTabBar(animated: animated)
        if previous !== tab, !deferringPlayback {
            view.didShowTab()
        }
    }

    /// Where the window goes to show `tab`: the size it last had (or its
    /// opening size), its top edge and middle kept, within the screen.
    private func frame(for tab: CaptureViewerTab, keepingTopOf current: CGRect) -> CGRect {
        let layout = tab.viewerView.viewerLayout
        let visible = (window.screen ?? screen).visibleFrame
        let size = tab.mediaAreaSize.map { layout.constrainedWindowSize(from: .zero, proposed: layout.windowSize(forMediaAreaSize: $0)) }
            ?? layout.initialWindowSize(fitting: visible.size)
        var frame = CGRect(
            x: (current.midX - size.width / 2).rounded(),
            y: current.maxY - size.height,
            width: size.width,
            height: size.height
        )
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return frame
    }

    /// Before a new window first shows: captures waiting in tabs ahead of
    /// its own, the window sized for the tab bar and centred again.
    private func insertTabsBeforeFirst(_ media: [CaptureViewerMedia]) {
        guard !media.isEmpty else { return }
        for (index, item) in media.enumerated() {
            let tab = Self.makeTab(item, in: window, scale: scale)
            tabs.insert(tab, at: index)
            configure(tab)
        }
        select(selectedTab, animated: false)
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.origin = CGPoint(x: (visible.midX - frame.width / 2).rounded(), y: (visible.midY - frame.height / 2).rounded())
        window.setFrame(frame, display: false)
    }

    /// A new tab right after the showing one. From a corner preview it
    /// flies in from the thumbnail, landing on the tab's media. A file
    /// opened was never copied, so its Copy starts ready.
    private func addTab(
        _ media: CaptureViewerMedia,
        flyingFrom source: (frame: CGRect, cornerRadius: CGFloat, tintOpacity: Float, hideSource: () -> Void)?,
        isFile: Bool = false
    ) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        let tab = Self.makeTab(media, in: window, scale: scale)
        if isFile {
            tab.viewerView.markNeverCopied()
        }
        let index = (tabs.firstIndex { $0 === selectedTab } ?? tabs.count - 1) + 1
        tabs.insert(tab, at: index)
        configure(tab)
        // Sound has no media to land on.
        let flies = source != nil && !media.isAudio && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        select(tab, animated: true, deferringPlayback: flies)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        guard let source else { return }
        guard flies else {
            source.hideSource()
            return
        }
        fly(media.posterImage, into: tab, from: source)
    }

    /// The thumbnail flies from the corner into the new tab's media, with
    /// the curve and timing of the viewer's opening flight, and the media
    /// shows through once it lands.
    private func fly(
        _ image: CGImage,
        into tab: CaptureViewerTab,
        from source: (frame: CGRect, cornerRadius: CGFloat, tintOpacity: Float, hideSource: () -> Void)
    ) {
        let view = tab.viewerView
        let target = frame(for: tab, keepingTopOf: window.frame)
        let layout = view.viewerLayout
        let media = layout.mediaFrame(inWindowOfSize: target.size).offsetBy(dx: target.minX, dy: target.minY)
        let screenFrame = (window.screen ?? screen).frame
        let overlay = NSPanel(contentRect: screenFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        overlay.setFrame(screenFrame, display: false)
        WindowConfiguration.apply(.passive, to: overlay, captureRole: .previewVisual)
        overlay.isFloatingPanel = false
        overlay.level = window.level
        let root = NSView(frame: CGRect(origin: .zero, size: screenFrame.size))
        root.wantsLayer = true
        overlay.contentView = root
        let imageLayer = CALayer()
        imageLayer.contents = image
        imageLayer.contentsGravity = .resize
        imageLayer.masksToBounds = true
        imageLayer.cornerCurve = .continuous
        let tint = CALayer()
        tint.backgroundColor = NSColor.black.cgColor
        imageLayer.addSublayer(tint)
        root.layer?.addSublayer(imageLayer)
        func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY) }
        let start = local(source.frame)
        let end = local(media)
        let endRadius = layout.mediaCornerRadius(forMediaSize: media.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = start
        imageLayer.cornerRadius = source.cornerRadius
        tint.frame = imageLayer.bounds
        tint.opacity = source.tintOpacity
        CATransaction.commit()
        view.setMediaVisible(false)
        overlay.order(.above, relativeTo: window.windowNumber)
        tabFlight = (overlay, tab)
        CATransaction.flush()
        // Let the overlay show before the thumbnail goes, as the opening does.
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenshotFeedbackStyle.flashLeadInDuration) { [weak self] in
            source.hideSource()
            guard let self, self.tabFlight?.window === overlay else { return }
            let duration = ScreenshotFeedbackStyle.animationDuration
            let timing = ScreenshotFeedbackStyle.animationTimingFunction()
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(timing)
            CATransaction.setCompletionBlock { [weak self] in self?.landTabFlight(overlay) }
            imageLayer.frame = end
            imageLayer.cornerRadius = endRadius
            tint.frame = CGRect(origin: .zero, size: end.size)
            tint.opacity = 0
            CATransaction.commit()
        }
    }

    /// The flying capture has landed: the tab's own media takes over.
    private func landTabFlight(_ overlay: NSWindow) {
        guard let flight = tabFlight, flight.window === overlay else { return }
        tabFlight = nil
        flight.tab.viewerView.setMediaVisible(true)
        flight.tab.viewerView.didShowTab()
        DispatchQueue.main.async { overlay.orderOut(nil) }
    }

    /// ⌘W: closes the showing tab, or the window when it's the last.
    private func closeSelectedTab() -> Bool {
        guard tabs.count > 1 else { return false }
        close(selectedTab)
        return true
    }

    /// The ×: the tab's editor stops and goes; the one beside it shows.
    private func close(_ tab: CaptureViewerTab) {
        guard tabs.count > 1 else {
            window.performClose(nil)
            return
        }
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        if tabFlight?.tab === tab, let overlay = tabFlight?.window {
            tabFlight = nil
            overlay.orderOut(nil)
        }
        tabs.remove(at: index)
        tab.viewerView.willHideTab()
        tab.viewerView.stopPlayback()
        if tab === selectedTab {
            select(tabs[min(index, tabs.count - 1)], animated: true)
        } else {
            // The bar may go, now there's one.
            select(selectedTab, animated: true)
        }
    }

    /// ⌃Tab / ⌘⇧] and back: the next or previous tab, round the ends.
    private func selectTab(offsetBy step: Int) -> Bool {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0 === selectedTab }) else { return false }
        select(tabs[(index + step + tabs.count) % tabs.count], animated: true)
        return true
    }

    /// + or ⌘O: photos, videos and sound files to open, each in a new tab.
    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie, .audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose photos, videos or audio to open in new tabs"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor [weak self] in
                for url in urls {
                    guard let self else { return }
                    if let open = self.tabs.first(where: { $0.fileURL?.standardizedFileURL == url.standardizedFileURL }) {
                        self.select(open, animated: true)
                    } else if let media = await Self.loadMedia(file: url) {
                        self.addTab(media, flyingFrom: nil, isFile: true)
                    }
                }
            }
        }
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

    /// Each tab has its own undo history.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        viewerView.tabUndoManager
    }

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        HotkeyManager.shared.setCaptureViewerKey(false)
        runPendingHideSource()
        removeActivationObserver()
        if let overlay = tabFlight?.window {
            tabFlight = nil
            overlay.orderOut(nil)
        }
        for tab in tabs where tab !== selectedTab {
            tab.viewerView.stopPlayback()
        }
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
            Self.publishEditorWindows()
            guard Self.openControllers.isEmpty else { return }
            focusRestoration?.restore()
        }
    }
}

/// The answer to an audio check, filled in by a background task while the
/// asking thread waits for it.
private nonisolated final class CaptureViewerAudioCheck: @unchecked Sendable {
    var value = 0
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
    /// ⌘⇧S: saves as a copy; whether it could.
    var onSaveCopy: (() -> Bool)?
    /// ⌘C with a crop to copy; returns whether there was one.
    var onCopy: (() -> Bool)?
    /// ⌘⇧C: copies as ⌘C does, then closes; whether anything was copied.
    var onCopyAndClose: (() -> Bool)?
    /// ⌘W; returns whether a tab closed (otherwise the window does).
    var onCloseTab: (() -> Bool)?
    /// ⌘O and the tabs' +.
    var onOpenFile: (() -> Void)?
    /// ⌘R: the name in the title bar, ready to type over, as a click on
    /// it does; whether there was one to edit.
    var onRename: (() -> Bool)?
    /// ⇧⌘R (Finder's own AirDrop key): AirDrop, ready to send the
    /// capture; whether it could.
    var onAirDrop: (() -> Bool)?
    /// ⌃Tab and ⌘⇧] (1), ⌃⇧Tab and ⌘⇧[ (-1); whether there was another tab.
    var onSwitchTab: ((Int) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        // ⌃Tab / ⌃⇧Tab cycle the tabs before anything else sees them (the
        // key view loop, or a title being edited, would take them).
        if event.type == .keyDown, event.keyCode == 48 {
            let plain = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if plain == .control || plain == [.control, .shift],
               onSwitchTab?(plain.contains(.shift) ? -1 : 1) == true {
                return
            }
        }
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
        let plain = modifiers.subtracting([.capsLock, .numericPad, .function])
        if plain == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "c", let onCopyAndClose {
            if !onCopyAndClose() { NSSound.beep() }
            return true
        }
        if plain == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "s", onSaveCopy?() == true {
            return true
        }
        if plain == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "r", let onAirDrop {
            if !onAirDrop() { NSSound.beep() }
            return true
        }
        if plain == [.command, .shift], let key = event.charactersIgnoringModifiers, ["[", "]", "{", "}"].contains(key) {
            if onSwitchTab?(key == "[" || key == "{" ? -1 : 1) == true { return true }
        }
        if modifiers == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                if onCloseTab?() != true { performClose(nil) }
                return true
            case "o":
                onOpenFile?()
                return true
            case "c":
                if onCopy?() == true { return true }
            case "m":
                performMiniaturize(nil)
                return true
            case "s":
                if onSave?() == true { return true }
            case "r":
                if onRename?() == true { return true }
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
    /// The whole frame's size in points (a video saved cropped shrinks it).
    private var fullMediaSize: CGSize
    /// Clips the media to the rounded well, and to the crop for media that
    /// can't show part of itself (animated images).
    private let mediaClipView = NSView()
    private let mediaView: NSView
    private let cropView = CaptureViewerCropView()
    /// The applied crop, what it was when the Crop tool opened, and the part
    /// of the image the well shows right now (all of it while cropping).
    private var appliedCrop = CaptureViewerCropGeometry.full
    private var cropAtToolStart = CaptureViewerCropGeometry.full
    /// The frame for the crop tool to open with, undoing an applied crop.
    private var cropToReopen: CGRect?
    private var measureTask: Task<Void, Never>?
    private var shownRect = CaptureViewerCropGeometry.full
    /// The part whose size the window is laid out for: what shows, except
    /// a video's keyframes zoom within its own crop (the saved size).
    private var layoutRect = CaptureViewerCropGeometry.full
    private var cropAspect = CaptureViewerCropAspect.free
    /// The Crop tool is open (on a photo, or a video's own keys).
    private var isCropping = false
    /// The media's corners go to this radius while cropping.
    private static let croppingMediaCornerRadius: CGFloat = 5
    /// How far the media's corners are from their usual radius (0) to the
    /// cropping one (1), easing between as the tool opens and closes.
    private var mediaCornerCropProgress: CGFloat = 0
    private var mediaCornerTransition: (link: CADisplayLink, startTime: CFTimeInterval?, from: CGFloat, to: CGFloat)?
    /// What a video's crop changes: its own crop, a keyframe's, or one for
    /// a keyframe the crop adds at the playhead (where keyframes already
    /// crop, so it eases in from what's showing there).
    private enum VideoCropTarget: Equatable {
        case video
        case keyframe(UUID)
        case newKeyframe(Double)
    }
    private var videoCropTarget: VideoCropTarget?
    /// While a video saves, the well keeps showing what it showed.
    private var holdsVideoCrop = false
    /// How much of the original frame each side keeps after saves that
    /// cropped the video, for the top bar's size.
    private var videoSavedScale = CGSize(width: 1, height: 1)
    /// Owns the undo steps made while cropping (each drag, aspect and
    /// Reset), so they can all go once the crop is applied or abandoned.
    private let cropStepUndoTarget = NSObject()
    /// The crop options closed for a ⌘-drawn crop, to open again after.
    private var cropOptionsCollapsed = false
    private var shownRectTransition: (
        link: CADisplayLink,
        startTime: CFTimeInterval?,
        fromRect: CGRect,
        toRect: CGRect,
        fromLayout: CGRect,
        toLayout: CGRect,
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
    /// Sound alone edits like a video, less what needs frames: no markup,
    /// crop or snapshots.
    private let isAudio: Bool
    /// What the capture is, for the extensions it can be saved as.
    private let fileKind: CaptureViewerInfo.FileKind
    /// FFmpeg writes .mp3; looked for once, as the viewer opens.
    private let hasFFmpeg = FinderMediaConversionService.ffmpegURL != nil
    private let saveButton: CaptureViewerOptionTile
    /// Joined to Save's trailing side: copies the capture as edited.
    private let copyButton: CaptureViewerOptionTile
    private let saveControls = NSView()
    private var copyFeedbackReset: DispatchWorkItem?
    /// The photo's markup and crop as last saved (nothing, until it is),
    /// and whether Snap wrote its file (so saves overwrite it, rather than
    /// sending someone's own file to the Trash first).
    private var savedAnnotations: [CaptureViewerAnnotation] = []
    /// What the clipboard was last given from here: to begin with the
    /// capture as it came, as it was copied when taken. `nil` for a file
    /// opened from Finder or ⌘O, which was never copied.
    private var copiedContent: CopiedContent? = CopiedContent()
    /// Saves that changed a video's frames, which a copy (its file) carries.
    private var videoSaveCount = 0
    private var savedCrop = CaptureViewerCropGeometry.full
    private var savedFileIsOwn = false
    private var saveState = SaveState.idle
    /// How far a conversion has got, while Converting shows it.
    private var convertingPercent: Int?
    /// What the joined buttons say and show.
    private let saveLabel = CaptureViewerTileLabelModel(text: SaveState.idle.title)
    private let copyLabel = CaptureViewerTileLabelModel()
    /// Saving shows for at least this long, so its words can be read.
    private static let minimumSavingTime: TimeInterval = 0.6
    /// The capture's file, if it has one yet.
    private var fileURL: URL?
    /// The file shown and the length to show for it (the kept range while
    /// trimming), for the top bar.
    var onVideoChange: ((URL, TimeInterval) -> Void)?
    /// The capture was renamed, or saved somewhere for the first time.
    var onFileChange: ((URL) -> Void)?
    /// A video saved as a GIF: the tab shows the GIF instead (or, kept as
    /// a copy, a new tab does).
    var onSavedAsAnimation: ((URL, _ replacesTab: Bool) -> Void)?
    /// A video's own row of keys, and whether the markup tools have taken
    /// its place.
    private var videoRowTools: [CaptureViewerTool]
    private var isMarkingUp = false
    /// The timeline's height without markup, the markup lane's rows, and
    /// each markup's row (kept while a bar is dragged).
    private var baseTimelineHeight: CGFloat
    /// The sound tracks the lanes and Volume's options were last made for:
    /// how many the source has, and the ones laid in.
    private var fittedTracks: (sourceTracks: Int, added: [UUID])?
    /// Audio is being dragged over the window, which can lay it in.
    private var acceptsDrop = false
    /// Its sound tracks, once read, and where the pointer last was (window
    /// coordinates). Counted, so a read finishing after the drag has gone
    /// (or come in again) is dropped.
    private var dropTracks: [DroppedTrack]?
    private var dropPoint = CGPoint.zero
    private var dropGeneration = 0
    /// The lanes its tracks wait in, which the timeline grows by.
    private var dropLanes = 0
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
        case idle, saving, converting, saved

        var title: String {
            switch self {
            case .idle: return "Save"
            case .saving: return "Saving"
            case .converting: return "Converting"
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
            target: videoEditor == nil ? nil : { [weak self] in self?.videoCropTargetTitle ?? "" },
            aspect: { [weak self] in self?.cropAspect ?? .free },
            setAspect: { [weak self] in self?.setCropAspect($0) },
            canChangeAspect: { [weak self] in self?.cropTargetChangesShape ?? true },
            isMeasuring: { [weak self] in self?.cropView.isMeasuring ?? false },
            toggleMeasuring: { [weak self] in self?.setCropMeasuring(!(self?.cropView.isMeasuring ?? true)) },
            canUseLast: { [weak self] in
                guard let self, let last = self.lastCropRect else { return false }
                return self.cropView.cropRect != last
            },
            useLast: { [weak self] in self?.useLastCrop() },
            canReset: { [weak self] in self.map { $0.cropView.cropRect != $0.resetCropRect } ?? false },
            reset: { [weak self] in self?.resetCrop() },
            done: { [weak self] in self?.closeCropTool() }
        ),
        .volume: makeVolumeOptions(),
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

    /// Its own history, so undo in one tab never reaches into another.
    let tabUndoManager = UndoManager()
    override var undoManager: UndoManager? { tabUndoManager }
    /// The window's tabs, under the top bar while this tab shows.
    /// It moves between tabs' views, so it's taken back each time.
    var tabBarView: NSView? {
        didSet {
            if let oldValue, oldValue !== tabBarView, oldValue.superview === self {
                oldValue.removeFromSuperview()
            }
            if let tabBarView, tabBarView.superview !== self {
                addSubview(tabBarView)
            }
            needsLayout = true
        }
    }
    /// The capture's own pixels, for copying a crop of it.
    private let sourceImage: CGImage
    private var hasPresented = false

    init(media: CaptureViewerMedia, layout: CaptureViewerLayout, tools: [CaptureViewerTool], audioTracks: Int, scale: CGFloat) {
        self.viewerLayout = layout
        isAudio = media.isAudio
        switch media {
        case .image: fileKind = .image
        case .animatedImage: fileKind = .animatedImage
        case .video: fileKind = .video
        case .audio: fileKind = .audio
        }
        videoRowTools = tools
        baseTimelineHeight = layout.timelineHeight
        fullMediaSize = layout.naturalMediaSize
        sourceImage = media.posterImage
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
            let playerView = CaptureViewerPlayerView()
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

        case .audio(let url, _):
            // Nothing to show: the well stays hidden, the timeline is all.
            mediaView = NSView()
            player = AVPlayer(url: url)
            playerCoverView = nil
        }
        if let url = media.fileURL, media.isVideo || media.isAudio, let player {
            videoEditor = CaptureViewerVideoEditor(player: player, url: url, isAudio: media.isAudio)
            timelineView = CaptureViewerTimelineView(
                layout: layout,
                audioTracks: audioTracks,
                showsFrames: !media.isAudio,
                posterFrame: media.posterImage
            )
        } else {
            videoEditor = nil
            timelineView = nil
        }
        saveButton = Self.makeSaveTile()
        copyButton = Self.makeCopyTile()
        fileURL = media.fileURL
        super.init(frame: .zero)

        mediaView.wantsLayer = true
        mediaView.layer?.masksToBounds = true
        mediaClipView.wantsLayer = true
        mediaClipView.layer?.masksToBounds = true
        mediaClipView.layer?.borderWidth = 1
        mediaClipView.addSubview(mediaView)
        addSubview(mediaClipView)
        addSubview(annotationView)
        // No well for sound, and nothing to draw on.
        mediaClipView.isHidden = isAudio
        annotationView.isHidden = isAudio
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
        if videoEditor != nil {
            registerForDraggedTypes([.fileURL])
        }

        annotationView.gestureTarget = mediaView
        annotationView.contentFrameProvider = { [weak self] in self?.imageFrame ?? .zero }
        (mediaView as? CaptureViewerImageView)?.onImageFrameChange = { [weak self] in
            self?.annotationView.contentFrameDidChange()
            self?.cropView.imageFrameDidChange()
        }
        cropView.gestureTarget = mediaView
        cropView.mediaSize = fullMediaSize
        cropView.pixelScale = CGFloat(sourceImage.width) / max(1, fullMediaSize.width)
        annotationView.pixelScale = cropView.pixelScale
        cropView.imageFrameProvider = { [weak self] in self?.imageFrame ?? .zero }
        cropView.onChange = { [weak self] _ in self?.toolOptions[.crop]?.refresh() }
        // Drawing a crop freely (⌘) has no use for its options: they close
        // back into the Crop key, and open again once ⌘ and the mouse are
        // both let go.
        cropView.onFreeDrawingChange = { [weak self] drawing in
            guard let self else { return }
            if drawing {
                guard self.toolbarView.isShowingOptions(for: .crop) else { return }
                self.cropOptionsCollapsed = true
                self.toolbarView.closeOptions()
            } else if self.cropOptionsCollapsed {
                self.cropOptionsCollapsed = false
                if self.isCropping {
                    self.showOptions(for: .crop)
                }
            }
        }
        cropView.onEdit = { [weak self] before in
            guard let self else { return }
            self.registerCropStep(restoring: before, aspect: self.cropAspect, actionName: "Crop")
        }
        cropView.onCommit = { [weak self] in self?.closeCropTool() }
        cropView.onMeasureDrawn = { [weak self] drawn in self?.measureCrop(drawn) }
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
        toolbarView.toolsWithOptions = videoEditor == nil ? [.crop, .draw, .arrow, .shape, .text, .highlight] : Self.videoToolsWithOptions
        toolbarView.onSelectionChange = { [weak self] tool in
            self?.toolSelectionDidChange(tool)
        }
    }

    // MARK: Video

    private func configureSaving() {
        saveButton.setSelected(true, animated: false)
        saveButton.onPress = { [weak self] in self?.save() }
        // Right-click (or ⌃-click, or on Save faded): Save as Copy.
        let saveMenu = NSMenu()
        let saveCopyItem = NSMenuItem(title: "Save as Copy", action: #selector(saveCopyFromMenu(_:)), keyEquivalent: "s")
        saveCopyItem.keyEquivalentModifierMask = [.command, .shift]
        saveCopyItem.target = self
        saveMenu.addItem(saveCopyItem)
        saveMenu.addItem(makeAirDropItem())
        saveButton.menu = saveMenu
        saveButton.onSecondaryPress = { [weak self] in
            guard let self, let event = NSApp.currentEvent else { return }
            NSMenu.popUpContextMenu(saveMenu, with: event, for: self.saveButton)
        }
        // Copy's right-click (faded too) and the name's offer AirDrop.
        let copyMenu = NSMenu()
        copyMenu.addItem(makeAirDropItem())
        copyButton.menu = copyMenu
        copyButton.onSecondaryPress = { [weak self] in
            guard let self, let event = NSApp.currentEvent else { return }
            NSMenu.popUpContextMenu(copyMenu, with: event, for: self.copyButton)
        }
        let titleMenu = NSMenu()
        titleMenu.addItem(makeAirDropItem())
        titlebarDragView.titleMenu = titleMenu
        saveButton.setLabel(saveLabel) { CaptureViewerSaveLabel(model: saveLabel) }
        copyButton.setLabel(copyLabel) { CaptureViewerCopyLabel(model: copyLabel) }
        copyButton.setSelected(true, animated: false)
        copyButton.toolTip = "Copy  ⌘C"
        // The button is strict: the capture as edited, only once it differs
        // from what was copied last (⌘C also copies a crop being drawn).
        copyButton.onPress = { [weak self] in _ = self?.copyEdited() }
        saveControls.addSubview(saveButton)
        saveControls.addSubview(copyButton)
        sizeSaveButton()
        titlebarDragView.accessoryView = saveControls
        titlebarDragView.savableExtensions = CaptureViewerInfo.savableExtensions(
            for: fileKind,
            imageExtensions: PreviewImageEncoder.supportedExtensions,
            convertsToMP3: hasFFmpeg
        )
        titlebarDragView.focusAfterEditing = mediaView
        titlebarDragView.onTitleEdit = { [weak self] in self?.updateSaveButton() }
        // Photos: new markup counts as something to save. (Videos follow
        // their markup in configureVideoEditing, which updates Save too.)
        annotationView.onMarkupChange = { [weak self] in self?.updateSaveButton() }
        updateSaveButton()
    }

    private static let saveControlsHeight: CGFloat = 28

    // Round at their outer ends, only slightly where they meet.
    private static func makeSaveTile() -> CaptureViewerOptionTile {
        CaptureViewerOptionTile(
            accessibilityLabel: SaveState.idle.title,
            cornerRadii: (saveControlsHeight / 2, joinedCornerRadius),
            makeGlyph: { _, _ in nil }
        )
    }

    private static func makeCopyTile() -> CaptureViewerOptionTile {
        CaptureViewerOptionTile(
            accessibilityLabel: "Copy",
            cornerRadii: (joinedCornerRadius, saveControlsHeight / 2),
            makeGlyph: { _, _ in nil }
        )
    }

    /// Save and Copy as they are now, for the opening flight to carry in
    /// the top bar (made alike, sharing their labels), and where they sit
    /// in the window.
    func saveControlsForFlight() -> (view: NSView, frameInWindow: CGRect)? {
        layoutSubtreeIfNeeded()
        guard saveControls.window != nil, !saveControls.isHidden, saveControls.frame.width > 0 else { return nil }
        let container = NSView(frame: CGRect(origin: .zero, size: saveControls.frame.size))
        let save = Self.makeSaveTile()
        save.setSelected(true, animated: false)
        save.setLabel(saveLabel) { CaptureViewerSaveLabel(model: self.saveLabel) }
        save.setEnabled(saveButton.isAccessibilityEnabled(), animated: false)
        save.frame = saveButton.frame
        let copy = Self.makeCopyTile()
        copy.setSelected(true, animated: false)
        copy.setLabel(copyLabel) { CaptureViewerCopyLabel(model: self.copyLabel) }
        copy.setEnabled(copyButton.isAccessibilityEnabled(), animated: false)
        copy.frame = copyButton.frame
        container.addSubview(save)
        container.addSubview(copy)
        return (container, saveControls.convert(saveControls.bounds, to: nil))
    }
    private static let joinedCornerRadius: CGFloat = 4
    private static let joinedGap: CGFloat = 2
    private static let copyButtonWidth: CGFloat = 44

    /// ⌘C or the copy button: while cropping, the crop as a new capture;
    /// otherwise the capture as edited (crop and markup drawn in) goes to
    /// the clipboard, ready to paste. The button shows a tick a moment.
    @discardableResult
    func copy() -> Bool {
        if copyCrop() {
            showCopied()
            return true
        }
        return copyEdited()
    }

    /// The parts of the capture a copy carries: a photo's markup and
    /// crop, or how many edits of a video's frames have been saved.
    private struct CopiedContent: Equatable {
        var annotations: [CaptureViewerAnnotation] = []
        var crop = CaptureViewerCropGeometry.full
        var videoSaves = 0
    }

    private var currentContent: CopiedContent {
        if mediaView is CaptureViewerImageView {
            return CopiedContent(annotations: annotationView.annotations, crop: appliedCrop)
        }
        return CopiedContent(videoSaves: videoSaveCount)
    }

    /// Something new to copy since the last copy.
    private var hasChangesToCopy: Bool { currentContent != copiedContent }

    /// A file opened here, not a capture: Copy has it ready to copy as is.
    func markNeverCopied() {
        copiedContent = nil
        updateCopyButton()
    }

    /// Copy is pressable once there's something new to copy (and not
    /// while it shows the tick).
    private func updateCopyButton() {
        guard copyFeedbackReset == nil else { return }
        copyButton.setEnabled(hasChangesToCopy, animated: true)
    }

    /// The capture as edited onto the clipboard.
    @discardableResult
    private func copyEdited() -> Bool {
        let pasteboard = NSPasteboard.general
        if mediaView is CaptureViewerImageView {
            guard let image = renderedPhoto(),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            if let tiff = NSImage(cgImage: image, size: .zero).tiffRepresentation {
                pasteboard.setData(tiff, forType: .tiff)
            }
        } else if let url = videoEditor?.url ?? fileURL {
            // A video (or GIF, or sound) goes as its file, as it's saved.
            pasteboard.clearContents()
            pasteboard.writeObjects([url as NSURL])
        } else {
            return false
        }
        copiedContent = currentContent
        showCopied()
        return true
    }

    private func showCopied() {
        copyFeedbackReset?.cancel()
        copyLabel.isOn = true
        copyButton.setAccessibilityLabel("Copied")
        copyButton.setEnabled(false, animated: true)
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copyFeedbackReset = nil
            self.copyLabel.isOn = false
            self.copyButton.setAccessibilityLabel("Copy")
            self.updateCopyButton()
        }
        copyFeedbackReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: reset)
    }

    /// The photo as edited, at its full size: cropped, with its markup
    /// drawn by the same renderer that shows it.
    private func renderedPhoto() -> CGImage? {
        guard let full = rendered(annotationView.annotations, over: sourceImage) else { return nil }
        return Self.cropped(full, to: appliedCrop)
    }

    /// The part of `image` inside the unit `crop`, at full size.
    private static func cropped(_ image: CGImage, to crop: CGRect) -> CGImage? {
        guard crop != CaptureViewerCropGeometry.full else { return image }
        let pixels = CaptureViewerCropGeometry.pixelRect(of: crop, width: image.width, height: image.height)
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        return image.cropping(to: pixels)
    }

    /// The video's frame at `time`, at full size, turned upright.
    private nonisolated static func frame(of url: URL, at time: Double) async -> CGImage? {
        try? await VideoFrameService.image(
            from: AVURLAsset(url: url),
            at: CMTime(seconds: time, preferredTimescale: 600)
        )
    }

    /// `markup` drawn over `image` at its full size, by the same renderer
    /// that shows it on screen, each at its own opacity.
    private func rendered(_ markup: [CaptureViewerAnnotation], over image: CGImage) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        let bounds = CGRect(origin: .zero, size: size)
        let root = CALayer()
        root.frame = bounds
        root.contents = image
        let renderer = CaptureViewerMarkupRenderer(contentFrame: bounds, naturalMediaSize: fullMediaSize, backingScale: 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for annotation in markup {
            let markupLayer = CaptureViewerMarkupRenderer.makeLayer(for: annotation.kind, scale: 1)
            renderer.render(annotation, into: markupLayer, layerBounds: bounds)
            markupLayer.opacity = Float(annotation.opacity)
            root.addSublayer(markupLayer)
        }
        CATransaction.commit()
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        root.render(in: context)
        return context.makeImage()
    }

    /// Snapshot (S): the frame under the playhead, at full size with the
    /// markup showing then drawn in, cropped as it shows (or to the crop
    /// being drawn), as a fresh capture (the flash, the flight into a
    /// corner preview, copied), as ⌘C on a crop does.
    private func takeSnapshot() {
        guard let videoEditor, !isAudio, let window else { return }
        let time = videoEditor.currentTime
        let url = videoEditor.url
        let markup = annotationView.annotations.compactMap { $0.shown(at: time) }
        let crop = isCropping ? cropView.cropRect : videoEditor.edit.crop(at: time)
        let shown = isCropping ? cropView.convert(cropView.cropFrame, to: nil) : mediaClipView.convert(mediaClipView.bounds, to: nil)
        let onScreen = window.convertToScreen(shown)
        let title = window.title
        Task { @MainActor [weak self] in
            guard let frame = await Self.frame(of: url, at: time) else {
                SnapLog.error(.capture, "snapshot: no frame at \(time)s")
                NSSound.beep()
                return
            }
            guard let self else { return }
            let drawn = markup.isEmpty ? frame : (self.rendered(markup, over: frame) ?? frame)
            guard let image = Self.cropped(drawn, to: crop) else { return }
            CaptureViewerWindowController.onCapture?(image, onScreen, title)
        }
    }

    /// A photo with markup or a crop that its file doesn't have yet.
    private var hasPhotoEdits: Bool {
        mediaView is CaptureViewerImageView
            && (annotationView.annotations != savedAnnotations || appliedCrop != savedCrop)
    }

    /// A capture that's nowhere on disk yet (or only in Snap's own
    /// temporary folders), which Save puts in Downloads.
    private var isUnsavedCapture: Bool {
        if mediaView is CaptureViewerImageView { return fileURL == nil }
        guard let url = videoEditor?.url ?? fileURL else { return false }
        return MediaFileStore.isUnsavedRecording(url)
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
        videoEditor.onTimeChange = { [weak self] time in
            guard let self else { return }
            self.timelineView?.setPlayhead(time)
            self.annotationView.setCurrentTime(time)
            // The crop follows its keyframes as the video plays.
            self.followVideoCrop()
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
            case .snapshot: self?.takeSnapshot()
            case .markup: self?.setMarkingUp(true)
            case .markupDone: self?.setMarkingUp(false)
            default: break
            }
        }
        videoEditor.onThumbnails = { [weak timelineView] images in timelineView?.setThumbnails(images) }
        videoEditor.onWaveforms = { [weak timelineView] peaks in timelineView?.setWaveforms(peaks) }
        videoEditor.onAddedWaveform = { [weak timelineView] id, peaks in timelineView?.setAddedWaveform(peaks, for: id) }
        timelineView.onTrackMove = { [weak self] edit in self?.showVideoEdit(edit) }
        timelineView.onRemoveTrack = { [weak self] id in self?.removeTrack(id) }
        // Dragging a volume line changes the sound as it goes, no seeking.
        timelineView.onVolumeChange = { [weak self] edit in
            guard let self else { return }
            self.videoEditor?.setEdit(edit)
            self.updateSaveButton()
            self.reportVideo()
            self.toolOptions[.volume]?.refresh()
        }
        timelineView.onScrub = { [weak self] time in
            guard let self else { return }
            self.videoEditor?.pause()
            self.videoEditor?.seek(to: time)
            self.annotationView.setCurrentTime(time)
            // Cropping, the crop goes with the playhead (a new keyframe's).
            self.retargetVideoCrop(seeking: false)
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
            // Cropping, a keyframe picked takes the crop to it.
            self?.retargetVideoCrop(seeking: true)
        }
    }

    // MARK: Markup on a video

    /// Markup: the video's keys make way for the markup tools (Select
    /// chosen), and markup on the video can be picked and drawn. Back: the
    /// video's keys return and nothing is picked.
    private func setMarkingUp(_ on: Bool) {
        guard let videoEditor, !isAudio, on != isMarkingUp else { return }
        if on, isCropping {
            finishCropping()
        }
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
            toolbarView.toolsWithOptions = Self.videoToolsWithOptions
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

    private func setMarkupLaneRows(_ rows: Int) {
        guard rows != markupLaneRows else { return }
        markupLaneRows = rows
        updateTimelineHeight()
    }

    /// A lane for each sound track: the source's own (a save can mix them
    /// into one) and those laid in, with Volume's options to match. A
    /// video without sound gets Volume once some is laid in.
    private func fitAudioLanes(to edit: CaptureViewerVideoEdit) {
        guard let timelineView else { return }
        let tracks = (edit.sourceTrackCount, edit.addedTracks.map(\.id))
        if let fittedTracks, fittedTracks == tracks { return }
        fittedTracks = tracks
        timelineView.setAudioTrackCount(edit.sourceTrackCount)
        if toolbarView.isShowingOptions(for: .volume) {
            toolbarView.closeOptions()
        }
        toolOptions[.volume] = makeVolumeOptions()
        baseTimelineHeight = CaptureViewerLayout.timelineRowHeight(audioTracks: edit.trackVolumes.count, showsFrames: !isAudio)
        updateTimelineHeight()
        let rowTools = isAudio ? videoRowTools : CaptureViewerTool.videoTools.filter { $0 != .volume || !edit.trackVolumes.isEmpty }
        guard rowTools != videoRowTools else { return }
        videoRowTools = rowTools
        if !isMarkingUp, let videoEditor {
            toolbarView.setTools(rowTools)
            toolbarView.setSymbolName(videoEditor.isPlaying ? "pause.fill" : "play.fill", for: .playPause)
        }
    }

    /// The timeline grows (or shrinks) for its lanes, those waiting for a
    /// drop and the markup lane's rows, and the window with it, from its
    /// bottom edge up, so the keys and the timeline stay where they are
    /// and the video keeps its size.
    private func updateTimelineHeight() {
        let target = baseTimelineHeight + CaptureViewerLayout.markupLaneHeight(rows: markupLaneRows)
            + CaptureViewerLayout.soundLanesHeight(dropLanes, showsFrames: !isAudio)
        let from = viewerLayout.timelineHeight
        stopTimelineHeightTransition()
        guard target != from else { return }
        guard let window else {
            // A tab behind another: its window fits it once it's in front.
            applyTimelineHeight(target, windowFrame: nil)
            return
        }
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
        return isAudio ? "Whole Clip" : "Whole Video"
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

    /// Volume's options, with each sound track's own volume when there are
    /// several (and Remove, for one laid in).
    private func makeVolumeOptions() -> CaptureViewerOptionsController {
        let edit = videoEditor?.edit
        let tracks = (edit?.trackVolumes.indices).map { indices in
            indices.map { track in
                edit?.addedTrack(at: track).map { ($0.name, true) } ?? ("Track \(track + 1)", false)
            }
        } ?? []
        return .volume(
            target: { [weak self] in self?.speedTargetTitle ?? "Whole Video" },
            current: { [weak self] in self?.volumeTarget ?? 1 },
            select: { [weak self] volume in self?.setVolume(volume) },
            fades: { [weak self] in self?.fadeTarget },
            setFade: { [weak self] fadeIn, on in self?.setFade(fadeIn: fadeIn, on: on) },
            tracks: tracks,
            trackVolume: { [weak self] track in self?.videoEditor?.edit.trackVolume(track) ?? 1 },
            setTrackVolume: { [weak self] track, volume in self?.setTrackVolume(volume, track: track) },
            removeTrack: { [weak self] track in
                guard let id = self?.videoEditor?.edit.addedTrack(at: track)?.id else { return }
                self?.removeTrack(id)
            }
        )
    }

    /// Takes a track laid in back out.
    private func removeTrack(_ id: UUID) {
        guard let videoEditor else { return }
        var edit = videoEditor.edit
        edit.removeTrack(id)
        setVideoEdit(edit, actionName: "Remove Track")
    }

    /// One sound track's own volume, whatever is selected.
    private func setTrackVolume(_ volume: Double, track: Int) {
        guard let videoEditor else { return }
        var edit = videoEditor.edit
        edit.setTrackVolume(volume, track: track)
        setVideoEdit(edit, actionName: volume == 0 ? "Mute Track" : "Change Track Volume")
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
        fitAudioLanes(to: edit)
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
        followVideoCrop()
        onCropChange?(CGRect(origin: .zero, size: CGSize(
            width: videoSavedScale.width * edit.crop.width,
            height: videoSavedScale.height * edit.crop.height
        )))
    }

    private func reportVideo() {
        guard let videoEditor, videoEditor.edit.duration > 0 else { return }
        onVideoChange?(videoEditor.url, videoEditor.edit.length)
    }

    /// Wide enough for its longest label, so it never jumps between states;
    /// while converting, wider still, springing out to fit and back after
    /// when `springs`. Copy stays where it is, and Save grows leftwards.
    private func sizeSaveButton(springs: Bool = false) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        // Wide enough for any percentage from the start, so it never grows.
        let titles = [SaveState.idle, .saving, .saved].map(\.title)
            + (saveState == .converting ? [Self.convertingTitle(percent: convertingPercent.map { _ in 100 })] : [])
        let widest = titles.map { title in
            NSAttributedString(string: title, attributes: [.font: font]).size().width
        }.max() ?? 40
        let height = Self.saveControlsHeight
        let saveFrame = CGRect(x: 0, y: 0, width: ceil(widest) + 22, height: height)
        guard saveFrame != saveButton.frame else { return }
        saveButton.setFrame(saveFrame, springs: springs)
        copyButton.setFrame(
            CGRect(x: saveFrame.maxX + Self.joinedGap, y: 0, width: Self.copyButtonWidth, height: height),
            springs: springs
        )
        saveControls.frame.size = CGSize(width: saveFrame.maxX + Self.joinedGap + Self.copyButtonWidth, height: height)
        titlebarDragView.accessoryDidResize(springs: springs)
    }

    /// Anything Save would write: a capture not saved yet, a new name,
    /// markup or a crop on a photo, or edits to the video (markup drawn
    /// on it included).
    private var hasChangesToSave: Bool {
        titlebarDragView.pendingTitle != nil
            || titlebarDragView.pendingExtension != nil
            || videoEditor?.edit.isEdited == true
            || hasVideoMarkup
            || hasPhotoEdits
            || isUnsavedCapture
    }

    private var hasVideoMarkup: Bool {
        videoEditor != nil && !annotationView.annotations.isEmpty
    }

    /// Something to save, and a name it can be saved under: an extension
    /// it can't be saved as (shown red) holds Save back.
    private var canSave: Bool {
        hasChangesToSave && !titlebarDragView.hasUnsavableExtension
    }

    /// A file of its own on disk that Save as Copy leaves as it is (else
    /// Save as Copy just saves).
    private var hasOriginalToKeep: Bool {
        guard let source = videoEditor?.url ?? fileURL else { return false }
        return !isUnsavedCapture && !MediaFileStore.isUnsavedRecording(source)
    }

    /// A copy can be saved even with nothing changed (a duplicate).
    private var canSaveCopy: Bool {
        saveState != .saving && saveState != .converting
            && (hasOriginalToKeep ? !titlebarDragView.hasUnsavableExtension : canSave)
    }

    @objc private func saveCopyFromMenu(_ sender: NSMenuItem) {
        if !saveCopy() { NSSound.beep() }
    }

    private func makeAirDropItem() -> NSMenuItem {
        let item = NSMenuItem(title: "AirDrop", action: #selector(airDropFromMenu(_:)), keyEquivalent: "r")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = self
        return item
    }

    @objc private func airDropFromMenu(_ sender: NSMenuItem) {
        if !airDrop() { NSSound.beep() }
    }

    /// ⇧⌘R, or AirDrop on Save's, Copy's or the name's right-click menu:
    /// the capture as edited, as Copy has it, under the name the title
    /// shows. A photo with markup or a crop (or not saved yet, or renamed)
    /// goes as a new file drawn for it; a video or sound goes as its file
    /// as saved, as Copy has it. Whether there was something to send.
    @discardableResult
    func airDrop() -> Bool {
        // A name still being typed counts, as if Return was pressed.
        titlebarDragView.endEditingTitle()
        guard window != nil else { return false }
        let stem = titlebarDragView.currentTitle
        let isRenamed = titlebarDragView.pendingTitle != nil || titlebarDragView.pendingExtension != nil
        if mediaView is CaptureViewerImageView {
            if let fileURL, !hasPhotoEdits, !isRenamed, FileManager.default.fileExists(atPath: fileURL.path) {
                return AirDropService.shared.share([fileURL], from: window)
            }
            guard let photo = renderedPhoto() else { return false }
            // In the format the title shows, if Snap writes it.
            let writable = PreviewImageEncoder.supportedExtensions
            let pathExtension = [titlebarDragView.currentExtension, fileURL?.pathExtension ?? ""]
                .first { writable.contains($0.lowercased()) } ?? "png"
            stageForAirDrop { folder in
                let staged = folder.appendingPathComponent(stem).appendingPathExtension(pathExtension)
                try PreviewImageEncoder.write(photo, to: staged)
                return staged
            }
            return true
        }
        guard let source = videoEditor?.url ?? fileURL,
              FileManager.default.fileExists(atPath: source.path) else { return false }
        let name = CaptureViewerInfo.fileName(stem: stem, pathExtension: source.pathExtension)
        guard name != source.lastPathComponent else {
            return AirDropService.shared.share([source], from: window)
        }
        // Renamed: a copy under the new name (a clone, so instant).
        stageForAirDrop { folder in
            let staged = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: source, to: staged)
            return staged
        }
        return true
    }

    /// Writes a file to send off the main thread, then opens AirDrop for it.
    private func stageForAirDrop(_ write: @escaping @Sendable (URL) throws -> URL) {
        Task { @MainActor [weak self] in
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try write(try AirDropService.makeStagingFolder())
                }.value
                guard let self, let window = self.window else { return }
                AirDropService.shared.share([staged], from: window)
            } catch {
                SnapLog.error(.capture, "AirDrop staging failed: \((error as NSError).description)")
                NSSound.beep()
            }
        }
    }

    /// Whether the sound, as edited, can be written under the extension
    /// the title shows. Snap can't write some formats it plays (.mp3
    /// without FFmpeg, say); rather than come out as another, the
    /// extension shows red until another is typed (see CaptureViewerSavePlan).
    private var writesShownExtension: Bool {
        guard isAudio, let videoEditor else { return true }
        let edit = videoEditor.edit
        let source = videoEditor.url.pathExtension
        let pending = titlebarDragView.pendingExtension
        // Only renaming, it stays as it is.
        guard edit.isEdited || pending.map({ PreviewSaveRequest.changesFormat(from: source, to: $0) }) == true else { return true }
        return CaptureViewerSavePlan.savedExtension(
            isAudio: true,
            sourceExtension: source,
            requestedExtension: pending,
            reencodesSound: edit.isRetimed || edit.isVolumeEdited,
            mixesTracks: !edit.addedTracks.isEmpty,
            hasFFmpeg: hasFFmpeg
        ) != nil
    }

    /// Save lights up once something changes, and while it saves.
    /// Save says what it's doing. It's pressable once there's something to
    /// save; "Saved" stays, faded, until something changes again.
    private func updateSaveButton() {
        // Whatever changes what there is to save changes what there is to copy.
        updateCopyButton()
        if saveState == .saved, hasChangesToSave {
            saveState = .idle
        }
        let writes = writesShownExtension
        titlebarDragView.writesCurrentExtension = writes
        saveButton.toolTip = writes ? nil
            : "Snap can't save this edit as .\(titlebarDragView.currentExtension). Rename it with another extension, such as .m4a."
        let title = saveState == .converting ? Self.convertingTitle(percent: convertingPercent) : saveState.title
        saveLabel.text = title
        saveButton.setAccessibilityLabel(title)
        sizeSaveButton(springs: true)
        switch saveState {
        case .idle: saveButton.setEnabled(canSave, animated: true)
        case .saving, .converting: saveButton.setEnabled(true, animated: true)
        case .saved: saveButton.setEnabled(false, animated: true)
        }
    }

    /// ⌘S or the Save button: saves the capture with its edits and any new
    /// name typed into the title, showing Saving then Saved, or explains
    /// what went wrong. A capture not saved yet goes to Downloads; a saved
    /// one is updated where it is. A photo is saved cropped with its markup
    /// drawn in, which stays editable (the next save draws it afresh).
    /// Markup on a video is drawn into its frames, and so leaves the editor.
    /// A new extension converts it (showing Converting), edits and all, in
    /// place of the original.
    ///
    /// `asCopy` (⌘⇧S, or Save's right-click menu) writes it all to a new
    /// file beside the original instead, under the name typed into the
    /// title or else "Name copy", leaving the original as it is; the editor
    /// carries on with the copy. Without anything changed, that's a
    /// duplicate. A capture not saved yet just saves.
    @discardableResult
    /// ⌘R: the file's name in the title bar, editable.
    func beginRenaming() -> Bool {
        titlebarDragView.beginRenaming()
    }

    func saveCopy() -> Bool {
        save(asCopy: true)
    }

    func save(asCopy: Bool = false) -> Bool {
        // A name still being typed counts, as if Return was pressed.
        titlebarDragView.endEditingTitle()
        // Straight after a save ("Saved" still showing) is fine too.
        guard asCopy ? canSaveCopy : saveState != .saving && saveState != .converting && canSave else { return false }
        let source = videoEditor?.url ?? fileURL
        let asCopy = asCopy && hasOriginalToKeep
        let pathExtension = titlebarDragView.pendingExtension
        // A copy goes under the name typed, or else "Name copy".
        let stem = titlebarDragView.pendingTitle ?? (asCopy ? source.map {
            MediaFileStore.copyStem(
                of: $0.deletingPathExtension().lastPathComponent,
                pathExtension: pathExtension ?? $0.pathExtension,
                in: $0.deletingLastPathComponent()
            )
        } : nil)
        let markup = hasVideoMarkup ? annotationView.annotations : []
        let isVideoEdit = videoEditor?.edit.isEdited == true || !markup.isEmpty
        let naturalMediaSize = fullMediaSize
        // Another spelling of the same format (.jpeg for .jpg) only renames.
        let converts = pathExtension.map {
            PreviewSaveRequest.changesFormat(from: source?.pathExtension ?? "png", to: $0)
        } ?? false
        let isPhoto = mediaView is CaptureViewerImageView
        let photo = isPhoto && (hasPhotoEdits || fileURL == nil || converts) ? renderedPhoto() : nil
        let photoName = stem ?? titlebarDragView.currentTitle
        let trashesOriginal = !savedFileIsOwn
        let isUnsaved = isUnsavedCapture
        let editedAnnotations = annotationView.annotations
        let editedCrop = appliedCrop
        // A video saved cropped comes back the size of its crop.
        let savedVideoCrop = videoEditor.flatMap { $0.edit.isCropped ? $0.edit.crop : nil }
        // A video converted is reloaded from its new file, as an edit is.
        let reloadsVideo = videoEditor != nil && (isVideoEdit || converts)
        holdsVideoCrop = isVideoEdit
        let startedSaving = Date()
        saveState = converts ? .converting : .saving
        // Videos and sound say how far they've got; photos take no time.
        convertingPercent = converts && reloadsVideo ? 0 : nil
        updateSaveButton()
        Task { @MainActor [weak self] in
            do {
                let saved: URL
                if reloadsVideo, let videoEditor = self?.videoEditor {
                    saved = try await videoEditor.save(
                        renamingTo: stem,
                        as: pathExtension,
                        markup: markup,
                        naturalMediaSize: naturalMediaSize,
                        keepingOriginal: asCopy,
                        progress: { [weak self] fraction in self?.showConvertingProgress(fraction) }
                    )
                } else if let photo {
                    saved = try await Task.detached(priority: .userInitiated) {
                        if let source {
                            return try MediaFileStore.replaceImage(
                                at: source,
                                with: photo,
                                stem: stem,
                                pathExtension: pathExtension,
                                trashingOriginal: trashesOriginal,
                                keepingOriginal: asCopy
                            )
                        }
                        if let pathExtension {
                            return try MediaFileStore.writeImageToDownloads(photo, fileNameStem: photoName, pathExtension: pathExtension)
                        }
                        return try MediaFileStore.writePNGToDownloads(photo, fileNameStem: photoName)
                    }.value
                } else if isUnsaved, let source {
                    saved = try await Task.detached(priority: .userInitiated) {
                        try MediaFileStore.copyRecordingToDownloads(source, stem: stem ?? photoName)
                    }.value
                } else if converts {
                    // Nothing above wrote the new format (the photo didn't render).
                    throw MediaFileStore.StoreError.imageEncodingFailed
                } else if asCopy, let source, let stem {
                    // Nothing to redraw: the file itself, duplicated.
                    saved = try await Task.detached(priority: .userInitiated) {
                        let pathExtension = pathExtension ?? source.pathExtension
                        return try MediaFileStore.copyRecording(
                            source,
                            to: source.deletingLastPathComponent(),
                            fileName: pathExtension.isEmpty ? stem : stem + "." + pathExtension
                        )
                    }.value
                } else if stem != nil || pathExtension != nil {
                    saved = try await Task.detached(priority: .userInitiated) {
                        guard let source else { throw CocoaError(.fileNoSuchFile) }
                        // Only the extension respelled: under the file's own name.
                        return try MediaFileStore.renameFile(
                            source,
                            toStem: stem ?? source.deletingPathExtension().lastPathComponent,
                            pathExtension: pathExtension
                        )
                    }.value
                } else {
                    // Nothing to write after all: back to how it was.
                    self?.saveState = .idle
                    self?.updateSaveButton()
                    return
                }
                if let source, source != saved, !FileManager.default.fileExists(atPath: source.path) {
                    CaptureViewerWindowController.onFileMoved?(source, saved)
                }
                guard let self else { return }
                if reloadsVideo, !self.isAudio, saved.pathExtension.lowercased() == "gif" {
                    self.onSavedAsAnimation?(saved, !asCopy)
                    return
                }
                if reloadsVideo {
                    self.videoSaveCount += 1
                    self.holdsVideoCrop = false
                    if let savedVideoCrop {
                        self.adoptSavedVideoCrop(savedVideoCrop)
                    }
                }
                if !markup.isEmpty {
                    self.annotationView.removeAllMarkup()
                    self.undoManager?.removeAllActions(withTarget: self.annotationView)
                }
                if photo != nil {
                    self.savedAnnotations = editedAnnotations
                    self.savedCrop = editedCrop
                }
                // Snap wrote it: later saves overwrite it, not trash it.
                if photo != nil || asCopy {
                    self.savedFileIsOwn = true
                }
                self.fileURL = saved
                self.videoEditor?.fileDidMove(to: saved)
                // The extension typed is done with only if it's what was saved.
                self.titlebarDragView.clearPendingName(
                    ifEqualTo: stem,
                    pathExtension: saved.pathExtension.lowercased() == pathExtension?.lowercased() ? pathExtension : nil
                )
                self.onFileChange?(saved)
                if self.saveState == .converting, self.convertingPercent != nil {
                    self.convertingPercent = 100
                    self.saveLabel.text = Self.convertingTitle(percent: 100)
                }
                // "Saving" stays long enough to read before "Saved".
                let wait = Self.minimumSavingTime - Date().timeIntervalSince(startedSaving)
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                }
                self.saveState = .saved
                self.updateSaveButton()
            } catch {
                guard let self else { return }
                self.holdsVideoCrop = false
                self.followVideoCrop()
                self.saveState = .idle
                self.updateSaveButton()
                SnapLog.error(.capture, "viewer save failed; source=\(source?.lastPathComponent ?? "unsaved"); error=\((error as NSError).description)")
                let alert = NSAlert()
                let verb = converts ? "Convert" : "Save"
                alert.messageText = reloadsVideo ? (self.isAudio ? "Couldn't \(verb) the Audio" : "Couldn't \(verb) the Video")
                    : isPhoto ? "Couldn't \(verb) the Image" : "Couldn't Save"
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

    /// "Converting 45%": it only ever counts up, and stops short of 100
    /// until the file is in place.
    private func showConvertingProgress(_ fraction: Double) {
        guard saveState == .converting, let shown = convertingPercent, fraction.isFinite else { return }
        let percent = min(99, max(0, Int(fraction * 100)))
        guard percent > shown else { return }
        convertingPercent = percent
        let title = Self.convertingTitle(percent: percent)
        saveLabel.text = title
        saveButton.setAccessibilityLabel(title)
    }

    private static func convertingTitle(percent: Int?) -> String {
        percent.map { "Converting \($0)%" } ?? SaveState.converting.title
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
            if tool == .crop, !isCropping {
                beginCropping()
            } else if tool != .crop, isCropping {
                finishCropping()
            }
            if let tool, CaptureViewerTool.videoTools.contains(tool), toolOptions[tool] != nil {
                showOptions(for: tool)
            } else {
                toolbarView.closeOptions()
            }
            return
        }
        annotationView.activeTool = tool
        if tool == .crop, !isCropping {
            beginCropping()
        } else if tool != .crop, isCropping {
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
        guard isCropping else { return }
        registerCropStep(restoring: cropView.cropRect, aspect: cropAspect, actionName: actionName)
        cropAspect = aspect
        cropView.aspectRatio = cropRatio(current: rect)
        cropView.setCropRect(rect, animated: true)
        toolOptions[.crop]?.refresh()
    }

    /// The steps made while cropping mean nothing once it's over.
    private func clearCropSteps() {
        undoManager?.removeAllActions(withTarget: cropStepUndoTarget)
    }

    /// Measure: drags draw crops that close in around what's inside them.
    /// Any shape, so a set aspect goes back to Free.
    private func setCropMeasuring(_ measuring: Bool) {
        cropView.isMeasuring = measuring
        if measuring, cropAspect != .free, cropTargetChangesShape {
            setCropAspect(.free)
        }
        toolOptions[.crop]?.refresh()
    }

    /// A crop drawn while measuring tightens around the edges inside it,
    /// gliding in as a measure-mode selection does (unless it has moved on
    /// meanwhile), and Measure ends so its handles can take over.
    private func measureCrop(_ drawn: CGRect) {
        measureTask?.cancel()
        let finished: () -> Void = { [weak self] in
            self?.setCropMeasuring(false)
        }
        guard let measure = CaptureViewerWindowController.measureCrop else {
            cropView.finishMeasuring(with: nil, completion: finished)
            return
        }
        // A video's is measured on the frame showing.
        let image = sourceImage
        let videoFrame = videoEditor.map { (url: $0.url, time: $0.currentTime) }
        measureTask = Task { @MainActor [weak self] in
            var source = image
            if let videoFrame {
                guard let frame = await Self.frame(of: videoFrame.url, at: videoFrame.time) else {
                    self?.cropView.finishMeasuring(with: nil, completion: finished)
                    return
                }
                source = frame
            }
            var measured = await measure(source, drawn)
            guard let self, !Task.isCancelled, self.isCropping, self.cropView.cropRect == drawn else { return }
            // A keyframe's crop keeps the video's shape, holding what was found.
            if !self.cropTargetChangesShape, let found = measured, let edit = self.videoEditor?.edit {
                measured = CaptureViewerCropGeometry.containing(found, like: edit.crop)
            }
            self.cropView.finishMeasuring(with: measured, completion: finished)
        }
    }

    /// Shows the whole image under the crop frame. A video pauses, on the
    /// keyframe it crops if one is picked.
    private func beginCropping() {
        guard !isAudio else { return }
        isCropping = true
        clearCropSteps()
        cropView.resetFreeDrawing()
        cropView.isMeasuring = false
        var start = appliedCrop
        if let videoEditor {
            videoEditor.pause()
            let target = currentVideoCropTarget()
            videoCropTarget = target
            seekToCropTarget()
            start = videoCrop(for: target)
        }
        cropAtToolStart = start
        // Reopened by undoing a crop: its frame is drawn again, while Escape
        // still leaves the image as it is now (uncropped).
        if videoEditor == nil, let reopen = cropToReopen {
            cropToReopen = nil
            start = reopen
        }
        cropView.setCropRect(start, animated: false)
        cropView.aspectRatio = cropRatio(current: start)
        annotationView.unitBounds = CaptureViewerCropGeometry.full
        setCropViewVisible(true)
        setMediaCornersCropping(true)
        transition(to: CaptureViewerCropGeometry.full)
        toolOptions[.crop]?.refresh()
    }

    /// Done, Return or a double-click inside: the crop applies as the tool
    /// closes (a video's keys have no Select to go back to).
    private func closeCropTool() {
        if videoEditor != nil {
            _ = toolbarView.clearSelection()
        } else {
            toolbarView.selectTool(.select)
        }
    }

    /// Leaving the tool applies the crop.
    private func finishCropping() {
        isCropping = false
        clearCropSteps()
        setCropViewVisible(false)
        setMediaCornersCropping(false)
        let crop = cropView.cropRect
        if let videoEditor {
            if crop != cropAtToolStart {
                if crop != CaptureViewerCropGeometry.full {
                    CaptureViewerLastCrop(rect: crop, aspect: cropAspect).save()
                }
                commitVideoCrop(crop)
            }
            videoCropTarget = nil
            transition(to: videoEditor.edit.crop(at: videoEditor.currentTime), layout: videoEditor.edit.crop)
            return
        }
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
    /// frame; otherwise the window reshapes around the new crop. Undoing it
    /// reopens the tool with this frame drawn, to adjust and apply again.
    private func applyCrop(_ crop: CGRect) {
        let previous = appliedCrop
        appliedCrop = crop
        undoManager?.registerUndo(withTarget: self) { $0.unapplyCrop(crop, previous: previous) }
        undoManager?.setActionName("Crop")
        onCropChange?(crop)
        updateSaveButton()
        if isCropping {
            cropView.setCropRect(crop, animated: true)
            toolOptions[.crop]?.refresh()
        } else {
            annotationView.unitBounds = crop
            transition(to: crop)
        }
    }

    /// Undo of an applied crop: the image goes back to `previous`, and the
    /// crop tool opens again with the frame where it was (`crop`), rather
    /// than the frame being lost. Redo applies it again.
    private func unapplyCrop(_ crop: CGRect, previous: CGRect) {
        appliedCrop = previous
        undoManager?.registerUndo(withTarget: self) { $0.reapplyCrop(crop) }
        undoManager?.setActionName("Crop")
        onCropChange?(previous)
        updateSaveButton()
        if isCropping {
            cropView.setCropRect(crop, animated: true)
            toolOptions[.crop]?.refresh()
            return
        }
        cropToReopen = crop
        toolbarView.selectTool(.crop)
        guard isCropping else {
            // The tool couldn't open (not for this media): just uncrop.
            cropToReopen = nil
            annotationView.unitBounds = previous
            transition(to: previous)
            return
        }
    }

    /// Redo of an applied crop: the frame goes back to it and the tool
    /// closes, applying it as Return would.
    private func reapplyCrop(_ crop: CGRect) {
        guard isCropping else {
            applyCrop(crop)
            return
        }
        cropView.setCropRect(crop, animated: false)
        closeCropTool()
    }

    /// Escape while cropping puts the crop back as the tool found it.
    private func cancelCropping() {
        clearCropSteps()
        cropView.setCropRect(cropAtToolStart, animated: false)
    }

    private func setCropAspect(_ aspect: CaptureViewerCropAspect) {
        guard cropTargetChangesShape else { return }
        let before = (cropView.cropRect, cropAspect)
        defer {
            if before.0 != cropView.cropRect || before.1 != cropAspect {
                registerCropStep(restoring: before.0, aspect: before.1, actionName: "Change Aspect")
            }
        }
        cropAspect = aspect
        // A set shape and a measured one don't go together.
        if aspect != .free {
            cropView.isMeasuring = false
        }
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
        guard let last = CaptureViewerLastCrop.load(), let rect = lastCropRect, cropView.cropRect != rect else { return }
        registerCropStep(restoring: cropView.cropRect, aspect: cropAspect, actionName: "Last Crop")
        if cropTargetChangesShape {
            cropAspect = last.aspect(onMediaOfSize: fullMediaSize)
        }
        cropView.aspectRatio = cropRatio(current: rect)
        cropView.setCropRect(rect, animated: true)
        toolOptions[.crop]?.refresh()
    }

    /// Where Last puts the crop: the last one applied (in the video's shape,
    /// on a keyframe).
    private var lastCropRect: CGRect? {
        guard let last = CaptureViewerLastCrop.load() else { return nil }
        guard !cropTargetChangesShape, let edit = videoEditor?.edit else { return last.rect }
        return CaptureViewerCropGeometry.reshaped(last.rect, like: edit.crop)
    }

    /// Where Reset puts the crop: the whole frame (the most of it in the
    /// video's shape, on a keyframe).
    private var resetCropRect: CGRect {
        guard !cropTargetChangesShape, let edit = videoEditor?.edit else { return CaptureViewerCropGeometry.full }
        return CaptureViewerCropGeometry.reshaped(CaptureViewerCropGeometry.full, like: edit.crop)
    }

    private func resetCrop() {
        let target = resetCropRect
        if cropView.cropRect != target || (cropTargetChangesShape && cropAspect != .free) {
            registerCropStep(restoring: cropView.cropRect, aspect: cropAspect, actionName: "Reset Crop")
        }
        if cropTargetChangesShape {
            cropAspect = .free
        }
        cropView.aspectRatio = cropRatio(current: target)
        cropView.setCropRect(target, animated: true)
        toolOptions[.crop]?.refresh()
    }

    // MARK: Crop on a video

    private static let videoToolsWithOptions: Set<CaptureViewerTool> = [.speed, .volume, .crop]

    /// Whether the crop being drawn sets the shape: a photo's, or a video's
    /// own crop. A keyframe's keeps the video's shape.
    private var cropTargetChangesShape: Bool {
        videoCropTarget == nil || videoCropTarget == .video
    }

    /// The shape the crop frame keeps (width over height in points), if any.
    private func cropRatio(current: CGRect) -> CGFloat? {
        guard !cropTargetChangesShape, let crop = videoEditor?.edit.crop else {
            return cropAspect.ratio(mediaSize: fullMediaSize, current: current)
        }
        return crop.width * fullMediaSize.width / max(.ulpOfOne, crop.height * fullMediaSize.height)
    }

    /// What cropping now changes: the picked keyframe, else the one under
    /// the playhead, else (where keyframes crop, past the first) a new one
    /// there, else the video's own crop.
    private func currentVideoCropTarget() -> VideoCropTarget {
        guard let videoEditor else { return .video }
        let edit = videoEditor.edit
        let visible = edit.visibleKeyframes.map(\.keyframe)
        let now = videoEditor.currentTime
        if let id = timelineView?.selectedKeyframeID, visible.contains(where: { $0.id == id }) {
            return .keyframe(id)
        }
        if let under = visible.first(where: { abs($0.time - now) <= CaptureViewerVideoEdit.keyframeTolerance }) {
            return .keyframe(under.id)
        }
        if edit.hasCropKeyframes, let first = visible.first, now >= first.time {
            return .newKeyframe(now)
        }
        return .video
    }

    private func videoCrop(for target: VideoCropTarget) -> CGRect {
        guard let edit = videoEditor?.edit else { return CaptureViewerCropGeometry.full }
        switch target {
        case .video:
            return edit.crop
        case .keyframe(let id):
            return edit.keyframes.first { $0.id == id }.map { edit.crop(at: $0.time) } ?? edit.crop
        case .newKeyframe(let time):
            return edit.crop(at: time)
        }
    }

    /// Said above the crop options on a video.
    private var videoCropTargetTitle: String {
        guard let videoEditor else { return "" }
        let edit = videoEditor.edit
        switch videoCropTarget ?? currentVideoCropTarget() {
        case .video:
            return edit.hasCropKeyframes ? "Before Keyframes" : "Whole Video"
        case .keyframe(let id):
            let time = edit.keyframes.first { $0.id == id }?.time ?? videoEditor.currentTime
            return "Keyframe at " + CaptureViewerVideoEdit.timeText(time)
        case .newKeyframe(let time):
            return "New Keyframe at " + CaptureViewerVideoEdit.timeText(time)
        }
    }

    /// A keyframe being cropped shows its own frame.
    private func seekToCropTarget() {
        guard let videoEditor, case .keyframe(let id)? = videoCropTarget,
              let keyframe = videoEditor.edit.keyframes.first(where: { $0.id == id }),
              abs(keyframe.time - videoEditor.currentTime) > CaptureViewerVideoEdit.keyframeTolerance else { return }
        videoEditor.seek(to: keyframe.time)
        timelineView?.setPlayhead(keyframe.time)
        annotationView.setCurrentTime(keyframe.time)
    }

    /// The crop drawn goes where it was aimed, as one undoable step.
    private func commitVideoCrop(_ rect: CGRect) {
        guard let videoEditor, let target = videoCropTarget else { return }
        var edit = videoEditor.edit
        switch target {
        case .video:
            edit.setCrop(rect)
        case .keyframe(let id):
            edit.setCrop(rect, keyframe: id)
        case .newKeyframe(let time):
            // One may have been added there meanwhile (F while cropping).
            let existing = edit.visibleKeyframes.first { abs($0.keyframe.time - time) <= CaptureViewerVideoEdit.keyframeTolerance }
            guard let id = existing?.keyframe.id ?? edit.insertKeyframe(at: time) else { return }
            edit.setCrop(rect, keyframe: id)
        }
        setVideoEdit(edit, actionName: "Crop")
    }

    /// Cropping, the playhead moved or a keyframe was picked: the crop so
    /// far goes to what it was aimed at, and the frame takes up what's
    /// aimed at now.
    private func retargetVideoCrop(seeking: Bool) {
        guard isCropping, videoEditor != nil, let current = videoCropTarget,
              currentVideoCropTarget() != current else { return }
        let rect = cropView.cropRect
        if rect != cropAtToolStart {
            commitVideoCrop(rect)
        }
        clearCropSteps()
        let target = currentVideoCropTarget()
        videoCropTarget = target
        if seeking {
            seekToCropTarget()
        }
        let start = videoCrop(for: target)
        cropAtToolStart = start
        cropView.aspectRatio = cropRatio(current: start)
        cropView.setCropRect(start, animated: seeking)
        toolOptions[.crop]?.refresh()
    }

    /// Not cropping, the well shows the part of the frame the crop (and its
    /// keyframes) shows at the playhead: following it as it plays, or
    /// reshaping the window, as for a photo, when its shape changes.
    private func followVideoCrop() {
        guard let videoEditor, !isCropping, !holdsVideoCrop, shownRectTransition == nil else { return }
        let edit = videoEditor.edit
        let target = edit.crop(at: videoEditor.currentTime)
        guard target != shownRect || edit.crop != layoutRect else { return }
        if CaptureViewerCropGeometry.hasSameShape(target, shownRect), CaptureViewerCropGeometry.hasSameShape(edit.crop, layoutRect) {
            applyShownRect(target, layout: edit.crop, windowFrame: nil)
        } else {
            transition(to: target, layout: edit.crop)
        }
    }

    /// The video was saved cropped: its file is now the crop, so the whole
    /// of it is what was showing (the window stays as it is).
    private func adoptSavedVideoCrop(_ crop: CGRect) {
        fullMediaSize = CGSize(width: fullMediaSize.width * crop.width, height: fullMediaSize.height * crop.height)
        videoSavedScale = CGSize(width: videoSavedScale.width * crop.width, height: videoSavedScale.height * crop.height)
        cropView.mediaSize = fullMediaSize
        annotationView.naturalMediaSize = fullMediaSize
        stopTransition()
        applyShownRect(CaptureViewerCropGeometry.full, windowFrame: nil)
        onCropChange?(CGRect(origin: .zero, size: videoSavedScale))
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
            guard let self, !visible, !self.isCropping else { return }
            self.cropView.isHidden = true
        }
    }

    /// Eases the media's corners to the cropping radius, or back.
    private func setMediaCornersCropping(_ cropping: Bool) {
        mediaCornerTransition?.link.invalidate()
        mediaCornerTransition = nil
        let target: CGFloat = cropping ? 1 : 0
        guard target != mediaCornerCropProgress else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil else {
            mediaCornerCropProgress = target
            needsLayout = true
            return
        }
        let link = displayLink(target: self, selector: #selector(mediaCornerLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        mediaCornerTransition = (link, nil, mediaCornerCropProgress, target)
    }

    @objc private func mediaCornerLinkDidFire(_ link: CADisplayLink) {
        guard var transition = mediaCornerTransition else { return }
        let startTime = transition.startTime ?? link.timestamp
        transition.startTime = startTime
        mediaCornerTransition = transition
        let progress = min(1, (link.timestamp - startTime) / Motion.duration(0.18))
        let eased = CGFloat(1 - pow(1 - progress, 3))
        mediaCornerCropProgress = transition.from + (transition.to - transition.from) * eased
        if progress >= 1 {
            link.invalidate()
            mediaCornerTransition = nil
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Glides the well to show `target` (unit rect of the image). The window
    /// reshapes to fit (`layout`, if given, for a video zoomed within its
    /// crop: the window is sized for that), placed so the image stays where
    /// it is on screen, as far as the screen allows.
    private func transition(to target: CGRect, layout: CGRect? = nil) {
        stopTransition()
        let targetLayout = layout ?? target
        // Nothing to reshape when the well already shows `target`.
        guard target != shownRect || targetLayout != layoutRect else { return }
        let fromFrame = window?.frame
        let toFrame = targetWindowFrame(showing: targetLayout)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil else {
            applyShownRect(target, layout: targetLayout, windowFrame: toFrame)
            return
        }
        if let toFrame, toFrame != fromFrame {
            toolbarView.dismissPopoversImmediately()
        }
        let link = displayLink(target: self, selector: #selector(transitionLinkDidFire(_:)))
        DisplayLinkSetup.install(link)
        shownRectTransition = (link, nil, shownRect, target, layoutRect, targetLayout, fromFrame, toFrame)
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
            layout: CaptureViewerCropGeometry.interpolate(transition.fromLayout, transition.toLayout, eased),
            windowFrame: frame
        )
        if progress >= 1 {
            stopTransition()
            applyShownRect(transition.toRect, layout: transition.toLayout, windowFrame: transition.toFrame)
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

    private func applyShownRect(_ rect: CGRect, layout: CGRect? = nil, windowFrame: CGRect?) {
        shownRect = rect
        layoutRect = layout ?? rect
        viewerLayout = viewerLayout.withNaturalMediaSize(CGSize(
            width: fullMediaSize.width * layoutRect.width,
            height: fullMediaSize.height * layoutRect.height
        ))
        (mediaView as? CaptureViewerImageView)?.setShownRect(rect)
        if videoEditor != nil {
            // Markup stays within what shows.
            annotationView.unitBounds = rect
        }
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
            height: visible.height - layout.topBarHeight - layout.bottomBarHeight - layout.timelineHeight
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

    // MARK: Laying in audio

    /// Sound or movie files dragged over a video or sound file (once it's
    /// loaded, and not while saving), whose sound can be laid in.
    private func droppableURLs(_ info: NSDraggingInfo) -> [URL] {
        guard let videoEditor, videoEditor.edit.duration > 0, saveState != .saving, saveState != .converting else { return [] }
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audiovisualContent) == true }
    }

    /// A sound track of a file dragged in: which of the file's, what
    /// Volume calls it, and how long it lasts.
    private typealias DroppedTrack = (url: URL, track: Int, name: String, length: Double)

    /// ⌘ or ⌃ held: what's dragged in starts right at the pointer, never snapping.
    private static var dropMovesFreely: Bool {
        !NSEvent.modifierFlags.intersection([.command, .control]).isEmpty
    }

    /// Reads each file's sound tracks off the main thread, so they can wait
    /// in lanes of their own while dragged over.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = droppableURLs(sender)
        acceptsDrop = !urls.isEmpty
        dropPoint = sender.draggingLocation
        dropGeneration += 1
        dropTracks = nil
        guard acceptsDrop else { return [] }
        let generation = dropGeneration
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { await Self.soundTracks(in: urls) }.value
            guard let self, self.dropGeneration == generation else { return }
            self.dropTracks = found
            // Nothing to lay in: the drag is turned away.
            guard !found.isEmpty else {
                self.acceptsDrop = false
                return
            }
            self.showDropPreview(found)
        }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropPoint = sender.draggingLocation
        if dropLanes > 0, let timelineView {
            timelineView.moveDropPreview(to: timelineView.convert(dropPoint, from: nil), free: Self.dropMovesFreely)
        }
        return acceptsDrop ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        endDropPreview()
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        endDropPreview()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        acceptsDrop = false
        endDropPreview()
    }

    /// Lays the tracks in where they wait; dropped before they were read,
    /// they're read first and start where they would have waited.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = droppableURLs(sender)
        guard !urls.isEmpty, let timelineView else {
            endDropPreview()
            return false
        }
        let point = timelineView.convert(sender.draggingLocation, from: nil)
        let free = Self.dropMovesFreely
        if let tracks = dropTracks, !tracks.isEmpty {
            let start = timelineView.dropPreviewStart ?? timelineView.dropStart(tracks.map(\.length), at: point, free: free)
            // The tracks take the lanes that waited for them, so the
            // timeline is already as tall as it will be.
            endDropPreview(keepingHeight: true)
            layIn(tracks, at: start)
            return true
        }
        endDropPreview()
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { await Self.soundTracks(in: urls) }.value
            guard let self, let timelineView = self.timelineView else { return }
            self.layIn(found, at: timelineView.dropStart(found.map(\.length), at: point, free: free))
        }
        return true
    }

    /// A lane for each dragged track below the rest, the window growing to
    /// fit them.
    private func showDropPreview(_ tracks: [DroppedTrack]) {
        guard let timelineView else { return }
        timelineView.setDropPreview(tracks.map(\.length), at: timelineView.convert(dropPoint, from: nil), free: Self.dropMovesFreely)
        dropLanes = tracks.count
        updateTimelineHeight()
    }

    /// The drag is over: its lanes go and the window shrinks back, unless
    /// `keepingHeight` for tracks about to take them.
    private func endDropPreview(keepingHeight: Bool = false) {
        dropGeneration += 1
        dropTracks = nil
        timelineView?.setDropPreview(nil, at: .zero, free: false)
        guard dropLanes > 0 else { return }
        dropLanes = 0
        if !keepingHeight {
            updateTimelineHeight()
        }
    }

    /// Lays in `tracks` from `time`, in one step (a beep, if there are none).
    private func layIn(_ tracks: [DroppedTrack], at time: Double) {
        guard let videoEditor else { return }
        var edit = videoEditor.edit
        for track in tracks {
            edit.addTrack(url: track.url, track: track.track, name: track.name, length: track.length, at: time)
        }
        if edit == videoEditor.edit {
            NSSound.beep()
        } else {
            setVideoEdit(edit, actionName: "Add Audio")
        }
        // Settles the height whatever happened to the lanes that waited.
        updateTimelineHeight()
    }

    /// Every sound track of `urls`; files without any are passed over.
    private nonisolated static func soundTracks(in urls: [URL]) async -> [DroppedTrack] {
        var found: [DroppedTrack] = []
        for url in urls {
            let asset = AVURLAsset(url: url)
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio) else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            for (index, track) in tracks.enumerated() {
                guard let range = try? await track.load(.timeRange) else { continue }
                let length = CMTimeGetSeconds(range.end)
                guard length.isFinite, length > 0 else { continue }
                found.append((url, index, tracks.count > 1 ? "\(stem), Track \(index + 1)" : stem, length))
            }
            withExtendedLifetime(asset) {}
        }
        return found
    }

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
            if handleCropShortcut(event) {
                return true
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
        if handleCropShortcut(event) {
            return true
        }
        return annotationView.handleKeyDown(event) || toolbarView.handleToolShortcut(event)
    }

    /// While cropping: Return applies the crop, M turns Measure on (or
    /// off) and L puts it where the last one was, as their tiles do (on a
    /// photo, in place of the Line tool's key and Markup's on a video).
    /// The arrows nudge the handle last pressed a pixel (⇧: ten).
    private func handleCropShortcut(_ event: NSEvent) -> Bool {
        guard isCropping else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            closeCropTool()
            return true
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty || modifiers == .shift,
           let step = CaptureViewerAnnotationView.arrowKeySteps[event.keyCode],
           cropView.nudgeHandle(by: step, pixels: modifiers == .shift ? CaptureViewerAnnotationView.largeNudge : 1) {
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "m":
            if !event.isARepeat {
                setCropMeasuring(!cropView.isMeasuring)
            }
            return true
        case "l":
            if !event.isARepeat {
                if lastCropRect == nil {
                    NSSound.beep()
                } else {
                    useLastCrop()
                }
            }
            return true
        default:
            return false
        }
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
            // Cropping, Escape puts the crop back and closes the tool.
            if isCropping {
                cancelCropping()
                return toolbarView.clearSelection()
            }
            return timelineView?.setSelectedKeyframe(nil) == true
                || timelineView?.setSelectedSegment(nil) == true
                || toolbarView.clearSelection()
        }
        if isCropping {
            cancelCropping()
        }
        return annotationView.deselect() || toolbarView.clearSelection()
    }

    func setInfo(title: String, pathExtension: String, details: String) {
        titlebarDragView.setInfo(title: title, pathExtension: pathExtension, details: details)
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
        let usualRadius = viewerLayout.mediaCornerRadius(forMediaSize: frame.size)
        let croppingRadius = min(usualRadius, Self.croppingMediaCornerRadius)
        let radius = usualRadius + (croppingRadius - usualRadius) * mediaCornerCropProgress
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
        tabBarView?.frame = CGRect(
            x: 0,
            y: bounds.height - viewerLayout.topBarHeight,
            width: bounds.width,
            height: viewerLayout.tabBarHeight
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMediaBorderColor()
    }

    /// Makes room for (or gives back) the row of tabs under the top bar.
    func setTabBarHeight(_ height: CGFloat) {
        guard viewerLayout.tabBarHeight != height else { return }
        viewerLayout = viewerLayout.withTabBarHeight(height)
        needsLayout = true
    }

    /// Hidden while a capture flies in, shown as it lands.
    func setMediaVisible(_ visible: Bool) {
        let views: [NSView] = [mediaClipView, annotationView]
        guard visible else {
            views.forEach { $0.alphaValue = 0 }
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            views.forEach { $0.animator().alphaValue = 1 }
        }
    }

    /// Another tab is taking the window: finish what's in hand and pause.
    func willHideTab() {
        titlebarDragView.endEditingTitle()
        toolbarView.dismissPopoversImmediately()
        _ = setPanOverride(false)
        if let videoEditor {
            videoEditor.pause()
        } else {
            player?.pause()
        }
    }

    /// This tab is in front; the first time, it starts as a new viewer does.
    func didShowTab() {
        guard !hasPresented else { return }
        didPresent()
    }

    /// ⌘C while cropping: the cropped part at full size (of a video, its
    /// frame under the playhead), as its own capture (the flash and the
    /// flight into a corner preview, copied as captures are). Returns
    /// whether there was a crop to copy.
    func copyCrop() -> Bool {
        guard isCropping, let window else { return false }
        let crop = cropView.cropRect
        let onScreen = window.convertToScreen(cropView.convert(cropView.cropFrame, to: nil))
        let title = window.title
        if let videoEditor {
            let url = videoEditor.url
            let time = videoEditor.currentTime
            Task { @MainActor in
                guard let frame = await Self.frame(of: url, at: time), let image = Self.cropped(frame, to: crop) else {
                    NSSound.beep()
                    return
                }
                CaptureViewerWindowController.onCapture?(image, onScreen, title)
            }
            return true
        }
        guard mediaView is CaptureViewerImageView, let image = Self.cropped(sourceImage, to: crop) else { return false }
        CaptureViewerWindowController.onCapture?(image, onScreen, title)
        return true
    }

    func didPresent() {
        hasPresented = true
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
        // The pointer stays an arrow: a hand would promise a drag that the
        // tools above (Select's marquee, drawing) mostly take for themselves.
        dragLocation = convert(event.locationInWindow, from: nil)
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
    /// The file's own name and extension, and a different one of each
    /// typed into the title and not saved yet.
    private var fileTitle = ""
    private var fileExtension = ""
    private(set) var pendingTitle: String?
    private(set) var pendingExtension: String?
    /// What else the file can be saved as; its own extension can too,
    /// unless the edits can't be written in its format.
    var savableExtensions: Set<String> = [] {
        didSet { styleTitle() }
    }
    /// The edits can be written under the extension shown (else it's red).
    var writesCurrentExtension = true {
        didSet { if writesCurrentExtension != oldValue { styleTitle() } }
    }
    /// A new name was typed (or the old one put back).
    var onTitleEdit: (() -> Void)?
    /// A right-click (or ⌃-click) on the name, while it isn't being edited.
    var titleMenu: NSMenu?
    /// Where typing goes once the name is done.
    weak var focusAfterEditing: NSView?
    private var isEditingTitle = false
    private var cancelsEdit = false
    private var editingClickMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.delegate = self
        titleLabel.focusRingType = .none
        // For the extension's colour while it's being typed.
        titleLabel.allowsEditingTextAttributes = true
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

    func setInfo(title: String, pathExtension: String, details: String) {
        fileTitle = title
        fileExtension = pathExtension
        if pendingTitle == title { pendingTitle = nil }
        if pendingExtension?.lowercased() == pathExtension.lowercased() { pendingExtension = nil }
        showName()
        detailsLabel.stringValue = details
        needsLayout = true
    }

    /// What the title shows: a new name typed in, or the file's own.
    var currentTitle: String { pendingTitle ?? fileTitle }
    var currentExtension: String { pendingExtension ?? fileExtension }

    /// A new extension typed that the file can't be saved as, or one the
    /// edits can't be written in.
    var hasUnsavableExtension: Bool {
        !writesCurrentExtension || pendingExtension.map { !savableExtensions.contains($0.lowercased()) } ?? false
    }

    /// Once `stem` and `pathExtension` are saved they're the file's own
    /// (a suffix may have been added to the name); newer ones typed
    /// meanwhile stay.
    func clearPendingName(ifEqualTo stem: String?, pathExtension: String?) {
        if pendingTitle == stem { pendingTitle = nil }
        if pendingExtension == pathExtension { pendingExtension = nil }
        showName()
        onTitleEdit?()
    }

    /// The name with its extension, unless it's being edited.
    private func showName() {
        let name = CaptureViewerInfo.fileName(stem: currentTitle, pathExtension: currentExtension)
        if !isEditingTitle {
            titleLabel.stringValue = name
            styleTitle()
        }
        titleLabel.toolTip = name
    }

    /// The name as shown (or typed), its extension red if the file can't
    /// be saved as that, as the preview's rename field does.
    private func styleTitle() {
        let editor = isEditingTitle ? titleLabel.currentEditor() as? NSTextView : nil
        let string = editor?.string ?? titleLabel.stringValue
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = isEditingTitle ? .byClipping : .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [
            .font: titleLabel.font ?? .systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let styled = NSMutableAttributedString(string: string, attributes: attributes)
        let savable = writesCurrentExtension ? savableExtensions.union([fileExtension.lowercased()]) : savableExtensions
        if let range = PreviewSaveRequest.unsupportedExtensionRange(in: string, supportedExtensions: savable) {
            styled.addAttribute(.foregroundColor, value: NSColor.systemRed, range: range)
        }
        if editor != nil {
            titleLabel.restyle(styled, typingAttributes: attributes)
        } else {
            titleLabel.attributedStringValue = styled
        }
    }

    // MARK: Editing the name

    /// ⌘R: as a click on the name does. Whether it's now being edited.
    func beginRenaming() -> Bool {
        beginEditingTitle()
        return isEditingTitle
    }

    /// The title becomes editable where it is, looking just the same, with
    /// the name selected (not its extension).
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
        styleTitle()
        titleLabel.currentEditor()?.selectedRange = PreviewSaveRequest.stemRange(in: titleLabel.stringValue)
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

    func controlTextDidChange(_ notification: Notification) {
        styleTitle()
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
        if !cancelsEdit, let name = CaptureViewerInfo.fileName(from: titleLabel.stringValue, currentExtension: currentExtension) {
            pendingTitle = name.stem == fileTitle ? nil : name.stem
            pendingExtension = name.pathExtension.lowercased() == fileExtension.lowercased() ? nil : name.pathExtension
        }
        cancelsEdit = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.cell?.isScrollable = false
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.cell?.truncatesLastVisibleLine = true
        showName()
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

    /// Lays out again for an accessory that changed size, springing it and
    /// the details to their new places when `springs`.
    func accessoryDidResize(springs: Bool) {
        let moving = [accessoryView?.layer, detailsLabel.layer].compactMap { $0 }
        let before = moving.map { $0.presentation()?.position ?? $0.position }
        needsLayout = true
        layoutSubtreeIfNeeded()
        guard springs, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for (moved, position) in zip(moving, before) where position != moved.position {
            moved.add(captureViewerKeySpring(#keyPath(CALayer.position), from: NSValue(point: position), to: NSValue(point: moved.position)), forKey: "accessory-spring-position")
        }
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
        let label = CaptureViewerFileNameField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = color
        label.lineBreakMode = truncation
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let titleMenu, !isEditingTitle, !titleLabel.isHidden,
              titleLabel.frame.contains(convert(event.locationInWindow, from: nil)) else {
            return super.menu(for: event)
        }
        return titleMenu
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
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

/// A label that edits as a file name: a double-click picks the name or the
/// extension alone (on the dot, all of it), where the system would take
/// "name.png" as one word.
@MainActor
private final class CaptureViewerFileNameField: NSTextField {
    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }

    private final class Cell: NSTextFieldCell {
        private lazy var editor: NSTextView = {
            let editor = Editor()
            editor.isFieldEditor = true
            editor.allowsUndo = true
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    }

    private final class Editor: NSTextView {
        override func selectionRange(
            forProposedRange proposedCharRange: NSRange,
            granularity: NSSelectionGranularity
        ) -> NSRange {
            guard granularity == .selectByWord else {
                return super.selectionRange(forProposedRange: proposedCharRange, granularity: granularity)
            }
            return PreviewSaveRequest.wordSelectionRange(in: string, around: proposedCharRange)
        }
    }
}

/// The player without its own two-finger scrubbing: only the timeline
/// scrubs a video.
@MainActor
private final class CaptureViewerPlayerView: AVPlayerView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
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

/// The viewer window's look, shared with the capture toolbar.
@MainActor
enum CaptureViewerStyle {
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
    fileprivate static func windowShadow(for appearance: NSAppearance) -> CaptureViewerShadow {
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

    /// A live view pinned to the window's top-right corner (Save and Copy).
    /// `frameFromTopRight` is measured from that corner, x negative.
    func setTrailingAccessory(_ view: NSView, frameFromTopRight: CGRect) {
        transitionView.setTrailingAccessory(view, frameFromTopRight: frameFromTopRight)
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
    /// Save and Copy, live, pinned there too.
    private var trailingAccessory: (view: NSView, frameFromTopRight: CGRect)?
    private var appliedGeometry: CaptureViewerTransitionGeometry?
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

    func setTrailingAccessory(_ view: NSView, frameFromTopRight: CGRect) {
        trailingAccessory?.view.removeFromSuperview()
        view.wantsLayer = true
        addSubview(view)
        trailingAccessory = (view, frameFromTopRight)
        if let appliedGeometry {
            placeTrailingAccessory(for: appliedGeometry)
        }
    }

    private func placeTrailingAccessory(for geometry: CaptureViewerTransitionGeometry) {
        guard let (view, frame) = trailingAccessory else { return }
        let corner = topRight(of: geometry.backdropFrame)
        view.frame = CGRect(
            x: corner.x + frame.minX,
            y: corner.y - frame.minY - frame.height,
            width: frame.width,
            height: frame.height
        )
        view.layer?.opacity = geometry.backdropOpacity
    }

    func apply(_ geometry: CaptureViewerTransitionGeometry) {
        appliedGeometry = geometry
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeTrailingAccessory(for: geometry)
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
        // Save and Copy move with that corner, from where it starts.
        if let accessoryLayer = trailingAccessory?.view.layer {
            let from = topRight(of: start.backdropFrame)
            let to = topRight(of: end.backdropFrame)
            let move = CABasicAnimation(keyPath: #keyPath(CALayer.position))
            move.isAdditive = true
            move.fromValue = NSValue(point: CGPoint(x: from.x - to.x, y: from.y - to.y))
            move.toValue = NSValue(point: .zero)
            let accessory = CAAnimationGroup()
            accessory.animations = [move, lightsOpacity]
            accessory.duration = duration
            accessory.timingFunction = timing
            accessoryLayer.add(accessory, forKey: "viewer-top-bar-accessory")
        }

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

