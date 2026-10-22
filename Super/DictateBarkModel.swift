import Accelerate
import Foundation
import MLX
import simd

/// Underdog Bark 3.0 Pro (Conway Research; NVIDIA Parakeet TDT 0.6B v3 via
/// Moondream parakeet-ultra, CC-BY-4.0): a FastConformer encoder and a TDT
/// decoder, run natively. The encoder runs on the GPU with MLX in fp16; greedy
/// decoding runs on the CPU, so each step costs no GPU round trip.
///
/// Weights load straight from the published bf16 `model.safetensors`
/// (transformers names). The graph follows mlx-audio's Parakeet port (MIT),
/// with three changes measured on 890 dictations (2026-10-21): the
/// convolution module's 1x1 convs run as matmuls, batch norm is folded into
/// the depthwise taps and the depthwise conv runs as shifted multiply-adds
/// (MLX's grouped conv is slow); log-mel features are computed in fp32 (the
/// power spectrum overflows fp16); and the decoder keeps fp16 weights on the
/// CPU and scores only English-usable (ASCII) tokens. Word error rate is
/// unchanged (2.38% against MAI, vs 2.40% for the reference bf16 run).
///
/// Not thread-safe: one instance is used from one serial queue.
nonisolated final class DictateBarkModel: @unchecked Sendable {
    nonisolated enum LoadError: LocalizedError {
        case missingFile(String)
        case unexpectedCheckpoint(String)

        var errorDescription: String? {
            switch self {
            case let .missingFile(name): return "Bark 3.0 Pro is missing \(name)."
            case let .unexpectedCheckpoint(detail): return "Bark 3.0 Pro's files are not the expected model (\(detail))."
            }
        }
    }

    static let sampleRate = 16_000
    /// Silence added before the audio, the setting Bark was evaluated with.
    static let leadingSilenceSamples = 4_000

    private let encoder: Encoder
    private let decoder: Decoder

    /// Loads `model.safetensors` and `mlx/config.json` from `directory`.
    init(directory: URL) throws {
        let weightsURL = directory.appendingPathComponent("model.safetensors")
        let configURL = directory.appendingPathComponent("mlx/config.json")
        guard FileManager.default.fileExists(atPath: weightsURL.path) else { throw LoadError.missingFile("model.safetensors") }
        guard let configData = try? Data(contentsOf: configURL) else { throw LoadError.missingFile("mlx/config.json") }
        let config = try Config(configData)
        var raw = try MLX.loadArrays(url: weightsURL)
        func take(_ name: String) throws -> MLXArray {
            guard let value = raw.removeValue(forKey: name) else { throw LoadError.unexpectedCheckpoint("no \(name)") }
            return value
        }
        encoder = try Encoder(take: take)
        decoder = try Decoder(take: take, config: config)
    }

    /// Transcribes mono 16 kHz samples in [-1, 1].
    func transcribe(_ samples: [Float]) -> String {
        guard !samples.isEmpty else { return "" }
        let padded = [Float](repeating: 0, count: Self.leadingSilenceSamples) + samples
        let projected = encoder.encodeProjected(padded, projector: decoder.encoderProjector)
        let frames = projected.dim(0)
        guard frames > 0 else { return "" }
        let values = projected.asArray(Float.self)
        return values.withUnsafeBufferPointer { decoder.decode($0.baseAddress!, frames: frames) }
    }

    /// Compiles the GPU kernels before the first dictation needs them. A
    /// long input covers ordinary blocks; inputs under a second pick other
    /// kernels for their few encoder frames (each compiling once, up to
    /// 0.8 s), and a short tail block cut at release would otherwise pay that.
    func warmUp() {
        let tone = { (seconds: Double) in
            (0 ..< Int(seconds * 16_000)).map { Float(sin(Double($0) * 0.05)) * 0.01 }
        }
        _ = transcribe(tone(3))
        for step in 1 ... 13 {
            _ = transcribe(tone(Double(step) * 0.08 - 0.06))
        }
    }

    /// Mono 16 kHz 16-bit PCM WAV, as Dictate prepares it, to samples.
    static func samples(fromWAV data: Data) -> [Float]? {
        guard data.count >= 12,
              data[data.startIndex ..< data.startIndex + 4].elementsEqual("RIFF".utf8),
              data[data.startIndex + 8 ..< data.startIndex + 12].elementsEqual("WAVE".utf8) else { return nil }
        func uint32(_ at: Int) -> Int { data[at ..< at + 4].reversed().reduce(0) { $0 << 8 | Int($1) } }
        func uint16(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
        var offset = data.startIndex + 12
        var formatOK = false
        while offset + 8 <= data.endIndex {
            let id = data[offset ..< offset + 4], size = uint32(offset + 4), body = offset + 8
            guard body + size <= data.endIndex else { return nil }
            if id.elementsEqual("fmt ".utf8), size >= 16 {
                formatOK = uint16(body) == 1 && uint16(body + 2) == 1 && uint32(body + 4) == sampleRate && uint16(body + 14) == 16
            } else if id.elementsEqual("data".utf8) {
                guard formatOK else { return nil }
                return data[body ..< body + size].withUnsafeBytes { bytes in
                    bytes.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 }
                }
            }
            offset = body + size + (size & 1)
        }
        return nil
    }
}

