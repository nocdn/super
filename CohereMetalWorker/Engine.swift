import Darwin
import Foundation
import Metal

/// What the worker needs from either engine.
protocol SpeechEngine {
    var model: Model { get }
    var device: MTLDevice { get }
    var precision: String { get }
    func transcribe(_ audio: [Float], mode: Engine.Mode) throws -> (text: String, timing: Engine.Timing)
    func warmPulse() throws
}

/// Cohere Transcribe 2 on the GPU from the full-precision export: audio in, text out. Not thread-safe; one transcription at
/// a time.
public final class Engine: SpeechEngine {
    public enum Mode: String { case verbatim, clean }

    public struct Timing {
        public var mel: Double = 0, encoder: Double = 0, decoder: Double = 0, cpuEncode: Double = 0, tokens = 0, steps = 0, capped = 0
        public var total: Double { mel + encoder + decoder }
        public init() {}
    }

    let gpu: GPU
    public let model: Model
    public var device: MTLDevice { gpu.device }
    /// Selected encoder compute precision after the startup micro-probe (`"w8a8"` on M5+, `"w8a16"` if faster on Apple8/9).
    public private(set) var precision: String = "w8a8"
    private var useW8A8: Bool = true
    /// Measured only on GPUs with neural accelerators, so the others keep to pulses.
    private let clocks: ClockHold?
    private let detok: Detokenizer
    private let cfg: Model.Config

    // sizes
    static let maxClipSeconds = 35.0
    static let maxRows = 8
    private static let decodeBatchSteps = 6
    private let maxFrames: Int, maxT1: Int, maxT2: Int, maxT3: Int, maxLen: Int
    private let activeVocab: Int

    // encoder buffers
    private let audioBuf, melWinBuf, melBuf, melStats, sub0, sub1, sub1p, sub2, sub2p: MTLBuffer
    private let x, xn, h, qkv, ah, g, g2, actQ8, actScale: MTLBuffer
    private let encCos, encSin, decCos, decSin: MTLBuffer

    // cross-KV buffers (batched across all decoder layers, stored INT8 head-contiguous)
    private let crossKVRaw, crossKq, crossVq, crossSc, knAll: MTLBuffer

    // decoder buffers
    private let xd, dqkv, dah, dq, dh, cacheK, cacheV, tokens, state: MTLBuffer
    private let partVal, partIdx, vocabMapBuf: MTLBuffer

    // quantized weights
    private var encPacked: MTLBuffer!
    private var decPacked: MTLBuffer!
    private var encRefs: [String: (q: Int, s: Int)] = [:]
    private var crossKVMat: (q: Int, s: Int)!

    private struct Q4Mat {
        let q: Int, s: Int
        let pipe1: MTLComputePipelineState
        let pipeRows: MTLComputePipelineState
        let rowsPerSimdgroup: Int
    }

    private struct DecLayer {
        let qkv, selfO, crossQ, crossO, gateUp, down: Q4Mat
        let inputNorm, crossNorm, mlpNorm: Int
        let qNorm, kNorm, crossQNorm: Int
        let cache: Int
    }

    private var decLayers: [DecLayer] = []
    private var headMat: Q4Mat!
    private var embedOff = 0, finalNormOff = 0

    // cached pipelines (resolved once at init)
    private var pMelFft, pMelStats, pSubConv0, pSubDw: MTLComputePipelineState!
    private var pRmsQ8, pRmsF16, pQuantF, pQuantD, pDwQ8, pDwF16, pQkRope, pAttnDev, pCrossNormQ8: MTLComputePipelineState!
    private var pDecEmbed, pDecPrep, pDecSelfAttn, pDecSelfAttnOne: MTLComputePipelineState!
    private var pDecCrossI8_16, pDecCrossI8_32, pDecNextPart: MTLComputePipelineState!

