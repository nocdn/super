import CoreGraphics
import Foundation
import Metal

/// The device, the compiled kernels, and buffers kept between runs.
final class ScreenTextGPU {
    let device: MTLDevice
    let queue: MTLCommandQueue
    /// Has the neural accelerators of the M5 and later.
    let isAccelerated: Bool
    private let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private var buffers: [String: MTLBuffer] = [:]

    init(library url: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4),
              let queue = device.makeCommandQueue() else { throw ScreenTextError.noGPU }
        self.device = device
        self.queue = queue
        queue.label = "ScreenText"
        isAccelerated = device.supportsFamily(.apple10)
        library = try device.makeLibrary(URL: url)
    }

    struct Options {
        var activation: Activation = .none
        var adds = false
        var pads = false
        var kernel = (x: 1, y: 1)
        var segmented = false
    }

    enum Activation: Int32 { case none, gelu, relu, silu }

    func pipeline(_ name: String, _ options: Options = Options()) throws -> MTLComputePipelineState {
        let key = "\(name) \(options.activation.rawValue) \(options.adds) \(options.pads) \(options.kernel) \(options.segmented)"
        if let pipeline = pipelines[key] { return pipeline }
        let constants = MTLFunctionConstantValues()
        var activation = options.activation.rawValue, adds = options.adds, pads = options.pads
        var x = Int32(options.kernel.x), y = Int32(options.kernel.y), segmented = options.segmented
        constants.setConstantValue(&activation, type: .int, index: 0)
        constants.setConstantValue(&adds, type: .bool, index: 1)
        constants.setConstantValue(&pads, type: .bool, index: 2)
        constants.setConstantValue(&x, type: .int, index: 3)
        constants.setConstantValue(&y, type: .int, index: 4)
        constants.setConstantValue(&segmented, type: .bool, index: 5)
        let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: name, constantValues: constants))
        pipelines[key] = pipeline
        return pipeline
    }

    /// A buffer that keeps its name from run to run and only ever grows.
    func buffer(_ name: String, bytes: Int, shared: Bool = false) throws -> MTLBuffer {
        if let buffer = buffers[name], buffer.length >= bytes { return buffer }
        guard let buffer = device.makeBuffer(length: max(bytes, 256) * 9 / 8, options: shared ? .storageModeShared : .storageModePrivate)
        else { throw ScreenTextError.noMemory }
        buffer.label = name
        buffers[name] = buffer
        return buffer
    }

    /// Gives back the working memory of a large picture.
    func trim() { buffers.removeAll() }

    var workingBytes: Int { buffers.values.reduce(0) { $0 + $1.length } }

    // MARK: - Pictures

    /// The picture as a texture. Its colours aren't matched: that takes
    /// longer than reading it, and text looks the same to the model.
    func texture(_ image: CGImage) throws -> MTLTexture {
        let (width, height) = (image.width, image.height)
        let alpha = image.alphaInfo, order = image.bitmapInfo.intersection(.byteOrderMask)
        let alphaIsFirst = [.first, .premultipliedFirst, .noneSkipFirst].contains(alpha)
        let alphaIsLast = [.last, .premultipliedLast, .noneSkipLast].contains(alpha)
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32, !image.bitmapInfo.contains(.floatComponents),
           image.colorSpace?.model == .rgb,
           let format: MTLPixelFormat = alphaIsFirst && order == .byteOrder32Little ? .bgra8Unorm
               : alphaIsLast && (order == .byteOrder32Big || order == .byteOrderDefault) ? .rgba8Unorm : nil,
           let data = image.dataProvider?.data, CFDataGetLength(data) >= image.bytesPerRow * (height - 1) + width * 4,
           CFDataGetLength(data) <= image.bytesPerRow * height {
            return try texture(width, height, format) { target, stride in
                let source = CFDataGetBytePtr(data)!
                for row in 0 ..< height { memcpy(target + row * stride, source + row * image.bytesPerRow, width * 4) }
            }
        }
        return try texture(width, height, .bgra8Unorm) { target, stride in
            guard let context = CGContext(
                data: target, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { throw ScreenTextError.badPicture }
            // Anything see-through is on white, not on black.
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func texture(
        _ width: Int, _ height: Int, _ format: MTLPixelFormat,
        fill: (UnsafeMutableRawPointer, Int) throws -> Void
    ) throws -> MTLTexture {
        let alignment = max(device.minimumLinearTextureAlignment(for: format), 64)
        let stride = (width * 4 + alignment - 1) / alignment * alignment
        let pixels = try buffer("picture", bytes: stride * height, shared: true)
        try fill(pixels.contents(), stride)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = pixels.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: stride) else {
            throw ScreenTextError.noMemory
        }
        return texture
    }
}
