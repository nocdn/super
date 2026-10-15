import AppKit
import Observation
import SwiftUI

/// A small pill beside the cursor saying what's under way and how far it's
/// got ("Converting 1/3", "Transcribing 2/2"), following the pointer until
/// the work is done. Snap's Finder conversions and Super's Finder
/// transcriptions both use it.
@MainActor
public final class CursorProgressPillPresenter {
    private let configuration: @MainActor () -> CursorFollowingPanelConfiguration
    private let configureWindow: @MainActor (NSPanel) -> Void
    private var window: CursorFollowingPanel?
    private var model: CursorProgressPillModel?
    private var generation = 0

    /// `configuration` is read for each pill (so an app's motion settings
    /// apply as they change); `configureWindow` lets an app set its panels
    /// up its own way (Snap keeps them out of its captures).
    public init(
        configuration: @escaping @MainActor () -> CursorFollowingPanelConfiguration = { .standard },
        configureWindow: @escaping @MainActor (NSPanel) -> Void = { _ in }
    ) {
        self.configuration = configuration
        self.configureWindow = configureWindow
    }

    /// Shows `title` with `count`/`total` after it; for a single item the
    /// count only shows if `showsCountForSingleItem`. `reservingTitles` are
    /// titles it may change to (see `finish`), so the pill is wide enough
    /// for them from the start.
    public func show(
        title: String,
        count: Int,
        total: Int,
        showsCountForSingleItem: Bool,
        reservingTitles: [String] = []
    ) {
        guard total > 0 else { return }
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main else { return }

        generation &+= 1
        dismissCurrent()

        let model = CursorProgressPillModel(
            title: title,
            count: count,
            total: total,
            showsCount: total > 1 || showsCountForSingleItem
        )
        let pillView = CursorProgressPillHostView(model: model, titles: [title] + reservingTitles)
        let window = CursorFollowingPanel(
            hostedView: pillView,
            contentSize: pillView.intrinsicContentSize,
            cursor: cursor,
            screenFrame: screen.frame,
            configuration: configuration()
        )
        configureWindow(window)
        self.model = model
        self.window = window
        window.present()
    }

    public func update(count: Int) {
        guard let model else { return }
        withAnimation(.snappy(duration: 0.2)) {
            model.count = min(model.total, max(0, count))
        }
    }

    /// Says `title` instead (without the count) if given, holds a moment,
    /// then fades away.
    public func finish(title: String? = nil, holdFor hold: Duration = .milliseconds(350)) async {
        guard let window else { return }
        if let title, let model {
            withAnimation(.snappy(duration: 0.2)) {
                model.title = title
                model.showsCount = false
            }
        }
        let currentGeneration = generation
        do {
            try await Task.sleep(for: hold)
        } catch {
            return
        }
        guard currentGeneration == generation, self.window === window else { return }

        window.dismiss()
        do {
            try await Task.sleep(for: .seconds(window.configuration.fadeOutDuration))
        } catch {
            return
        }
        guard currentGeneration == generation, self.window === window else { return }
        window.orderOut(nil)
        self.window = nil
        model = nil
    }

    private func dismissCurrent() {
        window?.stopFollowing()
        window?.orderOut(nil)
        window = nil
        model = nil
    }
}

@MainActor
@Observable
private final class CursorProgressPillModel {
    var title: String
    var count: Int
    let total: Int
    var showsCount: Bool

    init(title: String, count: Int, total: Int, showsCount: Bool) {
        self.title = title
        self.count = count
        self.total = total
        self.showsCount = showsCount
    }
}

@MainActor
private final class CursorProgressPillHostView: NSView {
    private static let contentSpacing: CGFloat = 4
    private static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 12, weight: .medium)
        let rounded = base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor
        let descriptor = rounded.addingAttributes([
            .featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
            ]],
        ])
        return NSFont(descriptor: descriptor, size: 12) ?? base
    }()

    private let fixedSize: CGSize
    private let hostingView: NSHostingView<CursorProgressPillView>

    /// Sized once, for the widest of `titles` with the count's widest form,
    /// so it never resizes as it counts.
    init(model: CursorProgressPillModel, titles: [String]) {
        func size(_ text: String) -> CGSize {
            (text as NSString).size(withAttributes: [.font: Self.font])
        }
        let countWidth = ceil(size("\(model.total)/\(model.total)").width)
        let titleWidth = titles.map { ceil(size($0).width) }.max() ?? 0
        let countSpace = model.showsCount ? Self.contentSpacing + countWidth : 0
        fixedSize = CGSize(
            width: ceil(titleWidth + countSpace + CursorPillChrome.horizontalPadding * 2),
            height: ceil(size("0").height + CursorPillChrome.verticalPadding * 2)
        )
        hostingView = NSHostingView(
            rootView: CursorProgressPillView(
                model: model,
                countWidth: countWidth,
                contentSpacing: Self.contentSpacing
            )
        )
        super.init(frame: CGRect(origin: .zero, size: fixedSize))

        CursorPillChrome.configureShadow(self)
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
        CursorPillChrome.drawCapsule(in: bounds)
    }
}

private struct CursorProgressPillView: View {
    let model: CursorProgressPillModel
    let countWidth: CGFloat
    let contentSpacing: CGFloat

    var body: some View {
        HStack(spacing: contentSpacing) {
            Text(model.title)
                .font(.system(size: 12, weight: .medium, design: .rounded))

            if model.showsCount {
                Text("\(model.count)/\(model.total)")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(model.count)))
                    .frame(width: countWidth, alignment: .trailing)
            }
        }
        .foregroundStyle(Color(nsColor: CursorPillChrome.labelColor))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(model.showsCount ? "\(model.title) \(model.count) of \(model.total)" : model.title)
    }
}
