//
//  FinderCustomConversionWindowController.swift
//  snap
//
//  Small native window opened by the Finder extension's Custom… command.
//

import AppKit
import Observation
import SharedUI
import SwiftUI

private enum FinderCustomConversionLayout {
    static let windowWidth: CGFloat = 380
    static let contentPadding: CGFloat = 20
    static let trafficLightDiameter: CGFloat = 14
    static let trafficLightGap: CGFloat = 9
    static let fileCountGap: CGFloat = 12
}

@MainActor
final class FinderCustomConversionWindowController: NSObject, NSWindowDelegate {
    static let shared = FinderCustomConversionWindowController()

    private var window: NSWindow?
    private var model: FinderCustomConversionModel?
    private var focusRestoration: ApplicationFocusRestoration?
    private var fileCountLabel: NSTextField?
    private var mediaKindControl: LiquidGlassTabSwitcher?
    private var titlebarConstraints: [NSLayoutConstraint] = []

    private override init() {
        super.init()
    }

    func present(sourceURLs: [URL]) {
        guard !sourceURLs.isEmpty else { return }
        dismiss(restoreFocus: false)

        let model = FinderCustomConversionModel(sourceURLs: sourceURLs)
        self.model = model
        focusRestoration = ApplicationFocusRestoration.capture()

        let fileCountLabel = NSTextField(labelWithString: model.fileCountLabel)
        fileCountLabel.font = .systemFont(
            ofSize: NSFont.systemFontSize,
            weight: .semibold
        )
        fileCountLabel.lineBreakMode = .byClipping
        fileCountLabel.sizeToFit()
        self.fileCountLabel = fileCountLabel

        if model.showsKindSwitcher {
            let mediaKindControl = LiquidGlassTabSwitcher(
                labels: ["Video", "Audio"],
                selectedSegment: model.selectedKind == .video ? 0 : 1,
                target: self,
                action: #selector(mediaKindDidChange(_:))
            )
            mediaKindControl.setAccessibilityLabel("Output media type")
            self.mediaKindControl = mediaKindControl
        }

        let hostingController = NSHostingController(
            rootView: FinderCustomConversionView(
                model: model,
                onCancel: { [weak self] in self?.cancel() },
                onConvert: { [weak self] in self?.startConversion() }
            )
        )
        hostingController.safeAreaRegions = []
        let window = NSWindow(contentViewController: hostingController)
        window.title = sourceURLs.count == 1
            ? sourceURLs[0].lastPathComponent
            : "Convert \(sourceURLs.count) Items"
        // Title-bar-less window: traffic lights float inside the content area.
        window.styleMask.remove(.resizable)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window

        SnapApplicationActivation.activateForTransientUI(ignoringOtherApps: true)
        window.setContentSize(hostingController.view.fittingSize)
        centerOnCursorScreen(window)
        window.makeKeyAndOrderFront(nil)
        installTitlebarLayout(in: window)
        Task { @MainActor [weak self, weak window] in
            await Task.yield()
            guard let self, let window else { return }
            self.installTitlebarLayout(in: window)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        dismiss(restoreFocus: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === self.window else { return }
        installTitlebarLayout(in: window)
    }

    private func cancel() {
        dismiss(restoreFocus: true)
    }

    @objc private func mediaKindDidChange(_ sender: NSSegmentedControl) {
        guard let model else { return }
        model.selectedKind = sender.selectedSegment == 0 ? .video : .audio
    }

    private func startConversion() {
        guard let model else { return }
        let sourceURLs = model.sourceURLs
        let targetFormat = model.targetFormat
        let options = FinderConversionOptions(
            quality: Int(model.quality),
            framesPerSecond: model.showsFramesPerSecond
                ? Int(model.framesPerSecond)
                : FinderGIFConversionSettings.defaultFramesPerSecond,
            maxHeight: model.showsResolution
                ? model.resolution.maxHeight
                : nil
        )
        dismiss(restoreFocus: true)
        FinderConversionRequestHandler.shared.convert(
            sourceURLs: sourceURLs,
            to: targetFormat,
            options: options
        )
    }

    private func dismiss(restoreFocus: Bool) {
        if let window {
            window.delegate = nil
            window.orderOut(nil)
        }
        NSLayoutConstraint.deactivate(titlebarConstraints)
        titlebarConstraints.removeAll()
        fileCountLabel?.removeFromSuperview()
        fileCountLabel = nil
        mediaKindControl?.removeFromSuperview()
        mediaKindControl = nil
        window = nil
        model = nil
        if restoreFocus, let focusRestoration {
            focusRestoration.restore()
        }
        focusRestoration = nil
    }

    private func centerOnCursorScreen(_ window: NSWindow) {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(cursor) }
            ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        let origin = NSPoint(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2
        )
        window.setFrameOrigin(origin)
    }

    private func installTitlebarLayout(in window: NSWindow) {
        guard titlebarConstraints.isEmpty,
              let closeButton = window.standardWindowButton(.closeButton),
              let miniaturizeButton = window.standardWindowButton(.miniaturizeButton),
              let zoomButton = window.standardWindowButton(.zoomButton),
              let titlebarView = closeButton.superview,
              miniaturizeButton.superview === titlebarView,
              zoomButton.superview === titlebarView,
              let frameView = window.contentView?.superview,
              let fileCountLabel else { return }

        let buttons = [closeButton, miniaturizeButton, zoomButton]
        for button in buttons {
            button.translatesAutoresizingMaskIntoConstraints = false
        }
        fileCountLabel.translatesAutoresizingMaskIntoConstraints = false
        frameView.addSubview(fileCountLabel, positioned: .above, relativeTo: nil)

        let trafficLightCenterInset = FinderCustomConversionLayout.contentPadding
            + closeButton.frame.height / 2
        let fileCountLeadingInset = FinderCustomConversionLayout.fileCountGap
            + fileCountLabel.alignmentRectInsets.left
        titlebarConstraints = [
            closeButton.leadingAnchor.constraint(
                equalTo: titlebarView.leadingAnchor,
                constant: FinderCustomConversionLayout.contentPadding
            ),
            closeButton.centerYAnchor.constraint(
                equalTo: titlebarView.topAnchor,
                constant: trafficLightCenterInset
            ),
            miniaturizeButton.leadingAnchor.constraint(
                equalTo: closeButton.trailingAnchor,
                constant: FinderCustomConversionLayout.trafficLightGap
            ),
            miniaturizeButton.centerYAnchor.constraint(
                equalTo: closeButton.centerYAnchor
            ),
            zoomButton.leadingAnchor.constraint(
                equalTo: miniaturizeButton.trailingAnchor,
                constant: FinderCustomConversionLayout.trafficLightGap
            ),
            zoomButton.centerYAnchor.constraint(
                equalTo: closeButton.centerYAnchor
            ),
            fileCountLabel.leadingAnchor.constraint(
                equalTo: zoomButton.trailingAnchor,
                constant: fileCountLeadingInset
            ),
            fileCountLabel.centerYAnchor.constraint(
                equalTo: closeButton.centerYAnchor
            ),
        ]
        if let mediaKindControl {
            mediaKindControl.translatesAutoresizingMaskIntoConstraints = false
            frameView.addSubview(mediaKindControl, positioned: .above, relativeTo: nil)
            titlebarConstraints += [
                mediaKindControl.trailingAnchor.constraint(
                    equalTo: frameView.trailingAnchor,
                    constant: -FinderCustomConversionLayout.contentPadding
                ),
                mediaKindControl.centerYAnchor.constraint(
                    equalTo: closeButton.centerYAnchor
                ),
            ]
        }
        NSLayoutConstraint.activate(titlebarConstraints)
        frameView.layoutSubtreeIfNeeded()
    }
}

@MainActor
@Observable
private final class FinderCustomConversionModel {
    private static let videoFormats: [FinderMediaConversionService.Format] = [
        .mp4, .mov, .m4v, .gif, .webm,
    ]
    private static let audioFormats: [FinderMediaConversionService.Format] = [
        .mp3, .wav, .m4a, .aac, .flac, .aiff,
    ]

