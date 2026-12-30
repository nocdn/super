import Metal
import simd

/// The layers of PP-OCRv6 medium, encoded in order into one command buffer.
/// Kernels.metal explains the layouts.
struct ScreenTextNetwork {
    let gpu: ScreenTextGPU
    let model: ScreenTextModel

    /// Working buffers. The same names are used over and over: the encoder
    /// runs one kernel after another.
    private struct Pass {
        let encoder: MTLComputeCommandEncoder
        let gpu: ScreenTextGPU
        let model: ScreenTextModel
        /// The columns table at each scale, when reading lines side by side.
        var columns: [Int: MTLBuffer] = [:]
        var lineCount = 1

        func tensor(_ name: String) throws -> ScreenTextModel.Tensor {
            guard let tensor = model.tensors[name] else { throw ScreenTextError.badModel }
            return tensor
        }

        func set(_ name: String, _ index: Int) throws {
            encoder.setBuffer(model.weights, offset: try tensor(name).offset, index: index)
        }

        func set<T>(_ value: T, _ index: Int) {
            withUnsafeBytes(of: value) { encoder.setBytes($0.baseAddress!, length: MemoryLayout<T>.stride, index: index) }
        }

        /// Those never needed at the same time share their memory.
        private static let sharing = [
            "mixed": "stem2a", "expanded": "joined", "level0": "joined", "packed0": "stem1", "packed": "stem2b", "doubled": "input",
        ]

        func half(_ name: String, _ count: Int) throws -> MTLBuffer {
            try gpu.buffer(Self.sharing[name] ?? name, bytes: count * 2)
        }

        /// One thread per element.
        func threads(_ pipeline: MTLComputePipelineState, _ x: Int, _ y: Int = 1, _ z: Int = 1) {
            encoder.setComputePipelineState(pipeline)
            let wide = pipeline.threadExecutionWidth
            let high = y > 1 ? min(y, pipeline.maxTotalThreadsPerThreadgroup / wide) : 1
            encoder.dispatchThreads(MTLSize(width: x, height: y, depth: z), threadsPerThreadgroup: MTLSize(width: min(wide, x), height: high, depth: 1))
        }

        // MARK: Layers

        /// `activate(x * weights + bias) + extra`, for each of `rows`.
        func matrix(
            _ x: MTLBuffer, _ name: String, rows: Int, to y: MTLBuffer,
            _ activation: ScreenTextGPU.Activation = .none, adding extra: MTLBuffer? = nil, padded: (width: Int, pad: Int)? = nil
        ) throws {
            let shape = try tensor(name + ".w").shape
            let wide = gpu.isAccelerated && shape[1] >= 256
            let options = ScreenTextGPU.Options(activation: activation, adds: extra != nil, pads: padded != nil)
            let pipeline = try gpu.pipeline(wide ? "matrix_64x64" : "matrix_64x32", options)
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(x, offset: 0, index: 0)
            try set(name + ".w", 1)
            try set(name + ".b", 2)
            encoder.setBuffer(y, offset: 0, index: 3)
            set((Int32(rows), Int32(shape[0]), Int32(shape[1]), Int32(padded?.width ?? 0), Int32(padded?.pad ?? 0)), 4)
            if let extra { encoder.setBuffer(extra, offset: 0, index: 5) }
            let tile = wide ? 64 : 32
            encoder.dispatchThreadgroups(
                MTLSize(width: (shape[0] + tile - 1) / tile, height: (rows + 63) / 64, depth: 1),
                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth * 4, height: 1, depth: 1)
            )
        }

        /// How much longer than its pixels a padded buffer is: the last
        /// windows of a row may reach past the end.
        static let slack = 80

        /// A padded image, its border zeroed.
        func image(_ name: String, _ height: Int, _ width: Int, _ channels: Int, pad: Int) throws -> MTLBuffer {
            let buffer = try half(name, ((height + 2 * pad) * (width + 2 * pad) + Self.slack) * channels)
            if pad > 0 {
                encoder.setBuffer(buffer, offset: 0, index: 0)
                set(SIMD4<Int32>(Int32(height), Int32(width), Int32(pad), Int32(channels / 4)), 1)
                threads(try gpu.pipeline("clear_border"), channels / 4, 2 * (width + 2 * pad) * pad + 2 * pad * height)
            }
            return buffer
        }

