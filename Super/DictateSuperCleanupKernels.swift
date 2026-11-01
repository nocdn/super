import Foundation
import MLX
import MLXNN

/// Super Cleanup's 4-bit matrix products for 5 to 32 rows on the M5's
/// neural accelerators. A verify pass multiplies the pending token plus its
/// draft (5 to 17 rows) by every weight matrix; MLX's kernels for that many
/// rows cost about twice a single row, while this one reads and dequantizes
/// each weight once and lets the accelerators apply it to up to 32 rows, so a
/// longer draft costs about the same as a short one.
///
/// Ported from the register variant of Locals' NAX kernel (locals_qmm_naxr,
/// github.com/Generated-Computers/Locals, nax_kernel.py) with its tuned
/// configuration for Qwen3.5-2B's shapes on an M5 Pro (SN 32, WN 1, WK 4,
/// TK 8): 4 simdgroups split K, each holds 32 output columns, and weights
/// are dequantized in registers with no threadgroup tile. Row count and
/// output width are runtime values so only K and the 16-row tile count
/// compile separate kernels. GPUs without neural accelerators fail the
/// startup check and keep MLX's kernels.
nonisolated enum DictateSuperCleanupKernels {
    /// Below this MLX's kernels are as fast (Locals' M5 Pro tuning).
    static let minimumRows = 5
    static let maximumRows = 32
    private static let columnsPerSimdgroup = 32
    private static let simdgroupsAlongK = 4
    private static let fragmentsAlongK = 8

    /// Whether the kernel compiles and matches MLX on this GPU; checked once.
    static let available: Bool = {
        guard ProcessInfo.processInfo.environment["SUPER_CLEANUP_NAX"] != "0" else { return false }
        let weight = MLXRandom.normal([128, 512], key: MLXRandom.key(1)).asType(.bfloat16)
        let (w, scales, biases) = MLX.quantized(weight, groupSize: 64, bits: 4)
        guard let biases else { return false }
        for rows in [5, 17] {
            let x = MLXRandom.normal([rows, 512], key: MLXRandom.key(2)).asType(.bfloat16)
            let reference = quantizedMM(x, w, scales: scales, biases: biases, transpose: true, groupSize: 64, bits: 4).asType(.float32)
            let tolerance = 0.05 * (1 + abs(reference).max().item(Float.self))
            let difference = abs(matmul(x, w, scales: scales, biases: biases).asType(.float32) - reference).max().item(Float.self)
            guard difference.isFinite, difference <= tolerance else { return false }
        }
        return true
    }()

    /// Whether `matmul` handles x (rows, K) times this 4-bit affine, group-64 weight.
    static func supports(rows: Int, weight: MLXArray, scales: MLXArray, groupSize: Int, bits: Int, mode: QuantizationMode) -> Bool {
        guard (minimumRows...maximumRows).contains(rows), bits == 4, groupSize == 64, mode == .affine,
              weight.dtype == .uint32, weight.ndim == 2 else { return false }
        let n = weight.dim(0)
        let k = weight.dim(1) * 8
        return n % (columnsPerSimdgroup) == 0 && k % (16 * fragmentsAlongK) == 0 && scales.dim(1) == k / 64 && available
    }

    /// x (rows, K) @ dequantize(w).T for a 4-bit affine, group-64 weight (N, K/8).
    static func matmul(_ x: MLXArray, _ w: MLXArray, scales: MLXArray, biases: MLXArray) -> MLXArray {
        let rows = x.dim(0)
        let k = x.dim(1)
        let n = w.dim(0)
        let threads = 32 * simdgroupsAlongK
        return kernel(
            [x, w, scales.asType(x.dtype), biases.asType(x.dtype), MLXArray([Int32(rows), Int32(n)])],
            template: [
                ("T", x.dtype), ("K", k), ("TM", (rows + 15) / 16),
                ("SN", columnsPerSimdgroup), ("WK", simdgroupsAlongK), ("TK", fragmentsAlongK),
            ],
            grid: (n / columnsPerSimdgroup * threads, 1, 1),
            threadGroup: (threads, 1, 1),
            outputShapes: [[rows, n]],
            outputDTypes: [x.dtype]
        )[0]
    }

    private static let kernel = MLXFast.metalKernel(
        name: "super_cleanup_qmm_naxr",
        inputNames: ["x", "w", "scales", "biases", "dims"],
        outputNames: ["y"],
        source: """
            constexpr int RED = (WK - 1) * TM * (SN / 16) * 8 * 32;
            threadgroup float red[RED > 0 ? RED : 1];
            super_cleanup_qmm_naxr<T, SN, WK, TK, K, TM>(
                x, w, scales, biases, y, dims[0], dims[1], red,
                threadgroup_position_in_grid, simdgroup_index_in_threadgroup, thread_index_in_simdgroup);
            """,
        header: header
    )

    // locals_qmm_naxr with WN = 1, SPLIT = 1 and M, N at runtime. A fragment's
    // thread holds 2 rows x 4 consecutive columns; the dot product does not
    // depend on the order of K, so fragment kk's columns of the thread with
    // column quad q stand for K positions q * 4 * TK + kk * 4 + j of a 16 * TK
    // chunk (the same for x and w).
    private static let header = """
        #include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

        #define SC_UNROLL _Pragma("clang loop unroll(full)")

        template <typename T, int SN, int WK, int TK, int K, int TM>
        METAL_FUNC void super_cleanup_qmm_naxr(
            const device T* x,
            const device uint32_t* w,
            const device T* scales,
            const device T* biases,
            device T* y,
            const int M,
            const int N,
            threadgroup float* red,
            uint3 tid,
            uint simd_gid,
            uint simd_lid) {
          using FragC = metal::vec<float, 8>;
          constexpr int TN = SN / 16;
          constexpr int KC = 16 * TK;
          constexpr int K_g = K / 64;
          constexpr int E = TM * TN * 8;

          const int wk = simd_gid;
          const int n0 = int(tid.x) * SN;
          // BaseNAXFrag::get_coord: this thread's column (fn) and row (fm) in a 16 x 16 fragment.
          const ushort lane = __metal_get_thread_index_in_simdgroup(ushort());
          const short qid = lane >> 2;
          const short fm = ((qid & 4) | ((lane >> 1) & 3));
          const short fn = ((qid & 2) | (lane & 1)) * 4;
          const short q = fn / 4;

          FragC C[TM][TN];
          for (short tm = 0; tm < TM; tm++)
            for (short t = 0; t < TN; t++)
              C[tm][t] = FragC(0);

          const int nr = n0 + fm;
          const device uint8_t* wb = (const device uint8_t*)w + nr * (K / 2);
          const device T* sb = scales + nr * K_g;
          const device T* bb = biases + nr * K_g;
          const device T* xb = x + fm * K;

          constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
              16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
          mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
          using CtA = decltype(op.template get_left_input_cooperative_tensor<T, T, float>());
          using CtB = decltype(op.template get_right_input_cooperative_tensor<T, T, float>());
          constexpr int P = TN / 2;
          static_assert(TM <= 2 && P <= 2, "up to 32 rows and 64 columns per simdgroup");
          auto cc00 = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
          auto cc01 = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
          auto cc10 = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
          auto cc11 = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
          SC_UNROLL
          for (short e = 0; e < 16; e++) {
            cc00[e] = 0.0f;
            cc01[e] = 0.0f;
            cc10[e] = 0.0f;
            cc11[e] = 0.0f;
          }

          for (int k = wk * KC; k < K; k += WK * KC) {
            const int kq = k + q * 4 * TK;
            uint32_t wv[TN][2][TK / 2];
            float s[TN][2], b[TN][2];
            SC_UNROLL
            for (short t = 0; t < TN; t++)
              SC_UNROLL
              for (short i = 0; i < 2; i++) {
                const int r = t * 16 + i * 8;
                const device uint8_t* src = wb + r * (K / 2) + kq / 2;
                if constexpr (TK == 4) {
                  uint2 v = *(const device uint2*)src;
                  wv[t][i][0] = v.x;
                  wv[t][i][1] = v.y;
                } else {
                  SC_UNROLL
                  for (short h = 0; h < TK / 8; h++) {
                    uint4 v = *(const device uint4*)(src + 16 * h);
                    wv[t][i][4 * h] = v.x;
                    wv[t][i][4 * h + 1] = v.y;
                    wv[t][i][4 * h + 2] = v.z;
                    wv[t][i][4 * h + 3] = v.w;
                  }
                }
                s[t][i] = float(sb[r * K_g + kq / 64]);
                b[t][i] = float(bb[r * K_g + kq / 64]);
              }
            SC_UNROLL
            for (short kk = 0; kk < TK; kk++) {
              auto load_a = [&](thread auto& ca, short tm) {
                SC_UNROLL
                for (short i = 0; i < 2; i++) {
                  const int r = tm * 16 + i * 8;
                  metal::vec<T, 4> v = (fm + r < M) ? *(const device metal::vec<T, 4>*)(xb + r * K + kq + kk * 4) : metal::vec<T, 4>(0);
                  SC_UNROLL
                  for (short j = 0; j < 4; j++)
                    ca[i * 4 + j] = v[j];
                }
              };
              auto load_b = [&](thread auto& cb, short p) {
                SC_UNROLL
                for (short h = 0; h < 2; h++)
                  SC_UNROLL
                  for (short i = 0; i < 2; i++) {
                    const short t = 2 * p + h;
                    const uint32_t word = wv[t][i][kk / 2];
                    const short base = (kk % 2) * 16;
                    SC_UNROLL
                    for (short j = 0; j < 4; j++)
                      cb[h * 8 + i * 4 + j] = T(s[t][i] * float((word >> (base + 4 * j)) & 0xF) + b[t][i]);
                  }
              };
              auto ca0 = op.template get_left_input_cooperative_tensor<T, T, float>();
              auto ca1 = op.template get_left_input_cooperative_tensor<T, T, float>();
              load_a(ca0, 0);
              if constexpr (TM > 1)
                load_a(ca1, 1);
              {
                auto cb = op.template get_right_input_cooperative_tensor<T, T, float>();
                load_b(cb, 0);
                op.run(ca0, cb, cc00);
                if constexpr (TM > 1)
                  op.run(ca1, cb, cc10);
              }
              if constexpr (P > 1) {
                auto cb = op.template get_right_input_cooperative_tensor<T, T, float>();
                load_b(cb, 1);
                op.run(ca0, cb, cc01);
                if constexpr (TM > 1)
                  op.run(ca1, cb, cc11);
              }
            }
          }
          SC_UNROLL
          for (short e = 0; e < 8; e++) {
            C[0][0][e] = cc00[e];
            C[0][1][e] = cc00[8 + e];
            if constexpr (P > 1) {
              C[0][2][e] = cc01[e];
              C[0][3][e] = cc01[8 + e];
            }
            if constexpr (TM > 1) {
              C[TM - 1][0][e] = cc10[e];
              C[TM - 1][1][e] = cc10[8 + e];
              if constexpr (P > 1) {
                C[TM - 1][2][e] = cc11[e];
                C[TM - 1][3][e] = cc11[8 + e];
              }
            }
          }

          if constexpr (WK > 1) {
            if (wk > 0) {
              for (short tm = 0; tm < TM; tm++)
                for (short t = 0; t < TN; t++)
                  for (short e = 0; e < 8; e++)
                    red[((wk - 1) * E + (tm * TN + t) * 8 + e) * 32 + simd_lid] = C[tm][t][e];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (wk != 0)
              return;
            for (int r = 1; r < WK; r++)
              for (short tm = 0; tm < TM; tm++)
                for (short t = 0; t < TN; t++)
                  for (short e = 0; e < 8; e++)
                    C[tm][t][e] += red[((r - 1) * E + (tm * TN + t) * 8 + e) * 32 + simd_lid];
          }

          for (short tm = 0; tm < TM; tm++)
            for (short i = 0; i < 2; i++) {
              const int m = tm * 16 + fm + i * 8;
              if (m < M)
                for (short t = 0; t < TN; t++)
                  for (short j = 0; j < 4; j++)
                    y[m * N + n0 + t * 16 + fn + j] = T(C[tm][t][i * 4 + j]);
            }
        }
        """

    /// Routes `model`'s 4-bit linear layers and tied output head to `matmul`
    /// for 5 to 32 rows; returns how many layers were replaced (0 when the
    /// GPU has no neural accelerators).
    @discardableResult
    static func install(in model: Module) -> Int {
        guard available else { return 0 }
        let updates = model.leafModules().flattened().compactMap { path, module -> (String, Module)? in
            if let layer = module as? QuantizedLinear, !(layer is FewRowQuantizedLinear), layer.globalScale == nil {
                return (path, FewRowQuantizedLinear(layer))
            }
            if let layer = module as? QuantizedEmbedding, !(layer is FewRowQuantizedEmbedding), layer.globalScale == nil {
                return (path, FewRowQuantizedEmbedding(layer))
            }
            return nil
        }
        model.update(modules: ModuleChildren.unflattened(updates))
        return updates.count
    }

    /// x (..., K) through the kernel when its rows fit, else nil.
    fileprivate static func apply(_ x: MLXArray, weight: MLXArray, scales: MLXArray, biases: MLXArray?, groupSize: Int, bits: Int, mode: QuantizationMode) -> MLXArray? {
        guard let biases, x.ndim >= 1 else { return nil }
        let k = x.dim(-1)
        let rows = x.size / max(1, k)
        guard supports(rows: rows, weight: weight, scales: scales, groupSize: groupSize, bits: bits, mode: mode),
              k == weight.dim(1) * 8 else { return nil }
        let y = matmul(x.reshaped(rows, k), weight, scales: scales, biases: biases)
        return y.reshaped(Array(x.shape.dropLast()) + [weight.dim(0)])
    }
}

