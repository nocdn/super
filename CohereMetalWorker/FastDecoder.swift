import Foundation
import Metal

/// Decodes by verification. A small CTC head on the encoder output drafts the whole transcript, then the decoder runs over
/// the draft in one pass and names its own greedy token at every position. Matching tokens are accepted, the first
/// mismatch is replaced by the decoder's token, and the realigned rest is checked again, so the text is always the one
/// token-by-token greedy decoding would have written.
final class FastDecoder {
    private typealias Epilogue = FastEncoder.Epilogue
    private struct Matrix { let q, s, N, K: Int, paired: Bool }
    private struct Layer {
        let qkv, selfO, crossQ, crossO, gateUp, down: Matrix
        let inputNorm, crossNorm, mlpNorm, qNorm, kNorm, crossQNorm, cache: Int
    }
    private struct DraftMatrix { let q, s, bias, N, K: Int }

    /// Rows one pass can hold; longer drafts are checked in windows.
    static let maxRows = 320
    private static let spans = [64, 128, 256, 448]

    private unowned let e: FastEngine
    private var gpu: GPU { e.gpu }
    private let layers: [Layer]
    private let crossKV: Matrix, head: Matrix
    private let maxLength: Int, eos: Int32
    /// Rows checked after a correction, at least. With neural accelerators a pass costs about the same whatever its size, so
    /// everything left is checked again; other GPUs pay for every row.
    let smallestWindow: Int
    private let ropeCos: MTLBuffer, ropeSin: MTLBuffer
    private let crossRaw: MTLBuffer, crossK: MTLBuffer, crossV: MTLBuffer, crossScale: MTLBuffer
    private let cacheK: MTLBuffer, cacheV: MTLBuffer
    private let ids: MTLBuffer, picked: MTLBuffer, best: MTLBuffer

    // drafter
    private let draftIn: DraftMatrix, draftOut: DraftMatrix
    private let draftLayers: [(norm: Int, taps: Int, bias: Int, mix: DraftMatrix)]
    private let draftX: MTLBuffer, draftNormed: MTLBuffer, frames: MTLBuffer

    private let pNorm, pQuantD, pQuantF, pPrep, pSelf, pQNorm, pArgmax, pArgmaxSmall, pArgmaxBias, pRowBest, pEmbed, pCrossKV, pCrossNorm: MTLComputePipelineState
    private let pDraftNorm, pDraftConv, pDraftLast: MTLComputePipelineState
    private let pCross: [MTLComputePipelineState]
    private let text: DraftText

