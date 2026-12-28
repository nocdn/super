import Foundation
import Metal

/// The Conformer encoder for GPUs with neural accelerators, from a packed model whose INT4 weights are already laid out for
/// the kernels. Every pipeline and offset is resolved at load, so encoding a request is a few hundred microseconds of
/// plain Metal calls.
final class FastEncoder {
    enum Epilogue: Int32 { case store = 0, swiglu = 1, glu = 2, silu = 3, residual = 4, float = 5 }

    private struct Matrix {
        let q, s, bias, N, K: Int, scale: Float, paired: Bool, epilogue: Epilogue, hasBias: Bool
    }
    private struct Layer {
        let ff1, down1, qkv, o, pw1, pw2, ff2, down2: Matrix
        let normFF1, normAttention, normConv, normFF2, qNorm, kNorm, taps, dwBias: Int
    }

    private unowned let e: FastEngine
    private let layers: [Layer]
    private let dim: Int, ffn: Int, heads: Int
    private let twiddle: MTLBuffer, melSpan: MTLBuffer, ropeCos: MTLBuffer, ropeSin: MTLBuffer
    private let mel: MTLBuffer, melStats: MTLBuffer, sub0: MTLBuffer, sub1: MTLBuffer, sub1p: MTLBuffer, sub2: MTLBuffer, sub2p: MTLBuffer
    private let pMel, pStats, pConv0, pSubDw, pNorm, pQuantF, pQuantD, pRope, pDw: MTLComputePipelineState
    private var pAttention: [String: MTLComputePipelineState] = [:]
    private static let spans = [64, 128, 192, 256, 320, 448]

    init(_ e: FastEngine) throws {
        self.e = e
        let c = e.cfg.encoder, m = e.model, g = e.gpu, D = c.dim, F = c.ffn
        (dim, ffn, heads) = (D, F, c.heads)
        guard e.maxT3 <= Self.spans.last! else { throw EngineError.badModel("clip length") }

        let filters = m.floats("mel.filters")
        guard filters.count == 128 * 257, (0..<128).allSatisfy({ filters[$0 * 257 + 256] == 0 }) else { throw EngineError.badModel("mel filters") }
        let table = (0..<256).map { k -> SIMD2<Float> in let a = -Double.pi * Double(k) / 256; return SIMD2(Float(cos(a)), Float(sin(a))) }
        let span = (0..<128).map { b -> SIMD2<Int16> in
            let row = filters[(b * 257)..<((b + 1) * 257)]
            guard let lo = row.firstIndex(where: { $0 != 0 }), let hi = row.lastIndex(where: { $0 != 0 }) else { return SIMD2(0, 0) }
            return SIMD2(Int16(lo - b * 257), Int16(hi - b * 257 + 1))
        }
        twiddle = try e.buffer(table); melSpan = try e.buffer(span)
        (ropeCos, ropeSin) = try e.ropeTables(positions: e.maxT3 + 8, headDim: D / c.heads, theta: c.rope_theta)
        mel = try e.buffer(bytes: e.maxFrames * 128 * 4); melStats = try e.buffer(bytes: 128 * 8)
        sub0 = try e.buffer(bytes: e.maxT1 * 64 * 256 * 2)
        sub1 = try e.buffer(bytes: e.maxT2 * 32 * 256 * 2); sub1p = try e.buffer(bytes: e.maxT2 * 32 * 256 * 2)
        sub2 = try e.buffer(bytes: e.maxT3 * 16 * 256 * 2); sub2p = try e.buffer(bytes: e.maxT3 * 16 * 256 * 2)

        pMel = try g.pipeline("mel_fast"); pStats = try g.pipeline("mel_stats")
        pConv0 = try g.pipeline("sub_conv0_v"); pSubDw = try g.pipeline("sub_dw_v")
        pNorm = try g.pipeline("rmsnorm_q8_\(D)"); pQuantF = try g.pipeline("quant_q8_\(F)"); pQuantD = try g.pipeline("quant_q8_\(D)")
        pRope = try g.pipeline("qk_norm_rope\(D / c.heads)"); pDw = try g.pipeline("dwconv_q8_v\(D)")
        for tn in [32, 64] { for epi in [Epilogue.silu, .float] {
            _ = try g.pipeline("gemm_fp16_64x\(tn)_4", ints: [0: epi.rawValue], bools: [1: true])
        } }

        layers = try (0..<c.layers).map { i in
            let o = "enc.\(i)."
            func matrix(_ n: String, _ N: Int, _ K: Int, _ epi: Epilogue, bias: Bool = true, scale: Float = 1, paired: Bool = false) throws -> Matrix {
                if i == 0 { for M in GemmShape.sampleRows { _ = try g.gemm(paired ? .paired(rows: M, bits: 4) : .flat(rows: M, N: N, K: K, bits: 4, accelerated: g.accelerated), epi, bias: bias) } }
                return Matrix(q: m.offset(o + n + ".q4"), s: m.offset(o + n + ".s"), bias: bias ? m.offset(o + n + ".b") : 0,
                              N: N, K: K, scale: scale, paired: paired, epilogue: epi, hasBias: bias)
            }
            return Layer(ff1: try matrix("ff1.gu", F, D, .swiglu, paired: true), down1: try matrix("ff1.down", D, F, .residual, scale: 0.5),
                         qkv: try matrix("attn.qkv", 3 * D, D, .store, bias: false), o: try matrix("attn.o", D, D, .residual),
                         pw1: try matrix("conv.pw1", D, D, .glu, paired: true), pw2: try matrix("conv.pw2", D, D, .residual),
                         ff2: try matrix("ff2.gu", F, D, .swiglu, paired: true), down2: try matrix("ff2.down", D, F, .residual, scale: 0.5),
                         normFF1: m.offset(o + "norm_feed_forward1"), normAttention: m.offset(o + "norm_self_att"),
                         normConv: m.offset(o + "norm_conv"), normFF2: m.offset(o + "norm_feed_forward2"),
                         qNorm: m.offset(o + "attn.qn"), kNorm: m.offset(o + "attn.kn"), taps: m.offset(o + "conv.dw.taps"), dwBias: m.offset(o + "conv.dw.b"))
        }
        for span in Self.spans { for (rows, groups) in [(32, 4), (16, 2)] { _ = try attention(span, rows, groups) } }
    }

