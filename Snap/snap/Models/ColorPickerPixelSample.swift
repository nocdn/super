//
//  ColorPickerPixelSample.swift
//  snap
//

import CoreGraphics
import Foundation

nonisolated enum ColorPickerZoom: Int, CaseIterable, Identifiable, Sendable {
    case fourX = 4
    case sixX = 6
    case eightX = 8
    case tenX = 10
    case twelveX = 12
    case sixteenX = 16
    case twentyX = 20

    static let defaultValue: Self = .tenX

    var id: Int { rawValue }
    var displayName: String { "\(rawValue)x" }
    var magnification: CGFloat { CGFloat(rawValue) }
    var precisionMovementScale: CGFloat { 1 / magnification }

    func sampleDiameter(covering diameter: CGFloat) -> Int {
        let minimum = max(1, Int(ceil(diameter / magnification)))
        return minimum.isMultiple(of: 2) ? minimum + 1 : minimum
    }

    func adjusted(by steps: Int) -> Self {
        guard let index = Self.allCases.firstIndex(of: self) else { return self }
        let nextIndex = min(Self.allCases.count - 1, max(0, index + steps))
        return Self.allCases[nextIndex]
    }
}

nonisolated struct ColorPickerPrecisionCursor {
    private(set) var location: CGPoint?
    private var activeScreenFrame: CGRect?

    mutating func begin(at location: CGPoint, screenFrame: CGRect) {
        self.location = location
        activeScreenFrame = screenFrame
    }

    @discardableResult
    mutating func move(by delta: CGPoint, movementScale: CGFloat) -> CGPoint? {
        guard let location, let activeScreenFrame else { return nil }
        let scale = min(1, max(0, movementScale))
        let nextLocation = CGPoint(
            x: location.x + delta.x * scale,
            y: location.y + delta.y * scale
        )
        let maximumX = max(activeScreenFrame.minX, activeScreenFrame.maxX.nextDown)
        let maximumY = max(activeScreenFrame.minY, activeScreenFrame.maxY.nextDown)
        let clampedLocation = CGPoint(
            x: min(maximumX, max(activeScreenFrame.minX, nextLocation.x)),
            y: min(maximumY, max(activeScreenFrame.minY, nextLocation.y))
        )
        self.location = clampedLocation
        return clampedLocation
    }

    mutating func reset() {
        location = nil
        activeScreenFrame = nil
    }
}

nonisolated struct ColorPickerPixelSample: Equatable, Sendable {
    static let defaultDiameter = 15

    let diameter: Int
    let pixels: [SIMD3<UInt8>]

    var selectedPixel: SIMD3<UInt8> {
        pixels[pixels.count / 2]
    }

    var sampledColor: SampledColor {
        SampledColor(
            red: Double(selectedPixel.x) / 255,
            green: Double(selectedPixel.y) / 255,
            blue: Double(selectedPixel.z) / 255
        )
    }

    init?(
        buffer: PixelBuffer,
        globalPoint: CGPoint,
        diameter: Int = defaultDiameter
    ) {
        guard let center = buffer.pixelPoint(fromGlobal: globalPoint) else { return nil }
        self.init(
            buffer: buffer,
            centerX: center.x,
            centerY: center.y,
            diameter: diameter
        )
    }

    init?(
        buffer: PixelBuffer,
        centerX: Int,
        centerY: Int,
        diameter: Int = defaultDiameter
    ) {
        self.init(
            pixelWidth: buffer.width,
            pixelHeight: buffer.height,
            centerX: centerX,
            centerY: centerY,
            diameter: diameter
        ) { x, y in
            let color = buffer.integerColor(x: x, y: y)
            return SIMD3<UInt8>(
                UInt8(clamping: Int(color.x)),
                UInt8(clamping: Int(color.y)),
                UInt8(clamping: Int(color.z))
            )
        }
    }

    init?(
        pixelWidth: Int,
        pixelHeight: Int,
        centerX: Int,
        centerY: Int,
        diameter: Int = defaultDiameter,
        colorAt: (_ x: Int, _ y: Int) -> SIMD3<UInt8>
    ) {
        guard pixelWidth > 0,
              pixelHeight > 0,
              diameter > 0,
              diameter.isMultiple(of: 2) == false,
              centerX >= 0,
              centerY >= 0,
              centerX < pixelWidth,
              centerY < pixelHeight else { return nil }

        self.diameter = diameter
        let radius = diameter / 2
        var pixels: [SIMD3<UInt8>] = []
        pixels.reserveCapacity(diameter * diameter)
        for row in 0..<diameter {
            let y = min(pixelHeight - 1, max(0, centerY + row - radius))
            for column in 0..<diameter {
                let x = min(pixelWidth - 1, max(0, centerX + column - radius))
                pixels.append(colorAt(x, y))
            }
        }
        self.pixels = pixels
    }

    func pixel(column: Int, row: Int) -> SIMD3<UInt8>? {
        guard column >= 0,
              row >= 0,
              column < diameter,
              row < diameter else { return nil }
        return pixels[row * diameter + column]
    }
}