    init(_ e: FastEngine) throws {
        self.e = e
        let c = e.cfg.decoder, m = e.model, g = e.gpu, D = c.dim, L = c.layers
        guard D == 1024, c.ffn == 3072, c.heads == 8, c.kv_heads == 4, c.head_dim == 128 else { throw EngineError.badModel("decoder shape") }
        maxLength = e.cfg.max_length; eos = Int32(e.cfg.eos)
        text = DraftText(e.vocab)

        func matrix(_ n: String, _ N: Int, _ K: Int, paired: Bool = false) -> Matrix {
            Matrix(q: m.offset(n + ".q4"), s: m.offset(n + ".s"), N: N, K: K, paired: paired)
        }
        let stride = c.kv_heads * maxLength * c.head_dim * 2
        layers = (0..<L).map { i in
            let o = "dec.\(i)."
            return Layer(qkv: matrix(o + "self.qkv", 2 * D, D), selfO: matrix(o + "self.o", D, D),
                         crossQ: matrix(o + "cross.q", D, D), crossO: matrix(o + "cross.o", D, D),
                         gateUp: matrix(o + "mlp.gu", c.ffn, D, paired: true), down: matrix(o + "mlp.down", D, c.ffn),
                         inputNorm: m.offset(o + "input_layernorm"), crossNorm: m.offset(o + "post_attention_layernorm"),
                         mlpNorm: m.offset(o + "final_layernorm"), qNorm: m.offset(o + "self.qn"), kNorm: m.offset(o + "self.kn"),
                         crossQNorm: m.offset(o + "cross.qn"), cache: i * stride)
        }
        crossKV = matrix("dec.cross.kv", L * 2 * D, e.cfg.encoder.dim)
        head = Matrix(q: m.offset("dec.head.q8"), s: m.offset("dec.head.s"), N: try m.count("dec.head.ids"), K: D, paired: false)

        let S = e.maxT3
        (ropeCos, ropeSin) = try e.ropeTables(positions: maxLength + 8, headDim: c.head_dim, theta: c.rope_theta)
        crossRaw = try e.buffer(bytes: S * L * 2 * D * 2)
        crossK = try e.buffer(bytes: L * 8 * S * 128); crossV = try e.buffer(bytes: L * 8 * S * 128); crossScale = try e.buffer(bytes: L * 8 * S * 4)
        cacheK = try e.buffer(bytes: L * stride); cacheV = try e.buffer(bytes: L * stride)
        ids = try e.buffer(bytes: Self.maxRows * 4); picked = try e.buffer(bytes: Self.maxRows * 4)
        best = try e.buffer(bytes: max(S, Self.maxRows) * 256 * 8)

        func draftMatrix(_ n: String) throws -> DraftMatrix {
            let shape = try m.shape(n + ".q8")
            return DraftMatrix(q: m.offset(n + ".q8"), s: m.offset(n + ".s"), bias: m.offset(n + ".b"), N: shape[0], K: shape[1])
        }
        draftIn = try draftMatrix("draft.in"); draftOut = try draftMatrix("draft.out")
        draftLayers = try (0..<(e.cfg.draft_layers ?? 0)).map { i in
            let o = "draft.\(i)."
            return (m.offset(o + "norm"), m.offset(o + "taps"), m.offset(o + "b"), try draftMatrix(o + "mix"))
        }
        let H = draftIn.N
        guard H == 768, draftIn.K == e.cfg.encoder.dim, draftOut.K == H, head.N <= 16384, draftOut.N <= 16384 else { throw EngineError.badModel("drafter shape") }
        draftX = try e.buffer(bytes: S * H * 4); draftNormed = try e.buffer(bytes: S * H * 2); frames = try e.buffer(bytes: S * 4)

        pNorm = try g.pipeline("rmsnorm_q8_1024"); pQuantD = try g.pipeline("quant_q8_1024"); pQuantF = try g.pipeline("quant_q8_3072")
        pPrep = try g.pipeline("seq_prep"); pSelf = try g.pipeline("seq_self"); pQNorm = try g.pipeline("seq_qnorm")
        pCross = try Self.spans.map { try g.pipeline("seq_cross_\($0)") }
        pArgmax = try g.pipeline("argmax_tiles_64", bools: [1: false]); pArgmaxSmall = try g.pipeline("argmax_tiles_16", bools: [1: false])
        pArgmaxBias = try g.pipeline("argmax_tiles_64", bools: [1: true])
        smallestWindow = g.accelerated ? Self.maxRows : 16
        pRowBest = try g.pipeline("row_best"); pEmbed = try g.pipeline("seq_embed"); pCrossNorm = try g.pipeline("cross_kv_norm_q8")
        pCrossKV = try g.pipeline("tile4_32x64_2", ints: [0: Epilogue.store.rawValue], bools: [1: false])
        pDraftNorm = try g.pipeline("rmsnorm_f16_768"); pDraftConv = try g.pipeline("dwconv_q8_v768"); pDraftLast = try g.pipeline("rmsnorm_q8_768")
        for M in GemmShape.sampleRows {
            _ = try g.gemm(.paired(rows: M, bits: 4), .swiglu, bias: false)
            for (N, K) in [(2 * D, D), (D, D), (D, c.ffn)] { for epi in [Epilogue.store, .residual] { _ = try g.gemm(.flat(rows: M, N: N, K: K, bits: 4, accelerated: gpu.accelerated), epi, bias: false) } }
            _ = try g.gemm(.flat(rows: M, N: H, K: draftIn.K, bits: 8, accelerated: gpu.accelerated), .float, bias: true)
            _ = try g.gemm(.flat(rows: M, N: H, K: H, bits: 8, accelerated: gpu.accelerated), .residual, bias: true)
        }
    }