    let sourceURLs: [URL]
    let fileCountLabel: String

    /// Shown only when every source is a video file; audio-only (or mixed)
    /// selections convert to audio directly.
    let showsKindSwitcher: Bool

    var selectedKind: FinderMediaConversionService.MediaKind {
        didSet {
            if !availableFormats.contains(targetFormat) {
                targetFormat = availableFormats[0]
            }
        }
    }

    var targetFormat: FinderMediaConversionService.Format
    var quality = Double(FinderConversionOptions.defaultQuality)
    var framesPerSecond = Double(FinderGIFConversionSettings.defaultFramesPerSecond)
    var resolution = FinderConversionResolution.original

    init(sourceURLs: [URL]) {
        self.sourceURLs = sourceURLs
        let kinds = sourceURLs.compactMap {
            FinderMediaConversionService.kind(for: $0)
        }
        let allVideo = kinds.count == sourceURLs.count
            && kinds.allSatisfy({ $0 == .video })
        let allAudio = kinds.count == sourceURLs.count
            && kinds.allSatisfy({ $0 == .audio })
        showsKindSwitcher = allVideo
        selectedKind = allVideo ? .video : .audio
        targetFormat = allVideo ? .mp4 : .mp3

        if allVideo {
            fileCountLabel = sourceURLs.count == 1
                ? "1 video"
                : "\(sourceURLs.count) videos"
        } else if allAudio {
            fileCountLabel = sourceURLs.count == 1
                ? "1 audio file"
                : "\(sourceURLs.count) audio files"
        } else {
            fileCountLabel = sourceURLs.count == 1
                ? "1 file"
                : "\(sourceURLs.count) files"
        }
    }

