//
//  FinderConversionProgressPresenter.swift
//  snap
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class FinderConversionProgressPresenter {
    static let shared = FinderConversionProgressPresenter()

    private var window: FinderConversionProgressWindow?
    private var model: FinderConversionProgressModel?
    private var generation = 0

    private init() {}

    func show(total: Int) {
        guard total > 0 else { return }
        let cursor = NSEvent.mouseLocation
        guard let screen = ScreenGeometry.screen(containing: cursor) else { return }

        generation &+= 1
        dismissCurrent()

        let model = FinderConversionProgressModel(total: total)
        let window = FinderConversionProgressWindow(
            model: model,
            cursor: cursor,
            screenFrame: screen.frame
        )
        self.model = model
        self.window = window
        window.fadeIn()
    }

    func update(completed: Int) {
        guard let model else { return }
        withAnimation(.snappy(duration: 0.2)) {
            model.completed = min(model.total, max(0, completed))
        }
    }

    func finish() async {
        guard let window else { return }
        let currentGeneration = generation
        do {
            try await Task.sleep(for: .milliseconds(350))
        } catch {
            return
        }
        guard currentGeneration == generation, self.window === window else { return }

        window.fadeOut()
        do {
            try await Task.sleep(for: .milliseconds(180))
        } catch {
            return
        }
        guard currentGeneration == generation, self.window === window else { return }
        window.orderOut(nil)
        self.window = nil
        model = nil
    }

    private func dismissCurrent() {
        window?.stopTracking()
        window?.orderOut(nil)
        window = nil
        model = nil
    }
}

@MainActor
@Observable
private final class FinderConversionProgressModel {
    let total: Int
    var completed = 0

    init(total: Int) {
        self.total = total
    }
}

@MainActor
private final class FinderConversionProgressWindow: NSPanel {
    private static let margin: CGFloat = 8

    private let pillView: FinderConversionProgressPillHostView
    private let pillSize: CGSize
    private var currentScreenFrame: CGRect
    private var lastCursor: CGPoint
    private var cursorFollower: CursorFollower?

    init(
        model: FinderConversionProgressModel,
        cursor: CGPoint,
        screenFrame: CGRect
    ) {
        let pillView = FinderConversionProgressPillHostView(model: model)
        let pillSize = pillView.intrinsicContentSize
        self.pillView = pillView
        self.pillSize = pillSize
        currentScreenFrame = screenFrame
        lastCursor = cursor

        let pillFrame = CursorAttachmentLayout.frame(
            size: pillSize,
            cursor: cursor,
            screenFrame: screenFrame
        )
        let windowFrame = pillFrame.insetBy(dx: -Self.margin, dy: -Self.margin)
        super.init(
            contentRect: windowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        let container = NSView(frame: CGRect(origin: .zero, size: windowFrame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        pillView.frame = CGRect(
            origin: CGPoint(x: Self.margin, y: Self.margin),
            size: pillSize
        )
        container.addSubview(pillView)
        contentView = container

        WindowConfiguration.apply(.passive, to: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func fadeIn() {
        pillView.alphaValue = 0
        orderFrontRegardless()
        startTracking()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionSpec.ocrFadeIn
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pillView.animator().alphaValue = 1
        }
    }

    func fadeOut() {
        stopTracking()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = MotionSpec.ocrFadeOut
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            pillView.animator().alphaValue = 0
        }
    }

    func stopTracking() {
        cursorFollower?.stop()
        cursorFollower = nil
    }

    private func startTracking() {
        stopTracking()
        let follower = CursorFollower(
            displayView: pillView,
            cursor: lastCursor,
            screenFrame: currentScreenFrame,
            response: MotionSpec.cursorAttachmentFollowResponse
        ) { [weak self] sample in
            self?.trackCursor(sample)
        }
        cursorFollower = follower
        follower.start()
    }

    private func trackCursor(_ sample: CursorFollower.Sample) {
        lastCursor = sample.cursor
        currentScreenFrame = sample.screenFrame
        let pillFrame = CursorAttachmentLayout.frame(
            size: pillSize,
            cursor: lastCursor,
            screenFrame: currentScreenFrame
        )
        setFrame(
            pillFrame.insetBy(dx: -Self.margin, dy: -Self.margin),
            display: true
        )
    }
}

@MainActor
private final class FinderConversionProgressPillHostView: NSView {
    private static let statusText = "Converting"
    private static let contentSpacing: CGFloat = 4

    private let fixedSize: CGSize
    private let hostingView: NSHostingView<FinderConversionProgressPillView>

    init(model: FinderConversionProgressModel) {
        let reservedLabel = "\(model.total)/\(model.total)"
        let reservedTextSize = (reservedLabel as NSString).size(withAttributes: [
            .font: MeasurementPillLayout.durationFont,
        ])
        let statusTextSize = (Self.statusText as NSString).size(withAttributes: [
            .font: MeasurementPillLayout.durationFont,
        ])
        let textWidth = ceil(reservedTextSize.width)
        let size = CGSize(
            width: ceil(
                statusTextSize.width
                    + Self.contentSpacing
                    + textWidth
                    + MeasurementPillLayout.padX * 2
            ),
            height: ceil(
                max(statusTextSize.height, reservedTextSize.height)
                    + MeasurementPillLayout.padY * 2
            )
        )
        fixedSize = size
        hostingView = NSHostingView(
            rootView: FinderConversionProgressPillView(
                model: model,
                textWidth: textWidth,
                contentSpacing: Self.contentSpacing
            )
        )
        super.init(frame: CGRect(origin: .zero, size: size))

        PillChrome.configureShadow(self)
        hostingView.sizingOptions = []
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize { fixedSize }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        PillChrome.drawCapsule(in: bounds)
    }
}

private struct FinderConversionProgressPillView: View {
    let model: FinderConversionProgressModel
    let textWidth: CGFloat
    let contentSpacing: CGFloat

    var body: some View {
        HStack(spacing: contentSpacing) {
            Text("Converting")
                .font(.system(size: 12, weight: .medium, design: .rounded))

            Text("\(model.completed)/\(model.total)")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(model.completed)))
                .frame(width: textWidth, alignment: .trailing)
        }
        .foregroundStyle(Color(nsColor: MeasurementPillLayout.labelColor))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Converting \(model.completed) of \(model.total)")
    }
}
