import CoreGraphics
import Foundation
import Metal
import simd

/// Reads the text in screenshots with PP-OCRv6 medium on the GPU. It knows
/// most languages in Latin letters, Chinese and Japanese.
///
/// Everything it needs ships in the app: no cache that macOS could delete, as
/// it does with Vision's models when the disk is full, holds part of it.
final class ScreenTextReader: @unchecked Sendable {
    static let shared = ScreenTextReader()

    /// Pictures are read one at a time, off the caller's threads.
    private let queue = DispatchQueue(label: "ScreenTextReader", qos: .userInitiated)
    private var loaded: ScreenTextNetwork?
    private var unloading: DispatchWorkItem?
    /// How long the model stays in memory after a picture.
    private let idleTime: TimeInterval

    init(idleTime: TimeInterval = 120) {
        self.idleTime = idleTime
    }

    /// Loads the model if it isn't yet, so that the next picture needn't wait.
    /// The kernels are compiled as they're first used, and macOS keeps the
    /// result: a second or two after an update, and next to nothing later.
    func prepare() {
        queue.async { [self] in
            defer { unloadLater() }
            guard loaded == nil, let network = try? network(), let picture = try? network.gpu.texture(Self.blank()) else { return }
            _ = try? find(in: picture, pixelsPerPoint: 1, network: network)
            _ = try? read([.init(center: SIMD2(32, 32), along: SIMD2(1, 0), down: SIMD2(0, 1), size: SIMD2(64, 48))], in: picture, network: network)
        }
    }