// MARK: - Configuration

nonisolated private struct Config {
    let vocabulary: [String]
    let durations: [Int]
    let maxSymbols: Int

    init(_ data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let joint = root["joint"] as? [String: Any],
              let vocabulary = joint["vocabulary"] as? [String],
              let decoding = root["decoding"] as? [String: Any],
              let durations = decoding["durations"] as? [Int],
              let preprocessor = root["preprocessor"] as? [String: Any],
              let encoder = root["encoder"] as? [String: Any] else {
            throw DictateBarkModel.LoadError.unexpectedCheckpoint("config.json is not a Parakeet TDT config")
        }
        // The graph below is written for exactly this architecture.
        let expected: [(Any?, AnyHashable)] = [
            (preprocessor["sample_rate"], 16_000), (preprocessor["features"], 128), (preprocessor["n_fft"], 512),
            (preprocessor["normalize"], "per_feature"), (encoder["d_model"], 1024), (encoder["n_layers"], 24),
            (encoder["n_heads"], 8), (encoder["subsampling_factor"], 8), (encoder["conv_kernel_size"], 9),
            (encoder["self_attention_model"], "rel_pos"), (encoder["xscaling"], false),
        ]
        for (value, want) in expected where (value as? AnyHashable) != want {
            throw DictateBarkModel.LoadError.unexpectedCheckpoint("config \(want) differs")
        }
        self.vocabulary = vocabulary
        self.durations = durations
        let greedy = decoding["greedy"] as? [String: Any]
        maxSymbols = greedy?["max_symbols"] as? Int ?? 10
    }
}

// MARK: - Features

nonisolated private enum LogMel {
    static let nFFT = 512, hop = 160, window = 400, features = 128

    /// Symmetric Hann window of 400 samples, zero-padded to 512 (centred).
    static let paddedWindow: MLXArray = {
        var values = [Float](repeating: 0, count: nFFT)
        let left = (nFFT - window) / 2
        for n in 0 ..< window {
            values[left + n] = 0.5 * (1 - cos(2 * Float.pi * Float(n) / Float(window - 1)))
        }
        return MLXArray(values)
    }()

    /// Slaney-scale, Slaney-normalised mel filters, [257, 128].
    static let filters: MLXArray = {
        let bins = nFFT / 2 + 1, sampleRate = Float(DictateBarkModel.sampleRate)
        let fSp: Float = 200 / 3, minLogHz: Float = 1_000, minLogMel = minLogHz / fSp, logStep = log(Float(6.4)) / 27
        func hzToMel(_ f: Float) -> Float { f < minLogHz ? f / fSp : minLogMel + log(f / minLogHz) / logStep }
        func melToHz(_ m: Float) -> Float { m < minLogMel ? fSp * m : minLogHz * exp(logStep * (m - minLogMel)) }
        let maxMel = hzToMel(sampleRate / 2)
        let points = (0 ..< features + 2).map { melToHz(Float($0) * maxMel / Float(features + 1)) }
        var bank = [Float](repeating: 0, count: bins * features)
        for i in 0 ..< bins {
            let f = Float(i) * sampleRate / Float(nFFT)
            for j in 0 ..< features {
                let low = points[j], centre = points[j + 1], high = points[j + 2]
                var value: Float = 0
                if f >= low && f < centre { value = (f - low) / (centre - low) }
                else if f >= centre && f <= high { value = (high - f) / (high - centre) }
                bank[i * features + j] = value * 2 / (high - low)
            }
        }
        return MLXArray(bank).reshaped([bins, features])
    }()

    /// [1, frames, 128] normalised log-mel features, fp32.
    static func features(_ samples: [Float]) -> MLXArray {
        var x = MLXArray(samples)
        x = MLX.concatenated([x[0 ..< 1], x[1...] - Float(0.97) * x[..<(x.dim(0) - 1)]], axis: 0)
        let padded = MLX.concatenated([MLXArray.zeros([nFFT / 2]), x, MLXArray.zeros([nFFT / 2])], axis: 0)
        let frames = 1 + (padded.dim(0) - nFFT) / hop
        let windows = asStrided(padded, [frames, nFFT], strides: [hop, 1], offset: 0) * paddedWindow
        let power = MLX.abs(rfft(windows, axis: 1)).square()
        let mel = MLX.log(MLX.matmul(power, filters) + Float(pow(2.0, -24.0)))
        let mean = mel.mean(axis: 0, keepDims: true)
        let variance = (mel - mean).square().sum(axis: 0, keepDims: true) / Float(max(frames - 1, 1))
        return ((mel - mean) / (MLX.sqrt(variance) + 1e-5)).expandedDimensions(axis: 0)
    }
}

