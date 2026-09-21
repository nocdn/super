//
//  PreviewChromeLayout.swift
//  snap
//

import CoreGraphics

struct PreviewChromeLayout {
    let durationPill: CGRect?
    let playbackButton: CGRect?
    let downloadButton: CGRect?
    let closeButton: CGRect?
    /// False when the settled thumbnail is too narrow or short for any chrome.
    let showsHoverControls: Bool

    var renameField: CGRect? {
        guard let downloadButton, let closeButton else { return nil }
        let gap: CGFloat = 6
        let width = closeButton.minX - downloadButton.maxX - gap * 2
        guard width >= 60 else { return nil }
        return CGRect(x: downloadButton.maxX + gap, y: downloadButton.minY,
                      width: width, height: downloadButton.height)
    }

    func offsetBy(dx: CGFloat, dy: CGFloat) -> PreviewChromeLayout {
        PreviewChromeLayout(
            durationPill: durationPill?.offsetBy(dx: dx, dy: dy),
            playbackButton: playbackButton?.offsetBy(dx: dx, dy: dy),
            downloadButton: downloadButton?.offsetBy(dx: dx, dy: dy),
            closeButton: closeButton?.offsetBy(dx: dx, dy: dy),
            showsHoverControls: showsHoverControls
        )
    }

    static func canFitHoverControls(in previewFrame: CGRect) -> Bool {
        let minimum = ScreenshotFeedbackStyle.minimumPreviewSideForControls
        return previewFrame.width >= minimum && previewFrame.height >= minimum
    }

    static func calculate(
        in previewFrame: CGRect,
        durationPillSize: CGSize?,
        playbackButtonSize: CGSize?,
        downloadButtonSize: CGSize,
        closeButtonSize: CGSize
    ) -> PreviewChromeLayout {
        let inset = ScreenshotFeedbackStyle.durationPillInset
        let showsHoverControls = canFitHoverControls(in: previewFrame)
        func bottomLeading(_ size: CGSize) -> CGRect {
            CGRect(x: previewFrame.minX + inset, y: previewFrame.minY + inset, width: size.width, height: size.height).integral
        }
        func bottomTrailing(_ size: CGSize) -> CGRect {
            CGRect(x: previewFrame.maxX - inset - size.width, y: previewFrame.minY + inset, width: size.width, height: size.height).integral
        }
        func topLeading(_ size: CGSize) -> CGRect {
            CGRect(x: previewFrame.minX + inset, y: previewFrame.maxY - inset - size.height, width: size.width, height: size.height).integral
        }
        func topTrailing(_ size: CGSize) -> CGRect {
            CGRect(x: previewFrame.maxX - inset - size.width, y: previewFrame.maxY - inset - size.height, width: size.width, height: size.height).integral
        }
        return PreviewChromeLayout(
            durationPill: showsHoverControls ? durationPillSize.map(bottomLeading) : nil,
            playbackButton: showsHoverControls ? playbackButtonSize.map(bottomTrailing) : nil,
            downloadButton: showsHoverControls ? topLeading(downloadButtonSize) : nil,
            closeButton: showsHoverControls ? topTrailing(closeButtonSize) : nil,
            showsHoverControls: showsHoverControls
        )
    }
}
