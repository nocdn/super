#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

constant int EPI [[function_constant(0)]];
constant bool HAS_BIAS [[function_constant(1)]];
constant bool DEC_STEP [[function_constant(2)]];
constant bool NORM_ [[function_constant(4)]];

enum { EPI_STORE = 0, EPI_SWIGLU = 1, EPI_GLU = 2, EPI_SILU = 3, EPI_RESIDUAL = 4, EPI_FLOAT = 5 };

struct DecState { int pos, done, promptLen, maxLen, eos; };
struct GemmParams { int M, N, K; float scale; };
struct GemvParams { int N, K, M; float scale, eps; };
struct NormParams { int D; float eps; };
struct NormRopeParams { int rowStride, qHeads, kHeads, qOff, kOff, pos0, doRope; float eps; };

inline float silu(float x) { return x / (1.0f + exp(-x)); }
inline float sigmoid(float x) { return 1.0f / (1.0f + exp(-x)); }
inline bool skip_step(device const DecState *st) { return DEC_STEP && st->done != 0; }

// =====================================================================================================================
// 1. Frontend: 512-point radix-2 FFT mel filterbank, per-bin stats, shared-TG sub_conv0, depthwise conv, FP16 sub GEMM
// =====================================================================================================================

kernel void mel_frames_fft(device const float *audio [[buffer(0)]],
                           device const float *win [[buffer(1)]],
                           device const float *F [[buffer(2)]],
                           device float *mel [[buffer(3)]],
                           constant int2 &nt [[buffer(4)]],
                           constant float2 &pg [[buffer(5)]],
                           uint f [[threadgroup_position_in_grid]],
                           uint tid [[thread_index_in_threadgroup]])
{
    if (int(f) >= nt.y) return;
    constexpr int N = 512, HOP = 160, WIN = 400, LEFT = 56, NB = 257;
    threadgroup float re[N], im[N];
    const int n = nt.x;
    const int s0 = int(f) * HOP - 200;

    for (int u = 0; u < 2; ++u) {
        uint idx = tid + u * 256;
        uint rev = reverse_bits(idx) >> 23;
        float v = 0.0f;
        int wIdx = int(idx) - LEFT;
        if (wIdx >= 0 && wIdx < WIN) {
            int t = s0 + wIdx;
            if (t == 0) v = audio[0];
            else if (t > 0 && t < n) v = audio[t] - pg.x * audio[t - 1];
            v *= win[wIdx];
        }
        re[rev] = v;
        im[rev] = 0.0f;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (int stage = 0; stage < 9; ++stage) {
        int halfLen = 1 << stage;
        int block = tid >> stage;
        int j = tid & (halfLen - 1);
        int i0 = (block << (stage + 1)) + j;
        int i1 = i0 + halfLen;
        float angle = -M_PI_F * float(j) / float(halfLen);
        float c = cos(angle), s = sin(angle);
        float r0 = re[i0], m0 = im[i0];
        float r1 = re[i1], m1 = im[i1];
        float tr = r1 * c - m1 * s;
        float ti = r1 * s + m1 * c;
        re[i0] = r0 + tr; im[i0] = m0 + ti;
        re[i1] = r0 - tr; im[i1] = m0 - ti;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid < 256) re[tid] = re[tid] * re[tid] + im[tid] * im[tid];
    if (tid == 0) re[256] = re[256] * re[256] + im[256] * im[256];
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid < 128) {
        device const float *fb = F + tid * NB;
        float acc = 0.0f;
        for (int k = 0; k < NB; ++k) acc += re[k] * fb[k];
        mel[f * 128 + tid] = log(acc + pg.y);
    }
}

kernel void mel_stats(device const float *mel [[buffer(0)]],
                      device float2 *stats [[buffer(1)]],
                      constant int &T [[buffer(2)]],
                      constant float &eps [[buffer(3)]],
                      uint b [[threadgroup_position_in_grid]],
                      uint tid [[thread_index_in_threadgroup]],
                      uint lane [[thread_index_in_simdgroup]],
                      uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8];
    float s = 0;
    for (int t = tid; t < T; t += 256) s += mel[t * 128 + b];
    s = simd_sum(s);
    if (lane == 0) part[sg] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = 0;
    for (int g = 0; g < 8; ++g) total += part[g];
    const float mean = total / T;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float v = 0;
    for (int t = tid; t < T; t += 256) { const float d = mel[t * 128 + b] - mean; v += d * d; }
    v = simd_sum(v);
    if (lane == 0) part[sg] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        float var = 0;
        for (int g = 0; g < 8; ++g) var += part[g];
        stats[b] = float2(mean, 1.0f / (sqrt(var / (T - 1)) + eps));
    }
}

// First conv: 1 -> 256 channels, stride 2, then SiLU. Caches normalized mel[3][130] once per TG and 9 weights per channel.
kernel void sub_conv0_fast(device const float *mel [[buffer(0)]],
                           device const float *w [[buffer(1)]],
                           device const float *b [[buffer(2)]],
                           device half *y [[buffer(3)]],
                           constant int2 &dims [[buffer(4)]],
                           device const float2 *stats [[buffer(5)]],
                           uint t [[threadgroup_position_in_grid]],
                           uint c [[thread_index_in_threadgroup]])
{
    if (int(t) >= dims.y) return;
    threadgroup float m[3][130];
    for (int idx = c; idx < 3 * 130; idx += 256) {
        int dt = idx / 130, fi_pad = idx % 130;
        int ti = 2 * int(t) + dt - 1, fi = fi_pad - 1;
        float val = 0.0f;
        if (ti >= 0 && ti < dims.x && fi >= 0 && fi < 128) {
            float2 st = stats[fi];
            val = (mel[ti * 128 + fi] - st.x) * st.y;
        }
        m[dt][fi_pad] = val;
    }
    float wc[9];
    _Pragma("unroll")
    for (int k = 0; k < 9; ++k) wc[k] = w[c * 9 + k];
    float bc = b[c];
    threadgroup_barrier(mem_flags::mem_threadgroup);

    device half *yt = y + size_t(t) * 64 * 256 + c;
    for (int f = 0; f < 64; ++f) {
        int f0 = 2 * f;
        float acc = bc
            + wc[0] * m[0][f0] + wc[1] * m[0][f0 + 1] + wc[2] * m[0][f0 + 2]
            + wc[3] * m[1][f0] + wc[4] * m[1][f0 + 1] + wc[5] * m[1][f0 + 2]
            + wc[6] * m[2][f0] + wc[7] * m[2][f0 + 1] + wc[8] * m[2][f0 + 2];
        yt[f * 256] = half(silu(acc));
    }
}

kernel void sub_dw(device const half *x [[buffer(0)]],
                   device const float *w [[buffer(1)]],
                   device const float *b [[buffer(2)]],
                   device half *y [[buffer(3)]],
                   constant int3 &dims [[buffer(4)]],
                   uint3 gid [[thread_position_in_grid]])
{
    const int c = gid.x, f = gid.y, t = gid.z;
    const int Ti = dims.x, To = dims.y, Fi = dims.z, Fo = Fi / 2;
    if (t >= To || f >= Fo) return;
    float acc = b[c];
    for (int dt = 0; dt < 3; ++dt) {
        const int ti = 2 * t + dt - 1;
        if (ti < 0 || ti >= Ti) continue;
        for (int df = 0; df < 3; ++df) {
            const int fi = 2 * f + df - 1;
            if (fi < 0 || fi >= Fi) continue;
            acc += w[c * 9 + dt * 3 + df] * float(x[(ti * Fi + fi) * 256 + c]);
        }
    }
    y[(t * Fo + f) * 256 + c] = half(acc);
}

// FP16 GEMM for small subsampler pointwise & projection layers
template <int TM, int TN, int NSG>
kernel void gemm_fp16(device const half *X [[buffer(0)]],
                      device const half *W [[buffer(1)]],
                      device const float *bias [[buffer(2)]],
                      device void *out [[buffer(3)]],
                      constant GemmParams &p [[buffer(4)]],
                      uint2 tg [[threadgroup_position_in_grid]])
{
    const int n0 = tg.x * TN, m0 = tg.y * TM;
    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)W, dextents<int32_t, 2>(p.K, p.N));
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (n >= p.N || m >= p.M) continue;
        float y = acc[i] + (HAS_BIAS ? bias[n] : 0.0f);
        if (EPI == EPI_FLOAT) ((device float *)out)[m * p.N + n] = y;
        else ((device half *)out)[m * p.N + n] = half(EPI == EPI_SILU ? silu(y) : y);
    }
}

template [[host_name("gemm_fp16_64x32_4")]] kernel void gemm_fp16<64, 32, 4>(device const half *, device const half *, device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_fp16_64x64_4")]] kernel void gemm_fp16<64, 64, 4>(device const half *, device const half *, device const float *, device void *, constant GemmParams &, uint2);

// =====================================================================================================================
// 2. Load-time weight quantization kernels (INT8 encoder + block-32 interleaved paired + Q4-g32 decoder)
// =====================================================================================================================

kernel void quantize_rows_i8(device const half *W [[buffer(0)]],
                             device int8_t *Q [[buffer(1)]],
                             device float *S [[buffer(2)]],
                             constant int &K [[buffer(3)]],
                             uint row [[threadgroup_position_in_grid]],
                             uint tid [[thread_position_in_threadgroup]],
                             uint lane [[thread_index_in_simdgroup]],
                             uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8];
    device const half *w = W + size_t(row) * K;
    float mx = 0;
    for (int i = tid; i < K; i += 256) mx = max(mx, abs(float(w[i])));
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int g = 0; g < 8; ++g) M = max(M, part[g]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;
    device int8_t *qr = Q + size_t(row) * K;
    for (int i = tid; i < K; i += 256) qr[i] = int8_t(clamp(rint(float(w[i]) * inv), -127.0f, 127.0f));
    if (tid == 0) S[row] = M / 127.0f;
}

// Packs [gate(N), up(N)] into blocks of [gate(32), up(32)] so SwiGLU / GLU runs in 1 matmul2d pass instead of 2.
kernel void quantize_paired_i8(device const half *W [[buffer(0)]],
                               device int8_t *Q [[buffer(1)]],
                               device float *S [[buffer(2)]],
                               constant int2 &NK [[buffer(3)]],
                               uint dstRow [[threadgroup_position_in_grid]],
                               uint tid [[thread_position_in_threadgroup]],
                               uint lane [[thread_index_in_simdgroup]],
                               uint sg [[simdgroup_index_in_threadgroup]])
{
    const int N = NK.x, K = NK.y;
    const int block = dstRow / 64;
    const int within = dstRow % 64;
    const int srcRow = (within < 32) ? (block * 32 + within) : (N + block * 32 + (within - 32));
    threadgroup float part[8];
    device const half *w = W + size_t(srcRow) * K;
    float mx = 0;
    for (int i = tid; i < K; i += 256) mx = max(mx, abs(float(w[i])));
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int g = 0; g < 8; ++g) M = max(M, part[g]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;
    device int8_t *qr = Q + size_t(dstRow) * K;
    for (int i = tid; i < K; i += 256) qr[i] = int8_t(clamp(rint(float(w[i]) * inv), -127.0f, 127.0f));
    if (tid == 0) S[dstRow] = M / 127.0f;
}

// Q4 group-32 quantizer for decoder matrices: mode 0=normal, 1=interleaved paired gate/up, 2=vocab rowMap.
kernel void quantize_q4_g32(device const half *W [[buffer(0)]],
                            device uchar *Q [[buffer(1)]],
                            device half2 *SM [[buffer(2)]],
                            device const int *rowMap [[buffer(3)]],
                            constant int3 &params [[buffer(4)]],  // (N_half_or_out, K, mode)
                            uint2 gid [[thread_position_in_grid]]) // (g in 0..<(K/32), dstRow)
{
    const int N = params.x, K = params.y, mode = params.z;
    const int G = K / 32, g = gid.x, dstRow = gid.y;
    if (g >= G) return;
    int srcRow;
    if (mode == 0) srcRow = dstRow;
    else if (mode == 1) srcRow = (dstRow & 1) == 0 ? (dstRow >> 1) : (N + (dstRow >> 1));
    else srcRow = rowMap[dstRow];

    device const half *w = W + size_t(srcRow) * K + g * 32;
    float lo = 65504.0f, hi = -65504.0f;
    for (int j = 0; j < 32; ++j) { lo = min(lo, float(w[j])); hi = max(hi, float(w[j])); }
    const half2 m = half2(half((hi - lo) / 15.0f), half(lo));
    const float scale = float(m.x), offset = float(m.y), inv = scale > 0 ? 1.0f / scale : 0.0f;
    device uchar *q = Q + (size_t(dstRow) * G + g) * 16;
    for (int j = 0; j < 16; ++j) {
        const int a = int(clamp(rint((float(w[j]) - offset) * inv), 0.0f, 15.0f));
        const int b = int(clamp(rint((float(w[j + 16]) - offset) * inv), 0.0f, 15.0f));
        q[j] = uchar(a | (b << 4));
    }
    SM[size_t(dstRow) * G + g] = m;
}

