import AppKit
import Foundation

@main
private enum SampledColorTests {
    @MainActor
    static func main() {
        let red = SampledColor(red: 1, green: 0, blue: 0)
        expect(red.hexString, equals: "#FF0000")
        expect(red.copyString(for: .hex), equals: "#FF0000")
        expect(red.copyString(for: .rgb), equals: "rgb(255, 0, 0)")
        expect(red.copyString(for: .hsl), equals: "hsl(0.0 100.0% 50.0%)")
        expect(red.copyString(for: .lch), equals: "lch(54.3% 106.8 40.9)")

        let white = SampledColor(red: 1, green: 1, blue: 1)
        expect(white.copyString(for: .lch), equals: "lch(100.0% 0.0 0.0)")

        let clamped = SampledColor(red: -1, green: 0.5, blue: 2)
        expect(clamped.hexString, equals: "#0080FF")

        guard let displayP3Red = SampledColor(
            nsColor: NSColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1)
        ) else {
            fail("Could not convert Display-P3 red")
        }
        expect(displayP3Red.hexString, equals: "#FF0000")
        expect(
            displayP3Red.copyString(for: .lch),
            equals: "lch(56.2% 136.8 46.3)"
        )
        expect(ColorPillDisplayDuration.defaultValue.rawValue, equals: 1_500)
        expect(ColorPickerZoom.defaultValue, equals: .tenX)
        expect(ColorPickerZoom.tenX.sampleDiameter(covering: 150), equals: 15)
        expect(ColorPickerZoom.fourX.sampleDiameter(covering: 150), equals: 39)
        expect(ColorPickerZoom.tenX.adjusted(by: 1), equals: .twelveX)
        expect(ColorPickerZoom.twentyX.adjusted(by: 1), equals: .twentyX)
        expect(ColorPickerZoom.fourX.adjusted(by: -1), equals: .fourX)
        expect(ColorPickerZoom.fourX.precisionMovementScale, equals: CGFloat(0.25))
        expect(ColorPickerZoom.twentyX.precisionMovementScale, equals: CGFloat(0.05))
        let precisionBounds = CGRect(x: 0, y: 0, width: 200, height: 200)
        var precisionCursor = ColorPickerPrecisionCursor()
        precisionCursor.begin(at: CGPoint(x: 100, y: 100), screenFrame: precisionBounds)
        expect(
            precisionCursor.move(
                by: CGPoint(x: 20, y: 0),
                movementScale: ColorPickerZoom.twentyX.precisionMovementScale
            ),
            equals: CGPoint(x: 101, y: 100)
        )
        expect(
            precisionCursor.move(
                by: CGPoint(x: 20, y: 0),
                movementScale: ColorPickerZoom.twentyX.precisionMovementScale
            ),
            equals: CGPoint(x: 102, y: 100)
        )
        expect(
            precisionCursor.move(
                by: .zero,
                movementScale: ColorPickerZoom.twentyX.precisionMovementScale
            ),
            equals: CGPoint(x: 102, y: 100)
        )
        expect(
            precisionCursor.move(by: CGPoint(x: 80, y: 0), movementScale: 1),
            equals: CGPoint(x: 182, y: 100)
        )
        let interiorMaximum = CGFloat(200).nextDown
        expect(
            precisionCursor.move(by: CGPoint(x: 80, y: 0), movementScale: 1),
            equals: CGPoint(x: interiorMaximum, y: 100)
        )
        expect(precisionBounds.contains(precisionCursor.location ?? .zero), equals: true)
        precisionCursor.reset()
        expect(precisionCursor.location, equals: nil)
        for zoom in ColorPickerZoom.allCases {
            let diameter = zoom.sampleDiameter(covering: 150)
            expect(diameter.isMultiple(of: 2), equals: false)
            guard let zoomSample = ColorPickerPixelSample(
                pixelWidth: 51,
                pixelHeight: 51,
                centerX: 25,
                centerY: 25,
                diameter: diameter,
                colorAt: { x, y in
                    SIMD3<UInt8>(UInt8(x), UInt8(y), UInt8(x + y))
                }
            ) else {
                fail("Could not create \(zoom.displayName) pixel sample")
            }
            expect(zoomSample.selectedPixel, equals: SIMD3<UInt8>(25, 25, 50))
        }
        expect(
            CapturePointerPolicy.showsSystemCursor(colorPickerIsVisible: false),
            equals: true
        )
        expect(
            CapturePointerPolicy.showsSystemCursor(colorPickerIsVisible: true),
            equals: false
        )
        expect(
            CapturePointerPolicy.showsSystemCursor(
                colorPickerIsVisible: false, includeCursor: false
            ),
            equals: false
        )