        /// A dense convolution of `x`, a padded image, writing `y`, another.
        func dense(
            _ x: MTLBuffer, _ name: String, from: (width: Int, pad: Int), to y: MTLBuffer,
            _ height: Int, _ width: Int, pad: Int, kernel: Int, stride: Int = 1, offset: Int? = nil,
            _ activation: ScreenTextGPU.Activation = .none, adding extra: MTLBuffer? = nil, scale: Int? = nil
        ) throws {
            let shape = try tensor(name + ".w").shape // kernel rows, outputs, kernel columns * inputs
            let table = scale.flatMap { columns[$0] }
            let tile = gpu.isAccelerated && shape[1] > 32 ? 64 : 32
            let pipeline = try gpu.pipeline("dense_32x\(tile)", .init(
                activation: activation, adds: extra != nil, kernel: (kernel, kernel), segmented: table != nil
            ))
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(x, offset: 0, index: 0)
            try set(name + ".w", 1)
            try set(name + ".b", 2)
            encoder.setBuffer(y, offset: 0, index: 3)
            set((
                Int32(height), Int32(width), Int32(shape[1]), Int32(shape[2] / kernel), Int32(stride),
                Int32(from.width), Int32(from.pad), Int32(offset ?? kernel / 2), Int32(pad)
            ), 4)
            if let extra { encoder.setBuffer(extra, offset: 0, index: 5) }
            if let table { encoder.setBuffer(table, offset: 0, index: 6) }
            encoder.dispatchThreadgroups(
                MTLSize(width: (shape[1] + tile - 1) / tile, height: (width + 31) / 32, depth: height),
                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)
            )
        }

        func depthwise(
            _ x: MTLBuffer, _ name: String, _ height: Int, _ width: Int, to y: MTLBuffer, stride: (x: Int, y: Int) = (1, 1),
            kernel: (x: Int, y: Int) = (3, 3), _ activation: ScreenTextGPU.Activation = .none, adds: Bool = false, scale: Int? = nil
        ) throws -> (height: Int, width: Int) {
            let channels = try tensor(name + ".w").shape[1]
            let out = (height: (height + stride.y - 1) / stride.y, width: (width + stride.x - 1) / stride.x)
            let table = scale.flatMap { columns[$0] }
            let pipeline = try gpu.pipeline("depthwise", .init(activation: activation, adds: adds, kernel: kernel, segmented: table != nil))
            encoder.setBuffer(x, offset: 0, index: 0)
            try set(name + ".w", 1)
            try set(name + ".b", 2)
            encoder.setBuffer(y, offset: 0, index: 3)
            set((
                Int32(out.height), Int32(out.width), Int32(channels), Int32(height), Int32(width), Int32(stride.x), Int32(stride.y)
            ), 4)
            if let table { encoder.setBuffer(table, offset: 0, index: 6) }
            threads(pipeline, channels / 4, out.width, out.height)
            return out
        }

        /// Squeeze and excitation, in place, within each of `spans` or over the
        /// whole width.
        func excite(_ x: MTLBuffer, _ name: String, _ height: Int, _ width: Int, _ channels: Int, spans: MTLBuffer?, scale: Int?) throws {
            func setSpans() {
                if let spans { encoder.setBuffer(spans, offset: 0, index: 3) } else { set((Int32(0), Int32(width), Int32(0)), 3) }
            }
            let size = SIMD4<Int32>(Int32(height), Int32(width), Int32(channels / 4), Int32(lineCount))
            let sums = try gpu.buffer("sums", bytes: lineCount * height * channels * 4)
            let means = try half("means", lineCount * channels), hidden = try half("hidden", lineCount * channels)
            let gains = try half("gains", lineCount * channels)
            encoder.setBuffer(x, offset: 0, index: 0)
            encoder.setBuffer(sums, offset: 0, index: 1)
            set(size, 2)
            setSpans()
            threads(try gpu.pipeline("squeeze_rows"), channels / 4, height, lineCount)
            encoder.setBuffer(sums, offset: 0, index: 0)
            encoder.setBuffer(means, offset: 0, index: 1)
            setSpans()
            threads(try gpu.pipeline("squeeze"), channels / 4, lineCount)
            for (part, from, to) in [("se1", means, hidden), ("se2", hidden, gains)] {
                let shape = try tensor("\(name).\(part).w").shape
                encoder.setBuffer(from, offset: 0, index: 0)
                try set("\(name).\(part).w", 1)
                try set("\(name).\(part).b", 2)
                encoder.setBuffer(to, offset: 0, index: 3)
                set(SIMD2<Int32>(Int32(shape[0]), Int32(shape[1] / 4)), 4)
                set(part == "se2", 5)
                threads(try gpu.pipeline("excite"), shape[0], lineCount)
            }
            let table = scale.flatMap { columns[$0] }
            encoder.setBuffer(x, offset: 0, index: 0)
            encoder.setBuffer(gains, offset: 0, index: 1)
            set(size, 2)
            if let table { encoder.setBuffer(table, offset: 0, index: 6) }
            threads(try gpu.pipeline("gate", .init(segmented: table != nil)), channels / 4, width, height)
        }
    }

    private func begin(_ command: MTLCommandBuffer, _ body: (inout Pass) throws -> Void) throws {
        guard let encoder = command.makeComputeCommandEncoder() else { throw ScreenTextError.noMemory }
        defer { encoder.endEncoding() }
        var pass = Pass(encoder: encoder, gpu: gpu, model: model)
        try body(&pass)
    }

    /// The backbone both networks share, from its padded input to each stage's
    /// flat features. `spans` holds each line's columns at a quarter size.
    private func backbone(
        _ pass: Pass, _ tag: String, _ input: MTLBuffer, _ height: Int, _ width: Int,
        strides: [(x: Int, y: Int)], spans: MTLBuffer? = nil
    ) throws -> [(buffer: MTLBuffer, height: Int, width: Int)] {
        // The reader's lines are told apart by a table for each scale.
        let isSegmented = !pass.columns.isEmpty
        func at(_ scale: Int) -> Int? { isSegmented ? scale : nil }
        var (h, w) = (height / 2, width / 2)
        let first = try pass.image("stem1", h, w, 64, pad: 1)
        try pass.dense(input, tag + ".stem1", from: (width, 1), to: first, h, w, pad: 1, kernel: 3, stride: 2, .relu, scale: at(2))
        let a = try pass.image("stem2a", h, w, 32, pad: 1), b = try pass.image("stem2b", h, w, 64, pad: 1)
        try pass.dense(first, tag + ".stem2a", from: (w, 1), to: a, h, w, pad: 1, kernel: 2, offset: 0, .relu, scale: at(2))
        try pass.dense(a, tag + ".stem2b", from: (w, 1), to: b, h, w, pad: 1, kernel: 2, offset: 0, .relu, scale: at(2))
        let joined = try pass.image("joined", h, w, 128, pad: 1)
        pass.encoder.setBuffer(first, offset: 0, index: 0)
        pass.encoder.setBuffer(b, offset: 0, index: 1)
        pass.encoder.setBuffer(joined, offset: 0, index: 2)
        pass.set(SIMD2<Int32>(Int32(h), Int32(w)), 3)
        if let columns = at(2).flatMap({ pass.columns[$0] }) { pass.encoder.setBuffer(columns, offset: 0, index: 6) }
        pass.threads(try gpu.pipeline("stem_join", .init(segmented: isSegmented)), 16, w, h)
        let wide = w
        (h, w) = (h / 2, w / 2)
        let last = try pass.image("stem3", h, w, 64, pad: 0)
        try pass.dense(joined, tag + ".stem3", from: (wide, 1), to: last, h, w, pad: 0, kernel: 3, stride: 2, .relu, scale: at(4))
        var x = try pass.half(tag + ".0", h * w * pass.tensor(tag + ".stem4.w").shape[0])
        try pass.matrix(last, tag + ".stem4", rows: h * w, to: x, .relu)

        var stages: [(MTLBuffer, Int, Int)] = []
        for stage in 0 ..< 4 {
            guard let blocks = model.numbers["\(tag).stage\(stage).blocks"] else { throw ScreenTextError.badModel }
            for block in 0 ..< blocks {
                let name = "\(tag).\(stage).\(block)"
                let channels = try pass.tensor(name + ".token.w").shape[1]
                let stride = block == 0 ? strides[stage] : (1, 1)
                let mixed = try pass.half("mixed", h * w * channels)
                (h, w) = try pass.depthwise(x, name + ".token", h, w, to: mixed, stride: stride, scale: at(4))
                if model.tensors[name + ".se1.w"] != nil {
                    try pass.excite(mixed, name, h, w, channels, spans: spans, scale: at(4))
                }
                let up = try pass.tensor(name + ".up.w").shape[0], out = try pass.tensor(name + ".down.w").shape[0]
                let hidden = try pass.half("expanded", h * w * up)
                try pass.matrix(mixed, name + ".up", rows: h * w, to: hidden, .gelu)
                // Each stage's features last until the neck has read them.
                x = try pass.half("\(tag).\(stage)", h * w * out)
                try pass.matrix(hidden, name + ".down", rows: h * w, to: x, adding: block == 0 && stage > 0 ? nil : mixed)
            }
            stages.append((x, h, w))
        }
        return stages.map { (buffer: $0.0, height: $0.1, width: $0.2) }
    }

    // MARK: - Finding text

    /// Encodes the detector for `size` pixels, a multiple of 32 each way, that
    /// show the picture at `scale` picture pixels each. The result says how
    /// likely each of them is text, from 0 to 255.
    func findText(
        in picture: MTLTexture, size: (width: Int, height: Int), scale: SIMD2<Float>, background: SIMD4<Float>,
        command: MTLCommandBuffer
    ) throws -> MTLBuffer {
        let result = try gpu.buffer("map", bytes: size.width * size.height, shared: true)
        try begin(command) { pass in
            let input = try pass.image("input", size.height, size.width, 16, pad: 1)
            pass.encoder.setTexture(picture, index: 0)
            pass.encoder.setBuffer(input, offset: 0, index: 0)
            pass.set(InputSize(
                scale: scale, image: SIMD2(Int32(picture.width), Int32(picture.height)),
                size: SIMD2(Int32(size.width), Int32(size.height)), background: background
            ), 1)
            pass.threads(try gpu.pipeline("detector_input"), size.width, size.height)

            let stages = try backbone(pass, "det", input, size.height, size.width, strides: [(1, 1), (2, 2), (2, 2), (2, 2)])
            var levels: [MTLBuffer] = [], projected: [MTLBuffer] = []
            for i in (0 ..< 4).reversed() {
                let (features, h, w) = stages[i]
                let channels = try pass.tensor("det.adjust\(i).w").shape[0]
                let level = try pass.half("level\(i)", h * w * channels)
                try pass.matrix(features, "det.adjust\(i)", rows: h * w, to: level)
                if i < 3 {
                    let above = try pass.tensor("det.above\(i)")
                    pass.encoder.setBuffer(level, offset: 0, index: 0)
                    pass.encoder.setBuffer(levels[0], offset: 0, index: 1)
                    try pass.set("det.above\(i)", 2)
                    let coarser = try pass.tensor("det.adjust\(i + 1).w").shape[0]
                    pass.set(SIMD4<Int32>(Int32(w), Int32(channels), Int32(coarser), 0), 3)
                    pass.threads(try gpu.pipeline("merge_levels"), above.shape[0], w, h)
                }
                levels.insert(level, at: 0)
            }
            for i in 0 ..< 4 {
                let (_, h, w) = stages[i]
                let picks = try pass.tensor("det.pick\(i)").shape[0]
                let packed = try pass.image("packed\(i)", h, w, picks, pad: 4)
                pass.encoder.setBuffer(levels[i], offset: 0, index: 0)
                pass.encoder.setBuffer(packed, offset: 0, index: 1)
                try pass.set("det.pick\(i)", 2)
                pass.set(SIMD4<Int32>(Int32(w), Int32(try pass.tensor("det.adjust\(i).w").shape[0]), Int32(picks), 4), 3)
                pass.threads(try gpu.pipeline("pick_channels"), picks, w, h)
                let out = try pass.image("projected\(i)", h, w, 64, pad: 4)
                try pass.dense(packed, "det.project\(i)", from: (w, 4), to: out, h, w, pad: 4, kernel: 9)
                projected.append(out)
            }
            var climbing = projected[0], finished: [MTLBuffer] = []
            for i in 0 ..< 4 {
                let (_, h, w) = stages[i]
                if i > 0 {
                    let next = try pass.image("climbing\(i)", h, w, 64, pad: 4)
                    try pass.dense(
                        climbing, "det.down\(i)", from: (stages[i - 1].width, 4), to: next, h, w, pad: 4,
                        kernel: 3, stride: 2, adding: projected[i]
                    )
                    climbing = next
                }
                let lateral = try pass.half("lateral", (h * w + Pass.slack) * 64)
                try pass.dense(climbing, "det.lateral\(i)", from: (w, 4), to: lateral, h, w, pad: 0, kernel: 9)
                var x = try pass.image("mix3", h, w, 32, pad: 3)
                try pass.matrix(lateral, "det.mix\(i).in", rows: h * w, to: x, padded: (w, 3))
                for (kernel, pad) in [(7, 2), (5, 1), (3, 0)] {
                    let y = try pass.image("mix\(pad)", h, w, 32, pad: pad)
                    try pass.dense(x, "det.mix\(i).\(kernel)", from: (w, pad + 1), to: y, h, w, pad: pad, kernel: kernel)
                    x = y
                }
                let out = try pass.half("finished\(i)", h * w * 64)
                try pass.matrix(x, "det.mix\(i).out", rows: h * w, to: out, .relu, adding: lateral)
                finished.append(out)
            }
            let (_, h, w) = stages[0]
            let picks = try pass.tensor("det.head.pick").shape[0]
            let packed = try pass.image("packed", h, w, picks, pad: 1)
            for (i, level) in finished.enumerated() { pass.encoder.setBuffer(level, offset: 0, index: i) }
            pass.encoder.setBuffer(packed, offset: 0, index: 4)
            try pass.set("det.head.pick", 5)
            pass.set(SIMD4<Int32>(Int32(w), Int32(picks), 1, 0), 6)
            pass.threads(try gpu.pipeline("pick_levels"), picks, w, h)
            let head = try pass.half("head", (h * w + Pass.slack) * 64)
            try pass.dense(packed, "det.head", from: (w, 1), to: head, h, w, pad: 0, kernel: 3, .relu)
            let doubled = try pass.half("doubled", h * w * 256)
            try pass.matrix(head, "det.head.up", rows: h * w, to: doubled, .relu)
            pass.encoder.setBuffer(doubled, offset: 0, index: 0)
            try pass.set("det.head.out.w", 1)
            try pass.set("det.head.out.b", 2)
            pass.encoder.setBuffer(result, offset: 0, index: 3)
            pass.set(Int32(w), 4)
            pass.threads(try gpu.pipeline("text_map"), size.width, size.height)
        }
        return result
    }

    // MARK: - Reading it

    /// As `Line` in Kernels.metal.
    struct Line {
        var origin: SIMD2<Float>, across: SIMD2<Float>, down: SIMD2<Float>
        var start: Int32, width: Int32
    }

    /// As `Guess` in Kernels.metal.
    struct Guess {
        var probability: Float
        var character: Int32
    }

    private struct InputSize {
        var scale: SIMD2<Float>
        var image: SIMD2<Int32>, size: SIMD2<Int32>
        var background: SIMD4<Float>
    }

    /// Columns between two lines, so that none is left at any scale.
    static let gap = 8
    static let lineHeight = 48

    /// Encodes the reader for `lines` side by side in `width` columns. The
    /// result has a guess for every 8 of them.
    func read(_ lines: [Line], width: Int, in picture: MTLTexture, slot: Int, command: MTLCommandBuffer) throws -> MTLBuffer {
        let positions = width / 8
        let result = try gpu.buffer("guesses\(slot)", bytes: positions * MemoryLayout<Guess>.stride, shared: true)
        let places = try gpu.buffer("lines\(slot)", bytes: lines.count * MemoryLayout<Line>.stride, shared: true)
        lines.withUnsafeBytes { places.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        try begin(command) { pass in
            pass.lineCount = lines.count
            var spans: [Int: MTLBuffer] = [:]
            for scale in [1, 2, 4, 8] {
                let columns = try gpu.buffer("columns\(slot).\(scale)", bytes: width / scale * 12, shared: true)
                let span = try gpu.buffer("spans\(slot).\(scale)", bytes: lines.count * 12, shared: true)
                let column = columns.contents().assumingMemoryBound(to: Int32.self), each = span.contents().assumingMemoryBound(to: Int32.self)
                for i in 0 ..< width / scale * 3 { column[i] = i % 3 == 2 ? -1 : 0 }
                for (index, line) in lines.enumerated() {
                    let from = Int(line.start) / scale, to = Int(line.start + line.width) / scale
                    for value in [(0, from), (1, to), (2, index)] { each[index * 3 + value.0] = Int32(value.1) }
                    for c in from ..< to { for k in 0 ..< 3 { column[c * 3 + k] = each[index * 3 + k] } }
                }
                pass.columns[scale] = columns
                spans[scale] = span
            }
            let height = Self.lineHeight
            let input = try pass.image("input", height, width, 16, pad: 1)
            pass.encoder.setTexture(picture, index: 0)
            pass.encoder.setBuffer(input, offset: 0, index: 0)
            pass.encoder.setBuffer(places, offset: 0, index: 1)
            pass.set(SIMD2<Int32>(Int32(height), Int32(width)), 2)
            pass.encoder.setBuffer(pass.columns[1]!, offset: 0, index: 6)
            pass.threads(try gpu.pipeline("reader_input"), width, height)
            let last = try backbone(pass, "rec", input, height, width, strides: [(1, 1), (1, 1), (1, 2), (1, 2)], spans: spans[4])[3]

            let channels = try pass.tensor("rec.3.0.down.w").shape[0]
            let features = try pass.half("averaged", positions * channels)
            pass.encoder.setBuffer(last.buffer, offset: 0, index: 0)
            pass.encoder.setBuffer(features, offset: 0, index: 1)
            pass.set(SIMD2<Int32>(Int32(last.width), Int32(channels / 4)), 2)
            pass.threads(try gpu.pipeline("average_rows"), channels / 4, positions)

            let size = 192
            let skip = try pass.half("skip", positions * size), entered = try pass.half("entered", positions * size)
            try pass.matrix(features, "rec.skip", rows: positions, to: skip, .silu)
            try pass.matrix(features, "rec.enter", rows: positions, to: entered, .silu)
            var x = try pass.half("text0", positions * size)
            _ = try pass.depthwise(entered, "rec.local", 1, positions, to: x, kernel: (7, 1), .silu, adds: true, scale: 8)
            let normal = try pass.half("normal", positions * size), wide = try pass.half("wide", positions * size * 4)
            func normalise(_ from: MTLBuffer, _ name: String, to: MTLBuffer, adding extra: MTLBuffer? = nil) throws {
                pass.encoder.setBuffer(from, offset: 0, index: 0)
                try pass.set(name + ".w", 1)
                try pass.set(name + ".b", 2)
                pass.encoder.setBuffer(to, offset: 0, index: 3)
                if let extra { pass.encoder.setBuffer(extra, offset: 0, index: 5) }
                pass.threads(try gpu.pipeline("normalise", .init(adds: extra != nil)), positions)
            }
            for block in 0 ..< 2 {
                let name = "rec.block\(block)."
                try normalise(x, name + "norm1", to: normal)
                try pass.matrix(normal, name + "qkv", rows: positions, to: wide)
                pass.encoder.setBuffer(wide, offset: 0, index: 0)
                pass.encoder.setBuffer(normal, offset: 0, index: 1)
                pass.encoder.setBuffer(pass.columns[8]!, offset: 0, index: 6)
                pass.threads(try gpu.pipeline("attend"), 8, positions)
                let attended = try pass.half("text1", positions * size)
                try pass.matrix(normal, name + "join", rows: positions, to: attended, adding: x)
                try normalise(attended, name + "norm2", to: normal)
                try pass.matrix(normal, name + "up", rows: positions, to: wide, .silu)
                x = try pass.half("text0", positions * size)
                try pass.matrix(wide, name + "down", rows: positions, to: x, adding: attended)
            }
            try normalise(x, "rec.norm", to: normal, adding: skip)

            let classes = try pass.tensor("rec.head.w").shape[0], parts = (classes + 63) / 64
            let partial = try gpu.buffer("partial", bytes: positions * parts * 12)
            let pipeline = try gpu.pipeline("classify")
            pass.encoder.setComputePipelineState(pipeline)
            pass.encoder.setBuffer(normal, offset: 0, index: 0)
            try pass.set("rec.head.w", 1)
            try pass.set("rec.head.b", 2)
            pass.encoder.setBuffer(partial, offset: 0, index: 3)
            pass.set((Int32(positions), Int32(classes), Int32(size), Int32(0), Int32(0)), 4)
            pass.encoder.setThreadgroupMemoryLength(32 * 64 * 4, index: 0)
            pass.encoder.dispatchThreadgroups(
                MTLSize(width: parts, height: (positions + 31) / 32, depth: 1),
                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)
            )
            pass.encoder.setBuffer(partial, offset: 0, index: 0)
            pass.encoder.setBuffer(result, offset: 0, index: 1)
            pass.set(Int32(parts), 2)
            pass.threads(try gpu.pipeline("decide"), positions)
        }
        return result
    }
}