    // MARK: - encoder side

    /// Every decoder layer's cross-attention keys and values, from the encoder output in `e.actQ8`.
    func encodeCrossKV(_ c: MTLComputeCommandEncoder, frames S: Int) {
        var par = (Int32(S), Int32(crossKV.N), Int32(crossKV.K), Float(1))
        c.setComputePipelineState(pCrossKV)
        c.setBuffer(e.actQ8, offset: 0, index: 0); c.setBuffer(e.model.buffer, offset: crossKV.q, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2); c.setBuffer(e.model.buffer, offset: crossKV.s, index: 3)
        c.setBuffer(e.model.buffer, offset: 0, index: 4); c.setBuffer(crossRaw, offset: 0, index: 5); c.setBytes(&par, length: 16, index: 6)
        c.dispatchThreadgroups(MTLSize(width: (S + 31) / 32, height: crossKV.N / 64, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))

        var size = SIMD2<Int32>(Int32(S), Int32(layers.count)), eps = Float(e.cfg.decoder.eps)
        c.setComputePipelineState(pCrossNorm)
        c.setBuffer(crossRaw, offset: 0, index: 0); c.setBuffer(e.model.buffer, offset: e.model.offset("dec.cross.kn"), index: 1)
        c.setBuffer(crossK, offset: 0, index: 2); c.setBuffer(crossV, offset: 0, index: 3); c.setBuffer(crossScale, offset: 0, index: 4)
        c.setBytes(&size, length: 8, index: 5); c.setBytes(&eps, length: 4, index: 6)
        c.dispatchThreadgroups(MTLSize(width: S, height: layers.count * 8, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    }

    /// One token (or 0 for none) per encoder frame, from the encoder output in `e.actQ8`, which it overwrites.
    func encodeDraft(_ c: MTLComputeCommandEncoder, frames S: Int) throws {
        let weights = e.model.buffer
        var eps: Float = 1e-5, t = Int32(S)
        func rows() { c.dispatchThreadgroups(MTLSize(width: S, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)) }
        func gemm(_ m: DraftMatrix, _ epi: Epilogue) throws {
            var par = (t, Int32(m.N), Int32(m.K), Float(1))
            let shape = GemmShape.flat(rows: S, N: m.N, K: m.K, bits: 8, accelerated: gpu.accelerated)
            c.setComputePipelineState(try e.gpu.gemm(shape, epi, bias: true))
            c.setBuffer(e.actQ8, offset: 0, index: 0); c.setBuffer(weights, offset: m.q, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2); c.setBuffer(weights, offset: m.s, index: 3)
            c.setBuffer(weights, offset: m.bias, index: 4); c.setBuffer(draftX, offset: 0, index: 5); c.setBytes(&par, length: 16, index: 6)
            shape.dispatch(c, M: S, N: m.N)
        }
        try gemm(draftIn, .float)
        for l in draftLayers {
            c.setComputePipelineState(pDraftNorm)
            c.setBuffer(draftX, offset: 0, index: 0); c.setBuffer(weights, offset: l.norm, index: 1); c.setBuffer(draftNormed, offset: 0, index: 2); c.setBytes(&eps, length: 4, index: 3)
            rows()
            c.setComputePipelineState(pDraftConv)
            c.setBuffer(draftNormed, offset: 0, index: 0); c.setBuffer(weights, offset: l.taps, index: 1); c.setBuffer(weights, offset: l.bias, index: 2)
            c.setBuffer(e.actQ8, offset: 0, index: 3); c.setBuffer(e.actScale, offset: 0, index: 4); c.setBytes(&t, length: 4, index: 5)
            rows()
            try gemm(l.mix, .residual)
        }
        c.setComputePipelineState(pDraftLast)
        c.setBuffer(draftX, offset: 0, index: 0); c.setBuffer(weights, offset: e.model.offset("draft.norm"), index: 1)
        c.setBuffer(e.actQ8, offset: 0, index: 2); c.setBuffer(e.actScale, offset: 0, index: 3); c.setBytes(&eps, length: 4, index: 4)
        rows()
        encodeArgmax(c, q: draftOut.q, s: draftOut.s, bias: draftOut.bias, N: draftOut.N, K: draftOut.K, rows: S, ids: "draft.ids", out: frames)
    }

    /// The drafted tokens, once the commands of `encodeDraft` have run.
    func draft(frames S: Int) -> [Int32] {
        let f = UnsafeBufferPointer(start: frames.contents().assumingMemoryBound(to: Int32.self), count: S)
        var out: [Int32] = [], previous: Int32 = 0
        for token in f { if token != 0, token != previous { out.append(token) }; previous = token }
        return out
    }

    // MARK: - verification

    struct Result { var tokens: [Int32], passes = 0, capped = false }

    /// The decoder's greedy tokens, without the end marker, for the encoder output `encodeCrossKV` prepared.
    func decode(prompt: [Int32], draft: [Int32], frames S: Int) throws -> Result {
        let P = prompt.count, limit = maxLength - 1
        var sequence = Array((prompt + draft).prefix(limit)), start = 0
        // The draft after the last solid agreement, and what has been accepted since then.
        var rest = draft, since: [Int32] = [], result = Result(tokens: []), window = Self.maxRows
        let input = ids.contents().assumingMemoryBound(to: Int32.self), output = picked.contents().assumingMemoryBound(to: Int32.self)
        while true {
            let M = min(sequence.count - start, window)
            for i in 0..<M { input[i] = sequence[start + i] }
            guard let command = e.gpu.queue.makeCommandBuffer(), let c = command.makeComputeCommandEncoder() else { throw EngineError.allocation }
            do { try encodePass(c, rows: M, start: start, frames: S) } catch { c.endEncoding(); throw error }
            c.endEncoding()
            try e.finish(command)
            result.passes += 1

            let first = max(start, P - 1)
            var at = first
            while at < start + M, at + 1 < sequence.count, output[at - start] == sequence[at + 1] { at += 1 }
            if at == start + M { start = at; window = min(window * 2, Self.maxRows); continue }  // a full window agreed; check the next one
            let next = output[at - start]
            if next == eos || at + 1 >= limit {
                result.tokens = Array(sequence[P...].prefix(at + 1 - P)); result.capped = next != eos
                return result
            }
            if at - first >= 3 || result.passes == 1 {
                rest = settled(sequence, from: at + 1, opinions: (0..<M).map { output[$0] }, start: start); since = [next]
            } else {
                since += sequence[(first + 1)..<(at + 1)] + [next]
            }
            sequence = Array(sequence[0...at]) + [next]
            let tail = text.align(since, rest)
            sequence = Array((sequence + (tail.isEmpty ? repetition(in: sequence[P...]) : tail)).prefix(limit))
            start = at + 1
            // About twice the usual run between corrections, in the kernels' steps of 16 rows.
            window = min(max(smallestWindow, (2 * (at - P) / result.passes + 15) / 16 * 16), Self.maxRows)
        }
    }

    /// Without a draft, the best guess is that the text repeats itself: what followed the last two tokens before.
    private func repetition(in written: ArraySlice<Int32>) -> [Int32] {
        let end = written.endIndex
        guard written.count > 2 else { return [] }
        for i in stride(from: end - 3, through: written.startIndex, by: -1) where written[i] == written[end - 2] && written[i + 1] == written[end - 1] {
            return Array(written[(i + 2)..<end].prefix(24))
        }
        return []
    }

    /// The draft from `from` on, with isolated disagreements already resolved the decoder's way. The decoder read the
    /// draft's own words before each position, so its opinion counts only where it agreed just before and just after.
    private func settled(_ sequence: [Int32], from: Int, opinions: [Int32], start: Int) -> [Int32] {
        let n = sequence.count
        func opinion(_ i: Int) -> Int32? { i - 1 - start < opinions.count ? opinions[i - 1 - start] : nil }
        func agrees(_ i: Int) -> Bool { i >= n || opinion(i) == nil || opinion(i) == sequence[i] }
        var out: [Int32] = [], i = from
        while i < n {
            let drafted = sequence[i]
            if i >= from + 2, !agrees(i), agrees(i - 1), i - 2 < from || agrees(i - 2), let wanted = opinion(i), wanted != eos {
                if i + 1 < n, wanted == sequence[i + 1], agrees(i + 2) { i += 1; continue }  // one token too many in the draft
                if agrees(i + 1) {
                    out.append(wanted)
                    if text.isMissing(wanted, before: drafted) { out.append(text.following(wanted, drafted)) }
                    i += 1; continue
                }
            }
            out.append(drafted); i += 1
        }
        return out
    }

    private func encodePass(_ c: MTLComputeCommandEncoder, rows M: Int, start: Int, frames S: Int) throws {
        let model = e.model.buffer, D = e.cfg.decoder.dim
        var eps = Float(e.cfg.decoder.eps)
        var own = (Int32(M), Int32(start), Int32(start + M), Int32(maxLength), eps), cross = (Int32(M), Int32(0), Int32(S), Int32(S), eps)
        let pCrossAttend = pCross[Self.spans.firstIndex { $0 >= S }!], crossBytes = 8 * S * 128
        func groups(_ w: Int, _ h: Int = 1, threads: Int) {
            c.dispatchThreadgroups(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
        }
        func norm(_ w: Int) {
            c.setComputePipelineState(pNorm)
            c.setBuffer(e.x, offset: 0, index: 0); c.setBuffer(model, offset: w, index: 1); c.setBuffer(e.actQ8, offset: 0, index: 2); c.setBuffer(e.actScale, offset: 0, index: 3); c.setBytes(&eps, length: 4, index: 4)
            groups(M, threads: 64)
        }
        func quantize(_ b: MTLBuffer, _ p: MTLComputePipelineState, threads: Int) {
            c.setComputePipelineState(p); c.setBuffer(b, offset: 0, index: 0); c.setBuffer(e.actQ8, offset: 0, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2)
            groups(M, threads: threads)
        }
        func gemm(_ m: Matrix, _ out: MTLBuffer, _ epi: Epilogue) throws {
            var par = (Int32(M), Int32(m.N), Int32(m.K), Float(1))
            let shape: GemmShape = m.paired ? .paired(rows: M, bits: 4) : .flat(rows: M, N: m.N, K: m.K, bits: 4, accelerated: gpu.accelerated)
            c.setComputePipelineState(try e.gpu.gemm(shape, epi, bias: false))
            c.setBuffer(e.actQ8, offset: 0, index: 0); c.setBuffer(model, offset: m.q, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2); c.setBuffer(model, offset: m.s, index: 3)
            c.setBuffer(model, offset: 0, index: 4); c.setBuffer(out, offset: 0, index: 5); c.setBytes(&par, length: 16, index: 6)
            shape.dispatch(c, M: M, N: m.N)
        }
        c.setComputePipelineState(pEmbed)
        c.setBuffer(model, offset: e.model.offset("dec.embed"), index: 0); c.setBuffer(ids, offset: 0, index: 1); c.setBuffer(e.x, offset: 0, index: 2)
        c.dispatchThreads(MTLSize(width: D / 4, height: M, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        for (i, l) in layers.enumerated() {
            norm(l.inputNorm); try gemm(l.qkv, e.qkv, .store)
            c.setComputePipelineState(pPrep)
            c.setBuffer(e.qkv, offset: 0, index: 0); c.setBuffer(model, offset: l.qNorm, index: 1); c.setBuffer(model, offset: l.kNorm, index: 2)
            c.setBuffer(ropeCos, offset: 0, index: 3); c.setBuffer(ropeSin, offset: 0, index: 4); c.setBuffer(cacheK, offset: l.cache, index: 5); c.setBuffer(cacheV, offset: l.cache, index: 6)
            c.setBytes(&own, length: 20, index: 7)
            groups(12, M, threads: 32)
            c.setComputePipelineState(pSelf)
            c.setBuffer(e.qkv, offset: 0, index: 0); c.setBuffer(cacheK, offset: l.cache, index: 1); c.setBuffer(cacheV, offset: l.cache, index: 2)
            c.setBuffer(e.attended, offset: 0, index: 3); c.setBytes(&own, length: 20, index: 4)
            groups((M + 31) / 32, 8, threads: 128)
            quantize(e.attended, pQuantD, threads: 64); try gemm(l.selfO, e.x, .residual)

            norm(l.crossNorm); try gemm(l.crossQ, e.g, .store)
            c.setComputePipelineState(pQNorm)
            c.setBuffer(e.g, offset: 0, index: 0); c.setBuffer(model, offset: l.crossQNorm, index: 1); c.setBytes(&cross, length: 20, index: 2)
            groups(8, M, threads: 32)
            c.setComputePipelineState(pCrossAttend)
            c.setBuffer(e.g, offset: 0, index: 0); c.setBuffer(crossK, offset: i * crossBytes, index: 1); c.setBuffer(crossV, offset: i * crossBytes, index: 2)
            c.setBuffer(crossScale, offset: i * 8 * S * 4, index: 3); c.setBuffer(e.attended, offset: 0, index: 4); c.setBytes(&cross, length: 20, index: 5)
            groups((M + 15) / 16, 8, threads: 64)
            quantize(e.attended, pQuantD, threads: 64); try gemm(l.crossO, e.x, .residual)

            norm(l.mlpNorm); try gemm(l.gateUp, e.h, .swiglu)
            quantize(e.h, pQuantF, threads: 128); try gemm(l.down, e.x, .residual)
        }
        norm(e.model.offset("dec.norm"))
        encodeArgmax(c, q: head.q, s: head.s, bias: nil, N: head.N, K: head.K, rows: M, ids: "dec.head.ids", out: picked)
    }

    /// The best class of every `e.actQ8` row against an INT8 head, as token ids.
    private func encodeArgmax(_ c: MTLComputeCommandEncoder, q: Int, s: Int, bias: Int?, N: Int, K: Int, rows: Int, ids: String, out: MTLBuffer) {
        let model = e.model.buffer, tiles = (N + 63) / 64
        var par = (Int32(rows), Int32(N), Int32(K), Float(1)), size = SIMD2<Int32>(Int32(rows), Int32(tiles))
        let small = bias == nil && rows <= 16, tile = small ? 16 : 64
        c.setComputePipelineState(small ? pArgmaxSmall : bias == nil ? pArgmax : pArgmaxBias)
        c.setBuffer(e.actQ8, offset: 0, index: 0); c.setBuffer(model, offset: q, index: 1); c.setBuffer(e.actScale, offset: 0, index: 2); c.setBuffer(model, offset: s, index: 3)
        c.setBuffer(model, offset: bias ?? 0, index: 4); c.setBuffer(best, offset: 0, index: 5); c.setBytes(&par, length: 16, index: 6)
        c.dispatchThreadgroups(MTLSize(width: (rows + tile - 1) / tile, height: tiles, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        c.setComputePipelineState(pRowBest)
        c.setBuffer(best, offset: 0, index: 0); c.setBuffer(model, offset: e.model.offset(ids), index: 1); c.setBuffer(out, offset: 0, index: 2); c.setBytes(&size, length: 8, index: 3)
        c.dispatchThreadgroups(MTLSize(width: rows, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    }
}