    var availableFormats: [FinderMediaConversionService.Format] {
        selectedKind == .video ? Self.videoFormats : Self.audioFormats
    }

    var formatSubtitle: String {
        if selectedKind == .video {
            return "Chooses the video file type to create."
        }
        let containsVideo = sourceURLs.contains {
            FinderMediaConversionService.kind(for: $0) == .video
        }
        return containsVideo
            ? "Chooses the audio format; soundtracks are extracted from video files."
            : "Chooses the audio file type to create."
    }

    var qualitySubtitle: String {
        targetFormat == .gif
            ? "Balances color depth against file size."
            : "Balances output quality against file size."
    }

    /// Lossless audio formats have no quality dial.
    var showsQuality: Bool {
        switch targetFormat {
        case .wav, .flac, .aiff:
            return false
        default:
            return true
        }
    }

    var showsFramesPerSecond: Bool {
        targetFormat == .gif
    }

    var showsResolution: Bool {
        targetFormat.kind == .video
    }
}

private struct FinderCustomConversionView: View {
    @Bindable var model: FinderCustomConversionModel
    let onCancel: () -> Void
    let onConvert: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Color.clear
                .frame(height: FinderCustomConversionLayout.trafficLightDiameter)

            SettingsMenuRow(
                title: "Format",
                subtitle: model.formatSubtitle,
                selection: $model.targetFormat,
                menuWidth: 120
            ) {
                ForEach(model.availableFormats, id: \.self) { format in
                    Text(format.displayName).tag(format)
                }
            }

            if model.showsQuality {
                // Continuous dial — a stepped 0…100 slider draws far too many
                // notches; haptic ticks every 5 points give the same feel.
                sliderRow(
                    title: "Quality",
                    subtitle: model.qualitySubtitle,
                    value: $model.quality,
                    in: 0...100,
                    valueLabel: "\(Int(model.quality))",
                    accessibilityLabel: "Quality"
                )
                .onChange(of: model.quality) { oldValue, newValue in
                    if Int(oldValue / 5) != Int(newValue / 5) {
                        hapticTick()
                    }
                }
            }

            if model.showsFramesPerSecond {
                sliderRow(
                    title: "Frames per second",
                    subtitle: "Controls how smoothly the animation plays.",
                    value: $model.framesPerSecond,
                    in: Double(FinderConversionOptions.minimumGIFFramesPerSecond)
                        ... Double(FinderConversionOptions.maximumGIFFramesPerSecond),
                    step: 1,
                    valueLabel: "\(Int(model.framesPerSecond)) fps",
                    accessibilityLabel: "Frames per second"
                )
                .onChange(of: model.framesPerSecond) { oldValue, newValue in
                    if Int(oldValue) != Int(newValue) {
                        hapticTick()
                    }
                }
            }

            if model.showsResolution {
                HStack {
                    SettingLabel(
                        title: "Resolution",
                        subtitle: "Scales the video down to fit; never enlarges it."
                    )
                    Slider(
                        value: Binding(
                            get: { Double(model.resolution.rawValue) },
                            set: {
                                model.resolution =
                                    FinderConversionResolution(rawValue: Int($0))
                                        ?? .original
                            }
                        ),
                        in: 0...Double(FinderConversionResolution.original.rawValue),
                        step: 1
                    )
                    .accessibilityLabel("Resolution")
                    .onChange(of: model.resolution) { _, _ in
                        hapticTick()
                    }
                    Text(model.resolution.displayName)
                        .frame(minWidth: 64, alignment: .trailing)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Convert", action: onConvert)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .padding(FinderCustomConversionLayout.contentPadding)
        .frame(width: FinderCustomConversionLayout.windowWidth)
    }

    private func sliderRow(
        title: String,
        subtitle: String,
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        step: Double? = nil,
        valueLabel: String,
        accessibilityLabel: String
    ) -> some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            if let step {
                Slider(value: value, in: range, step: step)
                    .accessibilityLabel(accessibilityLabel)
            } else {
                Slider(value: value, in: range)
                    .accessibilityLabel(accessibilityLabel)
            }
            Text(valueLabel)
                .monospacedDigit()
                .frame(minWidth: 64, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
    }
}

/// Trackpad haptic tick, fired when a slider crosses a notch boundary.
private func hapticTick() {
    NSHapticFeedbackManager.defaultPerformer.perform(
        .alignment,
        performanceTime: .now
    )
}