    private func attention(_ span: Int, _ rows: Int, _ groups: Int) throws -> MTLComputePipelineState {
        let name = "attn_\(dim / heads)_\(rows)_\(span)_\(groups)"
        if let p = pAttention[name] { return p }
        let p = try e.gpu.pipeline(name); pAttention[name] = p; return p
    }

    /// Log-mel features and convolutional subsampling: `samples` of `e.audio` to `T3` rows of `e.x`.
    func encodeFrontend(_ c: MTLComputeCommandEncoder, samples: Int, T: Int, T1: Int, T2: Int, T3: Int) throws {
        let m = e.model, weights = m.buffer
        func groups(_ w: Int, _ h: Int = 1, threads: Int) {
            c.dispatchThreadgroups(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        }
        var nt = SIMD2<Int32>(Int32(samples), Int32(T)), pg = SIMD2<Float>(Float(e.cfg.mel.preemphasis), Float(e.cfg.mel.log_guard))
        c.setComputePipelineState(pMel)
        c.setBuffer(e.audio, offset: 0, index: 0); c.setBuffer(weights, offset: m.offset("mel.window"), index: 1); c.setBuffer(weights, offset: m.offset("mel.filters"), index: 2)
        c.setBuffer(mel, offset: 0, index: 3); c.setBytes(&nt, length: 8, index: 4); c.setBytes(&pg, length: 8, index: 5); c.setBuffer(twiddle, offset: 0, index: 6); c.setBuffer(melSpan, offset: 0, index: 7)
        groups(T, threads: 128)
        var frames = Int32(T), eps = Float(e.cfg.mel.norm_eps)
        c.setComputePipelineState(pStats)
        c.setBuffer(mel, offset: 0, index: 0); c.setBuffer(melStats, offset: 0, index: 1); c.setBytes(&frames, length: 4, index: 2); c.setBytes(&eps, length: 4, index: 3)
        groups(128, threads: 256)
        var d2 = SIMD2<Int32>(Int32(T), Int32(T1))
        c.setComputePipelineState(pConv0)
        c.setBuffer(mel, offset: 0, index: 0); c.setBuffer(weights, offset: m.offset("sub.conv0.w"), index: 1); c.setBuffer(weights, offset: m.offset("sub.conv0.b"), index: 2)
        c.setBuffer(sub0, offset: 0, index: 3); c.setBytes(&d2, length: 8, index: 4); c.setBuffer(melStats, offset: 0, index: 5)
        groups(T1, threads: 256)

        func depthwise(_ from: MTLBuffer, _ to: MTLBuffer, Ti: Int, To: Int, Fi: Int, _ n: String) {
            var d3 = SIMD3<Int32>(Int32(Ti), Int32(To), Int32(Fi))
            c.setComputePipelineState(pSubDw)
            c.setBuffer(from, offset: 0, index: 0); c.setBuffer(weights, offset: m.offset(n + ".taps"), index: 1); c.setBuffer(weights, offset: m.offset(n + ".b"), index: 2)
            c.setBuffer(to, offset: 0, index: 3); c.setBytes(&d3, length: 16, index: 4)
            c.dispatchThreads(MTLSize(width: 64, height: Fi / 2, depth: To), threadsPerThreadgroup: MTLSize(width: 64, height: 4, depth: 1))
        }
        func pointwise(_ from: MTLBuffer, _ n: String, _ to: MTLBuffer, M: Int, N: Int, K: Int, _ epi: Epilogue) throws {
            let tn = M > 160 ? 64 : 32
            var par = (Int32(M), Int32(N), Int32(K), Float(1))
            c.setComputePipelineState(try e.gpu.pipeline("gemm_fp16_64x\(tn)_4", ints: [0: epi.rawValue], bools: [1: true]))
            c.setBuffer(from, offset: 0, index: 0); c.setBuffer(weights, offset: m.offset(n + ".w"), index: 1); c.setBuffer(weights, offset: m.offset(n + ".b"), index: 2)
            c.setBuffer(to, offset: 0, index: 3); c.setBytes(&par, length: 16, index: 4)
            groups((N + tn - 1) / tn, (M + 63) / 64, threads: 128)
        }
        depthwise(sub0, sub1, Ti: T1, To: T2, Fi: 64, "sub.dw1")
        try pointwise(sub1, "sub.pw1", sub1p, M: T2 * 32, N: 256, K: 256, .silu)
        depthwise(sub1p, sub2, Ti: T2, To: T3, Fi: 32, "sub.dw2")
        try pointwise(sub2, "sub.pw2", sub2p, M: T3 * 16, N: 256, K: 256, .silu)
        try pointwise(sub2p, "sub.out", e.x, M: T3, N: dim, K: 4096, .float)
    }

    var layerCount: Int { layers.count }

    func encodeLayers(_ c: MTLComputeCommandEncoder, _ range: Range<Int>, T3: Int) throws {
        guard let first = layers.first, !range.isEmpty else { return }
        let weights = e.model.buffer
        var eps = Float(e.cfg.encoder.eps), t = Int32(T3)
        var rope = (Int32(3 * dim), Int32(heads), Int32(heads), Int32(0), Int32(dim), Int32(0), Int32(1), eps)
        func rows(_ threads: Int) { c.dispatchThreadgroups(MTLSize(width: T3, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1)) }
        // Each matmul has the same shape in every layer, so its tiling is settled once per request.
        func tiling(_ m: Matrix) throws -> (GemmShape, MTLComputePipelineState) {
            let s: GemmShape = m.paired ? .paired(rows: T3, bits: 4) : .flat(rows: T3, N: m.N, K: m.K, bits: 4, accelerated: e.gpu.accelerated)
            return (s, try e.gpu.gemm(s, m.epilogue, bias: m.hasBias))
        }
        let kFF = try tiling(first.ff1), kDown = try tiling(first.down1), kQKV = try tiling(first.qkv), kO = try tiling(first.o), kPw1 = try tiling(first.pw1), kPw2 = try tiling(first.pw2)
        // Measured on 16 cores: 32-row blocks win for 3-8 s of audio, 16-row blocks everywhere else.
        let (qRows, qGroups) = T3 > 32 && T3 <= 100 ? (32, 4) : (16, 2)
        let pAttend = try attention(Self.spans.first { $0 >= T3 }!, qRows, qGroups)

        func norm(_ w: Int) {
            c.setComputePipelineState(pNorm)
            c.setBuffer(e.x, offset: 0, index: 0); c.setBuffer(weights, offset: w, index: 1); c.setBuffer(e.actQ8, offset: 0, index: 2); c.setBuffer(e.actScale, offset: 0, index: 3); c.setBytes(&eps, length: 4, index: 4)
            rows(64)
        }
        func quantize(_ b: MTLBuffer, _ p: MTLComputePipelineState, threads: Int) {
            c.setComputePipelineState(p); c.setBuffer(b, offset: 0, index: 0); c.setBuffer(e.actQ8, offset: 0, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2)
            rows(threads)
        }
        func gemm(_ m: Matrix, _ k: (GemmShape, MTLComputePipelineState), _ out: MTLBuffer) {
            var par = (t, Int32(m.N), Int32(m.K), m.scale)
            c.setComputePipelineState(k.1)
            c.setBuffer(e.actQ8, offset: 0, index: 0); c.setBuffer(weights, offset: m.q, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2); c.setBuffer(weights, offset: m.s, index: 3)
            c.setBuffer(weights, offset: m.bias, index: 4); c.setBuffer(out, offset: 0, index: 5); c.setBytes(&par, length: 16, index: 6)
            k.0.dispatch(c, M: T3, N: m.N)
        }
        let wide = ffn > 3072 ? 256 : 128
        for l in layers[range] {
            norm(l.normFF1); gemm(l.ff1, kFF, e.h); quantize(e.h, pQuantF, threads: wide); gemm(l.down1, kDown, e.x)

            norm(l.normAttention); gemm(l.qkv, kQKV, e.qkv)
            c.setComputePipelineState(pRope)
            c.setBuffer(e.qkv, offset: 0, index: 0); c.setBuffer(weights, offset: l.qNorm, index: 1); c.setBuffer(weights, offset: l.kNorm, index: 2)
            c.setBuffer(ropeCos, offset: 0, index: 3); c.setBuffer(ropeSin, offset: 0, index: 4); c.setBytes(&rope, length: 32, index: 5)
            c.dispatchThreadgroups(MTLSize(width: T3, height: 2 * heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            c.setComputePipelineState(pAttend)
            c.setBuffer(e.qkv, offset: 0, index: 0); c.setBuffer(e.attended, offset: 0, index: 1); c.setBytes(&t, length: 4, index: 2)
            c.dispatchThreadgroups(MTLSize(width: (T3 + qRows - 1) / qRows, height: heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 32 * qGroups, height: 1, depth: 1))
            quantize(e.attended, pQuantD, threads: 64); gemm(l.o, kO, e.x)

            norm(l.normConv); gemm(l.pw1, kPw1, e.g)
            c.setComputePipelineState(pDw)
            c.setBuffer(e.g, offset: 0, index: 0); c.setBuffer(weights, offset: l.taps, index: 1); c.setBuffer(weights, offset: l.dwBias, index: 2)
            c.setBuffer(e.actQ8, offset: 0, index: 3); c.setBuffer(e.actScale, offset: 0, index: 4); c.setBytes(&t, length: 4, index: 5)
            rows(64)
            gemm(l.pw2, kPw2, e.x)

            norm(l.normFF2); gemm(l.ff2, kFF, e.h); quantize(e.h, pQuantF, threads: wide); gemm(l.down2, kDown, e.x)
        }
    }

    /// Final norm: the encoder output as INT8 rows in `e.actQ8` / `e.actScale`.
    func encodeOutput(_ c: MTLComputeCommandEncoder, T3: Int) {
        var eps = Float(e.cfg.encoder.eps)
        c.setComputePipelineState(pNorm)
        c.setBuffer(e.x, offset: 0, index: 0); c.setBuffer(e.model.buffer, offset: e.model.offset("enc.out_norm"), index: 1)
        c.setBuffer(e.actQ8, offset: 0, index: 2); c.setBuffer(e.actScale, offset: 0, index: 3); c.setBytes(&eps, length: 4, index: 4)
        c.dispatchThreadgroups(MTLSize(width: T3, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    }
}