// =====================================================================================================================
// 3. Encoder W8A8 (M5+ INT8 tensor units) and W8A16 (M2/M3/M4 fallback) GEMMs: TG epilogue + 1-run paired + swizzle
// =====================================================================================================================

template <int TM, int TN, int NSG>
kernel void w8a8_tgepi(device const int8_t *X [[buffer(0)]],
                       device const int8_t *W [[buffer(1)]],
                       device const float *xScale [[buffer(2)]],
                       device const float *wScale [[buffer(3)]],
                       device const float *bias [[buffer(4)]],
                       device void *Y [[buffer(5)]],
                       constant GemmParams &p [[buffer(6)]],
                       uint2 tg [[threadgroup_position_in_grid]],
                       uint tid [[thread_index_in_threadgroup]])
{
    const int m0 = tg.x * TM, n0 = tg.y * TN;
    threadgroup int32_t tmp[TM * TN];
    auto tX = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)W, dextents<int32_t, 2>(p.K, p.N));
    auto tO = tensor<threadgroup int32_t, extents<int32_t, TN, TM>, tensor_inline>(tmp, extents<int32_t, TN, TM>());
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    op.run(mX, mW, tO);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TPG = NSG * 32;
    for (int i = tid * 4; i < TM * TN; i += TPG * 4) {
        int r = i / TN, c = i % TN;
        int m = m0 + r, n = n0 + c;
        if (m < p.M && n + 3 < p.N) {
            float4 a = float4(*(threadgroup int4 *)(tmp + i));
            float4 ws = *(device const float4 *)(wScale + n);
            float4 v = a * (xScale[m] * ws);
            if (HAS_BIAS) v += *(device const float4 *)(bias + n);
            if (EPI == EPI_RESIDUAL) {
                device float4 *yp = (device float4 *)((device float *)Y + size_t(m) * p.N + n);
                *yp += p.scale * v;
            } else if (EPI == EPI_FLOAT) {
                *(device float4 *)((device float *)Y + size_t(m) * p.N + n) = v;
            } else {
                *(device half4 *)((device half *)Y + size_t(m) * p.N + n) = half4(v);
            }
        } else if (m < p.M) {
            for (int u = 0; u < 4 && n + u < p.N; ++u) {
                float v = float(tmp[i + u]) * xScale[m] * wScale[n + u];
                if (HAS_BIAS) v += bias[n + u];
                if (EPI == EPI_RESIDUAL) ((device float *)Y)[size_t(m) * p.N + n + u] += p.scale * v;
                else if (EPI == EPI_FLOAT) ((device float *)Y)[size_t(m) * p.N + n + u] = v;
                else ((device half *)Y)[size_t(m) * p.N + n + u] = half(v);
            }
        }
    }
}

template <int TM, int NSG>
kernel void w8a8_paired_1run(device const int8_t *X [[buffer(0)]],
                             device const int8_t *W [[buffer(1)]],
                             device const float *xScale [[buffer(2)]],
                             device const float *wScale [[buffer(3)]],
                             device const float *bias [[buffer(4)]],
                             device half *Y [[buffer(5)]],
                             constant GemmParams &p [[buffer(6)]],
                             uint2 tg [[threadgroup_position_in_grid]],
                             uint tid [[thread_index_in_threadgroup]])
{
    constexpr int TN = 64, HALF_N = 32;
    const int m0 = tg.x * TM, n0 = tg.y * HALF_N;
    threadgroup int32_t tmp[TM * TN];
    auto tX = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)W, dextents<int32_t, 2>(p.K, 2 * p.N));
    auto tO = tensor<threadgroup int32_t, extents<int32_t, TN, TM>, tensor_inline>(tmp, extents<int32_t, TN, TM>());
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0 * 2);
    op.run(mX, mW, tO);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TPG = NSG * 32;
    for (int i = tid * 4; i < TM * HALF_N; i += TPG * 4) {
        int r = i / HALF_N, c = i % HALF_N;
        int m = m0 + r, n = n0 + c;
        if (m < p.M && n + 3 < p.N) {
            float xs = xScale[m];
            float4 a = float4(*(threadgroup int4 *)(tmp + r * TN + c)) * (xs * *(device const float4 *)(wScale + n0 * 2 + c));
            float4 b = float4(*(threadgroup int4 *)(tmp + r * TN + HALF_N + c)) * (xs * *(device const float4 *)(wScale + n0 * 2 + HALF_N + c));
            if (HAS_BIAS) {
                a += *(device const float4 *)(bias + n);
                b += *(device const float4 *)(bias + p.N + n);
            }
            float4 outv = (EPI == EPI_SWIGLU) ? ((a / (1.0f + exp(-a))) * b) : (a / (1.0f + exp(-b)));
            *(device half4 *)(Y + size_t(m) * p.N + n) = half4(outv);
        }
    }
}

template <int TM, int TN, int NSG>
kernel void w8a16_tgepi(device const half *X [[buffer(0)]],
                        device const int8_t *W [[buffer(1)]],
                        device const float *wScale [[buffer(2)]],
                        device const float *bias [[buffer(3)]],
                        device void *Y [[buffer(4)]],
                        constant GemmParams &p [[buffer(5)]],
                        uint2 tg [[threadgroup_position_in_grid]],
                        uint tid [[thread_index_in_threadgroup]])
{
    const int m0 = tg.x * TM, n0 = tg.y * TN;
    threadgroup float tmp[TM * TN];
    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)W, dextents<int32_t, 2>(p.K, p.N));
    auto tO = tensor<threadgroup float, extents<int32_t, TN, TM>, tensor_inline>(tmp, extents<int32_t, TN, TM>());
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    op.run(mX, mW, tO);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TPG = NSG * 32;
    for (int i = tid * 4; i < TM * TN; i += TPG * 4) {
        int r = i / TN, c = i % TN;
        int m = m0 + r, n = n0 + c;
        if (m < p.M && n + 3 < p.N) {
            float4 v = *(threadgroup float4 *)(tmp + i) * *(device const float4 *)(wScale + n);
            if (HAS_BIAS) v += *(device const float4 *)(bias + n);
            if (EPI == EPI_RESIDUAL) {
                device float4 *yp = (device float4 *)((device float *)Y + size_t(m) * p.N + n);
                *yp += p.scale * v;
            } else if (EPI == EPI_FLOAT) {
                *(device float4 *)((device float *)Y + size_t(m) * p.N + n) = v;
            } else {
                *(device half4 *)((device half *)Y + size_t(m) * p.N + n) = half4(v);
            }
        } else if (m < p.M) {
            for (int u = 0; u < 4 && n + u < p.N; ++u) {
                float v = tmp[i + u] * wScale[n + u];
                if (HAS_BIAS) v += bias[n + u];
                if (EPI == EPI_RESIDUAL) ((device float *)Y)[size_t(m) * p.N + n + u] += p.scale * v;
                else if (EPI == EPI_FLOAT) ((device float *)Y)[size_t(m) * p.N + n + u] = v;
                else ((device half *)Y)[size_t(m) * p.N + n + u] = half(v);
            }
        }
    }
}

template <int TM, int NSG>
kernel void w8a16_paired_1run(device const half *X [[buffer(0)]],
                              device const int8_t *W [[buffer(1)]],
                              device const float *wScale [[buffer(2)]],
                              device const float *bias [[buffer(3)]],
                              device half *Y [[buffer(4)]],
                              constant GemmParams &p [[buffer(5)]],
                              uint2 tg [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]])
{
    constexpr int TN = 64, HALF_N = 32;
    const int m0 = tg.x * TM, n0 = tg.y * HALF_N;
    threadgroup float tmp[TM * TN];
    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)W, dextents<int32_t, 2>(p.K, 2 * p.N));
    auto tO = tensor<threadgroup float, extents<int32_t, TN, TM>, tensor_inline>(tmp, extents<int32_t, TN, TM>());
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0 * 2);
    op.run(mX, mW, tO);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TPG = NSG * 32;
    for (int i = tid * 4; i < TM * HALF_N; i += TPG * 4) {
        int r = i / HALF_N, c = i % HALF_N;
        int m = m0 + r, n = n0 + c;
        if (m < p.M && n + 3 < p.N) {
            float4 a = *(threadgroup float4 *)(tmp + r * TN + c) * *(device const float4 *)(wScale + n0 * 2 + c);
            float4 b = *(threadgroup float4 *)(tmp + r * TN + HALF_N + c) * *(device const float4 *)(wScale + n0 * 2 + HALF_N + c);
            if (HAS_BIAS) {
                a += *(device const float4 *)(bias + n);
                b += *(device const float4 *)(bias + p.N + n);
            }
            float4 outv = (EPI == EPI_SWIGLU) ? ((a / (1.0f + exp(-a))) * b) : (a / (1.0f + exp(-b)));
            *(device half4 *)(Y + size_t(m) * p.N + n) = half4(outv);
        }
    }
}

#define I_TGE(TM, TN, NSG) \
template [[host_name("w8a8_tge_" #TM "x" #TN "_" #NSG)]] kernel void w8a8_tgepi<TM, TN, NSG>(device const int8_t *, device const int8_t *, device const float *, device const float *, device const float *, device void *, constant GemmParams &, uint2, uint); \
template [[host_name("w8a16_tge_" #TM "x" #TN "_" #NSG)]] kernel void w8a16_tgepi<TM, TN, NSG>(device const half *, device const int8_t *, device const float *, device const float *, device void *, constant GemmParams &, uint2, uint);

I_TGE(16, 32, 2)
I_TGE(16, 32, 4)
I_TGE(32, 64, 2)
I_TGE(64, 32, 2)
I_TGE(64, 64, 4)

template [[host_name("w8a8_p1_32x64_4")]]  kernel void w8a8_paired_1run<32, 4>(device const int8_t *, device const int8_t *, device const float *, device const float *, device const float *, device half *, constant GemmParams &, uint2, uint);
template [[host_name("w8a8_p1_64x64_4")]]  kernel void w8a8_paired_1run<64, 4>(device const int8_t *, device const int8_t *, device const float *, device const float *, device const float *, device half *, constant GemmParams &, uint2, uint);
template [[host_name("w8a16_p1_32x64_4")]] kernel void w8a16_paired_1run<32, 4>(device const half *, device const int8_t *, device const float *, device const float *, device half *, constant GemmParams &, uint2, uint);
template [[host_name("w8a16_p1_64x64_4")]] kernel void w8a16_paired_1run<64, 4>(device const half *, device const int8_t *, device const float *, device const float *, device half *, constant GemmParams &, uint2, uint);

// =====================================================================================================================
// 4. Encoder norms, quantization, depthwise conv, RoPE, Metal 4 FlashAttention, and batched INT8 cross-KV projection
// =====================================================================================================================

template <int D, int NSG>
kernel void rmsnorm_q8_fast(device const float *x [[buffer(0)]],
                            device const float *w [[buffer(1)]],
                            device int8_t *y [[buffer(2)]],
                            device float *rowScale [[buffer(3)]],
                            constant float &eps [[buffer(4)]],
                            uint row [[threadgroup_position_in_grid]],
                            uint tid [[thread_position_in_threadgroup]],
                            uint lane [[thread_index_in_simdgroup]],
                            uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int TPG = NSG * 32, VEC = D / 4, PER = (VEC + TPG - 1) / TPG;
    threadgroup float part[NSG], peak[NSG];  // separate: a slot must not be rewritten while another simdgroup still reads it
    device const float4 *xr = (device const float4 *)(x + size_t(row) * D);
    device const float4 *wr = (device const float4 *)w;
    float4 xv[PER], wv[PER];
    float ss = 0;
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) { float4 v = xr[idx]; xv[u] = v; wv[u] = wr[idx]; ss += dot(v, v); }
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float tot = 0;
    for (int s = 0; s < NSG; ++s) tot += part[s];
    const float r = rsqrt(tot / D + eps);

    float mx = 0;
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) {
            xv[u] = xv[u] * (r * wv[u]);
            float4 a = abs(xv[u]);
            mx = max(mx, max(max(a.x, a.y), max(a.z, a.w)));
        }
    }
    mx = simd_max(mx);
    if (lane == 0) peak[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int s = 0; s < NSG; ++s) M = max(M, peak[s]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;

    device char4 *yr = (device char4 *)(y + size_t(row) * D);
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) yr[idx] = char4(clamp(rint(xv[u] * inv), -127.0f, 127.0f));
    }
    if (tid == 0) rowScale[row] = M / 127.0f;
}

// Single-pass register-cached RMSNorm -> half (used when W8A16 path is selected)
template <int D, int NSG>
kernel void rmsnorm_f16_fast(device const float *x [[buffer(0)]],
                             device const float *w [[buffer(1)]],
                             device half *y [[buffer(2)]],
                             constant float &eps [[buffer(3)]],
                             uint row [[threadgroup_position_in_grid]],
                             uint tid [[thread_position_in_threadgroup]],
                             uint lane [[thread_index_in_simdgroup]],
                             uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int TPG = NSG * 32, VEC = D / 4, PER = (VEC + TPG - 1) / TPG;
    threadgroup float part[NSG];
    device const float4 *xr = (device const float4 *)(x + size_t(row) * D);
    device const float4 *wr = (device const float4 *)w;
    float4 xv[PER], wv[PER];
    float ss = 0;
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) { float4 v = xr[idx]; xv[u] = v; wv[u] = wr[idx]; ss += dot(v, v); }
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float tot = 0;
    for (int s = 0; s < NSG; ++s) tot += part[s];
    const float r = rsqrt(tot / D + eps);

    device half4 *yr = (device half4 *)(y + size_t(row) * D);
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) yr[idx] = half4(xv[u] * (r * wv[u]));
    }
}