    public init(folder: URL, kernels: URL) throws {
        gpu = try GPU(kernels: kernels)
        clocks = gpu.device.supportsFamily(.apple10) ? try ClockHold(gpu) : nil
        model = try Model(device: gpu.device, folder: folder)
        cfg = model.config
        detok = try Detokenizer(folder: folder)

        guard cfg.decoder.dim == 1024 else { throw EngineError.badModel("dec_next expects a decoder width of 1024") }
        guard cfg.prompts.values.allSatisfy({ $0.count <= Engine.maxRows }) else {
            throw EngineError.badModel("prompt longer than \(Engine.maxRows)")
        }

        maxFrames = Int(Engine.maxClipSeconds * 16000) / cfg.mel.hop + 1
        maxT1 = (maxFrames - 1) / 2 + 1
        maxT2 = (maxT1 - 1) / 2 + 1
        maxT3 = (maxT2 - 1) / 2 + 1
        maxLen = cfg.max_length
        let D = cfg.encoder.dim, F = cfg.encoder.ffn, DD = cfg.decoder.dim, L = cfg.decoder.layers
        let device = gpu.device
        func b(_ n: Int) throws -> MTLBuffer {
            guard let buffer = device.makeBuffer(length: max(n, 16), options: .storageModeShared) else {
                throw EngineError.allocation
            }
            return buffer
        }

        audioBuf = try b(Int(Engine.maxClipSeconds * 16000 + 16000) * 4)
        let win = model.floats("mel.window")
        guard let melWinBuf = device.makeBuffer(bytes: win, length: win.count * 4) else { throw EngineError.allocation }
        self.melWinBuf = melWinBuf
        melBuf = try b(maxFrames * 128 * 4)
        melStats = try b(128 * 8)
        sub0 = try b(maxT1 * 64 * 256 * 2)
        sub1 = try b(maxT2 * 32 * 256 * 2)
        sub1p = try b(maxT2 * 32 * 256 * 2)
        sub2 = try b(maxT3 * 16 * 256 * 2)
        sub2p = try b(maxT3 * 16 * 256 * 2)
        x = try b(maxT3 * D * 4)
        xn = try b(maxT3 * D * 2)
        h = try b(maxT3 * F * 2)
        qkv = try b((maxT3 + 32) * 3 * D * 2)
        ah = try b(maxT3 * D * 2)
        g = try b(maxT3 * D * 2)
        g2 = try b(maxT3 * D * 2)
        actQ8 = try b(maxT3 * max(D, F))
        actScale = try b(maxT3 * 4)

        crossKVRaw = try b(maxT3 * L * 2 * DD * 2)
        crossKq = try b(L * 8 * maxT3 * 128)
        crossVq = try b(L * 8 * maxT3 * 128)
        crossSc = try b(L * 8 * maxT3 * 4)
        knAll = try b(L * 128 * 4)
        for i in 0..<L {
            memcpy(knAll.contents().advanced(by: i * 128 * 4),
                   model.buffer.contents().advanced(by: model.offset("dec.\(i).cross.kn")), 128 * 4)
        }

        let R = Engine.maxRows
        xd = try b(R * DD * 4)
        dqkv = try b(R * (cfg.decoder.heads + 2 * cfg.decoder.kv_heads) * cfg.decoder.head_dim * 2)
        dah = try b(R * DD * 2)
        dq = try b(R * DD * 2)
        dh = try b(R * cfg.decoder.ffn * 2)
        cacheK = try b(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        cacheV = try b(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        tokens = try b(maxLen * 4)
        state = try b(32)
        partVal = try b(4096 * 4)
        partIdx = try b(4096 * 4)

        // Order head rows so Latin/ASCII + special pieces sit in [0..<activeVocab] in strictly ascending original ID order.
        let vocabOrder = try Self.buildVocabMap(folder: folder)
        activeVocab = vocabOrder.activeCount
        guard let vmb = device.makeBuffer(bytes: vocabOrder.ids, length: vocabOrder.ids.count * 4) else {
            throw EngineError.allocation
        }
        vocabMapBuf = vmb

        func ropeTables(_ positions: Int, _ headDim: Int, _ theta: Double) throws -> (MTLBuffer, MTLBuffer) {
            let (c, s) = Self.ropeTables(positions: positions, headDim: headDim, theta: theta)
            guard let cos = device.makeBuffer(bytes: c, length: c.count * 4),
                  let sin = device.makeBuffer(bytes: s, length: s.count * 4) else { throw EngineError.allocation }
            return (cos, sin)
        }
        (encCos, encSin) = try ropeTables(maxT3 + 8, D / cfg.encoder.heads, cfg.encoder.rope_theta)
        (decCos, decSin) = try ropeTables(maxLen + 8, cfg.decoder.head_dim, cfg.decoder.rope_theta)

        try quantizeAllWeights()
        try selectEncoderPrecision()
        try warmPipelines()
        gpu.persistBinaryArchive()
    }

    static func ropeTables(positions: Int, headDim: Int, theta: Double) -> (cos: [Float], sin: [Float]) {
        let half = headDim / 2
        var c = [Float](repeating: 0, count: positions * half), s = c
        for p in 0..<positions {
            for i in 0..<half {
                let inv = 1.0 / pow(theta, Double(2 * i) / Double(headDim))
                let a = Double(p) * Double(Float(inv))  // torch computes inv_freq in fp32
                c[p * half + i] = Float(cos(Double(Float(a))))
                s[p * half + i] = Float(sin(Double(Float(a))))
            }
        }
        return (c, s)
    }

    private struct VocabFile: Decodable { let pieces: [String]; let special: [Int] }

    private static func buildVocabMap(folder: URL) throws -> (ids: [Int32], activeCount: Int) {
        let data = try Data(contentsOf: folder.appendingPathComponent("vocab.json"))
        let vf = try JSONDecoder().decode(VocabFile.self, from: data)
        let special = Set(vf.special)
        var latin: [Int32] = []
        var rest: [Int32] = []
        latin.reserveCapacity(vf.pieces.count)
        for (i, tok) in vf.pieces.enumerated() {
            if special.contains(i) || (tok.hasPrefix("<|") && tok.hasSuffix("|>")) {
                latin.append(Int32(i))
                continue
            }
            let clean = tok.replacingOccurrences(of: "\u{2581}", with: "")
            let isLatin = clean.unicodeScalars.allSatisfy { sc in
                let v = sc.value
                return v < 0x0250 || (v >= 0x2000 && v <= 0x206F) || v == 0x20AC || v == 0x00A3 || v == 0x00A5
                    || (v >= 0x1E00 && v <= 0x1EFF)
            }
            if isLatin { latin.append(Int32(i)) } else { rest.append(Int32(i)) }
        }
        return (latin + rest, latin.count)
    }

    private enum Epi: Int32 { case store = 0, swiglu = 1, glu = 2, silu = 3, residual = 4, float = 5 }

    /// Quantizes encoder weights to symmetric per-row INT8 (block-32 interleaved for SwiGLU/GLU + batched cross-KV)
    /// and decoder weights to Q4 group-32 (interleaved paired gate-up + Latin-first head), then releases the quantized
    /// FP16 pages of `weights.bin` from resident memory via `MADV_DONTNEED`.
    private func quantizeAllWeights() throws {
        let c = cfg.encoder, dc = cfg.decoder, L = dc.layers
        var encJobs: [(name: String, paired: Bool)] = []
        for i in 0..<c.layers {
            let o = "enc.\(i)."
            encJobs += [
                (o + "ff1.gu.w", true), (o + "ff1.down.w", false),
                (o + "attn.qkv.w", false), (o + "attn.o.w", false),
                (o + "conv.pw1.w", true), (o + "conv.pw2.w", false),
                (o + "ff2.gu.w", true), (o + "ff2.down.w", false),
            ]
        }

        var encSize = 0
        for job in encJobs {
            let sh = model.entries[job.name]!.shape
            let qOff = encSize
            let sOff = ((qOff + sh[0] * sh[1] + 255) / 256) * 256
            encSize = ((sOff + sh[0] * 4 + 255) / 256) * 256
            encRefs[job.name] = (qOff, sOff)
        }
        let ckvRows = L * 2 * dc.dim, ckvK = c.dim
        let ckvQ = encSize
        let ckvS = ((ckvQ + ckvRows * ckvK + 255) / 256) * 256
        encSize = ((ckvS + ckvRows * 4 + 255) / 256) * 256
        crossKVMat = (ckvQ, ckvS)
        guard let encBuf = gpu.device.makeBuffer(length: encSize, options: .storageModeShared) else {
            throw EngineError.allocation
        }
        encPacked = encBuf

        // Decoder Q4 group-32 layout
        var decSize = 0
        var decAt: [String: (q: Int, s: Int, rows: Int, K: Int, mode: Int32, nHalf: Int)] = [:]
        func reg(_ key: String, rows: Int, K: Int, mode: Int32, nHalf: Int) {
            let q = decSize
            let s = ((q + rows * K / 2 + 255) / 256) * 256
            decSize = ((s + rows * (K / 32) * 4 + 255) / 256) * 256
            decAt[key] = (q, s, rows, K, mode, nHalf)
        }
        reg("dec.embed", rows: dc.vocab, K: dc.dim, mode: 2, nHalf: dc.vocab)
        for i in 0..<L {
            let o = "dec.\(i)."
            let qkvR = model.entries[o + "self.qkv.w"]!.shape[0]
            reg(o + "self.qkv.w", rows: qkvR, K: dc.dim, mode: 0, nHalf: qkvR)
            reg(o + "self.o.w", rows: dc.dim, K: dc.dim, mode: 0, nHalf: dc.dim)
            reg(o + "cross.q.w", rows: dc.dim, K: dc.dim, mode: 0, nHalf: dc.dim)
            reg(o + "cross.o.w", rows: dc.dim, K: dc.dim, mode: 0, nHalf: dc.dim)
            reg(o + "mlp.gu.w", rows: 2 * dc.ffn, K: dc.dim, mode: 1, nHalf: dc.ffn)
            reg(o + "mlp.down.w", rows: dc.dim, K: dc.ffn, mode: 0, nHalf: dc.dim)
        }
        guard let decBuf = gpu.device.makeBuffer(length: decSize, options: .storageModeShared),
              let cb = gpu.queue.makeCommandBuffer(),
              let e = cb.makeComputeCommandEncoder() else { throw EngineError.allocation }
        decPacked = decBuf

        let pI8 = try gpu.pipeline("quantize_rows_i8")
        let pPairI8 = try gpu.pipeline("quantize_paired_i8")
        for job in encJobs {
            let sh = model.entries[job.name]!.shape
            let (qOff, sOff) = encRefs[job.name]!
            e.setBuffer(model.buffer, offset: model.offset(job.name), index: 0)
            e.setBuffer(encBuf, offset: qOff, index: 1)
            e.setBuffer(encBuf, offset: sOff, index: 2)
            if job.paired {
                var nk = SIMD2<Int32>(Int32(sh[0] / 2), Int32(sh[1]))
                e.setComputePipelineState(pPairI8)
                e.setBytes(&nk, length: 8, index: 3)
            } else {
                var k32 = Int32(sh[1])
                e.setComputePipelineState(pI8)
                e.setBytes(&k32, length: 4, index: 3)
            }
            e.dispatchThreadgroups(MTLSize(width: sh[0], height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        e.setComputePipelineState(pI8)
        for i in 0..<L {
            let perL = 2 * dc.dim
            var k32 = Int32(ckvK)
            e.setBuffer(model.buffer, offset: model.offset("dec.\(i).cross.kv.w"), index: 0)
            e.setBuffer(encBuf, offset: ckvQ + i * perL * ckvK, index: 1)
            e.setBuffer(encBuf, offset: ckvS + i * perL * 4, index: 2)
            e.setBytes(&k32, length: 4, index: 3)
            e.dispatchThreadgroups(MTLSize(width: perL, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }

        let pQ4 = try gpu.pipeline("quantize_q4_g32")
        e.setComputePipelineState(pQ4)
        for (name, info) in decAt {
            e.setBuffer(model.buffer, offset: model.offset(name), index: 0)
            e.setBuffer(decBuf, offset: info.q, index: 1)
            e.setBuffer(decBuf, offset: info.s, index: 2)
            e.setBuffer(vocabMapBuf, offset: 0, index: 3)
            var par = SIMD3<Int32>(Int32(info.nHalf), Int32(info.K), info.mode)
            e.setBytes(&par, length: 16, index: 4)
            e.dispatchThreads(MTLSize(width: info.K / 32, height: info.rows, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
        e.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { throw err }

        // Release strictly-interior FP16 pages of quantized encoder & decoder weights (keeping norms/biases/embed hot).
        let pageSize = Int(getpagesize())
        let base = model.buffer.contents()
        var quantizedNames = encJobs.map(\.name)
        for i in 0..<L {
            let o = "dec.\(i)."
            quantizedNames += [o + "cross.kv.w", o + "self.qkv.w", o + "self.o.w",
                               o + "cross.q.w", o + "cross.o.w", o + "mlp.gu.w", o + "mlp.down.w"]
        }
        for name in quantizedNames {
            guard let entry = model.entries[name] else { continue }
            let byteCount = entry.shape.reduce(1, *) * 2
            let start = ((entry.offset + pageSize - 1) / pageSize) * pageSize
            let end = ((entry.offset + byteCount) / pageSize) * pageSize
            if end > start {
                madvise(base.advanced(by: start), end - start, MADV_DONTNEED)
            }
        }

        func makeMat(_ name: String, epi: Epi, norm: Bool, rows: Int = 1, isHead: Bool = false) throws -> Q4Mat {
            let info = decAt[name]!
            let k1 = isHead ? "dec_q4_hd_r\(rows)" : "dec_q4_r\(rows)"
            let p1 = try gpu.pipeline(k1, ints: [0: epi.rawValue], bools: [2: true, 4: norm])
            let pr = try gpu.pipeline("dec_gemv_q4_rows", ints: [0: epi.rawValue], bools: [2: true, 4: norm])
            return Q4Mat(q: info.q, s: info.s, pipe1: p1, pipeRows: pr, rowsPerSimdgroup: rows)
        }
        headMat = try makeMat("dec.embed", epi: .float, norm: true, rows: 2, isHead: true)
        embedOff = model.offset("dec.embed")
        finalNormOff = model.offset("dec.norm")
        let cacheStride = dc.kv_heads * maxLen * dc.head_dim * 2
        decLayers = try (0..<L).map { i in
            let o = "dec.\(i)."
            return DecLayer(
                qkv: try makeMat(o + "self.qkv.w", epi: .store, norm: true),
                selfO: try makeMat(o + "self.o.w", epi: .residual, norm: false),
                crossQ: try makeMat(o + "cross.q.w", epi: .store, norm: true),
                crossO: try makeMat(o + "cross.o.w", epi: .residual, norm: false),
                gateUp: try makeMat(o + "mlp.gu.w", epi: .swiglu, norm: true),
                down: try makeMat(o + "mlp.down.w", epi: .residual, norm: false),
                inputNorm: model.offset(o + "input_layernorm"),
                crossNorm: model.offset(o + "post_attention_layernorm"),
                mlpNorm: model.offset(o + "final_layernorm"),
                qNorm: model.offset(o + "self.qn"),
                kNorm: model.offset(o + "self.kn"),
                crossQNorm: model.offset(o + "cross.qn"),
                cache: i * cacheStride
            )
        }
    }

    /// 1 ms startup probe comparing W8A8 (native INT8xINT8 on M5+) vs W8A16 (FP16xINT8, often faster on Apple8/9 M2/M3/M4)
    /// on the exact same quantized INT8 encoder weights.
    private func selectEncoderPrecision() throws {
        if ProcessInfo.processInfo.environment["COHERE_FORCE_W8A16"] == "1" {
            useW8A8 = false
            precision = "w8a16"
            return
        }
        // GPUs with neural accelerators always run INT8xINT8 fastest. Timing it picked the slow mode whenever another app kept
        // the GPU busy at launch.
        if gpu.device.supportsFamily(.apple10) { return }
        let D = cfg.encoder.dim, M = 160, N = 3 * D, K = D
        guard let ref = encRefs["enc.0.attn.qkv.w"] else { return }
        let p8 = try gpu.pipeline("w8a8_tge_64x64_4", ints: [0: Epi.store.rawValue], bools: [1: false])
        let p16 = try gpu.pipeline("w8a16_tge_64x64_4", ints: [0: Epi.store.rawValue], bools: [1: false])
        let grid = MTLSize(width: (M + 63) / 64, height: (N + 63) / 64, depth: 1)
        let tg = MTLSize(width: 128, height: 1, depth: 1)
        var par = (Int32(M), Int32(N), Int32(K), Float(1))

        func measure(w8a8: Bool) throws -> Double {
            func once() throws -> Double {
                guard let cb = gpu.queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else {
                    throw EngineError.allocation
                }
                e.setComputePipelineState(w8a8 ? p8 : p16)
                for _ in 0..<4 {
                    if w8a8 {
                        e.setBuffer(actQ8, offset: 0, index: 0)
                        e.setBuffer(encPacked, offset: ref.q, index: 1)
                        e.setBuffer(actScale, offset: 0, index: 2)
                        e.setBuffer(encPacked, offset: ref.s, index: 3)
                        e.setBuffer(model.buffer, offset: 0, index: 4)
                        e.setBuffer(qkv, offset: 0, index: 5)
                        e.setBytes(&par, length: 16, index: 6)
                    } else {
                        e.setBuffer(xn, offset: 0, index: 0)
                        e.setBuffer(encPacked, offset: ref.q, index: 1)
                        e.setBuffer(encPacked, offset: ref.s, index: 2)
                        e.setBuffer(model.buffer, offset: 0, index: 3)
                        e.setBuffer(qkv, offset: 0, index: 4)
                        e.setBytes(&par, length: 16, index: 5)
                    }
                    e.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
                }
                e.endEncoding()
                cb.commit()
                cb.waitUntilCompleted()
                if let err = cb.error { throw err }
                return cb.gpuEndTime - cb.gpuStartTime
            }
            _ = try once()
            var times = [try once(), try once(), try once()]
            times.sort()
            return times[1]
        }

        let t8 = try measure(w8a8: true)
        let t16 = try measure(w8a8: false)
        // Prefer W8A8 when it clears the small dynamic-quantization overhead (~5%).
        useW8A8 = t8 < t16 * 0.95
        precision = useW8A8 ? "w8a8" : "w8a16"
    }

    /// Compiles every pipeline needed by the selected precision up front so the first transcription never stalls.
    private func warmPipelines() throws {
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        pMelFft = try gpu.pipeline("mel_frames_fft")
        pMelStats = try gpu.pipeline("mel_stats")
        pSubConv0 = try gpu.pipeline("sub_conv0_fast")
        pSubDw = try gpu.pipeline("sub_dw")
        pQkRope = try gpu.pipeline("qk_norm_rope\(D / cfg.encoder.heads)")
        pAttnDev = try gpu.pipeline("attn_dev_\(D / cfg.encoder.heads)")
        pCrossNormQ8 = try gpu.pipeline("cross_kv_norm_q8")

        if useW8A8 {
            pRmsQ8 = try gpu.pipeline("rmsnorm_q8_\(D)")
            pQuantF = try gpu.pipeline("quant_q8_\(F)")
            pQuantD = try gpu.pipeline("quant_q8_\(D)")
            pDwQ8 = try gpu.pipeline("dwconv_silu_q8_\(D)")
        } else {
            pRmsF16 = try gpu.pipeline("rmsnorm_f16_\(D)")
            pDwF16 = try gpu.pipeline("dwconv_silu_f16")
        }

        for tn in [32, 64] {
            _ = try gpu.pipeline("gemm_fp16_64x\(tn)_4", ints: [0: Epi.silu.rawValue], bools: [1: true])
            _ = try gpu.pipeline("gemm_fp16_64x\(tn)_4", ints: [0: Epi.float.rawValue], bools: [1: true])
        }
        let pfx = useW8A8 ? "w8a8" : "w8a16"
        for epi in [Epi.swiglu, .glu] {
            for tm in [32, 64] {
                _ = try gpu.pipeline("\(pfx)_p1_\(tm)x64_4", ints: [0: epi.rawValue], bools: [1: true])
            }
        }
        let tiles = ["16x32_2", "16x32_4", "32x64_2", "64x32_2", "64x64_4"]
        for (epi, bias) in [(Epi.residual, true), (Epi.store, false)] {
            for t in tiles {
                _ = try gpu.pipeline("\(pfx)_tge_\(t)", ints: [0: epi.rawValue], bools: [1: bias])
            }
        }

        pDecEmbed = try gpu.pipeline("dec_embed")
        pDecPrep = try gpu.pipeline("dec_prep")
        pDecSelfAttn = try gpu.pipeline("dec_self_attn")
        pDecSelfAttnOne = try gpu.pipeline("dec_self_attn_one")
        pDecCrossI8_16 = try gpu.pipeline("dec_cross_i8_s16")
        pDecCrossI8_32 = try gpu.pipeline("dec_cross_i8_s32")
        pDecNextPart = try gpu.pipeline("dec_next_part")
    }

    // MARK: - public API

    /// Transcribes 16 kHz mono samples in [-1, 1).
    public func transcribe(_ audio: [Float], mode: Mode = .clean) throws -> (text: String, timing: Timing) {
        clocks?.release()
        return try Self.transcribeChunks(audio, config: cfg.mel) { try transcribeChunk($0, mode: mode) }
    }

    static func transcribeChunks(_ audio: [Float], config: Model.Config.Mel,
                                 _ transcribe: ([Float]) throws -> (String, Timing)) throws -> (text: String, timing: Timing) {
        var timing = Timing()
        let limit = Int((config.max_clip_s - config.overlap_s) * 16000)
        let chunks = audio.count <= limit ? [audio[...]] : split(audio, config: config)
        var texts: [String] = []
        for chunk in chunks {
            if chunk.allSatisfy({ $0 == 0 }) { continue }
            let (text, t) = try transcribe(Array(chunk))
            timing.mel += t.mel; timing.encoder += t.encoder; timing.decoder += t.decoder
            timing.tokens += t.tokens; timing.steps += t.steps; timing.cpuEncode += t.cpuEncode; timing.capped += t.capped
            if !text.isEmpty { texts.append(text) }
        }
        return (texts.joined(separator: " "), timing)
    }

    /// Splits long audio at its quietest point near each 35 s boundary, as Cohere's feature extractor does.
    static func split(_ audio: [Float], config c: Model.Config.Mel) -> [ArraySlice<Float>] {
        let chunk = Int((c.max_clip_s * 16000).rounded()), context = Int((c.overlap_s * 16000).rounded())
        let win = c.min_energy_window
        var out: [ArraySlice<Float>] = []
        var idx = 0
        while idx < audio.count {
            if idx + chunk >= audio.count { out.append(audio[idx...]); break }
            let start = max(idx, idx + chunk - context), end = min(idx + chunk, audio.count)
            var split = idx + chunk
            if end > start {
                if end - start <= win {
                    split = (start + end) / 2
                } else {
                    var best = Float.infinity
                    split = start
                    var i = 0
                    while i < end - start - win {
                        var e: Float = 0
                        for j in 0..<win { let v = audio[start + i + j]; e += v * v }
                        e = (e / Float(win)).squareRoot()
                        if e < best { best = e; split = start + i }
                        i += win
                    }
                }
            }
            split = max(idx + 1, min(split, audio.count))
            out.append(audio[idx..<split])
            idx = split
        }
        return out
    }

    /// Lightweight GPU clock pulse: runs the frontend and the first `layers`
    /// Conformer layers on 0.2 s of silence with no decoder work (~2 ms when
    /// warm), keeping Apple silicon GPU clocks boosted while recording without
    /// blocking release-time transcription.
    public func warmPulse() throws {
        try warmPulse(layers: 2)
        clocks?.extend(milliseconds: 300)
    }

    func warmPulse(layers: Int) throws {
        let count = 3_200
        let T = count / cfg.mel.hop
        let T1 = (T - 1) / 2 + 1, T2 = (T1 - 1) / 2 + 1, T3 = (T2 - 1) / 2 + 1
        memset(audioBuf.contents(), 0, count * MemoryLayout<Float>.stride)
        guard let cb = gpu.queue.makeCommandBuffer() else { throw EngineError.allocation }
        let pass = try Pass(cb)
        try encodeEncoder(pass, samples: count, T: T, T1: T1, T2: T2, T3: T3, layerLimit: layers)
        pass.end()
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
    }

    // MARK: - one chunk

    private func transcribeChunk(_ audio: [Float], mode: Mode) throws -> (String, Timing) {
        var timing = Timing()
        let t0 = Date()
        let T = audio.count / cfg.mel.hop
        guard T >= 2 else { return ("", timing) }
        let T1 = (T - 1) / 2 + 1, T2 = (T1 - 1) / 2 + 1, T3 = (T2 - 1) / 2 + 1
        audio.withUnsafeBytes { _ = memcpy(audioBuf.contents(), $0.baseAddress!, $0.count) }
        timing.mel = Date().timeIntervalSince(t0)

        let prompt = cfg.prompts[mode.rawValue]!
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { tok[i] = Int32(id) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = Int32(prompt.count - 1); st[1] = 0; st[2] = Int32(prompt.count); st[3] = Int32(maxLen); st[4] = Int32(cfg.eos)

        let t1 = Date()
        guard let cb = gpu.queue.makeCommandBuffer() else { throw EngineError.allocation }
        let pass = try Pass(cb)
        try encodeEncoder(pass, samples: audio.count, T: T, T1: T1, T2: T2, T3: T3)
        encodeEmbedding(pass, rows: prompt.count)
        pass.end()
        cb.commit()
        timing.cpuEncode = Date().timeIntervalSince(t1)

        // Zero-overshoot pipelined decoder scheduler: keep 2 decoder CBs in flight (batch=6 steps)
        // so the GPU never waits for the CPU and stops within <=11 steps of EOS instead of running 60-100 idle steps.
        let maxSteps = maxLen - prompt.count
        var encodedSteps = 0
        var inflight: [MTLCommandBuffer] = [cb]
        while encodedSteps < maxSteps && st[1] == 0 {
            while inflight.count >= 3 {
                let submitted = inflight.removeFirst()
                submitted.waitUntilCompleted()
                if let error = submitted.error {
                    for pending in inflight { pending.waitUntilCompleted() }
                    throw error
                }
            }
            if st[1] != 0 { break }
            if inflight.count >= 2 && inflight[0] !== cb {
                let submitted = inflight.removeFirst()
                submitted.waitUntilCompleted()
                if let error = submitted.error {
                    for pending in inflight { pending.waitUntilCompleted() }
                    throw error
                }
                if st[1] != 0 { break }
            }
            let n = min(Engine.decodeBatchSteps, maxSteps - encodedSteps)
            guard let cbStep = gpu.queue.makeCommandBuffer() else {
                for submitted in inflight { submitted.waitUntilCompleted() }
                throw EngineError.allocation
            }
            let stepPass = try Pass(cbStep)
            encodeSteps(stepPass, count: n, S: T3, firstRows: encodedSteps == 0 ? prompt.count : 1)
            stepPass.end()
            cbStep.commit()
            inflight.append(cbStep)
            encodedSteps += n
        }
        for c in inflight { c.waitUntilCompleted() }
        if let error = cb.error ?? inflight.compactMap(\.error).first { throw error }
        let end = Date()
        timing.encoder = cb.gpuEndTime - cb.gpuStartTime
        timing.decoder = end.timeIntervalSince(t1) - timing.encoder
        let count = Int(st[0]) + 2
        let ids = (prompt.count..<min(count, maxLen)).map { Int(tok[$0]) }
        timing.tokens = ids.count
        timing.steps = encodedSteps
        timing.capped = ids.last == cfg.eos ? 0 : 1
        return (detok.decode(ids), timing)
    }

    // MARK: - encoder encoding

    private func encTile(M: Int, N: Int, K: Int) -> (Int, Int, Int) {
        if cfg.encoder.dim == 1280 {
            if M <= 64 { return N == 1280 ? (16, 32, 4) : (64, 32, 2) }
            if M <= 180 { return N == 1280 ? (32, 64, 2) : (64, 32, 2) }
            return (N == 3840 || N > 4096) ? (64, 32, 2) : (64, 64, 4)
        } else {
            if M <= 64 { return (16, 32, 4) }
            if M <= 180 { return (N == 768 && K == 768) ? (16, 32, 2) : (32, 64, 2) }
            return N >= 2048 ? (64, 64, 4) : (64, 32, 2)
        }
    }

    private func encodeEncoder(_ pass: Pass, samples: Int, T: Int, T1: Int, T2: Int, T3: Int, layerLimit: Int? = nil) throws {
        let c = cfg.encoder, D = c.dim, F = c.ffn
        // Frontend: FFT mel + mel_stats + fast shared-TG sub_conv0 + sub_dw
        var e = pass.begin("mel")
        e.setComputePipelineState(pMelFft)
        e.setBuffer(audioBuf, offset: 0, index: 0)
        e.setBuffer(melWinBuf, offset: 0, index: 1)
        e.setBuffer(model.buffer, offset: model.offset("mel.filters"), index: 2)
        e.setBuffer(melBuf, offset: 0, index: 3)
        var nt = SIMD2<Int32>(Int32(samples), Int32(T)), pg = SIMD2<Float>(Float(cfg.mel.preemphasis), Float(cfg.mel.log_guard))
        e.setBytes(&nt, length: 8, index: 4)
        e.setBytes(&pg, length: 8, index: 5)
        e.dispatchThreadgroups(MTLSize(width: T, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        e = pass.begin("mel_stats")
        e.setComputePipelineState(pMelStats)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        var tFrames = Int32(T), normEps = Float(cfg.mel.norm_eps)
        e.setBytes(&tFrames, length: 4, index: 2)
        e.setBytes(&normEps, length: 4, index: 3)
        e.dispatchThreadgroups(MTLSize(width: 128, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        e = pass.begin("sub_conv0")
        e.setComputePipelineState(pSubConv0)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(model.buffer, offset: model.offset("sub.conv0.w"), index: 1)
        e.setBuffer(model.buffer, offset: model.offset("sub.conv0.b"), index: 2)
        e.setBuffer(sub0, offset: 0, index: 3)
        var d2 = SIMD2<Int32>(Int32(T), Int32(T1))
        e.setBytes(&d2, length: 8, index: 4)
        e.setBuffer(melStats, offset: 0, index: 5)
        e.dispatchThreadgroups(MTLSize(width: T1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        func dw(_ inp: MTLBuffer, _ outp: MTLBuffer, Ti: Int, To: Int, Fi: Int, w: String, b: String) {
            let e = pass.begin("sub_dw")
            e.setComputePipelineState(pSubDw)
            e.setBuffer(inp, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: model.offset(w), index: 1)
            e.setBuffer(model.buffer, offset: model.offset(b), index: 2)
            e.setBuffer(outp, offset: 0, index: 3)
            var d3 = SIMD3<Int32>(Int32(Ti), Int32(To), Int32(Fi))
            e.setBytes(&d3, length: 16, index: 4)
            e.dispatchThreads(MTLSize(width: 256, height: Fi / 2, depth: To), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        func gemmFP16(_ xb: MTLBuffer, _ wt: String, _ bi: String, _ ob: MTLBuffer, M: Int, N: Int, K: Int, epi: Epi) throws {
            let tn = M > 160 ? 64 : 32
            let e = pass.begin("gemm_fp16")
            e.setComputePipelineState(try gpu.pipeline("gemm_fp16_64x\(tn)_4", ints: [0: epi.rawValue], bools: [1: true]))
            e.setBuffer(xb, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: model.offset(wt), index: 1)
            e.setBuffer(model.buffer, offset: model.offset(bi), index: 2)
            e.setBuffer(ob, offset: 0, index: 3)
            var par = (Int32(M), Int32(N), Int32(K), Float(1))
            e.setBytes(&par, length: 16, index: 4)
            e.dispatchThreadgroups(MTLSize(width: (N + tn - 1) / tn, height: (M + 63) / 64, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }
        dw(sub0, sub1, Ti: T1, To: T2, Fi: 64, w: "sub.dw1.w", b: "sub.dw1.b")
        try gemmFP16(sub1, "sub.pw1.w", "sub.pw1.b", sub1p, M: T2 * 32, N: 256, K: 256, epi: .silu)
        dw(sub1p, sub2, Ti: T2, To: T3, Fi: 32, w: "sub.dw2.w", b: "sub.dw2.b")
        try gemmFP16(sub2, "sub.pw2.w", "sub.pw2.b", sub2p, M: T3 * 16, N: 256, K: 256, epi: .silu)
        try gemmFP16(sub2p, "sub.out.w", "sub.out.b", x, M: T3, N: D, K: 4096, epi: .float)

        let pfx = useW8A8 ? "w8a8" : "w8a16"
        func rms(_ wt: String) {
            let e = pass.begin("enc rmsnorm")
            var eps = Float(c.eps)
            if useW8A8 {
                e.setComputePipelineState(pRmsQ8)
                e.setBuffer(x, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: model.offset(wt), index: 1)
                e.setBuffer(actQ8, offset: 0, index: 2)
                e.setBuffer(actScale, offset: 0, index: 3)
                e.setBytes(&eps, length: 4, index: 4)
            } else {
                e.setComputePipelineState(pRmsF16)
                e.setBuffer(x, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: model.offset(wt), index: 1)
                e.setBuffer(xn, offset: 0, index: 2)
                e.setBytes(&eps, length: 4, index: 3)
            }
            e.dispatchThreadgroups(MTLSize(width: T3, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        func quantAct(_ src: MTLBuffer, isF: Bool) {
            guard useW8A8 else { return }
            let e = pass.begin("quant_q8")
            e.setComputePipelineState(isF ? pQuantF : pQuantD)
            e.setBuffer(src, offset: 0, index: 0)
            e.setBuffer(actQ8, offset: 0, index: 1)
            e.setBuffer(actScale, offset: 0, index: 2)
            e.dispatchThreadgroups(MTLSize(width: T3, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: isF ? (F == 3840 ? 256 : 128) : 64, height: 1, depth: 1))
        }
        func gemmPaired(_ wt: String, _ bi: String, _ ob: MTLBuffer, N: Int, K: Int, epi: Epi) throws {
            let tm = T3 <= 64 ? 32 : 64
            let (qO, sO) = encRefs[wt]!
            let e = pass.begin("gemm \(epi)")
            e.setComputePipelineState(try gpu.pipeline("\(pfx)_p1_\(tm)x64_4", ints: [0: epi.rawValue], bools: [1: true]))
            var par = (Int32(T3), Int32(N), Int32(K), Float(1))
            if useW8A8 {
                e.setBuffer(actQ8, offset: 0, index: 0)
                e.setBuffer(encPacked, offset: qO, index: 1)
                e.setBuffer(actScale, offset: 0, index: 2)
                e.setBuffer(encPacked, offset: sO, index: 3)
                e.setBuffer(model.buffer, offset: model.offset(bi), index: 4)
                e.setBuffer(ob, offset: 0, index: 5)
                e.setBytes(&par, length: 16, index: 6)
            } else {
                e.setBuffer(xn, offset: 0, index: 0)
                e.setBuffer(encPacked, offset: qO, index: 1)
                e.setBuffer(encPacked, offset: sO, index: 2)
                e.setBuffer(model.buffer, offset: model.offset(bi), index: 3)
                e.setBuffer(ob, offset: 0, index: 4)
                e.setBytes(&par, length: 16, index: 5)
            }
            e.dispatchThreadgroups(MTLSize(width: (T3 + tm - 1) / tm, height: (N + 31) / 32, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        }
        func gemmNonPaired(_ srcF16: MTLBuffer, _ qO: Int, _ sO: Int, _ bi: String?, _ ob: MTLBuffer, N: Int, K: Int, epi: Epi, sc: Float = 1) throws {
            let (tm, tn, sgs) = encTile(M: T3, N: N, K: K)
            let e = pass.begin("gemm \(epi)")
            e.setComputePipelineState(try gpu.pipeline("\(pfx)_tge_\(tm)x\(tn)_\(sgs)", ints: [0: epi.rawValue], bools: [1: bi != nil]))
            var par = (Int32(T3), Int32(N), Int32(K), sc)
            if useW8A8 {
                e.setBuffer(actQ8, offset: 0, index: 0)
                e.setBuffer(encPacked, offset: qO, index: 1)
                e.setBuffer(actScale, offset: 0, index: 2)
                e.setBuffer(encPacked, offset: sO, index: 3)
                e.setBuffer(model.buffer, offset: bi.map { model.offset($0) } ?? 0, index: 4)
                e.setBuffer(ob, offset: 0, index: 5)
                e.setBytes(&par, length: 16, index: 6)
            } else {
                e.setBuffer(srcF16, offset: 0, index: 0)
                e.setBuffer(encPacked, offset: qO, index: 1)
                e.setBuffer(encPacked, offset: sO, index: 2)
                e.setBuffer(model.buffer, offset: bi.map { model.offset($0) } ?? 0, index: 3)
                e.setBuffer(ob, offset: 0, index: 4)
                e.setBytes(&par, length: 16, index: 5)
            }
            e.dispatchThreadgroups(MTLSize(width: (T3 + tm - 1) / tm, height: (N + tn - 1) / tn, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1))
        }

        var tBytes = Int32(T3)
        let layerCount = min(layerLimit ?? c.layers, c.layers)
        for i in 0..<layerCount {
            let o = "enc.\(i)."
            // feed-forward 1 (half step)
            rms(o + "norm_feed_forward1")
            try gemmPaired(o + "ff1.gu.w", o + "ff1.gu.b", h, N: F, K: D, epi: .swiglu)
            quantAct(h, isF: true)
            let d1 = encRefs[o + "ff1.down.w"]!
            try gemmNonPaired(h, d1.q, d1.s, o + "ff1.down.b", x, N: D, K: F, epi: .residual, sc: 0.5)
            // self-attention
            rms(o + "norm_self_att")
            let qr = encRefs[o + "attn.qkv.w"]!
            try gemmNonPaired(xn, qr.q, qr.s, nil, qkv, N: 3 * D, K: D, epi: .store)

            e = pass.begin("qk_norm_rope")
            e.setComputePipelineState(pQkRope)
            e.setBuffer(qkv, offset: 0, index: 0)
            e.setBuffer(model.buffer, offset: model.offset(o + "attn.qn"), index: 1)
            e.setBuffer(model.buffer, offset: model.offset(o + "attn.kn"), index: 2)
            e.setBuffer(encCos, offset: 0, index: 3)
            e.setBuffer(encSin, offset: 0, index: 4)
            var nrp = (Int32(3 * D), Int32(c.heads), Int32(c.heads), Int32(0), Int32(D), Int32(0), Int32(1), Float(c.eps))
            e.setBytes(&nrp, length: 32, index: 5)
            e.dispatchThreadgroups(MTLSize(width: T3, height: 2 * c.heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))

            e = pass.begin("attn_dev")
            e.setComputePipelineState(pAttnDev)
            e.setBuffer(qkv, offset: 0, index: 0)
            e.setBuffer(ah, offset: 0, index: 1)
            e.setBytes(&tBytes, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: (T3 + 31) / 32, height: c.heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

            quantAct(ah, isF: false)
            let ao = encRefs[o + "attn.o.w"]!
            try gemmNonPaired(ah, ao.q, ao.s, o + "attn.o.b", x, N: D, K: D, epi: .residual)
            // convolution module
            rms(o + "norm_conv")
            try gemmPaired(o + "conv.pw1.w", o + "conv.pw1.b", g, N: D, K: D, epi: .glu)

            if useW8A8 {
                e = pass.begin("dwconv_silu_q8")
                e.setComputePipelineState(pDwQ8)
                e.setBuffer(g, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: model.offset(o + "conv.dw.w"), index: 1)
                e.setBuffer(model.buffer, offset: model.offset(o + "conv.dw.b"), index: 2)
                e.setBuffer(actQ8, offset: 0, index: 3)
                e.setBuffer(actScale, offset: 0, index: 4)
                e.setBytes(&tBytes, length: 4, index: 5)
                e.dispatchThreadgroups(MTLSize(width: T3, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            } else {
                e = pass.begin("dwconv_silu_f16")
                e.setComputePipelineState(pDwF16)
                e.setBuffer(g, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: model.offset(o + "conv.dw.w"), index: 1)
                e.setBuffer(model.buffer, offset: model.offset(o + "conv.dw.b"), index: 2)
                e.setBuffer(g2, offset: 0, index: 3)
                var convShape = SIMD2<Int32>(tBytes, Int32(D))
                e.setBytes(&convShape, length: 8, index: 4)
                e.dispatchThreads(MTLSize(width: D, height: T3, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }

            let pw2 = encRefs[o + "conv.pw2.w"]!
            try gemmNonPaired(g2, pw2.q, pw2.s, o + "conv.pw2.b", x, N: D, K: D, epi: .residual)
            // feed-forward 2 (half step)
            rms(o + "norm_feed_forward2")
            try gemmPaired(o + "ff2.gu.w", o + "ff2.gu.b", h, N: F, K: D, epi: .swiglu)
            quantAct(h, isF: true)
            let d2r = encRefs[o + "ff2.down.w"]!
            try gemmNonPaired(h, d2r.q, d2r.s, o + "ff2.down.b", x, N: D, K: F, epi: .residual, sc: 0.5)
        }
        if layerLimit != nil { return }

        // Batched cross-KV projection + single-launch norm/transpose/INT8 quantization across all decoder layers.
        rms("enc.out_norm")
        let dc = cfg.decoder, L = dc.layers
        try gemmNonPaired(xn, crossKVMat.q, crossKVMat.s, nil, crossKVRaw, N: L * 2 * dc.dim, K: D, epi: .store)

        var tl = SIMD2<Int32>(Int32(T3), Int32(L)), deps = Float(dc.eps)
        e = pass.begin("cross_kv_norm_q8")
        e.setComputePipelineState(pCrossNormQ8)
        e.setBuffer(crossKVRaw, offset: 0, index: 0)
        e.setBuffer(knAll, offset: 0, index: 1)
        e.setBuffer(crossKq, offset: 0, index: 2)
        e.setBuffer(crossVq, offset: 0, index: 3)
        e.setBuffer(crossSc, offset: 0, index: 4)
        e.setBytes(&tl, length: 8, index: 5)
        e.setBytes(&deps, length: 4, index: 6)
        e.dispatchThreadgroups(MTLSize(width: T3, height: L * 8, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    }

    // MARK: - decoder encoding

    private func encodeEmbedding(_ pass: Pass, rows: Int) {
        var M = Int32(rows)
        let e = pass.begin("dec_embed")
        e.setComputePipelineState(pDecEmbed)
        e.setBuffer(model.buffer, offset: embedOff, index: 0)
        e.setBuffer(tokens, offset: 0, index: 1)
        e.setBuffer(xd, offset: 0, index: 2)
        e.setBuffer(state, offset: 0, index: 3)
        e.setBytes(&M, length: 4, index: 4)
        e.dispatchThreads(MTLSize(width: rows * cfg.decoder.dim, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func encodeSteps(_ pass: Pass, count: Int, S: Int, firstRows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps)
        let selfAttnThreads = MTLSize(width: 512, height: 1, depth: 1) // DA_SG=16
        let crossPipe = S <= 96 ? pDecCrossI8_16! : pDecCrossI8_32!
        let crossThreads = MTLSize(width: S <= 96 ? 512 : 1024, height: 1, depth: 1)

        func gemv(_ label: String, _ m: Q4Mat, xBuf: MTLBuffer, xOff: Int = 0, out: MTLBuffer, N: Int, K: Int, rows: Int, norm: Int = 0) -> Int {
            let e = pass.begin(label)
            var par = (Int32(N), Int32(K), Int32(rows), Float(1), eps)
            if rows == 1 {
                e.setComputePipelineState(m.pipe1)
                e.setBuffer(decPacked, offset: m.q, index: 0)
                e.setBuffer(xBuf, offset: xOff, index: 1)
                e.setBuffer(decPacked, offset: m.s, index: 2)
                e.setBuffer(out, offset: 0, index: 3)
                e.setBuffer(partVal, offset: 0, index: 4)
                e.setBuffer(partIdx, offset: 0, index: 5)
                e.setBytes(&par, length: 20, index: 6)
                e.setBuffer(state, offset: 0, index: 7)
                e.setBuffer(model.buffer, offset: norm, index: 8)
                let perGroup = 8 * m.rowsPerSimdgroup
                let nTG = (N + perGroup - 1) / perGroup
                e.dispatchThreadgroups(MTLSize(width: nTG, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                return nTG
            } else {
                e.setComputePipelineState(m.pipeRows)
                e.setBuffer(decPacked, offset: m.q, index: 0)
                e.setBuffer(xBuf, offset: xOff, index: 1)
                e.setBuffer(decPacked, offset: m.s, index: 2)
                e.setBuffer(out, offset: 0, index: 3)
                e.setBytes(&par, length: 20, index: 4)
                e.setBuffer(state, offset: 0, index: 5)
                e.setBuffer(model.buffer, offset: norm, index: 6)
                let nTG = (N + 7) / 8
                e.dispatchThreadgroups(MTLSize(width: nTG, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                return nTG
            }
        }

        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            var M = Int32(rows)
            let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
            for (li, l) in decLayers.enumerated() {
                _ = gemv("gemv qkv", l.qkv, xBuf: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm)
                var e: MTLComputeCommandEncoder
                if rows == 1 {
                    e = pass.begin("dec_self_attn_one")
                    e.setComputePipelineState(pDecSelfAttnOne)
                } else {
                    e = pass.begin("dec_prep")
                    e.setComputePipelineState(pDecPrep)
                }
                e.setBuffer(dqkv, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: l.qNorm, index: 1)
                e.setBuffer(model.buffer, offset: l.kNorm, index: 2)
                e.setBuffer(decCos, offset: 0, index: 3)
                e.setBuffer(decSin, offset: 0, index: 4)
                e.setBuffer(cacheK, offset: l.cache, index: 5)
                e.setBuffer(cacheV, offset: l.cache, index: 6)
                e.setBuffer(state, offset: 0, index: 7)
                e.setBytes(&eps, length: 4, index: 8)
                if rows == 1 {
                    e.setBuffer(dah, offset: 0, index: 9)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnThreads)
                } else {
                    e.setBytes(&M, length: 4, index: 9)
                    e.dispatchThreadgroups(MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1),
                                           threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                    e = pass.begin("dec_self_attn")
                    e.setComputePipelineState(pDecSelfAttn)
                    e.setBuffer(dqkv, offset: 0, index: 0)
                    e.setBuffer(cacheK, offset: l.cache, index: 1)
                    e.setBuffer(cacheV, offset: l.cache, index: 2)
                    e.setBuffer(dah, offset: 0, index: 3)
                    e.setBuffer(state, offset: 0, index: 4)
                    e.setBytes(&M, length: 4, index: 5)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: selfAttnThreads)
                }
                _ = gemv("gemv self.o", l.selfO, xBuf: dah, out: xd, N: DD, K: DD, rows: rows)
                _ = gemv("gemv cross.q", l.crossQ, xBuf: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm)

                e = pass.begin("dec_cross_attn")
                e.setComputePipelineState(crossPipe)
                e.setBuffer(dq, offset: 0, index: 0)
                e.setBuffer(model.buffer, offset: l.crossQNorm, index: 1)
                e.setBuffer(crossKq, offset: li * 8 * S * 128, index: 2)
                e.setBuffer(crossVq, offset: li * 8 * S * 128, index: 3)
                e.setBuffer(crossSc, offset: li * 8 * S * 4, index: 4)
                e.setBuffer(dah, offset: 0, index: 5)
                e.setBuffer(state, offset: 0, index: 6)
                e.setBytes(&sBytes, length: 4, index: 7)
                e.setBytes(&eps, length: 4, index: 8)
                e.dispatchThreadgroups(heads, threadsPerThreadgroup: crossThreads)

                _ = gemv("gemv cross.o", l.crossO, xBuf: dah, out: xd, N: DD, K: DD, rows: rows)
                _ = gemv("gemv gate-up", l.gateUp, xBuf: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm)
                _ = gemv("gemv down", l.down, xBuf: dh, out: xd, N: DD, K: dc.ffn, rows: rows)
            }

            // Head + fused partial argmax across Latin/ASCII+special vocab rows
            let numPart = gemv("gemv head", headMat, xBuf: xd, xOff: (rows - 1) * DD * 4, out: partVal, N: activeVocab, K: DD, rows: 1, norm: finalNormOff)
            var np32 = Int32(numPart)
            let e = pass.begin("dec_next")
            e.setComputePipelineState(pDecNextPart)
            e.setBuffer(partVal, offset: 0, index: 0)
            e.setBuffer(partIdx, offset: 0, index: 1)
            e.setBuffer(vocabMapBuf, offset: 0, index: 2)
            e.setBuffer(tokens, offset: 0, index: 3)
            e.setBuffer(state, offset: 0, index: 4)
            e.setBytes(&np32, length: 4, index: 5)
            e.setBuffer(model.buffer, offset: embedOff, index: 6)
            e.setBuffer(xd, offset: 0, index: 7)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1024, height: 1, depth: 1))
        }
    }
}