        guard let pixelSample = ColorPickerPixelSample(
            pixelWidth: 3,
            pixelHeight: 3,
            centerX: 1,
            centerY: 1,
            diameter: 3,
            colorAt: testPixel
        ) else {
            fail("Could not create center pixel sample")
        }
        expect(pixelSample.selectedPixel, equals: SIMD3<UInt8>(10, 20, 60))
        expect(pixelSample.sampledColor.hexString, equals: "#0A143C")

        guard let edgeSample = ColorPickerPixelSample(
            pixelWidth: 3,
            pixelHeight: 3,
            centerX: 0,
            centerY: 0,
            diameter: 3,
            colorAt: testPixel
        ) else {
            fail("Could not create edge pixel sample")
        }
        expect(edgeSample.pixel(column: 0, row: 0), equals: SIMD3<UInt8>(0, 0, 0))
        expect(edgeSample.pixel(column: 2, row: 2), equals: SIMD3<UInt8>(10, 20, 60))

        let oneXBounds = CGRect(x: 0, y: 0, width: 3, height: 3)
        guard let oneXBottom = PixelBuffer.pixelPoint(
            fromGlobal: CGPoint(x: 0, y: 0),
            displayBounds: oneXBounds,
            width: 3,
            height: 3,
            scale: 1
        ) else {
            fail("Could not map the bottom display row")
        }
        expect(oneXBottom.x, equals: 0)
        expect(oneXBottom.y, equals: 2)

        guard let twoXBottom = PixelBuffer.pixelPoint(
            fromGlobal: CGPoint(x: 0, y: 0),
            displayBounds: CGRect(x: 0, y: 0, width: 2, height: 2),
            width: 4,
            height: 4,
            scale: 2
        ) else {
            fail("Could not map the bottom Retina display row")
        }
        expect(twoXBottom.y, equals: 3)

        if PixelBuffer.pixelPoint(
            fromGlobal: CGPoint(x: 2, y: 1),
            displayBounds: CGRect(x: 0, y: 0, width: 2, height: 2),
            width: 4,
            height: 4,
            scale: 2
        ) != nil {
            fail("Display seam mapped to the display on its left")
        }
        guard let seam = PixelBuffer.pixelPoint(
            fromGlobal: CGPoint(x: 2, y: 1),
            displayBounds: CGRect(x: 2, y: 0, width: 2, height: 2),
            width: 4,
            height: 4,
            scale: 2
        ) else {
            fail("Could not map the display on the right side of a seam")
        }
        expect(seam.x, equals: 0)

        print("SampledColor tests passed")
    }

    private static func testPixel(x: Int, y: Int) -> SIMD3<UInt8> {
        SIMD3<UInt8>(UInt8(x * 10), UInt8(y * 20), UInt8((x + y) * 30))
    }

    private static func expect<Value: Equatable>(_ actual: Value, equals expected: Value) {
        guard actual == expected else {
            FileHandle.standardError.write(
                Data("Expected \(expected), got \(actual)\n".utf8)
            )
            exit(1)
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(1)
    }
}