    private static func blank() throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ), let image = context.makeImage() else { throw ScreenTextError.noMemory }
        return image
    }

    /// The text in `image`. `pixelsPerPoint` is its display's scale: text needs
    /// fewer pixels to be found than to be read, so large Retina pictures are
    /// searched at a lower resolution.
    func page(in image: CGImage, pixelsPerPoint: CGFloat) async throws -> ScreenTextPage {
        let isCancelled = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(with: Result {
                        defer { unloadLater() }
                        guard !isCancelled.value else { throw CancellationError() }
                        return try read(image, pixelsPerPoint: pixelsPerPoint, network: network())
                    })
                }
            }
        } onCancel: {
            isCancelled.set()
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        var value: Bool { lock.withLock { isSet } }
        func set() { lock.withLock { isSet = true } }
    }

    private func network() throws -> ScreenTextNetwork {
        if let loaded { return loaded }
        guard let kernels = Bundle.module.url(forResource: "default", withExtension: "metallib"),
              let weights = Bundle.module.url(forResource: "ScreenText", withExtension: "model") else {
            throw ScreenTextError.badModel
        }
        let gpu = try ScreenTextGPU(library: kernels)
        let network = try ScreenTextNetwork(gpu: gpu, model: ScreenTextModel(contentsOf: weights, device: gpu.device))
        loaded = network
        return network
    }

    private func unloadLater() {
        unloading?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.loaded = nil }
        unloading = work
        queue.asyncAfter(deadline: .now() + idleTime, execute: work)
    }

    // MARK: - Reading a picture

    /// The most pixels searched before a picture is shrunk, if it can be.
    private static let searchPixels: CGFloat = 1_500_000
    /// The widest strip of lines read at once, which bounds the memory.
    private static let stripWidth = 6_144
    /// Lines it was less sure of than this are read again, this much wider.
    private static let unsureBelow: Float = 0.9, extraRoom: Float = 1.35

    private func read(_ image: CGImage, pixelsPerPoint: CGFloat, network: ScreenTextNetwork) throws -> ScreenTextPage {
        let alphabet = network.model.alphabet
        guard image.width >= 4, image.height >= 4 else { return ScreenTextPage(parts: [], alphabet: alphabet) }
        // A selection's memory is kept for the next one, a whole display's isn't.
        defer { if network.gpu.workingBytes > 200 << 20 { network.gpu.trim() } }
        let picture = try network.gpu.texture(image)
        let regions = try find(in: picture, pixelsPerPoint: pixelsPerPoint, network: network)
        return ScreenTextPage(parts: try read(regions, in: picture, network: network), alphabet: alphabet)
    }

    private func find(in picture: MTLTexture, pixelsPerPoint: CGFloat, network: ScreenTextNetwork) throws -> [ScreenTextLayout.Region] {
        let (width, height) = (CGFloat(picture.width), CGFloat(picture.height))
        let scale = min(1, max(1 / max(pixelsPerPoint, 1), (Self.searchPixels / (width * height)).squareRoot()))
        func padded(_ length: CGFloat) -> Int { (Int((length * scale).rounded(.up)) + 31) / 32 * 32 }
        let size = (width: padded(width), height: padded(height))
        let command = try commandBuffer(network)
        let map = try network.findText(
            in: picture, size: size, scale: SIMD2(repeating: Float(1 / scale)),
            background: background(of: picture), command: command
        )
        try finish(command)
        let regions = ScreenTextLayout.regions(
            in: map.contents().assumingMemoryBound(to: UInt8.self), width: size.width, height: size.height
        )
        return regions.map { region in
            var region = region
            region.center /= Float(scale)
            region.size /= Float(scale)
            return region
        }
    }

    /// What's around the picture: the middle of the colours at its edge.
    private func background(of picture: MTLTexture) -> SIMD4<Float> {
        var channels: [[UInt8]] = [[], [], []]
        for i in 0 ..< 64 {
            let (x, y) = (picture.width * i / 64, picture.height * i / 64)
            for (x, y) in [(x, 0), (x, picture.height - 1), (0, y), (picture.width - 1, y)] {
                var pixel = SIMD4<UInt8>()
                picture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                for c in 0 ..< 3 { channels[c].append(pixel[c]) }
            }
        }
        let middle = channels.map { Float($0.sorted()[$0.count / 2]) / 255 }
        return picture.pixelFormat == .bgra8Unorm
            ? SIMD4(middle[2], middle[1], middle[0], 1) : SIMD4(middle[0], middle[1], middle[2], 1)
    }

    private func read(
        _ regions: [ScreenTextLayout.Region], in picture: MTLTexture, network: ScreenTextNetwork
    ) throws -> [ScreenTextPage.Part] {
        // Tall and narrow is a single character such as "l" or a bar, or text
        // on its side: try it each way up and keep the likeliest.
        var attempts: [(region: Int, shape: ScreenTextLayout.Region)] = []
        for (index, region) in regions.enumerated() {
            attempts.append((index, region))
            if region.size.y > region.size.x * 2.5, region.size.y > 40 {
                for sign: Float in [1, -1] {
                    attempts.append((index, .init(
                        center: region.center, along: region.down * sign, down: -region.along * sign,
                        size: SIMD2(region.size.y, region.size.x)
                    )))
                }
            }
        }
        var best: [ScreenTextPage.Part?] = Array(repeating: nil, count: regions.count)
        func keep(_ attempts: [(region: Int, shape: ScreenTextLayout.Region)], stretch: Float) throws {
            for (attempt, guess) in zip(attempts, try guess(attempts.map(\.shape), stretch: stretch, in: picture, network: network)) {
                if let other = best[attempt.region], other.line.confidence >= guess.confidence { continue }
                best[attempt.region] = ScreenTextPage.Part(
                    line: ScreenTextLine(text: guess.text, confidence: guess.confidence, bounds: attempt.shape.bounds),
                    isDoubtful: attempt.shape.size.x > attempt.shape.size.y * 1.5 && (guess.confidence < Self.unsureBelow || guess.hasUnreadInk)
                )
            }
        }
        try keep(attempts, stretch: 1)
        // Letters packed too tightly run together. Give lines it was unsure of
        // more room.
        let unsure = attempts.filter { best[$0.region]!.line.confidence < Self.unsureBelow }
        if !unsure.isEmpty { try keep(unsure, stretch: Self.extraRoom) }
        return best.map { $0! }
    }

    /// What the model makes of each region, `stretch` times as wide as it is.
    private func guess(
        _ regions: [ScreenTextLayout.Region], stretch: Float, in picture: MTLTexture, network: ScreenTextNetwork
    ) throws -> [Guess] {
        let widths = regions.map { region in
            let width = Float(ScreenTextNetwork.lineHeight) * stretch * region.size.x / max(region.size.y, 1)
            return max(1, Int((width / 8).rounded(.up))) * 8
        }
        // Wide lines first, so that strips fill evenly.
        var strips: [(lines: [ScreenTextNetwork.Line], regions: [Int], width: Int)] = []
        for index in regions.indices.sorted(by: { widths[$0] > widths[$1] }) {
            let region = regions[index]
            let strip = strips.firstIndex { $0.width + widths[index] <= Self.stripWidth } ?? strips.count
            if strip == strips.count { strips.append(([], [], 0)) }
            let across = region.along * region.size.x, down = region.down * region.size.y
            strips[strip].lines.append(.init(
                origin: region.center - across / 2 - down / 2, across: across, down: down,
                start: Int32(strips[strip].width), width: Int32(widths[index])
            ))
            strips[strip].regions.append(index)
            strips[strip].width += widths[index] + ScreenTextNetwork.gap
        }

        var running: [(command: MTLCommandBuffer, guesses: MTLBuffer)] = []
        for (slot, strip) in strips.enumerated() {
            let command = try commandBuffer(network)
            let guesses = try network.read(strip.lines, width: strip.width, in: picture, slot: slot, command: command)
            command.commit()
            running.append((command, guesses))
        }
        var results = Array(repeating: Guess(), count: regions.count)
        for (strip, (command, buffer)) in zip(strips, running) {
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            let guesses = buffer.contents().assumingMemoryBound(to: ScreenTextNetwork.Guess.self)
            for (line, region) in zip(strip.lines, strip.regions) {
                results[region] = decode(guesses, line, stretch: stretch, network.model.characters)
                results[region].hasUnreadInk = results[region].gaps.contains { hasInk(regions[region], $0, in: picture) }
            }
        }
        return results
    }

    private struct Guess {
        var text = ""
        var confidence: Float = 0
        /// Stretches it saw no letter in, too wide to be normal, as fractions
        /// of the line. There's usually nothing there. If there is, it's
        /// probably a letter the model doesn't know: it leaves those out.
        var gaps: [ClosedRange<Float>] = []
        var hasUnreadInk = false
    }

    /// Runs of the same guess are one character; the first class separates them.
    private func decode(
        _ guesses: UnsafePointer<ScreenTextNetwork.Guess>, _ line: ScreenTextNetwork.Line, stretch: Float, _ characters: [String]
    ) -> Guess {
        var result = Guess(), sum: Float = 0
        let first = Int(line.start) / 8, count = Int(line.width) / 8
        var letters: [(character: String, from: Int, to: Int)] = [], previous = 0
        for position in 0 ..< count {
            let guess = guesses[first + position], index = Int(guess.character)
            defer { previous = index }
            guard index > 0, index < characters.count else { continue }
            if index == previous {
                letters[letters.count - 1].to = position + 1
            } else {
                letters.append((characters[index], position, position + 1))
                sum += guess.probability
            }
        }
        result.confidence = letters.isEmpty ? 0 : sum / Float(letters.count)

        func keepGap(_ from: Int, _ to: Int) { result.gaps.append(Float(from) / Float(count) ... Float(to) / Float(count)) }
        guard let start = letters.first, let end = letters.last else {
            keepGap(0, count)
            return result
        }
        // A guess is a sixth of the line's height wide. Before and after the
        // text there may be an icon.
        for (from, to) in [(0, start.from), (end.to, count)] where Float(to - from) > 12 * stretch { keepGap(from, to) }
        let spaces = zip(letters, letters.dropFirst()).map { $1.from - $0.to }, usual = spaces.sorted().dropFirst(spaces.count / 2).first ?? 0
        result.text = start.character
        for (index, space) in spaces.enumerated() {
            let (left, right) = (letters[index], letters[index + 1])
            // It tends to leave out the spaces around the dot in "Album · 2026".
            let isBesideDot = left.character == "·" || right.character == "·"
            if isBesideDot, space >= 2, left.character != " ", right.character != " " { result.text += " " }
            result.text += right.character
            // Between two small letters even one that's missing stands out.
            // Half of a full-width character is part of the space beside it.
            let widest = Self.isNarrow(left.character) && Self.isNarrow(right.character)
                ? Float(max(2, usual + 1))
                : (4 + [left, right].reduce(0) { $0 + ($1.character.unicodeScalars.first!.value >= 0x2E80 ? 1.5 : 0) }) * stretch
            if Float(space) > widest { keepGap(left.to, right.from) }
        }
        result.text = result.text.trimmingCharacters(in: .whitespaces)
        return result
    }

    private static func isNarrow(_ character: String) -> Bool {
        guard let first = character.first, first.isLowercase, first.unicodeScalars.first!.value < 0x2E80 else { return false }
        return !"mwœæ".contains(first)
    }

    /// Whether anything is drawn across the middle of part of a line: light
    /// pixels beside dark ones.
    private func hasInk(_ region: ScreenTextLayout.Region, _ part: ClosedRange<Float>, in picture: MTLTexture) -> Bool {
        guard let pixels = picture.buffer?.contents() else { return false }
        var low = 255, high = 0
        for i in 0 ..< 24 {
            for j in 0 ..< 12 {
                let across = part.lowerBound + (part.upperBound - part.lowerBound) * (Float(i) + 0.5) / 24 - 0.5
                let down = ((Float(j) + 0.5) / 12 - 0.5) * 0.6
                let at = region.center + region.along * region.size.x * across + region.down * region.size.y * down
                let x = min(max(Int(at.x), 0), picture.width - 1), y = min(max(Int(at.y), 0), picture.height - 1)
                let pixel = (pixels + y * picture.bufferBytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
                let grey = (Int(pixel[0]) + 2 * Int(pixel[1]) + Int(pixel[2])) / 4
                low = min(low, grey)
                high = max(high, grey)
            }
        }
        return high - low > 48
    }

    private func commandBuffer(_ network: ScreenTextNetwork) throws -> MTLCommandBuffer {
        guard let command = network.gpu.queue.makeCommandBuffer() else { throw ScreenTextError.noMemory }
        return command
    }

    private func finish(_ command: MTLCommandBuffer) throws {
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
    }
}