template <int K, int NSG>
kernel void quant_q8_fast(device const half *x [[buffer(0)]],
                          device int8_t *y [[buffer(1)]],
                          device float *rowScale [[buffer(2)]],
                          uint row [[threadgroup_position_in_grid]],
                          uint tid [[thread_position_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int TPG = NSG * 32, VEC = K / 4, PER = (VEC + TPG - 1) / TPG;
    threadgroup float part[NSG];
    device const half4 *xr = (device const half4 *)(x + size_t(row) * K);
    half4 xv[PER];
    half4 amax = 0;
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) { half4 v = xr[idx]; xv[u] = v; amax = max(amax, abs(v)); }
    }
    float mx = max(max(float(amax.x), float(amax.y)), max(float(amax.z), float(amax.w)));
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int s = 0; s < NSG; ++s) M = max(M, part[s]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;

    device char4 *yr = (device char4 *)(y + size_t(row) * K);
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) yr[idx] = char4(clamp(rint(float4(xv[u]) * inv), -127.0f, 127.0f));
    }
    if (tid == 0) rowScale[row] = M / 127.0f;
}

template <int D, int NSG>
kernel void dwconv_silu_q8(device const half *x [[buffer(0)]],
                           device const float *w [[buffer(1)]],
                           device const float *b [[buffer(2)]],
                           device int8_t *y [[buffer(3)]],
                           device float *rowScale [[buffer(4)]],
                           constant int &T [[buffer(5)]],
                           uint t [[threadgroup_position_in_grid]],
                           uint tid [[thread_position_in_threadgroup]],
                           uint lane [[thread_index_in_simdgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int TPG = NSG * 32, VEC = D / 4, PER = (VEC + TPG - 1) / TPG;
    threadgroup float part[NSG];
    float4 yv[PER];
    float mx = 0;
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) {
            int c0 = idx * 4;
            float4 acc = *(device const float4 *)(b + c0);
            for (int k = 0; k < 9; ++k) {
                int s = int(t) + k - 4;
                if (s >= 0 && s < T) {
                    float4 xv = float4(*(device const half4 *)(x + size_t(s) * D + c0));
                    float4 wv = float4(w[(c0 + 0) * 9 + k], w[(c0 + 1) * 9 + k], w[(c0 + 2) * 9 + k], w[(c0 + 3) * 9 + k]);
                    acc += xv * wv;
                }
            }
            float4 sv = acc / (1.0f + exp(-acc));
            yv[u] = sv;
            float4 a = abs(sv);
            mx = max(mx, max(max(a.x, a.y), max(a.z, a.w)));
        }
    }
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int s = 0; s < NSG; ++s) M = max(M, part[s]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;

    device char4 *yr = (device char4 *)(y + size_t(t) * D);
    _Pragma("unroll")
    for (int u = 0; u < PER; ++u) {
        int idx = tid + u * TPG;
        if (idx < VEC) yr[idx] = char4(clamp(rint(yv[u] * inv), -127.0f, 127.0f));
    }
    if (tid == 0) rowScale[t] = M / 127.0f;
}

// FP16 depthwise conv + SiLU (used when W8A16 path is selected)
kernel void dwconv_silu_f16(device const half *x [[buffer(0)]],
                            device const float *w [[buffer(1)]],
                            device const float *b [[buffer(2)]],
                            device half *y [[buffer(3)]],
                            constant int2 &dims [[buffer(4)]],
                            uint2 gid [[thread_position_in_grid]])
{
    const int c = gid.x, t = gid.y, T = dims.x, D = dims.y;
    if (c >= D || t >= T) return;
    float acc = b[c];
    for (int k = 0; k < 9; ++k) {
        const int s = t + k - 4;
        if (s >= 0 && s < T) acc += w[c * 9 + k] * float(x[size_t(s) * D + c]);
    }
    y[size_t(t) * D + c] = half(silu(acc));
}

template <int HD>
kernel void qk_norm_rope(device half *buf [[buffer(0)]],
                         device const float *qw [[buffer(1)]],
                         device const float *kw [[buffer(2)]],
                         device const float *cosT [[buffer(3)]],
                         device const float *sinT [[buffer(4)]],
                         constant NormRopeParams &p [[buffer(5)]],
                         uint2 tg [[threadgroup_position_in_grid]],
                         uint lane [[thread_index_in_simdgroup]])
{
    constexpr int PER = HD / 32, HALF = HD / 2;
    threadgroup float tmp[HD];
    const int row = tg.x, h = tg.y;
    const bool isQ = h < p.qHeads;
    const int hi = isQ ? h : h - p.qHeads;
    device half *v = buf + size_t(row) * p.rowStride + (isQ ? p.qOff : p.kOff) + hi * HD;
    device const float *w = isQ ? qw : kw;
    float x[PER], ss = 0;
    for (int i = 0; i < PER; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + p.eps);
    for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; x[i] *= r * w[d]; tmp[d] = x[i]; }
    if (!p.doRope) {
        for (int i = 0; i < PER; ++i) v[lane + 32 * i] = half(x[i]);
        return;
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    const int pos = p.pos0 + row;
    for (int i = 0; i < PER; ++i) {
        const int d = lane + 32 * i, f = d % HALF;
        const float c = cosT[pos * HALF + f], s = sinT[pos * HALF + f];
        v[d] = half(x[i] * c + (d < HALF ? -tmp[d + HALF] : tmp[d - HALF]) * s);
    }
}

