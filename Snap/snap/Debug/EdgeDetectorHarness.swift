#if DEBUG

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Runs the production PixelBuffer + EdgeDetector against a still image.
///
/// Environment:
/// - SNAP_TEST_IMAGE: input PNG/JPEG path, unless using the synthetic cap case
/// - SNAP_TEST_SYNTHETIC_RAY_CAPS: use an in-memory cap-collision fixture
/// - SNAP_TEST_THIN_RAYS: disable cap-aware detection, matching held Option
/// - SNAP_TEST_X / SNAP_TEST_Y: cursor in image coordinates (origin top-left)
/// - SNAP_TEST_SELECTION: optional left,top,right,bottom selection coordinates
/// - SNAP_TEST_TOLERANCE: optional lenient, medium, or strict level
/// - SNAP_TEST_OUTPUT_DIR: result.json and annotated.png destination
@MainActor
enum EdgeDetectorHarness {
    enum HarnessError: LocalizedError {
        case missingEnvironment(String)
        case invalidNumber(String)
        case invalidTolerance(String)
        case unreadableImage(String)
        case cannotEncodePNG

        var errorDescription: String? {
            switch self {
            case .missingEnvironment(let key): return "Missing \(key)"
            case .invalidNumber(let key): return "Invalid number in \(key)"
            case .invalidTolerance(let value): return "Invalid tolerance \(value)"
            case .unreadableImage(let path): return "Cannot read image at \(path)"
            case .cannotEncodePNG: return "Cannot encode annotated PNG"
            }
        }
    }