/// A 4-bit linear layer whose 5–32-row products use `DictateSuperCleanupKernels`.
nonisolated final class FewRowQuantizedLinear: QuantizedLinear {
    init(_ other: QuantizedLinear) {
        super.init(weight: other.weight, bias: other.bias, scales: other.scales, biases: other.biases,
                   groupSize: other.groupSize, bits: other.bits, mode: other.mode)
        freeze()
    }

    override func callAsFunction(_ x: MLXArray) -> MLXArray {
        guard var result = DictateSuperCleanupKernels.apply(x, weight: weight, scales: scales, biases: biases,
                                                            groupSize: groupSize, bits: bits, mode: mode) else {
            return super.callAsFunction(x)
        }
        if let bias { result = result + bias }
        return result
    }
}

/// A 4-bit tied embedding whose output-head products of 5–32 rows use `DictateSuperCleanupKernels`.
nonisolated final class FewRowQuantizedEmbedding: QuantizedEmbedding {
    init(_ other: QuantizedEmbedding) {
        super.init(weight: other.weight, scales: other.scales, biases: other.biases,
                   groupSize: other.groupSize, bits: other.bits, mode: other.mode)
        freeze()
    }

    override func asLinear(_ x: MLXArray) -> MLXArray {
        DictateSuperCleanupKernels.apply(x, weight: weight, scales: scales, biases: biases,
                                         groupSize: groupSize, bits: bits, mode: mode) ?? super.asLinear(x)
    }
}