// Direct device-strided Metal 4 FlashAttention (32x64 tile, 4 simdgroups, in-register O rescale)
template <int HD, int BQ, int BK, int NSG>
kernel void attn_mpp_dev(device const half *qkv [[buffer(0)]],
                         device half *out [[buffer(1)]],
                         constant int &T [[buffer(2)]],
                         uint2 tg [[threadgroup_position_in_grid]],
                         uint tid [[thread_index_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int D = 8 * HD, ST = 3 * D;
    const int h = tg.y, q0 = tg.x * BQ;
    threadgroup float scores[BQ * BK];
    threadgroup half probs[BQ * BK];
    threadgroup float rowM[BQ], rowL[BQ], rowCorr[BQ];
    if (tid < BQ) { rowM[tid] = -1e30f; rowL[tid] = 0.0f; }

    const array<int32_t, 2> st = {1, ST};
    auto tQ = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)(qkv + h * HD), dextents<int32_t, 2>(HD, T), st);
    auto tK = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)(qkv + D + h * HD), dextents<int32_t, 2>(HD, T), st);
    auto tV = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)(qkv + 2 * D + h * HD), dextents<int32_t, 2>(HD, T), st);
    auto tS = tensor<threadgroup float, extents<int32_t, BK, BQ>, tensor_inline>(scores, extents<int32_t, BK, BQ>());
    auto tP = tensor<threadgroup half, extents<int32_t, BK, BQ>, tensor_inline>(probs, extents<int32_t, BK, BQ>());

    constexpr auto descQK = matmul2d_descriptor(BQ, BK, HD, false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<descQK, execution_simdgroups<NSG>> opQK;
    constexpr auto descPV = matmul2d_descriptor(BQ, HD, BK, false, false, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<descPV, execution_simdgroups<NSG>> opPV;

    auto mQ = tQ.slice(0, q0);
    auto O = opPV.template get_destination_cooperative_tensor<decltype(tP), decltype(tV), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < O.get_capacity(); ++i)
        if (O.is_valid_element(i)) O[i] = 0.0f;

    const float scale = rsqrt(float(HD));
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (int k0 = 0; k0 < T; k0 += BK) {
        auto mK = tK.slice(0, k0);
        opQK.run(mQ, mK, tS);
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (int r = sg; r < BQ; r += NSG) {
            float m_old = rowM[r];
            float mx = -1e30f;
            float sv[BK / 32];
            _Pragma("unroll")
            for (int u = 0; u < BK / 32; ++u) {
                int c = lane + u * 32;
                float val = (k0 + c < T) ? scores[r * BK + c] * scale : -1e30f;
                sv[u] = val;
                mx = max(mx, val);
            }
            mx = simd_max(mx);
            float mn = max(m_old, mx);
            float corr = exp(m_old - mn);
            float sum = 0.0f;
            _Pragma("unroll")
            for (int u = 0; u < BK / 32; ++u) {
                int c = lane + u * 32;
                float pk = (k0 + c < T) ? exp(sv[u] - mn) : 0.0f;
                probs[r * BK + c] = half(pk);
                sum += pk;
            }
            sum = simd_sum(sum);
            if (lane == 0) { rowM[r] = mn; rowL[r] = rowL[r] * corr + sum; rowCorr[r] = corr; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (k0 > 0) {
            _Pragma("unroll")
            for (uint16_t i = 0; i < O.get_capacity(); ++i) {
                if (!O.is_valid_element(i)) continue;
                auto idx = O.get_multidimensional_index(i);
                O[i] *= rowCorr[idx[1]];
            }
        }
        auto mV = tV.slice(0, k0);
        opPV.run(tP, mV, O);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    _Pragma("unroll")
    for (uint16_t i = 0; i < O.get_capacity(); ++i) {
        if (!O.is_valid_element(i)) continue;
        auto idx = O.get_multidimensional_index(i);
        int d = idx[0], r = idx[1], t = q0 + r;
        if (t < T) out[size_t(t) * D + h * HD + d] = half(O[i] / rowL[r]);
    }
}

// Batched cross-KV RMSNorm + head-contiguous transpose + per-frame INT8 quantization for all L decoder layers.
kernel void cross_kv_norm_q8(device const half *raw [[buffer(0)]],
                             device const float *knAll [[buffer(1)]],
                             device int8_t *Kq [[buffer(2)]],
                             device int8_t *Vq [[buffer(3)]],
                             device half2 *sc [[buffer(4)]],
                             constant int2 &TL [[buffer(5)]],
                             constant float &eps [[buffer(6)]],
                             uint2 tg [[threadgroup_position_in_grid]],
                             uint lane [[thread_index_in_simdgroup]])
{
    const int t = tg.x, lh = tg.y, T = TL.x, L = TL.y;
    const int l = lh >> 3, h = lh & 7;
    const size_t base = size_t(t) * (L * 2048) + l * 2048;
    device const half4 *kp = (device const half4 *)(raw + base + h * 128);
    device const half4 *vp = (device const half4 *)(raw + base + 1024 + h * 128);
    device const float4 *kn = (device const float4 *)(knAll + l * 128);

    float4 kf = float4(kp[lane]);
    float ss = simd_sum(dot(kf, kf));
    float r = rsqrt(ss / 128.0f + eps);
    kf *= r * kn[lane];
    float4 ka = abs(kf);
    float kmx = simd_max(max(max(ka.x, ka.y), max(ka.z, ka.w)));
    float kinv = kmx > 0 ? 127.0f / kmx : 0.0f;

    float4 vf = float4(vp[lane]);
    float4 va = abs(vf);
    float vmx = simd_max(max(max(va.x, va.y), max(va.z, va.w)));
    float vinv = vmx > 0 ? 127.0f / vmx : 0.0f;

    const size_t dst = (size_t(lh) * T + t) * 128;
    ((device char4 *)(Kq + dst))[lane] = char4(clamp(rint(kf * kinv), -127.0f, 127.0f));
    ((device char4 *)(Vq + dst))[lane] = char4(clamp(rint(vf * vinv), -127.0f, 127.0f));
    if (lane == 0) sc[size_t(lh) * T + t] = half2(half(kmx / 127.0f), half(vmx / 127.0f));
}

template [[host_name("rmsnorm_q8_1280")]]  kernel void rmsnorm_q8_fast<1280, 2>(device const float *, device const float *, device int8_t *, device float *, constant float &, uint, uint, uint, uint);
template [[host_name("rmsnorm_q8_768")]]   kernel void rmsnorm_q8_fast<768, 2>(device const float *, device const float *, device int8_t *, device float *, constant float &, uint, uint, uint, uint);
template [[host_name("rmsnorm_f16_1280")]] kernel void rmsnorm_f16_fast<1280, 2>(device const float *, device const float *, device half *, constant float &, uint, uint, uint, uint);
template [[host_name("rmsnorm_f16_768")]]  kernel void rmsnorm_f16_fast<768, 2>(device const float *, device const float *, device half *, constant float &, uint, uint, uint, uint);
template [[host_name("quant_q8_3840")]]    kernel void quant_q8_fast<3840, 8>(device const half *, device int8_t *, device float *, uint, uint, uint, uint);
template [[host_name("quant_q8_1280")]]    kernel void quant_q8_fast<1280, 2>(device const half *, device int8_t *, device float *, uint, uint, uint, uint);
template [[host_name("quant_q8_2304")]]    kernel void quant_q8_fast<2304, 4>(device const half *, device int8_t *, device float *, uint, uint, uint, uint);
template [[host_name("quant_q8_768")]]     kernel void quant_q8_fast<768, 2>(device const half *, device int8_t *, device float *, uint, uint, uint, uint);
template [[host_name("dwconv_silu_q8_1280")]] kernel void dwconv_silu_q8<1280, 2>(device const half *, device const float *, device const float *, device int8_t *, device float *, constant int &, uint, uint, uint, uint);
template [[host_name("dwconv_silu_q8_768")]]  kernel void dwconv_silu_q8<768, 2>(device const half *, device const float *, device const float *, device int8_t *, device float *, constant int &, uint, uint, uint, uint);
template [[host_name("qk_norm_rope160")]]  kernel void qk_norm_rope<160>(device half *, device const float *, device const float *, device const float *, device const float *, constant NormRopeParams &, uint2, uint);
template [[host_name("qk_norm_rope96")]]   kernel void qk_norm_rope<96>(device half *, device const float *, device const float *, device const float *, device const float *, constant NormRopeParams &, uint2, uint);
template [[host_name("attn_dev_160")]]     kernel void attn_mpp_dev<160, 32, 64, 4>(device const half *, device half *, constant int &, uint2, uint, uint, uint);
template [[host_name("attn_dev_96")]]      kernel void attn_mpp_dev<96, 32, 64, 4>(device const half *, device half *, constant int &, uint2, uint, uint, uint);

// =====================================================================================================================
// 5. Decoder kernels: zero-barrier half4 Q4-g32 GEMV, fused head partial argmax, DA_SG=16 self-attn, INT8 cross-attn
// =====================================================================================================================

kernel void dec_embed(device const half *E [[buffer(0)]],
                      device const int *tokens [[buffer(1)]],
                      device float *x [[buffer(2)]],
                      device const DecState *st [[buffer(3)]],
                      constant int &M [[buffer(4)]],
                      uint i [[thread_position_in_grid]])
{
    if (st->done) return;
    const int row = i / 1024, d = i % 1024;
    x[i] = float(E[tokens[st->pos - (M - 1) + row] * 1024 + d]);
}

// Zero-barrier Q4-g32 half4 GEMV for single-token decode (interleaved paired SwiGLU & optional fused partial argmax).
template <int GV_ROWS, bool ARGMAX_OUT>
kernel void dec_gemv_q4(device const uint4 *W [[buffer(0)]],
                        device const void *xin [[buffer(1)]],
                        device const half2 *sm [[buffer(2)]],
                        device void *out [[buffer(3)]],
                        device float *partVal [[buffer(4)]],
                        device int *partIdx [[buffer(5)]],
                        constant GemvParams &p [[buffer(6)]],
                        device const DecState *st [[buffer(7)]],
                        device const float *normW [[buffer(8)]],
                        uint tg [[threadgroup_position_in_grid]],
                        uint tid [[thread_index_in_threadgroup]],
                        uint lane [[thread_index_in_simdgroup]],
                        uint sg [[simdgroup_index_in_threadgroup]],
                        uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    const bool paired = (EPI == EPI_SWIGLU);
    const int row0 = (tg * nsg + sg) * GV_ROWS;
    const int G = p.K / 32;

    float bestV = -INFINITY;
    int bestI = 0;

    if (row0 < p.N) {
        float acc[GV_ROWS], acc2[GV_ROWS], ss = 0;
        for (int r = 0; r < GV_ROWS; ++r) { acc[r] = 0; acc2[r] = 0; }

        for (int g = lane; g < G; g += 32) {
            half4 xh[8];
            float xsum;
            if (NORM_) {
                device const float4 *xp = (device const float4 *)((device const float *)xin + g * 32);
                device const float4 *nw = (device const float4 *)(normW + g * 32);
                float4 s4 = 0;
                _Pragma("unroll")
                for (int i = 0; i < 8; ++i) {
                    float4 v = xp[i];
                    ss += dot(v, v);
                    v *= nw[i];
                    xh[i] = half4(v);
                    s4 += v;
                }
                xsum = s4.x + s4.y + s4.z + s4.w;
            } else {
                device const half4 *xp = (device const half4 *)((device const half *)xin + g * 32);
                half4 s4 = 0;
                _Pragma("unroll")
                for (int i = 0; i < 8; ++i) {
                    half4 v = xp[i];
                    xh[i] = v;
                    s4 += v;
                }
                xsum = float(s4.x) + float(s4.y) + float(s4.z) + float(s4.w);
            }

            _Pragma("unroll")
            for (int r = 0; r < GV_ROWS; ++r) {
                int rIdx = row0 + r;
                if (rIdx >= p.N) continue;
                for (int half_ = 0; half_ < (paired ? 2 : 1); ++half_) {
                    const int row = paired ? (rIdx * 2 + half_) : rIdx;
                    const uint4 w = W[size_t(row) * G + g];
                    const half2 m = sm[size_t(row) * G + g];
                    const uchar4 b0 = as_type<uchar4>(w.x), b1 = as_type<uchar4>(w.y), b2 = as_type<uchar4>(w.z), b3 = as_type<uchar4>(w.w);
                    half dh = dot(half4(b0 & 15), xh[0]) + dot(half4(b1 & 15), xh[1])
                            + dot(half4(b2 & 15), xh[2]) + dot(half4(b3 & 15), xh[3])
                            + dot(half4(b0 >> 4), xh[4]) + dot(half4(b1 >> 4), xh[5])
                            + dot(half4(b2 >> 4), xh[6]) + dot(half4(b3 >> 4), xh[7]);
                    const float val = float(m.x) * float(dh) + float(m.y) * xsum;
                    if (half_ == 0) acc[r] += val; else acc2[r] += val;
                }
            }
        }
        const float inv = NORM_ ? rsqrt(simd_sum(ss) / p.K + p.eps) : 1.0f;
        _Pragma("unroll")
        for (int r = 0; r < GV_ROWS; ++r) {
            int rIdx = row0 + r;
            if (rIdx >= p.N) continue;
            const float a = simd_sum(acc[r]) * inv;
            const float b = paired ? simd_sum(acc2[r]) * inv : 0.0f;
            if (lane == 0) {
                if (ARGMAX_OUT) {
                    if (a > bestV || (a == bestV && rIdx < bestI)) { bestV = a; bestI = rIdx; }
                } else if (paired) {
                    ((device half *)out)[rIdx] = half(silu(a) * b);
                } else if (EPI == EPI_RESIDUAL) {
                    ((device float *)out)[rIdx] += a;
                } else {
                    ((device half *)out)[rIdx] = half(a);
                }
            }
        }
    }

    if (ARGMAX_OUT) {
        threadgroup float sgV[16];
        threadgroup int sgI[16];
        if (lane == 0) { sgV[sg] = bestV; sgI[sg] = bestI; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0) {
            float bv = sgV[0]; int bi = sgI[0];
            for (uint s = 1; s < nsg; ++s) {
                if (sgV[s] > bv || (sgV[s] == bv && sgI[s] < bi)) { bv = sgV[s]; bi = sgI[s]; }
            }
            partVal[tg] = bv;
            partIdx[tg] = bi;
        }
    }
}

// Multi-row prompt Q4-g32 GEMV (up to 8 prompt tokens in step 0; loads each weight row once across all prompt rows).
kernel void dec_gemv_q4_rows(device const uint4 *W [[buffer(0)]],
                             device const void *xin [[buffer(1)]],
                             device const half2 *sm [[buffer(2)]],
                             device void *out [[buffer(3)]],
                             constant GemvParams &p [[buffer(4)]],
                             device const DecState *st [[buffer(5)]],
                             device const float *normW [[buffer(6)]],
                             uint tg [[threadgroup_position_in_grid]],
                             uint lane [[thread_index_in_simdgroup]],
                             uint sg [[simdgroup_index_in_threadgroup]],
                             uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    const bool paired = (EPI == EPI_SWIGLU);
    const int row0 = tg * nsg + sg;
    if (row0 >= p.N) return;
    const int G = p.K / 32;
    float acc[8], acc2[8], ss[8];
    for (int v = 0; v < p.M; ++v) { acc[v] = 0; acc2[v] = 0; ss[v] = 0; }
    for (int g = lane; g < G; g += 32) {
        const int rowA = paired ? (row0 * 2) : row0;
        const uint4 w0 = W[size_t(rowA) * G + g];
        const half2 m0 = sm[size_t(rowA) * G + g];
        const uchar4 a0 = as_type<uchar4>(w0.x), a1 = as_type<uchar4>(w0.y), a2 = as_type<uchar4>(w0.z), a3 = as_type<uchar4>(w0.w);
        half2 m1 = 0;
        uchar4 b0 = 0, b1 = 0, b2 = 0, b3 = 0;
        if (paired) {
            const int rowB = row0 * 2 + 1;
            const uint4 w1 = W[size_t(rowB) * G + g];
            m1 = sm[size_t(rowB) * G + g];
            b0 = as_type<uchar4>(w1.x); b1 = as_type<uchar4>(w1.y); b2 = as_type<uchar4>(w1.z); b3 = as_type<uchar4>(w1.w);
        }
        for (int v = 0; v < p.M; ++v) {
            float4 xv[8];
            if (NORM_) {
                device const float4 *xf = (device const float4 *)((device const float *)xin + v * p.K + g * 32);
                device const float4 *nw = (device const float4 *)(normW + g * 32);
                _Pragma("unroll")
                for (int i = 0; i < 8; ++i) { xv[i] = xf[i]; ss[v] += dot(xv[i], xv[i]); xv[i] *= nw[i]; }
            } else {
                device const half4 *xh = (device const half4 *)((device const half *)xin + v * p.K + g * 32);
                _Pragma("unroll")
                for (int i = 0; i < 8; ++i) xv[i] = float4(xh[i]);
            }
            float4 s4 = 0;
            for (int i = 0; i < 8; ++i) s4 += xv[i];
            const float xsum = s4.x + s4.y + s4.z + s4.w;
            float d0 = dot(float4(a0 & 15), xv[0]) + dot(float4(a1 & 15), xv[1]) + dot(float4(a2 & 15), xv[2]) + dot(float4(a3 & 15), xv[3])
                     + dot(float4(a0 >> 4), xv[4]) + dot(float4(a1 >> 4), xv[5]) + dot(float4(a2 >> 4), xv[6]) + dot(float4(a3 >> 4), xv[7]);
            acc[v] += float(m0.x) * d0 + float(m0.y) * xsum;
            if (paired) {
                float d1 = dot(float4(b0 & 15), xv[0]) + dot(float4(b1 & 15), xv[1]) + dot(float4(b2 & 15), xv[2]) + dot(float4(b3 & 15), xv[3])
                         + dot(float4(b0 >> 4), xv[4]) + dot(float4(b1 >> 4), xv[5]) + dot(float4(b2 >> 4), xv[6]) + dot(float4(b3 >> 4), xv[7]);
                acc2[v] += float(m1.x) * d1 + float(m1.y) * xsum;
            }
        }
    }
    for (int v = 0; v < p.M; ++v) {
        const float inv = NORM_ ? rsqrt(simd_sum(ss[v]) / p.K + p.eps) : 1.0f;
        const float a = simd_sum(acc[v]) * inv;
        const float b = paired ? simd_sum(acc2[v]) * inv : 0.0f;
        if (lane == 0) {
            const int o = v * p.N + row0;
            if (paired) ((device half *)out)[o] = half(silu(a) * b);
            else if (EPI == EPI_RESIDUAL) ((device float *)out)[o] += a;
            else ((device half *)out)[o] = half(a);
        }
    }
}

template [[host_name("dec_q4_r1")]]    kernel void dec_gemv_q4<1, false>(device const uint4 *, device const void *, device const half2 *, device void *, device float *, device int *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint, uint);
template [[host_name("dec_q4_hd_r2")]] kernel void dec_gemv_q4<2, true>(device const uint4 *, device const void *, device const half2 *, device void *, device float *, device int *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint, uint);

// ---- Decoder Attention ----

inline void norm_rope128(device const half *v, device const float *w, device const float *cosT, device const float *sinT,
                         int pos, float eps, uint lane, threadgroup float *t, thread float *x)
{
    constexpr int HD = 128, PER = 4, HALF = 64;
    float ss = 0;
    for (int i = 0; i < PER; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + eps);
    for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; x[i] *= r * w[d]; t[d] = x[i]; }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = 0; i < PER; ++i) {
        const int d = lane + 32 * i, f = d % HALF;
        const float c = cosT[pos * HALF + f], s = sinT[pos * HALF + f];
        x[i] = x[i] * c + (d < HALF ? -t[d + HALF] : t[d - HALF]) * s;
    }
}

kernel void dec_prep(device half *qkv [[buffer(0)]],
                     device const float *qw [[buffer(1)]],
                     device const float *kw [[buffer(2)]],
                     device const float *cosT [[buffer(3)]],
                     device const float *sinT [[buffer(4)]],
                     device half *cacheK [[buffer(5)]],
                     device half *cacheV [[buffer(6)]],
                     device const DecState *st [[buffer(7)]],
                     constant float &eps [[buffer(8)]],
                     constant int &M [[buffer(9)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint lane [[thread_index_in_simdgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, PER = 4;
    threadgroup float t[HD];
    const int h = tg.x, row = tg.y, pos = st->pos - (M - 1) + row;
    float x[PER];
    if (h < 8) {
        device half *q = qkv + row * 2048 + h * HD;
        norm_rope128(q, qw, cosT, sinT, pos, eps, lane, t, x);
        for (int i = 0; i < PER; ++i) q[lane + 32 * i] = half(x[i]);
    } else {
        const int kvh = h - 8;
        norm_rope128(qkv + row * 2048 + 1024 + kvh * HD, kw, cosT, sinT, pos, eps, lane, t, x);
        device half *ck = cacheK + (kvh * st->maxLen + pos) * HD;
        device half *cv = cacheV + (kvh * st->maxLen + pos) * HD;
        device const half *v = qkv + row * 2048 + 1536 + kvh * HD;
        for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; ck[d] = half(x[i]); cv[d] = v[d]; }
    }
}

template <int DA_SG>
inline float attend_f16(threadgroup const float *q, device const half *K, device const half *V, int len,
                        uint tid, uint lane, uint sg, threadgroup float *red)
{
    const float4 qf = *(threadgroup const float4 *)(q + lane * 4);
    float m = -1e30f, l = 0;
    float4 o = 0;
    for (int j0 = sg * 4; j0 < len; j0 += DA_SG * 4) {
        float s[4];
        half4 v[4];
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            int j = min(j0 + u, len - 1);
            s[u] = dot(float4(*(device const half4 *)(K + j * 128 + lane * 4)), qf);
            v[u] = *(device const half4 *)(V + j * 128 + lane * 4);
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = j0 + u < len ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp(m - mn);
        l *= corr; o *= corr;
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) { const float pk = exp(s[u] - mn); l += pk; o += pk * float4(v[u]); }
        m = mn;
    }
    threadgroup float *rm = red + DA_SG * 128, *rl = rm + DA_SG;
    *(threadgroup float4 *)(red + sg * 128 + lane * 4) = o;
    if (lane == 0) { rm[sg] = m; rl[sg] = l; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= 128) return 0;
    float M = -1e30f;
    for (int g = 0; g < DA_SG; ++g) M = max(M, rm[g]);
    float acc = 0, L = 0;
    for (int g = 0; g < DA_SG; ++g) { const float w = exp(rm[g] - M); acc += w * red[g * 128 + tid]; L += w * rl[g]; }
    return acc / L;
}

kernel void dec_self_attn(device const half *qkv [[buffer(0)]],
                          device const half *cacheK [[buffer(1)]],
                          device const half *cacheV [[buffer(2)]],
                          device half *out [[buffer(3)]],
                          device const DecState *st [[buffer(4)]],
                          constant int &M [[buffer(5)]],
                          uint2 tg [[threadgroup_position_in_grid]],
                          uint tid [[thread_index_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int DA_SG = 16;
    threadgroup float q[128], red[DA_SG * 130];
    const int h = tg.x, row = tg.y, pos = st->pos - (M - 1) + row;
    if (tid < 128) q[tid] = float(qkv[row * 2048 + h * 128 + tid]) * rsqrt(128.0f);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int kvh = h / 2;
    const float o = attend_f16<DA_SG>(q, cacheK + kvh * st->maxLen * 128, cacheV + kvh * st->maxLen * 128, pos + 1, tid, lane, sg, red);
    if (tid < 128) out[row * 1024 + h * 128 + tid] = half(o);
}

kernel void dec_self_attn_one(device const half *qkv [[buffer(0)]],
                              device const float *qw [[buffer(1)]],
                              device const float *kw [[buffer(2)]],
                              device const float *cosT [[buffer(3)]],
                              device const float *sinT [[buffer(4)]],
                              device half *cacheK [[buffer(5)]],
                              device half *cacheV [[buffer(6)]],
                              device const DecState *st [[buffer(7)]],
                              constant float &eps [[buffer(8)]],
                              device half *out [[buffer(9)]],
                              uint h [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]],
                              uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int DA_SG = 16, HD = 128, PER = 4;
    threadgroup float q[HD], tq[HD], tk[HD], red[DA_SG * 130];
    const int pos = st->pos, kvh = h / 2;
    device half *ck = cacheK + kvh * st->maxLen * HD, *cv = cacheV + kvh * st->maxLen * HD;
    float x[PER];
    if (sg == 0) {
        norm_rope128(qkv + h * HD, qw, cosT, sinT, pos, eps, lane, tq, x);
        for (int i = 0; i < PER; ++i) q[lane + 32 * i] = x[i] * rsqrt(float(HD));
    } else if (sg == 1) {
        norm_rope128(qkv + 1024 + kvh * HD, kw, cosT, sinT, pos, eps, lane, tk, x);
        for (int i = 0; i < PER; ++i) ck[pos * HD + lane + 32 * i] = half(x[i]);
    } else if (sg == 2) {
        for (int i = 0; i < PER; ++i) cv[pos * HD + lane + 32 * i] = qkv[1536 + kvh * HD + lane + 32 * i];
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    const float o = attend_f16<DA_SG>(q, ck, cv, pos + 1, tid, lane, sg, red);
    if (tid < HD) out[h * HD + tid] = half(o);
}

// INT8 head-contiguous cross-attention with per-frame half2 scales.
template <int DA_SG>
kernel void dec_cross_attn_i8(device const half *qin [[buffer(0)]],
                              device const float *qw [[buffer(1)]],
                              device const int8_t *Kq [[buffer(2)]],
                              device const int8_t *Vq [[buffer(3)]],
                              device const half2 *sc [[buffer(4)]],
                              device half *out [[buffer(5)]],
                              device const DecState *st [[buffer(6)]],
                              constant int &S [[buffer(7)]],
                              constant float &eps [[buffer(8)]],
                              uint2 tg [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]],
                              uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int HD = 128;
    threadgroup half qh_tg[HD];
    threadgroup float red[DA_SG * 130];
    const int h = tg.x, row = tg.y;
    if (sg == 0) {
        float4 xv = float4(*(device const half4 *)(qin + row * 1024 + h * HD + lane * 4));
        float ss = simd_sum(dot(xv, xv));
        float r = rsqrt(ss / HD + eps) * rsqrt(float(HD));
        xv *= r * *(device const float4 *)(qw + lane * 4);
        *(threadgroup half4 *)(qh_tg + lane * 4) = half4(xv);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const half4 qh = *(threadgroup const half4 *)(qh_tg + lane * 4);
    device const int8_t *Kh = Kq + size_t(h) * S * HD;
    device const int8_t *Vh = Vq + size_t(h) * S * HD;
    device const half2 *sh = sc + size_t(h) * S;

    float m = -1e30f, l = 0;
    float4 o = 0;
    for (int j0 = sg * 4; j0 < S; j0 += DA_SG * 4) {
        float s[4], vs[4];
        char4 v[4];
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            int j = min(j0 + u, S - 1);
            char4 kk = *(device const char4 *)(Kh + j * HD + lane * 4);
            half2 kvS = sh[j];
            s[u] = float(dot(half4(kk), qh)) * float(kvS.x);
            v[u] = *(device const char4 *)(Vh + j * HD + lane * 4);
            vs[u] = float(kvS.y);
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = j0 + u < S ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp(m - mn);
        l *= corr; o *= corr;
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) { const float pk = exp(s[u] - mn); l += pk; o += (pk * vs[u]) * float4(v[u]); }
        m = mn;
    }
    threadgroup float *rm = red + DA_SG * 128, *rl = rm + DA_SG;
    *(threadgroup float4 *)(red + sg * 128 + lane * 4) = o;
    if (lane == 0) { rm[sg] = m; rl[sg] = l; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= 128) return;
    float M = -1e30f;
    for (int g = 0; g < DA_SG; ++g) M = max(M, rm[g]);
    float acc = 0, L = 0;
    for (int g = 0; g < DA_SG; ++g) { const float w = exp(rm[g] - M); acc += w * red[g * 128 + tid]; L += w * rl[g]; }
    out[row * 1024 + h * HD + tid] = half(acc / L);
}

template [[host_name("dec_cross_i8_s16")]] kernel void dec_cross_attn_i8<16>(device const half *, device const float *, device const int8_t *, device const int8_t *, device const half2 *, device half *, device const DecState *, constant int &, constant float &, uint2, uint, uint, uint);
template [[host_name("dec_cross_i8_s32")]] kernel void dec_cross_attn_i8<32>(device const half *, device const float *, device const int8_t *, device const int8_t *, device const half2 *, device half *, device const DecState *, constant int &, constant float &, uint2, uint, uint, uint);

// Final partial-argmax reduction across head threadgroups + vocabMap lookup + next-token embedding load.
kernel void dec_next_part(device const float *partVal [[buffer(0)]],
                          device const int *partIdx [[buffer(1)]],
                          device const int *vocabMap [[buffer(2)]],
                          device int *tokens [[buffer(3)]],
                          device DecState *st [[buffer(4)]],
                          constant int &numPart [[buffer(5)]],
                          device const half *E [[buffer(6)]],
                          device float *x [[buffer(7)]],
                          uint tid [[thread_position_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float bv[32];
    threadgroup int bi[32];
    threadgroup int meta[2]; // [0] = next origId, [1] = finished
    const int pos = st->pos;
    float best = -INFINITY;
    int idx = 0;
    for (int i = tid; i < numPart; i += 1024) {
        const float v = partVal[i];
        const int ii = partIdx[i];
        if (v > best || (v == best && ii < idx)) { best = v; idx = ii; }
    }
    for (int off = 16; off > 0; off >>= 1) {
        const float ov = simd_shuffle_down(best, off);
        const int oi = simd_shuffle_down(idx, off);
        if (ov > best || (ov == best && oi < idx)) { best = ov; idx = oi; }
    }
    if (lane == 0) { bv[sg] = best; bi[sg] = idx; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        for (int s = 1; s < 32; ++s)
            if (bv[s] > best || (bv[s] == best && bi[s] < idx)) { best = bv[s]; idx = bi[s]; }
        const int origId = vocabMap[idx];
        tokens[pos + 1] = origId;
        meta[0] = origId;
        meta[1] = (origId == st->eos || pos + 2 >= st->maxLen) ? 1 : 0;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (meta[1] != 0) {
        if (tid == 0) st->done = 1;
        return;
    }
    x[tid] = float(E[meta[0] * 1024 + tid]);
    if (tid == 0) st->pos = pos + 1;
}

// =====================================================================================================================
// 6. GEMMs for GPUs with neural accelerators: INT8 activations, INT8 or INT4 weights, shapes that keep every core busy
// =====================================================================================================================

#define GEMM_ARGS device const int8_t *, device const uchar *, device const float *, device const float *, device const float *

// One tile of R rows by TN columns. INT4 weights are packed two per byte, low nibble first.
template <typename WT, int R, int TN, int NSG>
inline void tile_mm(device const int8_t *X, device const uchar *W, constant GemmParams &p, int cols, int m0, int n0, threadgroup int32_t *tmp)
{
    using TW = tensor<device WT, dextents<int32_t, 2>, tensor_inline>;
    constexpr auto d = matmul2d_descriptor(R, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<d, execution_simdgroups<NSG>> op;
    auto tX = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)X, dextents<int32_t, 2>(p.K, p.M));
    TW tW((typename TW::data_handle_type)((device uchar *)W), dextents<int32_t, 2>(p.K, cols));
    auto tO = tensor<threadgroup int32_t, extents<int32_t, TN, R>, tensor_inline>(tmp, extents<int32_t, TN, R>());
    auto mX = tX.slice(0, m0); auto mW = tW.slice(0, n0);
    op.run(mX, mW, tO);
}

inline void gemm_out(float4 v, device void *Y, constant GemmParams &p, device const float *bias, int m, int n)
{
    if (HAS_BIAS) v += *(device const float4 *)(bias + n);
    if (EPI == EPI_RESIDUAL) *(device float4 *)((device float *)Y + size_t(m) * p.N + n) += p.scale * v;
    else if (EPI == EPI_FLOAT) *(device float4 *)((device float *)Y + size_t(m) * p.N + n) = v;
    else *(device half4 *)((device half *)Y + size_t(m) * p.N + n) = half4(v);
}

// One simdgroup's share of a split tile: R rows by TN columns over KS inputs.
template <typename WT, int R, int TN>
inline void split_mm(device const int8_t *X, device const uchar *W, int K, int KS, int M, int N, threadgroup int32_t *tmp)
{
    using TW = tensor<device WT, dextents<int32_t, 2>, tensor_inline>;
    const array<int32_t, 2> st = {1, K};
    tensor<device int8_t, dextents<int32_t, 2>, tensor_inline> tX((device int8_t *)X, dextents<int32_t, 2>(KS, M), st);
    TW tW((typename TW::data_handle_type)((device uchar *)W), dextents<int32_t, 2>(KS, N), st);
    tensor<threadgroup int32_t, extents<int32_t, TN, R>, tensor_inline> tO(tmp, extents<int32_t, TN, R>());
    constexpr auto d = matmul2d_descriptor(R, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<d, execution_simdgroup> op;
    op.run(tX, tW, tO);
}

// S simdgroups share one TM x TN tile. Each multiplies its own K/S inputs, then the integer partial sums are added, so a
// long K is read by S streams at once. K/S must be even for INT4.
template <typename WT, int PER_BYTE, int TM, int TN, int S>
kernel void gemm_split(device const int8_t *X [[buffer(0)]], device const uchar *W [[buffer(1)]], device const float *xScale [[buffer(2)]],
                       device const float *wScale [[buffer(3)]], device const float *bias [[buffer(4)]], device void *Y [[buffer(5)]],
                       constant GemmParams &p [[buffer(6)]], uint2 tg [[threadgroup_position_in_grid]],
                       uint tid [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    const int m0 = tg.x * TM, n0 = tg.y * TN, KS = p.K / S, k0 = sg * KS, left = p.M - m0;
    threadgroup int32_t tmp[S * TM * TN];
    device const int8_t *x = X + size_t(m0) * p.K + k0;
    device const uchar *w = W + (size_t(n0) * p.K + k0) / PER_BYTE;
    threadgroup int32_t *o = tmp + sg * TM * TN;
    if (TM > 16 && left <= 16) split_mm<WT, 16, TN>(x, w, p.K, KS, left, p.N - n0, o);
    else if (TM > 32 && left <= 32) split_mm<WT, 32, TN>(x, w, p.K, KS, left, p.N - n0, o);
    else if (TM > 48 && left <= 48) split_mm<WT, 48, TN>(x, w, p.K, KS, left, p.N - n0, o);
    else split_mm<WT, TM, TN>(x, w, p.K, KS, left, p.N - n0, o);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = tid * 4; i < TM * TN; i += S * 128) {
        const int m = m0 + i / TN, n = n0 + i % TN;
        if (m >= p.M || n + 3 >= p.N) continue;
        int4 a = 0;
        for (int s = 0; s < S; ++s) a += *(threadgroup int4 *)(tmp + s * TM * TN + i);
        gemm_out(float4(a) * (xScale[m] * *(device const float4 *)(wScale + n)), Y, p, bias, m, n);
    }
}

template <typename WT, int TM, int TN, int NSG>
kernel void gemm_tile(device const int8_t *X [[buffer(0)]], device const uchar *W [[buffer(1)]], device const float *xScale [[buffer(2)]],
                      device const float *wScale [[buffer(3)]], device const float *bias [[buffer(4)]], device void *Y [[buffer(5)]],
                      constant GemmParams &p [[buffer(6)]], uint2 tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
    const int m0 = tg.x * TM, n0 = tg.y * TN;
    threadgroup int32_t tmp[TM * TN];
    if (TM > 16 && p.M - m0 <= 16) tile_mm<WT, 16, TN, NSG>(X, W, p, p.N, m0, n0, tmp);
    else tile_mm<WT, TM, TN, NSG>(X, W, p, p.N, m0, n0, tmp);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = tid * 4; i < TM * TN; i += NSG * 128) {
        const int m = m0 + i / TN, n = n0 + i % TN;
        if (m >= p.M || n + 3 >= p.N) continue;
        gemm_out(float4(*(threadgroup int4 *)(tmp + i)) * (xScale[m] * *(device const float4 *)(wScale + n)), Y, p, bias, m, n);
    }
}

// Interleaved [gate(32), up(32)] weight rows: one 64-column tile gives 32 SwiGLU / GLU outputs.
template <typename WT, int TM, int NSG>
kernel void gemm_pair(device const int8_t *X [[buffer(0)]], device const uchar *W [[buffer(1)]], device const float *xScale [[buffer(2)]],
                      device const float *wScale [[buffer(3)]], device const float *bias [[buffer(4)]], device half *Y [[buffer(5)]],
                      constant GemmParams &p [[buffer(6)]], uint2 tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
    constexpr int TN = 64, HN = 32;
    const int m0 = tg.x * TM, n0 = tg.y * HN;
    threadgroup int32_t tmp[TM * TN];
    if (TM > 16 && p.M - m0 <= 16) tile_mm<WT, 16, TN, NSG>(X, W, p, 2 * p.N, m0, n0 * 2, tmp);
    else tile_mm<WT, TM, TN, NSG>(X, W, p, 2 * p.N, m0, n0 * 2, tmp);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = tid * 4; i < TM * HN; i += NSG * 128) {
        const int r = i / HN, c = i % HN, m = m0 + r, n = n0 + c;
        if (m >= p.M || n + 3 >= p.N) continue;
        const float xs = xScale[m];
        float4 a = float4(*(threadgroup int4 *)(tmp + r * TN + c)) * (xs * *(device const float4 *)(wScale + n0 * 2 + c));
        float4 b = float4(*(threadgroup int4 *)(tmp + r * TN + HN + c)) * (xs * *(device const float4 *)(wScale + n0 * 2 + HN + c));
        if (HAS_BIAS) { a += *(device const float4 *)(bias + n); b += *(device const float4 *)(bias + p.N + n); }
        *(device half4 *)(Y + size_t(m) * p.N + n) = half4(EPI == EPI_SWIGLU ? (a / (1.0f + exp(-a))) * b : a / (1.0f + exp(-b)));
    }
}

#define G_SPLIT(TM, TN, S) \
template [[host_name("split8_" #TM "x" #TN "_" #S)]] kernel void gemm_split<int8_t, 1, TM, TN, S>(GEMM_ARGS, device void *, constant GemmParams &, uint2, uint, uint); \
template [[host_name("split4_" #TM "x" #TN "_" #S)]] kernel void gemm_split<int4b_format, 2, TM, TN, S>(GEMM_ARGS, device void *, constant GemmParams &, uint2, uint, uint);
G_SPLIT(32, 16, 4) G_SPLIT(64, 16, 4) G_SPLIT(32, 32, 4)
#define G_TILE(TM, TN, S) \
template [[host_name("tile8_" #TM "x" #TN "_" #S)]] kernel void gemm_tile<int8_t, TM, TN, S>(GEMM_ARGS, device void *, constant GemmParams &, uint2, uint); \
template [[host_name("tile4_" #TM "x" #TN "_" #S)]] kernel void gemm_tile<int4b_format, TM, TN, S>(GEMM_ARGS, device void *, constant GemmParams &, uint2, uint);
G_TILE(32, 64, 2) G_TILE(16, 32, 2)
#define G_PAIR(TM, S) \
template [[host_name("pair8_" #TM "_" #S)]] kernel void gemm_pair<int8_t, TM, S>(GEMM_ARGS, device half *, constant GemmParams &, uint2, uint); \
template [[host_name("pair4_" #TM "_" #S)]] kernel void gemm_pair<int4b_format, TM, S>(GEMM_ARGS, device half *, constant GemmParams &, uint2, uint);
G_PAIR(32, 2) G_PAIR(16, 2)

// =====================================================================================================================
// 7. Encoder attention, depthwise convolution and frontend for the same GPUs
// =====================================================================================================================

// BQ query rows against every frame (<= MAXT, 35 s at most): all scores, one softmax, one value product. The score block is
// sized to the clip so that cores can overlap several threadgroups.
template <int HD, int BQ, int MAXT, int NSG>
kernel void attn_block(device half *qkv [[buffer(0)]], device half *out [[buffer(1)]], constant int &T [[buffer(2)]],
                       uint2 tg [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int D = 8 * HD, ST = 3 * D, BK = 64;
    const int h = tg.y, q0 = tg.x * BQ;
    threadgroup half s[BQ * MAXT];
    threadgroup float inv[BQ];
    const array<int32_t, 2> st = {1, ST}, ss = {1, MAXT};
    using TT = tensor<device half, dextents<int32_t, 2>, tensor_inline>;
    TT tQ(qkv + h * HD, dextents<int32_t, 2>(HD, T), st), tK(qkv + D + h * HD, dextents<int32_t, 2>(HD, T), st), tV(qkv + 2 * D + h * HD, dextents<int32_t, 2>(HD, T), st);
    constexpr auto dQK = matmul2d_descriptor(BQ, BK, HD, false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<dQK, execution_simdgroups<NSG>> qk;
    auto mQ = tQ.slice(0, q0);
    for (int k0 = 0; k0 < T; k0 += BK) {
        auto mK = tK.slice(0, k0);
        tensor<threadgroup half, extents<int32_t, BK, BQ>, tensor_inline> tS(s + k0, extents<int32_t, BK, BQ>(), ss);
        qk.run(mQ, mK, tS);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float scale = rsqrt(float(HD));
    for (int r = sg; r < BQ; r += NSG) {
        threadgroup half *row = s + r * MAXT;
        float mx = -INFINITY;
        for (int c = lane; c < T; c += 32) mx = max(mx, float(row[c]));
        mx = simd_max(mx);
        float sum = 0;
        for (int c = lane; c < T; c += 32) { const float p = exp((float(row[c]) - mx) * scale); row[c] = half(p); sum += p; }
        sum = simd_sum(sum);
        if (lane == 0) inv[r] = 1.0f / sum;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    constexpr auto dPV = matmul2d_descriptor(BQ, HD, static_cast<int>(dynamic_extent), false, false, false, matmul2d_descriptor::mode::multiply);
    matmul2d<dPV, execution_simdgroups<NSG>> pv;
    tensor<threadgroup half, dextents<int32_t, 2>, tensor_inline> tP(s, dextents<int32_t, 2>(T, BQ), ss);
    auto O = pv.template get_destination_cooperative_tensor<decltype(tP), decltype(tV), float>();
    pv.run(tP, tV, O);
    _Pragma("unroll") for (uint16_t i = 0; i < O.get_capacity(); ++i) {
        if (!O.is_valid_element(i)) continue;
        auto idx = O.get_multidimensional_index(i);
        const int t = q0 + idx[1];
        if (t < T) out[size_t(t) * D + h * HD + idx[0]] = half(O[i] * inv[idx[1]]);
    }
}
#define ATTN_BLOCK(HD, BQ, MAXT, S) template [[host_name("attn_" #HD "_" #BQ "_" #MAXT "_" #S)]] kernel void attn_block<HD, BQ, MAXT, S>(device half *, device half *, constant int &, uint2, uint, uint);
#define ATTN_SET(HD, BQ, S) ATTN_BLOCK(HD, BQ, 64, S) ATTN_BLOCK(HD, BQ, 128, S) ATTN_BLOCK(HD, BQ, 192, S) ATTN_BLOCK(HD, BQ, 256, S) ATTN_BLOCK(HD, BQ, 320, S) ATTN_BLOCK(HD, BQ, 448, S)
ATTN_SET(160, 32, 4) ATTN_SET(160, 16, 2) ATTN_SET(96, 32, 4) ATTN_SET(96, 16, 2)

// Depthwise conv + SiLU + INT8 rows with weights stored tap-first (w[k][channel]), so every load is a vector.
template <int D, int NSG>
kernel void dwconv_q8_v(device const half *x [[buffer(0)]], device const float4 *w [[buffer(1)]], device const float4 *b [[buffer(2)]],
                        device char4 *y [[buffer(3)]], device float *rowScale [[buffer(4)]], constant int &T [[buffer(5)]],
                        uint t [[threadgroup_position_in_grid]], uint tid [[thread_position_in_threadgroup]],
                        uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int TPG = NSG * 32, V = D / 4, PER = (V + TPG - 1) / TPG;
    threadgroup float part[NSG];
    float4 yv[PER];
    float mx = 0;
    const int k0 = max(0, 4 - int(t)), k1 = min(9, T + 4 - int(t));
    _Pragma("unroll") for (int u = 0; u < PER; ++u) {
        const int i = tid + u * TPG;
        if (i >= V) continue;
        float4 a = b[i];
        for (int k = k0; k < k1; ++k) a += float4(((device const half4 *)(x + size_t(int(t) + k - 4) * D))[i]) * w[k * V + i];
        a = a / (1.0f + exp(-a));
        yv[u] = a; a = abs(a);
        mx = max(mx, max(max(a.x, a.y), max(a.z, a.w)));
    }
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int s = 0; s < NSG; ++s) M = max(M, part[s]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;
    _Pragma("unroll") for (int u = 0; u < PER; ++u) {
        const int i = tid + u * TPG;
        if (i < V) y[size_t(t) * V + i] = char4(clamp(rint(yv[u] * inv), -127.0f, 127.0f));
    }
    if (tid == 0) rowScale[t] = M / 127.0f;
}
template [[host_name("dwconv_q8_v1280")]] kernel void dwconv_q8_v<1280, 2>(device const half *, device const float4 *, device const float4 *, device char4 *, device float *, constant int &, uint, uint, uint, uint);
template [[host_name("dwconv_q8_v768")]]  kernel void dwconv_q8_v<768, 2>(device const half *, device const float4 *, device const float4 *, device char4 *, device float *, constant int &, uint, uint, uint, uint);

kernel void mel_fast(device const float *audio [[buffer(0)]], device const float *win [[buffer(1)]], device const float *F [[buffer(2)]],
                     device float *mel [[buffer(3)]], constant int2 &nt [[buffer(4)]], constant float2 &pg [[buffer(5)]],
                     constant float2 *tw [[buffer(6)]],      // exp(-i*pi*k/256), k < 256
                     constant short2 *span [[buffer(7)]],    // first and one-past-last non-zero FFT bin of each mel band
                     uint f [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
    constexpr int HOP = 160, WIN = 400, LEFT = 56, NB = 257;
    threadgroup float2 z[512];
    const int s0 = int(f) * HOP - 200;
    for (uint u = 0; u < 4; ++u) {
        const uint i = tid + u * 128;
        const int w = int(i) - LEFT, t = s0 + w;
        float v = 0;
        if (w >= 0 && w < WIN && t >= 0 && t < nt.x) v = (t == 0 ? audio[0] : audio[t] - pg.x * audio[t - 1]) * win[w];
        z[reverse_bits(i) >> 23] = float2(v, 0);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // Stage pairs as radix-4 butterflies (stages 0-7), then one radix-2 stage.
    for (int s = 0; s < 8; s += 2) {
        const int h = 1 << s;
        const int j = tid & (h - 1), base = (int(tid) >> s) * 4 * h + j;
        const float2 w1 = tw[j * (256 >> s)], w2 = tw[j * (128 >> s)];
        #define CMUL(a, b) float2((a).x * (b).x - (a).y * (b).y, (a).x * (b).y + (a).y * (b).x)
        const float2 a0 = z[base], a1 = CMUL(z[base + h], w1), a2 = z[base + 2 * h], a3 = CMUL(z[base + 3 * h], w1);
        const float2 b0 = a0 + a1, b1 = a0 - a1, b2 = CMUL(a2 + a3, w2), b3 = CMUL(a2 - a3, w2);
        const float2 m3 = float2(b3.y, -b3.x);  // times -i
        z[base] = b0 + b2; z[base + h] = b1 + m3; z[base + 2 * h] = b0 - b2; z[base + 3 * h] = b1 - m3;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    threadgroup float P[256];  // bin 256 has no weight in any band
    for (int u = 0; u < 2; ++u) { const int j = tid + u * 128; const float2 a = z[j] + CMUL(z[j + 256], tw[j]); P[j] = dot(a, a); }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device const float *fb = F + tid * NB;
    float acc = 0;
    for (int k = span[tid].x; k < min(int(span[tid].y), 256); ++k) acc += P[k] * fb[k];
    mel[f * 128 + tid] = log(acc + pg.y);
}

kernel void sub_conv0_v(device const float *mel [[buffer(0)]], device const float *w [[buffer(1)]], device const float *b [[buffer(2)]],
                        device half *y [[buffer(3)]], constant int2 &dims [[buffer(4)]], device const float2 *stats [[buffer(5)]],
                        uint t [[threadgroup_position_in_grid]], uint c [[thread_index_in_threadgroup]])
{
    // Normalised mel rows t-1, t, t+1 split into even / odd padded columns, so four output bins are one vector step.
    threadgroup float ev[3][68], od[3][68];
    for (int i = c; i < 3 * 130; i += 256) {
        const int r = i / 130, p = i % 130, ti = 2 * int(t) + r - 1, fi = p - 1;
        float v = 0;
        if (ti >= 0 && ti < dims.x && fi >= 0 && fi < 128) v = (mel[ti * 128 + fi] - stats[fi].x) * stats[fi].y;
        if (p & 1) od[r][p >> 1] = v; else ev[r][p >> 1] = v;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device const float *wc = w + c * 9;
    const float3 w0 = float3(wc[0], wc[1], wc[2]), w1 = float3(wc[3], wc[4], wc[5]), w2 = float3(wc[6], wc[7], wc[8]);
    const float bc = b[c];
    device half *yt = y + size_t(t) * 64 * 256 + c;
    for (int f = 0; f < 64; f += 4) {
        #define V4(a, r, o) float4(*(threadgroup packed_float4 *)(&a[r][f + o]))
        const float4 v = bc + w0.x * V4(ev, 0, 0) + w0.y * V4(od, 0, 0) + w0.z * V4(ev, 0, 1) + w1.x * V4(ev, 1, 0) + w1.y * V4(od, 1, 0) + w1.z * V4(ev, 1, 1)
                       + w2.x * V4(ev, 2, 0) + w2.y * V4(od, 2, 0) + w2.z * V4(ev, 2, 1);
        const half4 o = half4(v / (1.0f + exp(-v)));
        yt[f * 256] = o.x; yt[(f + 1) * 256] = o.y; yt[(f + 2) * 256] = o.z; yt[(f + 3) * 256] = o.w;
    }
}

// Depthwise 3x3, stride 2, with taps stored [k][channel].
kernel void sub_dw_v(device const half4 *x [[buffer(0)]], device const float4 *w [[buffer(1)]], device const float4 *b [[buffer(2)]],
                     device half4 *y [[buffer(3)]], constant int3 &dims [[buffer(4)]], uint3 g [[thread_position_in_grid]])
{
    const int c = g.x, f = g.y, t = g.z, Ti = dims.x, Fi = dims.z;
    float4 a = b[c];
    for (int dt = 0; dt < 3; ++dt) {
        const int ti = 2 * t + dt - 1;
        if (ti < 0 || ti >= Ti) continue;
        for (int df = 0; df < 3; ++df) {
            const int fi = 2 * f + df - 1;
            if (fi >= 0 && fi < Fi) a += w[(dt * 3 + df) * 64 + c] * float4(x[(ti * Fi + fi) * 64 + c]);
        }
    }
    y[(t * (Fi / 2) + f) * 64 + c] = half4(a);
}

// =====================================================================================================================
// 8. Draft verification: a CTC head drafts the transcript, the decoder checks all of it in one pass
// =====================================================================================================================

template [[host_name("rmsnorm_q8_1024")]] kernel void rmsnorm_q8_fast<1024, 2>(device const float *, device const float *, device int8_t *, device float *, constant float &, uint, uint, uint, uint);
template [[host_name("quant_q8_1024")]]   kernel void quant_q8_fast<1024, 2>(device const half *, device int8_t *, device float *, uint, uint, uint, uint);
template [[host_name("quant_q8_3072")]]   kernel void quant_q8_fast<3072, 4>(device const half *, device int8_t *, device float *, uint, uint, uint, uint);

// Same as quantize_rows_i8, but row r of the output is row rowMap[r] of the source.
kernel void quantize_mapped_i8(device const half *W [[buffer(0)]], device int8_t *Q [[buffer(1)]], device float *S [[buffer(2)]],
                               constant int &K [[buffer(3)]], device const int *rowMap [[buffer(4)]],
                               uint row [[threadgroup_position_in_grid]], uint tid [[thread_position_in_threadgroup]],
                               uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8];
    device const half *w = W + size_t(rowMap[row]) * K;
    float mx = 0;
    for (int i = tid; i < K; i += 256) mx = max(mx, abs(float(w[i])));
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int g = 0; g < 8; ++g) M = max(M, part[g]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;
    for (int i = tid; i < K; i += 256) Q[size_t(row) * K + i] = int8_t(clamp(rint(float(w[i]) * inv), -127.0f, 127.0f));
    if (tid == 0) S[row] = M / 127.0f;
}

struct SeqParams { int rows, pos0, keys, stride; float eps; };

// Rows [pos0, pos0+rows): q/k RMSNorm + RoPE in place, keys and values into the self-attention cache.
kernel void seq_prep(device half *qkv [[buffer(0)]], device const float *qw [[buffer(1)]], device const float *kw [[buffer(2)]],
                     device const float *cosT [[buffer(3)]], device const float *sinT [[buffer(4)]],
                     device half *cacheK [[buffer(5)]], device half *cacheV [[buffer(6)]], constant SeqParams &p [[buffer(7)]],
                     uint2 tg [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    constexpr int HD = 128, PER = 4;
    threadgroup float t[HD];
    const int h = tg.x, row = tg.y, pos = p.pos0 + row;
    float x[PER];
    if (h < 8) {
        device half *q = qkv + row * 2048 + h * HD;
        norm_rope128(q, qw, cosT, sinT, pos, p.eps, lane, t, x);
        for (int i = 0; i < PER; ++i) q[lane + 32 * i] = half(x[i]);
    } else {
        const int kvh = h - 8;
        norm_rope128(qkv + row * 2048 + 1024 + kvh * HD, kw, cosT, sinT, pos, p.eps, lane, t, x);
        device half *ck = cacheK + (kvh * p.stride + pos) * HD, *cv = cacheV + (kvh * p.stride + pos) * HD;
        device const half *v = qkv + row * 2048 + 1536 + kvh * HD;
        for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; ck[d] = half(x[i]); cv[d] = v[d]; }
    }
}

// Causal self-attention for a block of rows over the shared-head key/value cache.
kernel void seq_self(device half *Q [[buffer(0)]], device half *Kb [[buffer(1)]], device half *Vb [[buffer(2)]],
                     device half *out [[buffer(3)]], constant SeqParams &p [[buffer(4)]],
                     uint2 tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]],
                     uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int HD = 128, BQ = 32, BK = 64, NSG = 4;
    const int h = tg.y, q0 = tg.x * BQ, kh = h / 2;
    threadgroup float scores[BQ * BK];
    threadgroup half probs[BQ * BK];
    threadgroup float rowM[BQ], rowL[BQ], rowCorr[BQ];
    if (tid < BQ) { rowM[tid] = -1e30f; rowL[tid] = 0.0f; }
    const array<int32_t, 2> st = {1, 2048};
    auto tQ = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Q + h * HD, dextents<int32_t, 2>(HD, p.rows), st);
    auto tK = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Kb + size_t(kh) * p.stride * HD, dextents<int32_t, 2>(HD, p.keys));
    auto tV = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Vb + size_t(kh) * p.stride * HD, dextents<int32_t, 2>(HD, p.keys));
    auto tS = tensor<threadgroup float, extents<int32_t, BK, BQ>, tensor_inline>(scores, extents<int32_t, BK, BQ>());
    auto tP = tensor<threadgroup half, extents<int32_t, BK, BQ>, tensor_inline>(probs, extents<int32_t, BK, BQ>());
    constexpr auto dQK = matmul2d_descriptor(BQ, BK, HD, false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<dQK, execution_simdgroups<NSG>> opQK;
    constexpr auto dPV = matmul2d_descriptor(BQ, HD, BK, false, false, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<dPV, execution_simdgroups<NSG>> opPV;
    auto mQ = tQ.slice(0, q0);
    auto O = opPV.template get_destination_cooperative_tensor<decltype(tP), decltype(tV), float>();
    _Pragma("unroll") for (uint16_t i = 0; i < O.get_capacity(); ++i) if (O.is_valid_element(i)) O[i] = 0.0f;
    const float scale = rsqrt(float(HD));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int last = min(p.keys, p.pos0 + q0 + BQ);
    for (int k0 = 0; k0 < last; k0 += BK) {
        auto mK = tK.slice(0, k0);
        opQK.run(mQ, mK, tS);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int r = sg; r < BQ; r += NSG) {
            const int lim = min(last, p.pos0 + q0 + r + 1);
            const float m_old = rowM[r];
            float mx = -1e30f, sv[2];
            for (int u = 0; u < 2; ++u) {
                const int c = lane + u * 32;
                const bool ok = k0 + c < lim;
                sv[u] = ok ? scores[r * BK + c] * scale : -1e30f;
                mx = max(mx, sv[u]);
            }
            mx = simd_max(mx);
            const float mn = max(m_old, mx), corr = exp(m_old - mn);
            float sum = 0;
            for (int u = 0; u < 2; ++u) {
                const int c = lane + u * 32;
                const float pk = k0 + c < lim ? exp(sv[u] - mn) : 0.0f;
                probs[r * BK + c] = half(pk);
                sum += pk;
            }
            sum = simd_sum(sum);
            if (lane == 0) { rowM[r] = mn; rowL[r] = rowL[r] * corr + sum; rowCorr[r] = corr; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (k0 > 0) {
            _Pragma("unroll") for (uint16_t i = 0; i < O.get_capacity(); ++i)
                if (O.is_valid_element(i)) O[i] *= rowCorr[O.get_multidimensional_index(i)[1]];
        }
        auto mV = tV.slice(0, k0);
        opPV.run(tP, mV, O);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    _Pragma("unroll") for (uint16_t i = 0; i < O.get_capacity(); ++i) {
        if (!O.is_valid_element(i)) continue;
        auto idx = O.get_multidimensional_index(i);
        const int r = q0 + idx[1];
        if (r < p.rows) out[size_t(r) * 1024 + h * HD + idx[0]] = half(O[i] / rowL[idx[1]]);
    }
}

// Cross-attention for draft rows: every frame's score at once, one softmax. Queries arrive pre-scaled by 1/16 so INT8
// keys cannot overflow half; the factor returns in the softmax.
constant float CROSS_PRESCALE = 1.0f / 16.0f;
kernel void seq_qnorm(device half *q [[buffer(0)]], device const float *qw [[buffer(1)]], constant SeqParams &p [[buffer(2)]],
                        uint2 tg [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    device half4 *v = (device half4 *)(q + tg.y * 1024 + tg.x * 128) + lane;
    float4 x = float4(*v);
    const float r = rsqrt(simd_sum(dot(x, x)) / 128.0f + p.eps) * CROSS_PRESCALE;
    *v = half4(x * (r * *((device const float4 *)qw + lane)));
}
template <int MAXS>
kernel void seq_cross_block(device half *Q [[buffer(0)]], device int8_t *Kb [[buffer(1)]], device int8_t *Vb [[buffer(2)]],
                            device const half2 *sc [[buffer(3)]], device half *out [[buffer(4)]], constant SeqParams &p [[buffer(5)]],
                            uint2 tg [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int HD = 128, BQ = 16, BK = 64, NSG = 2;
    const int h = tg.y, q0 = tg.x * BQ, S = p.keys;
    threadgroup half s[BQ * MAXS];
    threadgroup float inv[BQ];
    const array<int32_t, 2> st = {1, 1024}, ss = {1, MAXS};
    tensor<device half, dextents<int32_t, 2>, tensor_inline> tQ(Q + h * HD, dextents<int32_t, 2>(HD, p.rows), st);
    tensor<device int8_t, dextents<int32_t, 2>, tensor_inline> tK(Kb + size_t(h) * p.stride * HD, dextents<int32_t, 2>(HD, S)), tV(Vb + size_t(h) * p.stride * HD, dextents<int32_t, 2>(HD, S));
    constexpr auto dQK = matmul2d_descriptor(BQ, BK, HD, false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<dQK, execution_simdgroups<NSG>> qk;
    auto mQ = tQ.slice(0, q0);
    for (int k0 = 0; k0 < S; k0 += BK) {
        auto mK = tK.slice(0, k0);
        tensor<threadgroup half, extents<int32_t, BK, BQ>, tensor_inline> tS(s + k0, extents<int32_t, BK, BQ>(), ss);
        qk.run(mQ, mK, tS);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device const half2 *sh = sc + size_t(h) * p.stride;
    const float scale = rsqrt(float(HD)) / CROSS_PRESCALE;
    for (int r = sg; r < BQ; r += NSG) {
        if (q0 + r >= p.rows) break;
        threadgroup half *row = s + r * MAXS;
        float mx = -INFINITY, sum = 0;
        for (int c = lane; c < S; c += 32) mx = max(mx, float(row[c]) * float(sh[c].x));
        mx = simd_max(mx);
        for (int c = lane; c < S; c += 32) { const half2 k = sh[c]; const float e = exp((float(row[c]) * float(k.x) - mx) * scale); sum += e; row[c] = half(e * float(k.y)); }
        sum = simd_sum(sum);
        if (lane == 0) inv[r] = 1.0f / sum;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    constexpr auto dPV = matmul2d_descriptor(BQ, HD, static_cast<int>(dynamic_extent), false, false, false, matmul2d_descriptor::mode::multiply);
    matmul2d<dPV, execution_simdgroups<NSG>> pv;
    tensor<threadgroup half, dextents<int32_t, 2>, tensor_inline> tP(s, dextents<int32_t, 2>(S, BQ), ss);
    auto O = pv.template get_destination_cooperative_tensor<decltype(tP), decltype(tV), float>();
    pv.run(tP, tV, O);
    _Pragma("unroll") for (uint16_t i = 0; i < O.get_capacity(); ++i) {
        if (!O.is_valid_element(i)) continue;
        auto idx = O.get_multidimensional_index(i);
        const int r = q0 + idx[1];
        if (r < p.rows) out[size_t(r) * 1024 + h * HD + idx[0]] = half(O[i] * inv[idx[1]]);
    }
}
#define CROSS_BLOCK(N) template [[host_name("seq_cross_" #N)]] kernel void seq_cross_block<N>(device half *, device int8_t *, device int8_t *, device const half2 *, device half *, constant SeqParams &, uint2, uint, uint);
CROSS_BLOCK(64) CROSS_BLOCK(128) CROSS_BLOCK(256) CROSS_BLOCK(448)

// Row-wise argmax of X·Wᵀ (+ bias), one winner per 64-column tile; row_best then reduces the tiles.
template <int TM>
kernel void argmax_tiles(device int8_t *X [[buffer(0)]], device int8_t *W [[buffer(1)]], device const float *xScale [[buffer(2)]],
                         device const float *wScale [[buffer(3)]], device const float *bias [[buffer(4)]], device float2 *best [[buffer(5)]],
                         constant GemmParams &p [[buffer(6)]], uint2 tg [[threadgroup_position_in_grid]],
                         uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int TN = 64, NSG = 4;
    const int m0 = tg.x * TM, n0 = tg.y * TN, tiles = (p.N + TN - 1) / TN;
    threadgroup int32_t tmp[TM * TN];
    auto tX = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>(X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>(W, dextents<int32_t, 2>(p.K, p.N));
    auto tO = tensor<threadgroup int32_t, extents<int32_t, TN, TM>, tensor_inline>(tmp, extents<int32_t, TN, TM>());
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<desc, execution_simdgroups<NSG>> op;
    auto mX = tX.slice(0, m0); auto mW = tW.slice(0, n0);
    op.run(mX, mW, tO);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int r = sg; r < TM; r += NSG) {
        const int m = m0 + r;
        if (m >= p.M) continue;
        float bv = -INFINITY; int bi = 0;
        for (int u = 0; u < 2; ++u) {
            const int n = n0 + lane + u * 32;
            if (n >= p.N) continue;
            float v = float(tmp[r * TN + lane + u * 32]) * wScale[n] * xScale[m];
            if (HAS_BIAS) v += bias[n];
            if (v > bv) { bv = v; bi = n; }
        }
        const float top = simd_max(bv);
        const int at = simd_min(bv == top ? bi : INT_MAX);
        if (lane == 0) best[size_t(m) * tiles + tg.y] = float2(top, as_type<float>(at));
    }
}

#define ARGMAX(TM) template [[host_name("argmax_tiles_" #TM)]] kernel void argmax_tiles<TM>(device int8_t *, device int8_t *, device const float *, device const float *, device const float *, device float2 *, constant GemmParams &, uint2, uint, uint);
ARGMAX(16) ARGMAX(64)

kernel void row_best(device const float2 *best [[buffer(0)]], device const int *idMap [[buffer(1)]], device int *ids [[buffer(2)]],
                     constant int2 &MT [[buffer(3)]], uint m [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]])
{
    float bv = -INFINITY; int bi = INT_MAX;
    for (int t = lane; t < MT.y; t += 32) {
        const float2 v = best[size_t(m) * MT.y + t];
        if (v.x > bv) { bv = v.x; bi = as_type<int>(v.y); }
    }
    const float top = simd_max(bv);
    const int at = simd_min(bv == top ? bi : INT_MAX);
    if (lane == 0) ids[m] = idMap[at];
}

kernel void seq_embed(device const half4 *E [[buffer(0)]], device const int *ids [[buffer(1)]], device float4 *x [[buffer(2)]],
                      uint2 gid [[thread_position_in_grid]])
{
    x[gid.y * 256 + gid.x] = float4(E[size_t(ids[gid.y]) * 256 + gid.x]);
}

// One core's worth of arithmetic that ends early once the CPU sets `stop` (ClockHold.swift).
kernel void clock_hold(device atomic_uint *stop [[buffer(0)]], device uint *sink [[buffer(1)]], constant uint &rounds [[buffer(2)]],
                       uint tid [[thread_position_in_threadgroup]])
{
    uint v = tid;
    for (uint r = 0; r < rounds && atomic_load_explicit(stop, memory_order_relaxed) == 0; ++r)
        for (uint i = 0; i < 1000; ++i) v = v * 1664525u + 1013904223u + (v >> 7);
    sink[tid] = v;
}
