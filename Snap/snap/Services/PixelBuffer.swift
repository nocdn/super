//
//  PixelBuffer.swift
//  snap
//
//  Fast CPU-side BGRA bitmap for edge scanning.
//

import AppKit
import CoreGraphics
import CoreVideo
import Foundation

/// Owns a tightly packed BGRA8 bitmap in display-pixel coordinates.
nonisolated final class PixelBuffer: @unchecked Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let scale: CGFloat
    /// Global screen origin of the top-left of this buffer (AppKit coords: origin bottom-left).
    let globalOrigin: CGPoint
    /// Display bounds in AppKit global points.
    let displayBounds: CGRect
    let displayID: CGDirectDisplayID

    private let storage: UnsafeMutableRawPointer
    private let freeWhenDone: Bool
    /// A captured frame read in place, locked until this goes.
    private let lockedPixelBuffer: CVPixelBuffer?

    init?(
        cgImage: CGImage,
        scale: CGFloat,
        globalOrigin: CGPoint,
        displayBounds: CGRect,
        displayID: CGDirectDisplayID
    ) {
        width = cgImage.width
        height = cgImage.height
        // Prefer density implied by the bitmap vs display points — SCK can
        // disagree with NSScreen.backingScaleFactor and break ray alignment.
        let sx = displayBounds.width > 0 ? CGFloat(cgImage.width) / displayBounds.width : scale
        let sy = displayBounds.height > 0 ? CGFloat(cgImage.height) / displayBounds.height : scale
        self.scale = (abs(sx - sy) < 0.05) ? sx : scale
        self.globalOrigin = globalOrigin
        self.displayBounds = displayBounds
        self.displayID = displayID

        bytesPerRow = width * 4
        guard let storage = malloc(bytesPerRow * height) else { return nil }
        self.storage = storage
        freeWhenDone = true
        lockedPixelBuffer = nil

        guard let ctx = CGContext(
            data: storage,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            free(storage)
            return nil
        }
        // CGImage pixel data is already copied into bitmap memory with its
        // first scanline at y=0. Flipping the bitmap context here mirrors the
        // captured display vertically, so the detector scans an unrelated row
        // while the overlay still draws at the cursor's real position.
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// A whole display's BGRA frame from a stream, read where it is rather
    /// than copied (a display's worth of pixels many times a second).
    init?(
        pixelBuffer: CVPixelBuffer,
        scale: CGFloat,
        displayBounds: CGRect,
        displayID: CGDirectDisplayID
    ) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            return nil
        }
        width = CVPixelBufferGetWidth(pixelBuffer)
        height = CVPixelBufferGetHeight(pixelBuffer)
        bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let sx = displayBounds.width > 0 ? CGFloat(width) / displayBounds.width : scale
        let sy = displayBounds.height > 0 ? CGFloat(height) / displayBounds.height : scale
        self.scale = (abs(sx - sy) < 0.05) ? sx : scale
        globalOrigin = displayBounds.origin
        self.displayBounds = displayBounds
        self.displayID = displayID
        storage = base
        freeWhenDone = false
        lockedPixelBuffer = pixelBuffer
    }

    deinit {
        if freeWhenDone {
            free(storage)
        }
        if let lockedPixelBuffer {
            CVPixelBufferUnlockBaseAddress(lockedPixelBuffer, .readOnly)
        }
    }

    @inline(__always)
    func color(x: Int, y: Int) -> SIMD3<Float> {
        guard x >= 0, y >= 0, x < width, y < height else {
            return SIMD3<Float>(0, 0, 0)
        }
        let offset = y * bytesPerRow + x * 4
        let p = storage.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        // BGRA (little-endian 32-bit premultiplied first)
        let b = Float(p[0])
        let g = Float(p[1])
        let r = Float(p[2])
        return SIMD3<Float>(r, g, b)
    }

    /// Integer RGB load used by the detector's hottest loops. Keeping samples
    /// in byte-range integers avoids millions of UInt8-to-Float conversions.
    @inline(__always)
    func integerColor(x: Int, y: Int) -> SIMD3<Int32> {
        guard x >= 0, y >= 0, x < width, y < height else {
            return SIMD3<Int32>(repeating: 0)
        }
        let offset = y * bytesPerRow + x * 4
        let p = storage.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return SIMD3<Int32>(Int32(p[2]), Int32(p[1]), Int32(p[0]))
    }

    @inline(__always)
    static func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        sqrt(squaredDistance(a, b))
    }

    /// Squared RGB distance for threshold comparisons. Hot edge-scanning paths
    /// avoid a square root for every candidate pixel boundary.
    @inline(__always)
    static func squaredDistance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = a - b
        return d.x * d.x + d.y * d.y + d.z * d.z
    }

    /// Convert global AppKit point → pixel coordinates in this buffer.
    func pixelPoint(fromGlobal point: CGPoint) -> (x: Int, y: Int)? {
        Self.pixelPoint(
            fromGlobal: point,
            displayBounds: displayBounds,
            width: width,
            height: height,
            scale: scale
        )
    }

    static func pixelPoint(
        fromGlobal point: CGPoint,
        displayBounds: CGRect,
        width: Int,
        height: Int,
        scale: CGFloat
    ) -> (x: Int, y: Int)? {
        guard width > 0,
              height > 0,
              scale > 0,
              displayBounds.contains(point) else { return nil }
        let localX = (point.x - displayBounds.minX) * scale
        // AppKit Y grows upward; our buffer Y grows downward from top of display.
        let localYFromTop = (displayBounds.maxY - point.y) * scale
        let x = min(width - 1, max(0, Int(localX.rounded(.down))))
        let y = min(height - 1, max(0, Int(localYFromTop.rounded(.down))))
        return (x, y)
    }

    /// Convert pixel rect (origin top-left of display, Y down) → global AppKit rect.
    func globalRect(pixelX: Int, pixelY: Int, pixelW: Int, pixelH: Int) -> CGRect {
        let x = displayBounds.minX + CGFloat(pixelX) / scale
        let maxY = displayBounds.maxY - CGFloat(pixelY) / scale
        let w = CGFloat(pixelW) / scale
        let h = CGFloat(pixelH) / scale
        return CGRect(x: x, y: maxY - h, width: w, height: h)
    }

    func cgImageSnapshot() -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: storage,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        return ctx.makeImage()
    }
}
