//
//  PillChrome.swift
//  snap
//
//  Shared capsule geometry and rendering for measurement and preview chrome.
//

import AppKit

nonisolated enum PillChrome {
    static let previewOutline = NSColor(
        srgbRed: 202 / 255,
        green: 202 / 255,
        blue: 202 / 255,
        alpha: 1
    )
    static let fill = NSColor(
        srgbRed: 251 / 255,
        green: 251 / 255,
        blue: 251 / 255,
        alpha: 1
    )
    static let outline = NSColor(
        srgbRed: 229 / 255,
        green: 229 / 255,
        blue: 229 / 255,
        alpha: 1
    )
    static let labelColor = NSColor(
        srgbRed: 51 / 255,
        green: 51 / 255,
        blue: 51 / 255,
        alpha: 1
    )
    static let outlineWidth: CGFloat = 1
    static let horizontalPadding: CGFloat = 8
    static let verticalPadding: CGFloat = 3

    static func drawCapsule(
        in bounds: CGRect,
        fillColor: NSColor = fill,
        outlineColor: NSColor = outline
    ) {
        let path = NSBezierPath(
            roundedRect: bounds,
            xRadius: bounds.height / 2,
            yRadius: bounds.height / 2
        )
        fillColor.setFill()
        path.fill()
        outlineColor.setStroke()
        path.lineWidth = outlineWidth
        path.stroke()
    }

    static func drawPreviewChrome(in bounds: CGRect) {
        drawCapsule(in: bounds, outlineColor: previewOutline)
    }

    @MainActor
    static func configureShadow(_ view: NSView, opacity: Float? = nil) {
        view.wantsLayer = true
        view.layer?.masksToBounds = false
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = opacity ?? ScreenshotFeedbackStyle.chromeShadowOpacity
        view.layer?.shadowRadius = ScreenshotFeedbackStyle.chromeShadowRadius
        view.layer?.shadowOffset = ScreenshotFeedbackStyle.chromeShadowOffset
    }
}

nonisolated enum MeasurementPillLayout {
    static let font = SnapFonts.system(ofSize: 12)
    static let roundedFont = SnapFonts.roundedMedium(ofSize: 12)
    static let padX = PillChrome.horizontalPadding
    static let padY = PillChrome.verticalPadding
    static let gapAboveSelection: CGFloat = 9
    static let gapAboveCommittedSelection = gapAboveSelection
    static let baseFill = PillChrome.fill
    static let outlineStroke = PillChrome.outline
    static let labelColor = PillChrome.labelColor

    static let textAttributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: labelColor,
    ]
    static let roundedStatusAttributes: [NSAttributedString.Key: Any] = [
        .font: roundedFont,
        .foregroundColor: labelColor,
    ]


    static func textSize(_ text: String) -> CGSize {
        (text as NSString).size(withAttributes: textAttributes)
    }

    static func measurementPillFrame(
        for text: String,
        near point: CGPoint,
        centeredOnX centerX: CGFloat? = nil,
        clampTo frame: CGRect? = nil
    ) -> CGRect {
        let textSize = textSize(text)
        let box = CGRect(
            x: centerX.map { $0 - (textSize.width + padX * 2) / 2 } ?? point.x,
            y: point.y,
            width: textSize.width + padX * 2,
            height: textSize.height + padY * 2
        )
        return clampPillFrame(box, to: frame)
    }

    static func dimensionLabel(for rect: CGRect, scale: CGFloat) -> String {
        let width = max(1, Int((rect.width * scale).rounded()))
        let height = max(1, Int((rect.height * scale).rounded()))
        return "\(width) × \(height)"
    }

    static func durationLabel(totalSeconds: Int, alwaysShowHours: Bool = false) -> String {
        let clampedSeconds = max(0, totalSeconds)
        let hours = clampedSeconds / 3600
        let minutes = (clampedSeconds % 3600) / 60
        let seconds = clampedSeconds % 60
        if alwaysShowHours || hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", clampedSeconds / 60, seconds)
    }

    static var durationFont: NSFont {
        let base = SnapFonts.roundedMedium(ofSize: 12)
        let descriptor = base.fontDescriptor.addingAttributes([
            .featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
            ]]
        ])
        return NSFont(descriptor: descriptor, size: 12)
            ?? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    }

    static var pillContentLineHeight: CGFloat {
        ("0" as NSString).size(withAttributes: [.font: durationFont]).height
    }
    static var pillHeight: CGFloat { pillContentLineHeight + padY * 2 }

    static func durationPillContentSize(
        totalSeconds: Int,
        alwaysShowHours: Bool = false
    ) -> CGSize {
        let label = durationLabel(
            totalSeconds: totalSeconds,
            alwaysShowHours: alwaysShowHours
        )
        let textSize = (label as NSString).size(withAttributes: [
            .font: durationFont
        ])
        return CGSize(
            width: ceil(textSize.width + padX * 2),
            height: ceil(textSize.height + padY * 2)
        )
    }

    static func selectionPillFrame(
        selection: CGRect,
        scale: CGFloat,
        clampTo screenFrame: CGRect?,
        committed: Bool = true
    ) -> CGRect {
        let text = textSize(dimensionLabel(for: selection, scale: scale))
        let gap = committed ? gapAboveCommittedSelection : gapAboveSelection
        return clampPillFrame(
            CGRect(
                x: selection.midX - (text.width + padX * 2) / 2,
                y: selection.maxY + gap,
                width: text.width + padX * 2,
                height: text.height + padY * 2
            ),
            to: screenFrame
        )
    }

    static func clampPillFrame(_ frame: CGRect, to bounds: CGRect?) -> CGRect {
        var frame = frame
        guard let bounds else { return frame }
        if frame.maxX > bounds.maxX - 4 { frame.origin.x = bounds.maxX - frame.width - 4 }
        if frame.maxY > bounds.maxY - 4 { frame.origin.y = bounds.maxY - frame.height - 4 }
        if frame.minX < bounds.minX + 4 { frame.origin.x = bounds.minX + 4 }
        if frame.minY < bounds.minY + 4 { frame.origin.y = bounds.minY + 4 }
        return frame
    }
}