// MARK: - Encoder

nonisolated private struct Encoder {
    struct Norm { let weight: MLXArray, bias: MLXArray }
    struct Layer {
        let normFF1: Norm, ff1In: MLXArray, ff1Out: MLXArray
        let normAttention: Norm, q: MLXArray, k: MLXArray, v: MLXArray, out: MLXArray, position: MLXArray
        let biasU: MLXArray, biasV: MLXArray
        let normConv: Norm, convIn: MLXArray, taps: MLXArray, tapBias: MLXArray, convOut: MLXArray
        let normFF2: Norm, ff2In: MLXArray, ff2Out: MLXArray
        let normOut: Norm
    }

    static let dtype = DType.float16
    static let heads = 8, headDim = 128

    let subsampling: [(weight: MLXArray, bias: MLXArray, groups: Int)]
    let subsamplingOut: (weight: MLXArray, bias: MLXArray)
    let layers: [Layer]

    init(take: (String) throws -> MLXArray) throws {
        func half(_ name: String) throws -> MLXArray { try take(name).asType(Self.dtype) }
        // Subsampling: conv, then two depthwise + pointwise pairs, each pair
        // followed by ReLU (transformers indices 0, 2/3, 5/6), channels last.
        var convs: [(MLXArray, MLXArray, Int)] = []
        for (index, groups) in [(0, 1), (2, 256), (3, 1), (5, 256), (6, 1)] {
            let weight = try half("encoder.subsampling.layers.\(index).weight").transposed(0, 2, 3, 1)
            convs.append((weight, try half("encoder.subsampling.layers.\(index).bias"), groups))
        }
        subsampling = convs
        subsamplingOut = (try half("encoder.subsampling.linear.weight"), try half("encoder.subsampling.linear.bias"))

        var layers: [Layer] = []
        for i in 0 ..< 24 {
            let p = "encoder.layers.\(i)."
            func norm(_ name: String) throws -> Norm { Norm(weight: try half(p + name + ".weight"), bias: try half(p + name + ".bias")) }
            // Batch norm folded into the depthwise taps, in fp32.
            let gamma = try take(p + "conv.norm.weight").asType(.float32)
            let variance = try take(p + "conv.norm.running_var").asType(.float32)
            let beta = try take(p + "conv.norm.bias").asType(.float32)
            let mean = try take(p + "conv.norm.running_mean").asType(.float32)
            let scale = gamma * rsqrt(variance + 1e-5)
            let shift = beta - mean * scale
            let depthwise = try take(p + "conv.depthwise_conv.weight").asType(.float32)[0..., 0, 0...]  // [C, K]
            layers.append(Layer(
                normFF1: try norm("norm_feed_forward1"),
                ff1In: try half(p + "feed_forward1.linear1.weight"), ff1Out: try half(p + "feed_forward1.linear2.weight"),
                normAttention: try norm("norm_self_att"),
                q: try half(p + "self_attn.q_proj.weight"), k: try half(p + "self_attn.k_proj.weight"),
                v: try half(p + "self_attn.v_proj.weight"), out: try half(p + "self_attn.o_proj.weight"),
                position: try half(p + "self_attn.relative_k_proj.weight"),
                biasU: try half(p + "self_attn.bias_u"), biasV: try half(p + "self_attn.bias_v"),
                normConv: try norm("norm_conv"),
                convIn: try half(p + "conv.pointwise_conv1.weight")[0..., 0..., 0],
                taps: (depthwise * scale.expandedDimensions(axis: 1)).T.asType(Self.dtype),
                tapBias: shift.asType(Self.dtype),
                convOut: try half(p + "conv.pointwise_conv2.weight")[0..., 0..., 0],
                normFF2: try norm("norm_feed_forward2"),
                ff2In: try half(p + "feed_forward2.linear1.weight"), ff2Out: try half(p + "feed_forward2.linear2.weight"),
                normOut: try norm("norm_out")
            ))
        }
        self.layers = layers
        for layer in layers {
            eval(layer.ff1In, layer.ff1Out, layer.q, layer.k, layer.v, layer.out, layer.position, layer.convIn,
                 layer.taps, layer.tapBias, layer.convOut, layer.ff2In, layer.ff2Out)
        }
        eval(subsamplingOut.weight)
    }

    /// Encoder output through the joint's encoder projection: [frames, 640], fp32, evaluated.
    func encodeProjected(_ samples: [Float], projector: (weight: MLXArray, bias: MLXArray)) -> MLXArray {
        var x = LogMel.features(samples).asType(Self.dtype).expandedDimensions(axis: 3)  // [1, T, 128, 1]
        for (index, conv) in subsampling.enumerated() {
            let strided = index == 0 || conv.groups > 1
            x = conv2d(x, conv.weight, stride: IntOrPair(strided ? 2 : 1), padding: IntOrPair(strided ? 1 : 0),
                       groups: conv.groups) + conv.bias
            if !(conv.groups > 1) { x = Self.relu(x) }
        }
        let (batch, time, freq, channels) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        x = x.transposed(0, 1, 3, 2).reshaped([batch, time, channels * freq])
        x = matmul(x, subsamplingOut.weight.T) + subsamplingOut.bias

        let position = Self.relativePositions(time).asType(Self.dtype)
        for layer in layers { x = Self.block(layer, x, position: position) }
        let projected = (matmul(x[0], projector.weight.T) + projector.bias).asType(.float32)
        eval(projected)
        return projected
    }

    private static func relu(_ x: MLXArray) -> MLXArray { MLX.maximum(x, MLXArray(Float(0)).asType(x.dtype)) }
    private static func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }

    private static func norm(_ x: MLXArray, _ n: Norm) -> MLXArray {
        layerNorm(x, weight: n.weight, bias: n.bias, eps: 1e-5)
    }

    private static func block(_ l: Layer, _ input: MLXArray, position: MLXArray) -> MLXArray {
        var x = input + Float(0.5) * matmul(silu(matmul(norm(input, l.normFF1), l.ff1In.T)), l.ff1Out.T)
        x = x + attention(l, norm(x, l.normAttention), position: position)
        x = x + convolution(l, norm(x, l.normConv))
        x = x + Float(0.5) * matmul(silu(matmul(norm(x, l.normFF2), l.ff2In.T)), l.ff2Out.T)
        return norm(x, l.normOut)
    }

    /// Relative-position self-attention (Transformer-XL style, as in NeMo).
    private static func attention(_ l: Layer, _ x: MLXArray, position: MLXArray) -> MLXArray {
        let t = x.dim(1), positions = position.dim(1)
        let q = matmul(x, l.q.T).reshaped([1, t, heads, headDim])
        let k = matmul(x, l.k.T).reshaped([1, t, heads, headDim]).transposed(0, 2, 1, 3)
        let v = matmul(x, l.v.T).reshaped([1, t, heads, headDim]).transposed(0, 2, 1, 3)
        let p = matmul(position, l.position.T).reshaped([1, positions, heads, headDim]).transposed(0, 2, 1, 3)
        let qU = (q + l.biasU).transposed(0, 2, 1, 3)
        let qV = (q + l.biasV).transposed(0, 2, 1, 3)
        let scale = 1 / Float(headDim).squareRoot()
        // Shift the [T, 2T-1] position scores so column j is the key offset.
        var scores = matmul(qV, p.swappedAxes(-2, -1))
        scores = MLX.padded(scores, widths: [.init(0), .init(0), .init(0), .init((1, 0))])
            .reshaped([1, heads, positions + 1, t])[0..., 0..., 1..., 0...]
            .reshaped([1, heads, t, positions])[0..., 0..., 0..., ..<t] * scale
        let attended = scaledDotProductAttention(queries: qU, keys: k, values: v, scale: scale, mask: scores)
        return matmul(attended.transposed(0, 2, 1, 3).reshaped([1, t, heads * headDim]), l.out.T)
    }

    /// Pointwise conv, GLU, depthwise conv (as shifted multiply-adds, batch
    /// norm folded in), SiLU, pointwise conv.
    private static func convolution(_ l: Layer, _ x: MLXArray) -> MLXArray {
        let halves = matmul(x, l.convIn.T).split(parts: 2, axis: 2)
        let gated = halves[0] * sigmoid(halves[1])
        let k = l.taps.dim(0), pad = (k - 1) / 2, t = gated.dim(1)
        let padded = MLX.padded(gated, widths: [.init(0), .init((pad, pad)), .init(0)])
        var y = l.tapBias
        for i in 0 ..< k { y = y + padded[0..., i ..< i + t, 0...] * l.taps[i] }
        return matmul(silu(y), l.convOut.T)
    }

    /// Sinusoidal embeddings for offsets t-1 … -(t-1), [1, 2t-1, 1024].
    private static func relativePositions(_ t: Int) -> MLXArray {
        let offsets = MLXArray(Array(stride(from: Float(t - 1), through: Float(-(t - 1)), by: -1))).expandedDimensions(axis: 1)
        let frequencies = MLX.exp(MLXArray(Array(stride(from: Float(0), to: 1024, by: 2))) * -(Float(log(10_000.0)) / 1024))
        let angles = offsets * frequencies.expandedDimensions(axis: 0)
        return MLX.stacked([MLX.sin(angles), MLX.cos(angles)], axis: 2).reshaped([1, 2 * t - 1, 1024])
    }
}