    static var isRequested: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["SNAP_TEST_IMAGE"] != nil
            || environment["SNAP_TEST_SYNTHETIC_RAY_CAPS"] == "1"
    }

    static func run() throws {
        let environment = ProcessInfo.processInfo.environment
        let outputPath = try required("SNAP_TEST_OUTPUT_DIR", in: environment)
        let cursorX = try number("SNAP_TEST_X", in: environment)
        let cursorYFromTop = try number("SNAP_TEST_Y", in: environment)
        let tolerance = try tolerance(from: environment["SNAP_TEST_TOLERANCE"])
        let includeRayCaps = environment["SNAP_TEST_THIN_RAYS"] != "1"

        let image: CGImage
        if environment["SNAP_TEST_SYNTHETIC_RAY_CAPS"] == "1" {
            image = try syntheticRayCapImage()
        } else {
            let imagePath = try required("SNAP_TEST_IMAGE", in: environment)
            let imageURL = URL(fileURLWithPath: imagePath)
            guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                  let loadedImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw HarnessError.unreadableImage(imagePath)
            }
            image = loadedImage
        }

        let size = CGSize(width: image.width, height: image.height)
        let displayBounds = CGRect(origin: .zero, size: size)
        guard let buffer = PixelBuffer(
            cgImage: image,
            scale: 1,
            globalOrigin: .zero,
            displayBounds: displayBounds,
            displayID: 0
        ) else {
            throw HarnessError.unreadableImage("test image")
        }

        let cursorGlobal = CGPoint(
            x: cursorX,
            y: size.height - cursorYFromTop
        )
        let frame = EdgeDetector.measure(
            atGlobal: cursorGlobal,
            in: buffer,
            guides: [],
            tolerance: tolerance,
            includeRayCaps: includeRayCaps
        )
        let selection = try selection(
            from: environment["SNAP_TEST_SELECTION"],
            imageHeight: size.height
        )
        let shrinkWrapped = selection.flatMap {
            EdgeDetector.shrinkWrap(
                selectionGlobal: $0,
                in: buffer,
                tolerance: tolerance
            )
        }

        let outputURL = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputURL,
            withIntermediateDirectories: true
        )
        try writeJSON(
            frame: frame,
            buffer: buffer,
            cursorYFromTop: cursorYFromTop,
            tolerance: tolerance,
            includeRayCaps: includeRayCaps,
            shrinkWrapped: shrinkWrapped,
            to: outputURL.appendingPathComponent("result.json")
        )
        // Also keep the normalized bitmap used by PixelBuffer. If it is not
        // visually identical to the input, the bug is in image normalization,
        // not edge scoring.
        if let normalized = buffer.cgImageSnapshot() {
            try writePNG(
                normalized,
                to: outputURL.appendingPathComponent("normalized.png")
            )
        }
        try writeAnnotated(
            source: image,
            frame: frame,
            shrinkWrapped: shrinkWrapped,
            to: outputURL.appendingPathComponent("annotated.png")
        )
    }

    private static func required(
        _ key: String,
        in environment: [String: String]
    ) throws -> String {
        guard let value = environment[key], !value.isEmpty else {
            throw HarnessError.missingEnvironment(key)
        }
        return value
    }

    /// The center row and column remain white, with one black block offset into
    /// each ray's cap span. Thin rays reach the display edges; rendered
    /// seven-point T-caps collide with the four blocks first.
    private static func syntheticRayCapImage() throws -> CGImage {
        let width = 100
        let height = 80
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw HarnessError.cannotEncodePNG
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 0, alpha: 1)
        // Right and left ray obstacles, offset above/below the center row.
        context.fill(CGRect(x: 70, y: 44, width: 12, height: 4))
        context.fill(CGRect(x: 18, y: 32, width: 12, height: 4))
        // Up and down ray obstacles, offset left/right of the center column.
        context.fill(CGRect(x: 44, y: 50, width: 4, height: 12))
        context.fill(CGRect(x: 53, y: 18, width: 4, height: 12))
        guard let image = context.makeImage() else {
            throw HarnessError.cannotEncodePNG
        }
        return image
    }

    private static func number(
        _ key: String,
        in environment: [String: String]
    ) throws -> CGFloat {
        let string = try required(key, in: environment)
        guard let value = Double(string) else {
            throw HarnessError.invalidNumber(key)
        }
        return CGFloat(value)
    }

    private static func selection(
        from string: String?,
        imageHeight: CGFloat
    ) throws -> CGRect? {
        guard let string, !string.isEmpty else { return nil }
        let values = string.split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard values.count == 4,
              values[0] < values[2],
              values[1] < values[3] else {
            throw HarnessError.invalidNumber("SNAP_TEST_SELECTION")
        }
        return CGRect(
            x: values[0],
            y: Double(imageHeight) - values[3],
            width: values[2] - values[0],
            height: values[3] - values[1]
        )
    }

    private static func tolerance(from string: String?) throws -> MeasurementTolerance {
        switch string?.lowercased() ?? "medium" {
        case "lenient": return .lenient
        case "medium": return .medium
        case "strict": return .strict
        case let value: throw HarnessError.invalidTolerance(value)
        }
    }

    private static func writeJSON(
        frame: OverlayFrame,
        buffer: PixelBuffer,
        cursorYFromTop: CGFloat,
        tolerance: MeasurementTolerance,
        includeRayCaps: Bool,
        shrinkWrapped: MeasurementBounds?,
        to url: URL
    ) throws {
        guard let pixel = buffer.pixelPoint(fromGlobal: frame.cursorGlobal),
              let bounds = frame.bounds else {
            throw HarnessError.unreadableImage(url.path)
        }

        let top = buffer.height - Int(bounds.rect.maxY.rounded())
        let bottom = buffer.height - Int(bounds.rect.minY.rounded())
        var payload: [String: Any] = [
            "tolerance": tolerance.displayName.lowercased(),
            "rayCaps": includeRayCaps,
            "cursor": [
                "x": pixel.x,
                "y": Int(cursorYFromTop.rounded())
            ],
            "edges": [
                "left": Int(bounds.rect.minX.rounded()),
                "right": Int(bounds.rect.maxX.rounded()),
                "top": top,
                "bottom": bottom
            ],
            "size": [
                "width": bounds.pixelWidth,
                "height": bounds.pixelHeight
            ],
            "buffer": [
                "width": buffer.width,
                "height": buffer.height,
                "scale": buffer.scale
            ]
        ]
        if let shrinkWrapped {
            payload["shrinkWrap"] = [
                "left": Int(shrinkWrapped.rect.minX.rounded()),
                "right": Int(shrinkWrapped.rect.maxX.rounded()),
                "top": buffer.height - Int(shrinkWrapped.rect.maxY.rounded()),
                "bottom": buffer.height - Int(shrinkWrapped.rect.minY.rounded())
            ]
        }
        let data = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url)
    }

    private static func writeAnnotated(
        source: CGImage,
        frame: OverlayFrame,
        shrinkWrapped: MeasurementBounds?,
        to url: URL
    ) throws {
        guard let context = CGContext(
            data: nil,
            width: source.width,
            height: source.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw HarnessError.cannotEncodePNG
        }
        context.interpolationQuality = .none
        context.draw(
            source,
            in: CGRect(x: 0, y: 0, width: source.width, height: source.height)
        )

        if let bounds = frame.bounds {
            let cursorX = frame.cursorGlobal.x
            let cursorY = frame.cursorGlobal.y
            let left = bounds.rect.minX
            let right = bounds.rect.maxX

            context.setStrokeColor(red: 1, green: 0.18, blue: 0.42, alpha: 1)
            context.setLineWidth(2)
            context.move(to: CGPoint(x: left, y: cursorY))
            context.addLine(to: CGPoint(x: right, y: cursorY))
            context.move(to: CGPoint(x: cursorX, y: bounds.rect.minY))
            context.addLine(to: CGPoint(x: cursorX, y: bounds.rect.maxY))
            context.strokePath()
        }

        if let shrinkWrapped {
            context.setStrokeColor(red: 0.1, green: 0.85, blue: 0.75, alpha: 1)
            context.setLineWidth(2)
            context.stroke(shrinkWrapped.rect)
        }

        guard let annotated = context.makeImage() else {
            throw HarnessError.cannotEncodePNG
        }
        try writePNG(annotated, to: url)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw HarnessError.cannotEncodePNG
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw HarnessError.cannotEncodePNG
        }
    }
}

#endif