@MainActor
class PreviewTextPillView: NSView {
    private let textAttributes: [NSAttributedString.Key: Any]
    private var fixedSize: CGSize
    private var text: String

    init(text: String) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: MeasurementPillLayout.durationFont,
            .foregroundColor: MeasurementPillLayout.labelColor,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let size = CGSize(
            width: ceil(textSize.width + MeasurementPillLayout.padX * 2),
            height: ceil(textSize.height + MeasurementPillLayout.padY * 2)
        )
        textAttributes = attributes
        fixedSize = size
        self.text = text
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize { fixedSize }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        PillChrome.drawPreviewChrome(in: bounds)
        let textSize = (text as NSString).size(withAttributes: textAttributes)
        (text as NSString).draw(
            at: CGPoint(
                x: floor((bounds.width - textSize.width) / 2),
                y: MeasurementPillLayout.padY
            ),
            withAttributes: textAttributes
        )
    }

    func setText(_ text: String, updatesIntrinsicSize: Bool = false) {
        guard self.text != text else { return }
        self.text = text
        if updatesIntrinsicSize {
            let textSize = (text as NSString).size(withAttributes: textAttributes)
            fixedSize = CGSize(
                width: ceil(textSize.width + MeasurementPillLayout.padX * 2),
                height: ceil(textSize.height + MeasurementPillLayout.padY * 2)
            )
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }
}

/// Duration chrome shown on settled video previews.
@MainActor
final class VideoDurationPillView: PreviewTextPillView {
    private let duration: TimeInterval
    private let totalDisplaySeconds: Int
    private let showsHours: Bool
    private var displayedSeconds: Int

    init(duration: TimeInterval) {
        let duration = max(0, duration)
        let totalDisplaySeconds = Int(duration.rounded())
        let showsHours = totalDisplaySeconds >= 3600
        self.duration = duration
        self.totalDisplaySeconds = totalDisplaySeconds
        self.showsHours = showsHours
        displayedSeconds = totalDisplaySeconds
        super.init(
            text: MeasurementPillLayout.durationLabel(
                totalSeconds: totalDisplaySeconds,
                alwaysShowHours: showsHours
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(elapsed: TimeInterval) {
        let clamped = min(duration, max(0, elapsed))
        let seconds = clamped >= duration - 0.05
            ? totalDisplaySeconds
            : Int(clamped.rounded(.down))
        guard seconds != displayedSeconds else { return }
        displayedSeconds = seconds
        setText(
            MeasurementPillLayout.durationLabel(
                totalSeconds: seconds,
                alwaysShowHours: showsHours
            )
        )
    }
}