// MARK: - Decoder

/// Greedy TDT decoding on the CPU. The prediction network (2-layer LSTM)
/// runs only when a token is emitted; the joint head runs once per step.
/// Weights are fp16 (bandwidth-bound matvecs), arithmetic fp32.
nonisolated private final class Decoder {
    static let threads = 4
    let encoderProjector: (weight: MLXArray, bias: MLXArray)
    private let hidden: Int, joint: Int
    private let vocabulary: [String], durations: [Int], maxSymbols: Int, blank: Int
    private let embedding: [Float]
    /// Per LSTM layer: [Wih | Whh], [4H, in + H], fp16; summed biases.
    private let lstm: [(weights: [Float16], inputs: Int, bias: [Float])]
    private let projector: [Float16], projectorBias: [Float]
    /// Joint head rows kept: ASCII tokens and blank, then the durations.
    private let head: [Float16], headBias: [Float], headTokens: [Int], headRows: Int
    private let special: Set<Int>

    init(take: (String) throws -> MLXArray, config: Config) throws {
        func floats(_ name: String) throws -> [Float] { try take(name).asType(.float32).asArray(Float.self) }
        vocabulary = config.vocabulary
        durations = config.durations
        maxSymbols = config.maxSymbols
        blank = vocabulary.count
        let projectorWeight = try take("encoder_projector.weight").asType(Encoder.dtype)
        let projectorBias16 = try take("encoder_projector.bias").asType(Encoder.dtype)
        eval(projectorWeight, projectorBias16)
        encoderProjector = (projectorWeight, projectorBias16)
        joint = projectorWeight.dim(0)

        embedding = try floats("decoder.embedding.weight")
        var layers: [([Float16], Int, [Float])] = []
        var hiddenSize = 0
        for i in 0 ..< 2 {
            let ih = try take("decoder.lstm.weight_ih_l\(i)").asType(.float32), hh = try take("decoder.lstm.weight_hh_l\(i)").asType(.float32)
            hiddenSize = hh.dim(1)
            let fused = MLX.concatenated([ih, hh], axis: 1).asType(.float16)
            let bias = try floats("decoder.lstm.bias_ih_l\(i)")
            let biasHH = try floats("decoder.lstm.bias_hh_l\(i)")
            layers.append((fused.asArray(Float16.self), ih.dim(1), zip(bias, biasHH).map(+)))
        }
        hidden = hiddenSize
        lstm = layers.map { (weights: $0.0, inputs: $0.1, bias: $0.2) }
        projector = try take("decoder.decoder_projector.weight").asType(.float16).asArray(Float16.self)
        projectorBias = try floats("decoder.decoder_projector.bias")

        let headWeight = try take("joint.head.weight").asType(.float32)
        let headBiasAll = try floats("joint.head.bias")
        let classes = headWeight.dim(0)
        guard classes == blank + 1 + durations.count, embedding.count == (blank + 1) * hidden,
              headWeight.dim(1) == joint, projector.count == joint * hidden else {
            throw DictateBarkModel.LoadError.unexpectedCheckpoint("decoder shapes")
        }
        // Bark transcribes English; other scripts' tokens are never wanted.
        let pieces = config.vocabulary, blankID = blank
        let kept = (0 ..< blankID).filter { pieces[$0].unicodeScalars.allSatisfy { $0.isASCII || $0 == "▁" } } + [blankID]
        let rows = kept + Array(blank + 1 ..< classes)
        head = headWeight.take(MLXArray(rows.map { Int32($0) }), axis: 0).asType(.float16).asArray(Float16.self)
        headBias = rows.map { headBiasAll[$0] }
        headTokens = kept
        headRows = rows.count
        special = Set((0 ..< blankID).filter {
            let piece = pieces[$0]
            return (piece.hasPrefix("<|") && piece.hasSuffix("|>")) || piece == "<unk>" || piece == "<pad>"
        })
    }

    /// y += W x for fp16 row-major W [rows, cols] (cols % 16 == 0), split
    /// across threads: these matvecs are memory-bound.
    private static func matvec(_ w: UnsafePointer<Float16>, rows: Int, cols: Int, _ x: UnsafePointer<Float>, _ y: UnsafeMutablePointer<Float>) {
        let chunk = (rows + threads - 1) / threads
        // Each worker reads shared inputs and writes its own rows of y.
        nonisolated(unsafe) let w = w, x = x, y = y
        DispatchQueue.concurrentPerform(iterations: threads) { part in
            let input = UnsafeRawPointer(x)
            for r in part * chunk ..< min(rows, (part + 1) * chunk) {
                let row = UnsafeRawPointer(w + r * cols)
                var a0 = SIMD8<Float>(), a1 = SIMD8<Float>()
                var k = 0
                while k < cols {
                    a0 = simd_muladd(simd_float(row.loadUnaligned(fromByteOffset: k * 2, as: SIMD8<Float16>.self)),
                                     input.loadUnaligned(fromByteOffset: k * 4, as: SIMD8<Float>.self), a0)
                    a1 = simd_muladd(simd_float(row.loadUnaligned(fromByteOffset: (k + 8) * 2, as: SIMD8<Float16>.self)),
                                     input.loadUnaligned(fromByteOffset: (k + 8) * 4, as: SIMD8<Float>.self), a1)
                    k += 16
                }
                y[r] += simd_reduce_add(a0 + a1)
            }
        }
    }

    private struct State {
        var h: [[Float]], c: [[Float]]
        init(layers: Int, size: Int) {
            h = Array(repeating: Array(repeating: 0, count: size), count: layers)
            c = h
        }
    }

    /// One prediction-network step from `state` with `token`: the new state
    /// and the joint's prediction projection.
    private func predict(_ token: Int, from state: State) -> (State, [Float]) {
        var next = state
        var input = token == blank ? [Float](repeating: 0, count: hidden) : Array(embedding[token * hidden ..< (token + 1) * hidden])
        var gates = [Float](repeating: 0, count: 4 * hidden), scratch = [Float](repeating: 0, count: 4 * hidden)
        let h = hidden
        for (i, layer) in lstm.enumerated() {
            let xh = input + state.h[i]
            gates = layer.bias
            layer.weights.withUnsafeBufferPointer { w in xh.withUnsafeBufferPointer { x in gates.withUnsafeMutableBufferPointer { g in
                Self.matvec(w.baseAddress!, rows: 4 * h, cols: layer.inputs + h, x.baseAddress!, g.baseAddress!)
            } } }
            // Gates i, f, g, o: sigmoid on i, f, o; tanh on g.
            var count = Int32(4 * h), n = Int32(h)
            var minusOne: Float = -1, one: Float = 1
            gates.withUnsafeMutableBufferPointer { g in scratch.withUnsafeMutableBufferPointer { s in
                let g = g.baseAddress!, s = s.baseAddress!
                vDSP_vsmul(g, 1, &minusOne, s, 1, vDSP_Length(4 * h))
                vvexpf(s, s, &count)
                for gate in [0, 1, 3] {
                    vDSP_vsadd(s + gate * h, 1, &one, s + gate * h, 1, vDSP_Length(h))
                    vvrecf(g + gate * h, s + gate * h, &n)
                }
                vvtanhf(g + 2 * h, g + 2 * h, &n)
                next.c[i].withUnsafeMutableBufferPointer { c in next.h[i].withUnsafeMutableBufferPointer { hOut in
                    // c' = f * c + i * g, h' = o * tanh(c')
                    vDSP_vmul(g + h, 1, c.baseAddress!, 1, c.baseAddress!, 1, vDSP_Length(h))
                    vDSP_vma(g, 1, g + 2 * h, 1, c.baseAddress!, 1, c.baseAddress!, 1, vDSP_Length(h))
                    vvtanhf(s, c.baseAddress!, &n)
                    vDSP_vmul(g + 3 * h, 1, s, 1, hOut.baseAddress!, 1, vDSP_Length(h))
                } }
            } }
            input = next.h[i]
        }
        var prediction = projectorBias
        projector.withUnsafeBufferPointer { w in input.withUnsafeBufferPointer { x in prediction.withUnsafeMutableBufferPointer { y in
            Self.matvec(w.baseAddress!, rows: joint, cols: h, x.baseAddress!, y.baseAddress!)
        } } }
        return (next, prediction)
    }

    func decode(_ encoded: UnsafePointer<Float>, frames: Int) -> String {
        // The committed state, and the prediction made from it for the last token.
        var committed = State(layers: lstm.count, size: hidden)
        var (pending, prediction) = predict(blank, from: committed)
        var tokens: [Int] = [], t = 0, symbols = 0
        var activation = [Float](repeating: 0, count: joint), logits = [Float](repeating: 0, count: headRows)
        let tokenRows = headTokens.count
        var zero: Float = 0
        while t < frames {
            activation.withUnsafeMutableBufferPointer { a in
                vDSP_vadd(encoded + t * joint, 1, prediction, 1, a.baseAddress!, 1, vDSP_Length(joint))
                vDSP_vthres(a.baseAddress!, 1, &zero, a.baseAddress!, 1, vDSP_Length(joint))
            }
            logits = headBias
            head.withUnsafeBufferPointer { w in activation.withUnsafeBufferPointer { x in logits.withUnsafeMutableBufferPointer { y in
                Self.matvec(w.baseAddress!, rows: headRows, cols: joint, x.baseAddress!, y.baseAddress!)
            } } }
            var best: Float = 0, bestRow: vDSP_Length = 0, bestDuration: Float = 0, durationRow: vDSP_Length = 0
            logits.withUnsafeBufferPointer { l in
                vDSP_maxvi(l.baseAddress!, 1, &best, &bestRow, vDSP_Length(tokenRows))
                vDSP_maxvi(l.baseAddress! + tokenRows, 1, &bestDuration, &durationRow, vDSP_Length(headRows - tokenRows))
            }
            let token = headTokens[Int(bestRow)], duration = durations[Int(durationRow)]
            if token != blank {
                committed = pending
                tokens.append(token)
                (pending, prediction) = predict(token, from: committed)
            }
            t += duration
            symbols += 1
            if duration != 0 {
                symbols = 0
            } else if symbols >= maxSymbols {
                t += 1
                symbols = 0
            }
        }
        return tokens.filter { !special.contains($0) }
            .map { vocabulary[$0].replacingOccurrences(of: "▁", with: " ") }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
