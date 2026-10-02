//
//  ScreenshotService.swift
//  snap
//
//  Captures an on-screen region clean or with measurement overlays burned in.
//

import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

@MainActor
enum ScreenshotService {
    enum Style {
        case cleanAsset
        case withMeasurements
    }

    /// Capture `rect` in global AppKit coordinates.
    static func capture(rect: CGRect, style: Style) async -> NSImage? {
        guard rect.width > 1, rect.height > 1 else { return nil }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let target = DisplayCaptureTarget.containing(center),
              let buffer = await ScreenCaptureService.shared.buffer(
                  for: target,
                  forceRefresh: true,
                  includeCursor: CapturePointerPolicy.showsSystemCursor(
                    colorPickerIsVisible: ColorPickerSession.shared.isMagnifierVisible,
                    includeCursor: AppSettings.shared.captureOptions.pictureIncludesCursor
                  )
              ),
              let full = buffer.cgImageSnapshot() else { return nil }

        // rect.minX,maxY is top-left in AppKit; buffer origin is top-left of the display.
        let px = Int(((rect.minX - buffer.displayBounds.minX) * buffer.scale).rounded())
        let py = Int(((buffer.displayBounds.maxY - rect.maxY) * buffer.scale).rounded())
        let pw = max(1, Int((rect.width * buffer.scale).rounded()))
        let ph = max(1, Int((rect.height * buffer.scale).rounded()))

        let cropRect = CGRect(
            x: max(0, px),
            y: max(0, py),
            width: min(pw, full.width - max(0, px)),
            height: min(ph, full.height - max(0, py))
        )
        guard cropRect.width > 0, cropRect.height > 0,
              let cropped = full.cropping(to: cropRect) else { return nil }

        // Persistent guides and held measurements are drawn back into the crop
        // like every other capture path; the clamped crop is the frame actually captured.
        let capturedFrame = rect.standardized.intersection(buffer.displayBounds)
        let composited = HeldMeasurementScreenshotRenderer.compositingPersistentChrome(
            cropped,
            captureFrame: capturedFrame.isNull ? rect : capturedFrame,
            displayFrame: buffer.displayBounds,
            displayID: buffer.displayID
        )
        let base = NSImage(
            cgImage: composited,
            size: NSSize(width: cropRect.width / buffer.scale, height: cropRect.height / buffer.scale)
        )

        switch style {
        case .cleanAsset:
            return base
        case .withMeasurements:
            return burnInMeasurements(base: base, pixelWidth: Int(cropRect.width), pixelHeight: Int(cropRect.height), scale: buffer.scale)
        }
    }

    static func saveToDesktop(_ image: NSImage, capturedContent: CapturedContentInfo) -> URL? {
        save(image, to: .desktopDirectory, capturedContent: capturedContent)
    }

    static func saveToDownloads(_ image: NSImage, capturedContent: CapturedContentInfo) -> URL? {
        save(image, to: .downloadsDirectory, capturedContent: capturedContent)
    }

    private static func save(
        _ image: NSImage,
        to directory: FileManager.SearchPathDirectory,
        capturedContent: CapturedContentInfo
    ) -> URL? {
        let cgImage = image.cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        )
        let fileNameStem = MediaFilenameTemplate.resolvedStem(
            template: AppSettings.shared.pictureFilenameTemplate,
            fallback: MediaFilenameTemplate.captureDefault,
            appName: capturedContent.appName,
            windowTitle: capturedContent.windowTitle,
            width: cgImage?.width,
            height: cgImage?.height,
            lowercaseAppName: AppSettings.shared.pictureLowercaseAppName
        )
        return try? MediaFileStore.writePNG(
            image,
            to: directory,
            fileNameStem: fileNameStem
        )
    }

    private static func burnInMeasurements(base: NSImage, pixelWidth: Int, pixelHeight: Int, scale: CGFloat) -> NSImage {
        let size = base.size
        let out = NSImage(size: size)
        out.lockFocus()
        base.draw(in: NSRect(origin: .zero, size: size))

        SnapColors.accent.setStroke()
        let border = NSBezierPath(rect: NSRect(x: 0.5, y: 0.5, width: size.width - 1, height: size.height - 1))
        border.lineWidth = 1
        border.stroke()

        // Dimension label
        let label = "\(pixelWidth) × \(pixelHeight)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: SnapFonts.monospaced(ofSize: 11),
            .foregroundColor: NSColor.white
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let pad: CGFloat = 6
        let box = NSRect(
            x: (size.width - textSize.width) / 2 - pad,
            y: size.height - textSize.height - pad * 2 - 8,
            width: textSize.width + pad * 2,
            height: textSize.height + pad
        )
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        (label as NSString).draw(at: NSPoint(x: box.minX + pad, y: box.minY + pad / 2), withAttributes: attrs)

        out.unlockFocus()
        return out
    }
}
