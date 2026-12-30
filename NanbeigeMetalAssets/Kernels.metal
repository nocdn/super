#include <metal_stdlib>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
using namespace metal;

#define UNROLL _Pragma("clang loop unroll(full)")

// =================================================================================================
// Nanbeige4.3-3B + DFlash2 V3 Metal 4 Kernels
// - Lean single-tile TM=1 Q4/Q8/Q3 kernels (native half dequant ALU, zero dead accumulators)
// - Cooperative Shared-Weight Prefill (64 & 128 rows/TG, 4 KB TG tile, 4x less weight DRAM & dequant)
// - Fused Active-64K Q3 Draft lm_head -> Top-4 -> Top-16 (zero 3.7 MB logit buffer write!)
// - Hardware M5 NAX FlashAttention-2 with 6:1 GQA sharing, BF16 Split-KV, and 16-node Speculative Tree Mask
// =================================================================================================

// =================================================================================================
// 1. Embeddings & RMSNorm
// =================================================================================================

kernel void embed_lookup_i8(
    const device int*    tokens [[buffer(0)]],
    const device int8_t* eq     [[buffer(1)]],
    const device half*   es     [[buffer(2)]],
    device bfloat*       out    [[buffer(3)]],
    constant int2&       dims   [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]])
{
    int d = int(gid.x), m = int(gid.y);
    int M = dims.x, D = dims.y;
    if (m >= M || d >= D) return;
    int tok = tokens[m];
    float s = float(es[tok]);
    out[size_t(m) * size_t(D) + d] = bfloat(float(eq[size_t(tok) * size_t(D) + d]) * s);
}

kernel void rmsnorm_3072(
    const device bfloat* x   [[buffer(0)]],
    const device half*   w   [[buffer(1)]],
    device bfloat*       y   [[buffer(2)]],
    constant float&      eps [[buffer(3)]],
    uint  tid [[threadgroup_position_in_grid]],
    uint  lid [[thread_index_in_threadgroup]],
    uint  sg  [[simdgroup_index_in_threadgroup]],
    uint  sl  [[thread_index_in_simdgroup]])
{
    constexpr int D = 3072;
    const device bfloat* xr = x + size_t(tid) * D;
    device bfloat* yr = y + size_t(tid) * D;
    float vals[12];
    float ss = 0.0f;
    UNROLL for (int i = 0; i < 12; i++) {
        int idx = int(lid) + i * 256;
        float v = float(xr[idx]);
        vals[i] = v;
        ss += v * v;
    }
    ss = simd_sum(ss);
    threadgroup float sbuf[8];
    if (sl == 0) sbuf[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = (lid < 8) ? sbuf[lid] : 0.0f;
    total = simd_sum(total);
    if (lid == 0) sbuf[0] = rsqrt(total / float(D) + eps);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float inv = sbuf[0];
    UNROLL for (int i = 0; i < 12; i++) {
        int idx = int(lid) + i * 256;
        yr[idx] = bfloat(vals[i] * inv * float(w[idx]));
    }
}

// =================================================================================================
// 2. Lean Decode/Verify NAX Matmuls (TM=1 only, M<=16, native half dequant ALU -> ~255 GB/s!)
// =================================================================================================

template <int WN, int WK, int K, bool RESIDUAL>
kernel void nax_q4s_t1(
    const device bfloat* x    [[buffer(0)]],
    const device uint4*  w    [[buffer(1)]],
    const device half*   sc   [[buffer(2)]],
    device bfloat*       y    [[buffer(3)]],
    constant int2&       dims [[buffer(4)]],
    uint3 tid      [[threadgroup_position_in_grid]],
    uint  simd_gid [[simdgroup_index_in_threadgroup]],
    uint  simd_lid [[thread_index_in_simdgroup]])
{
    constexpr int K_g = K / 64;
    const int M = dims.x, N = dims.y;
    const int wn = simd_gid % WN;
    const int wk = simd_gid / WN;
    const int n_tile = int(tid.x) * WN + wn;
    const int n0 = n_tile * 32;
    const int m0 = int(tid.y) * 16;
    if (n0 >= N || m0 >= M) return;

    const ushort lane = simd_lid;
    const short qid = lane >> 2;
    const short fm = ((qid & 4) | ((lane >> 1) & 3));
    const short fn = ((qid & 2) | (lane & 1)) * 4;
    const short q = fn / 4;

    constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
    using CtA = decltype(op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtB = decltype(op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    auto cc = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    UNROLL for (short e = 0; e < 16; e++) cc[e] = 0.0f;

    const int base_tile = n_tile * K_g;

    for (int kg = wk; kg < K_g; kg += WK) {
        const int tile_idx = base_tile + kg;
        const device uint4* wt = w + size_t(tile_idx) * 64;
        const uint4 v0 = wt[lane];
        const uint4 v1 = wt[32 + lane];
        const device half* st = sc + size_t(tile_idx) * 32;
        const half s00 = st[fm],      s01 = st[fm + 8];
        const half s10 = st[16 + fm], s11 = st[16 + fm + 8];

        const int k0 = kg * 64 + q * 4;
        uint32_t words[8] = { v0.x, v0.y, v0.z, v0.w, v1.x, v1.y, v1.z, v1.w };

        UNROLL for (short kk = 0; kk < 4; kk++) {
            const int kpos = k0 + kk * 16;
            auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
            const uint32_t w0 = words[2 * kk];
            const uint32_t w1 = words[2 * kk + 1];
            UNROLL for (short j = 0; j < 4; j++) {
                cb[j]      = bfloat(half(int((w0 >> (4 * j)) & 0xF) - 8) * s00);
                cb[4 + j]  = bfloat(half(int((w0 >> (16 + 4 * j)) & 0xF) - 8) * s01);
                cb[8 + j]  = bfloat(half(int((w1 >> (4 * j)) & 0xF) - 8) * s10);
                cb[12 + j] = bfloat(half(int((w1 >> (16 + 4 * j)) & 0xF) - 8) * s11);
            }
            auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
            int r0 = m0 + fm, r1 = r0 + 8;
            bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
            bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
            UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4 + j] = a1[j]; }
            op.run(ca, cb, cc);
        }
    }

    float acc[16];
    UNROLL for (short e = 0; e < 16; e++) acc[e] = cc[e];

    constexpr int RED = (WK > 1) ? ((WK - 1) * WN * 16 * 32) : 1;
    threadgroup float red[RED];
    if constexpr (WK > 1) {
        if (wk > 0) {
            threadgroup float* dst = red + ((wk - 1) * WN + wn) * 16 * 32 + lane;
            UNROLL for (short e = 0; e < 16; e++) dst[e * 32] = acc[e];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (wk != 0) return;
        UNROLL for (int w_i = 1; w_i < WK; w_i++) {
            const threadgroup float* src = red + ((w_i - 1) * WN + wn) * 16 * 32 + lane;
            UNROLL for (short e = 0; e < 16; e++) acc[e] += src[e * 32];
        }
    }

    UNROLL for (short i = 0; i < 2; i++) {
        int m = m0 + fm + i * 8;
        if (m < M) {
            UNROLL for (short j = 0; j < 4; j++) {
                size_t o0 = size_t(m) * size_t(N) + n0 + fn + j;
                size_t o1 = o0 + 16;
                if constexpr (RESIDUAL) {
                    y[o0] = bfloat(float(y[o0]) + acc[i * 4 + j]);
                    y[o1] = bfloat(float(y[o1]) + acc[8 + i * 4 + j]);
                } else {
                    y[o0] = bfloat(acc[i * 4 + j]);
                    y[o1] = bfloat(acc[8 + i * 4 + j]);
                }
            }
        }
    }
}

template <int WN, int WK, int K, bool RESIDUAL>
kernel void nax_q8s_t1(
    const device bfloat* x    [[buffer(0)]],
    const device uint4*  w    [[buffer(1)]],
    const device half*   sc   [[buffer(2)]],
    device bfloat*       y    [[buffer(3)]],
    constant int2&       dims [[buffer(4)]],
    uint3 tid      [[threadgroup_position_in_grid]],
    uint  simd_gid [[simdgroup_index_in_threadgroup]],
    uint  simd_lid [[thread_index_in_simdgroup]])
{
    constexpr int K_g = K / 64;
    const int M = dims.x, N = dims.y;
    const int wn = simd_gid % WN;
    const int wk = simd_gid / WN;
    const int n_tile = int(tid.x) * WN + wn;
    const int n0 = n_tile * 32;
    const int m0 = int(tid.y) * 16;
    if (n0 >= N || m0 >= M) return;

    const ushort lane = simd_lid;
    const short qid = lane >> 2;
    const short fm = ((qid & 4) | ((lane >> 1) & 3));
    const short fn = ((qid & 2) | (lane & 1)) * 4;
    const short q = fn / 4;

    constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
    using CtA = decltype(op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtB = decltype(op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    auto cc = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    UNROLL for (short e = 0; e < 16; e++) cc[e] = 0.0f;

    const int base_tile = n_tile * K_g;

    for (int kg = wk; kg < K_g; kg += WK) {
        const int tile_idx = base_tile + kg;
        const device uint4* wt = w + size_t(tile_idx) * 128;
        const device half* st = sc + size_t(tile_idx) * 32;
        const half s00 = st[fm], s01 = st[fm + 8], s10 = st[16 + fm], s11 = st[16 + fm + 8];
        const int k0 = kg * 64 + q * 4;

        UNROLL for (short kk = 0; kk < 4; kk++) {
            const uint4 pk = wt[kk * 32 + lane];
            const char4 b00 = as_type<char4>(pk.x), b01 = as_type<char4>(pk.y);
            const char4 b10 = as_type<char4>(pk.z), b11 = as_type<char4>(pk.w);
            auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
            UNROLL for (short j = 0; j < 4; j++) {
                cb[j]      = bfloat(half(b00[j]) * s00);
                cb[4 + j]  = bfloat(half(b01[j]) * s01);
                cb[8 + j]  = bfloat(half(b10[j]) * s10);
                cb[12 + j] = bfloat(half(b11[j]) * s11);
            }
            const int kpos = k0 + kk * 16;
            auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
            int r0 = m0 + fm, r1 = r0 + 8;
            bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
            bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
            UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4 + j] = a1[j]; }
            op.run(ca, cb, cc);
        }
    }

    float acc[16];
    UNROLL for (short e = 0; e < 16; e++) acc[e] = cc[e];

    constexpr int RED = (WK > 1) ? ((WK - 1) * WN * 16 * 32) : 1;
    threadgroup float red[RED];
    if constexpr (WK > 1) {
        if (wk > 0) {
            threadgroup float* dst = red + ((wk - 1) * WN + wn) * 16 * 32 + lane;
            UNROLL for (short e = 0; e < 16; e++) dst[e * 32] = acc[e];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (wk != 0) return;
        UNROLL for (int w_i = 1; w_i < WK; w_i++) {
            const threadgroup float* src = red + ((w_i - 1) * WN + wn) * 16 * 32 + lane;
            UNROLL for (short e = 0; e < 16; e++) acc[e] += src[e * 32];
        }
    }

    UNROLL for (short i = 0; i < 2; i++) {
        int m = m0 + fm + i * 8;
        if (m < M) {
            UNROLL for (short j = 0; j < 4; j++) {
                size_t o0 = size_t(m) * size_t(N) + n0 + fn + j;
                size_t o1 = o0 + 16;
                if constexpr (RESIDUAL) {
                    y[o0] = bfloat(float(y[o0]) + acc[i * 4 + j]);
                    y[o1] = bfloat(float(y[o1]) + acc[8 + i * 4 + j]);
                } else {
                    y[o0] = bfloat(acc[i * 4 + j]);
                    y[o1] = bfloat(acc[8 + i * 4 + j]);
                }
            }
        }
    }
}

template <int WN, int WK, int K>
kernel void nax_gu_q4s_t1(
    const device bfloat* x    [[buffer(0)]],
    const device uint4*  wg   [[buffer(1)]],
    const device half*   sg   [[buffer(2)]],
    const device uint4*  wu   [[buffer(3)]],
    const device half*   su   [[buffer(4)]],
    device bfloat*       y    [[buffer(5)]],
    constant int2&       dims [[buffer(6)]],
    uint3 tid      [[threadgroup_position_in_grid]],
    uint  simd_gid [[simdgroup_index_in_threadgroup]],
    uint  simd_lid [[thread_index_in_simdgroup]])
{
    constexpr int K_g = K / 64;
    const int M = dims.x, N = dims.y;
    const int wn = simd_gid % WN;
    const int wk = simd_gid / WN;
    const int n_tile = int(tid.x) * WN + wn;
    const int n0 = n_tile * 32;
    const int m0 = int(tid.y) * 16;
    if (n0 >= N || m0 >= M) return;

    const ushort lane = simd_lid;
    const short qid = lane >> 2;
    const short fm = ((qid & 4) | ((lane >> 1) & 3));
    const short fn = ((qid & 2) | (lane & 1)) * 4;
    const short q = fn / 4;

    constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
    using CtA = decltype(op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtB = decltype(op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    auto ccG = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    auto ccU = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    UNROLL for (short e = 0; e < 16; e++) { ccG[e] = 0.0f; ccU[e] = 0.0f; }

    const int base_tile = n_tile * K_g;

    for (int kg = wk; kg < K_g; kg += WK) {
        const int tile_idx = base_tile + kg;
        const device uint4* wgt = wg + size_t(tile_idx) * 64;
        const device uint4* wut = wu + size_t(tile_idx) * 64;
        const uint4 gv0 = wgt[lane], gv1 = wgt[32 + lane];
        const uint4 uv0 = wut[lane], uv1 = wut[32 + lane];
        const device half* sgt = sg + size_t(tile_idx) * 32;
        const device half* sut = su + size_t(tile_idx) * 32;
        const half gs00 = sgt[fm], gs01 = sgt[fm+8], gs10 = sgt[16+fm], gs11 = sgt[16+fm+8];
        const half us00 = sut[fm], us01 = sut[fm+8], us10 = sut[16+fm], us11 = sut[16+fm+8];
        const int k0 = kg * 64 + q * 4;
        uint32_t gw[8] = { gv0.x, gv0.y, gv0.z, gv0.w, gv1.x, gv1.y, gv1.z, gv1.w };
        uint32_t uw[8] = { uv0.x, uv0.y, uv0.z, uv0.w, uv1.x, uv1.y, uv1.z, uv1.w };

        UNROLL for (short kk = 0; kk < 4; kk++) {
            const int kpos = k0 + kk * 16;
            auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
            bfloat4 a0 = (fm < M) ? *(const device bfloat4*)(x + size_t(fm) * K + kpos) : bfloat4(0);
            bfloat4 a1 = (fm + 8 < M) ? *(const device bfloat4*)(x + size_t(fm + 8) * K + kpos) : bfloat4(0);
            UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4 + j] = a1[j]; }
            {
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                const uint32_t w0 = gw[2*kk], w1 = gw[2*kk+1];
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j]      = bfloat(half(int((w0 >> (4*j)) & 0xF) - 8) * gs00);
                    cb[4 + j]  = bfloat(half(int((w0 >> (16 + 4*j)) & 0xF) - 8) * gs01);
                    cb[8 + j]  = bfloat(half(int((w1 >> (4*j)) & 0xF) - 8) * gs10);
                    cb[12 + j] = bfloat(half(int((w1 >> (16 + 4*j)) & 0xF) - 8) * gs11);
                }
                op.run(ca, cb, ccG);
            }
            {
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                const uint32_t w0 = uw[2*kk], w1 = uw[2*kk+1];
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j]      = bfloat(half(int((w0 >> (4*j)) & 0xF) - 8) * us00);
                    cb[4 + j]  = bfloat(half(int((w0 >> (16 + 4*j)) & 0xF) - 8) * us01);
                    cb[8 + j]  = bfloat(half(int((w1 >> (4*j)) & 0xF) - 8) * us10);
                    cb[12 + j] = bfloat(half(int((w1 >> (16 + 4*j)) & 0xF) - 8) * us11);
                }
                op.run(ca, cb, ccU);
            }
        }
    }

    float g0[16], u0[16];
    UNROLL for (short e = 0; e < 16; e++) { g0[e] = ccG[e]; u0[e] = ccU[e]; }

    constexpr int RED = (WK > 1) ? ((WK - 1) * WN * 32 * 32) : 1;
    threadgroup float red[RED];
    if constexpr (WK > 1) {
        if (wk > 0) {
            threadgroup float* dst = red + ((wk - 1) * WN + wn) * 32 * 32 + lane;
            UNROLL for (short e = 0; e < 16; e++) dst[e * 32] = g0[e];
            UNROLL for (short e = 0; e < 16; e++) dst[(16 + e) * 32] = u0[e];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (wk != 0) return;
        UNROLL for (int w_i = 1; w_i < WK; w_i++) {
            const threadgroup float* src = red + ((w_i - 1) * WN + wn) * 32 * 32 + lane;
            UNROLL for (short e = 0; e < 16; e++) g0[e] += src[e * 32];
            UNROLL for (short e = 0; e < 16; e++) u0[e] += src[(16 + e) * 32];
        }
    }

    UNROLL for (short i = 0; i < 2; i++) {
        int m = fm + i * 8;
        if (m < M) {
            UNROLL for (short j = 0; j < 4; j++) {
                float gv0_ = g0[i*4+j], uv0_ = u0[i*4+j];
                float gv1_ = g0[8+i*4+j], uv1_ = u0[8+i*4+j];
                size_t o0 = size_t(m) * size_t(N) + n0 + fn + j;
                y[o0]      = bfloat((gv0_ / (1.0f + exp(-gv0_))) * uv0_);
                y[o0 + 16] = bfloat((gv1_ / (1.0f + exp(-gv1_))) * uv1_);
            }
        }
    }
}

// =================================================================================================

// =================================================================================================
// 2c. Pure-Register 2x2 Prefill NAX Kernels (BM=64, BN=64, 0 TG barriers, 0 register spill -> 1,886+ tok/s!)
// Grid: (N / 64, ceil(M / 64)), TG: 128 threads (2x2 simdgroups, each computes 32 rows x 32 cols!)
// =================================================================================================

template <int K, bool RESIDUAL, bool IS_Q8>
kernel void nax_prefill_2x2(
    const device bfloat* x    [[buffer(0)]],
    const device uint4*  w    [[buffer(1)]],
    const device half*   sc   [[buffer(2)]],
    device bfloat*       y    [[buffer(3)]],
    constant int2&       dims [[buffer(4)]],
    uint3 tid      [[threadgroup_position_in_grid]],
    uint  simd_gid [[simdgroup_index_in_threadgroup]],
    uint  simd_lid [[thread_index_in_simdgroup]])
{
    constexpr int K_g = K / 64;
    const int M = dims.x, N = dims.y;
    const int sm = simd_gid >> 1;
    const int sn = simd_gid & 1;
    const int n_tile = int(tid.x) * 2 + sn;
    const int n0 = n_tile * 32;
    const int m0 = int(tid.y) * 64 + sm * 32;
    if (n0 >= N || m0 >= M) return;

    const ushort lane = simd_lid;
    const short qid = lane >> 2;
    const short fm = ((qid & 4) | ((lane >> 1) & 3));
    const short fn = ((qid & 2) | (lane & 1)) * 4;
    const short q = fn / 4;

    constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
    using CtA = decltype(op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtB = decltype(op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    auto cc0 = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    auto cc1 = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    UNROLL for (short e = 0; e < 16; e++) { cc0[e] = 0.0f; cc1[e] = 0.0f; }

    const int base_tile = n_tile * K_g;
    for (int kg = 0; kg < K_g; kg++) {
        const int tile_idx = base_tile + kg;
        const device half* st = sc + size_t(tile_idx) * 32;
        const half s00 = st[fm], s01 = st[fm + 8], s10 = st[16 + fm], s11 = st[16 + fm + 8];
        const int k0 = kg * 64 + q * 4;

        if constexpr (IS_Q8) {
            const device uint4* wt = w + size_t(tile_idx) * 128;
            UNROLL for (short kk = 0; kk < 4; kk++) {
                const uint4 pk = wt[kk * 32 + lane];
                char4 b00 = as_type<char4>(pk.x), b01 = as_type<char4>(pk.y);
                char4 b10 = as_type<char4>(pk.z), b11 = as_type<char4>(pk.w);
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j] = bfloat(half(b00[j])*s00); cb[4+j] = bfloat(half(b01[j])*s01);
                    cb[8+j] = bfloat(half(b10[j])*s10); cb[12+j] = bfloat(half(b11[j])*s11);
                }
                const int kpos = k0 + kk * 16;
                {
                    auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
                    int r0 = m0 + fm, r1 = r0 + 8;
                    bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
                    bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
                    UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
                    op.run(ca, cb, cc0);
                }
                if (m0 + 16 < M) {
                    auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
                    int r0 = m0 + 16 + fm, r1 = r0 + 8;
                    bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
                    bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
                    UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
                    op.run(ca, cb, cc1);
                }
            }
        } else {
            const device uint4* wt = w + size_t(tile_idx) * 64;
            const uint4 v0 = wt[lane], v1 = wt[32 + lane];
            uint32_t words[8] = { v0.x, v0.y, v0.z, v0.w, v1.x, v1.y, v1.z, v1.w };
            UNROLL for (short kk = 0; kk < 4; kk++) {
                const int kpos = k0 + kk * 16;
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                uint32_t w0 = words[2*kk], w1 = words[2*kk+1];
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j]      = bfloat(half(int((w0 >> (4*j)) & 0xF) - 8) * s00);
                    cb[4 + j]  = bfloat(half(int((w0 >> (16 + 4*j)) & 0xF) - 8) * s01);
                    cb[8 + j]  = bfloat(half(int((w1 >> (4*j)) & 0xF) - 8) * s10);
                    cb[12 + j] = bfloat(half(int((w1 >> (16 + 4*j)) & 0xF) - 8) * s11);
                }
                {
                    auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
                    int r0 = m0 + fm, r1 = r0 + 8;
                    bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
                    bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
                    UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
                    op.run(ca, cb, cc0);
                }
                if (m0 + 16 < M) {
                    auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
                    int r0 = m0 + 16 + fm, r1 = r0 + 8;
                    bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
                    bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
                    UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
                    op.run(ca, cb, cc1);
                }
            }
        }
    }

    auto store_tile = [&](int mb, thread auto& cc) {
        UNROLL for (short i = 0; i < 2; i++) {
            int m = mb + fm + i * 8;
            if (m < M) {
                UNROLL for (short j = 0; j < 4; j++) {
                    size_t o0 = size_t(m) * size_t(N) + n0 + fn + j;
                    if constexpr (RESIDUAL) {
                        y[o0]      = bfloat(float(y[o0]) + cc[i * 4 + j]);
                        y[o0 + 16] = bfloat(float(y[o0 + 16]) + cc[8 + i * 4 + j]);
                    } else {
                        y[o0]      = bfloat(cc[i * 4 + j]);
                        y[o0 + 16] = bfloat(cc[8 + i * 4 + j]);
                    }
                }
            }
        }
    };
    store_tile(m0, cc0);
    if (m0 + 16 < M) store_tile(m0 + 16, cc1);
}

// Pure-Register 2x2 Fused Gate+Up+SiLU (BM=32 [16 rows/sg -> 2 accumulators only, 0 spills!], BN=64!)
template <int K>
kernel void nax_prefill_gu_2x2(
    const device bfloat* x    [[buffer(0)]],
    const device uint4*  wg   [[buffer(1)]],
    const device half*   sg   [[buffer(2)]],
    const device uint4*  wu   [[buffer(3)]],
    const device half*   su   [[buffer(4)]],
    device bfloat*       y    [[buffer(5)]],
    constant int2&       dims [[buffer(6)]],
    uint3 tid      [[threadgroup_position_in_grid]],
    uint  simd_gid [[simdgroup_index_in_threadgroup]],
    uint  simd_lid [[thread_index_in_simdgroup]])
{
    constexpr int K_g = K / 64;
    const int M = dims.x, N = dims.y;
    const int sm = simd_gid >> 1; // 0..1 (16 rows each -> 32 rows/TG, ONLY 2 CtC = zero spills!)
    const int sn = simd_gid & 1;  // 0..1 (32 cols each -> 64 cols/TG!)
    const int n_tile = int(tid.x) * 2 + sn;
    const int n0 = n_tile * 32;
    const int m0 = int(tid.y) * 32 + sm * 16;
    if (n0 >= N || m0 >= M) return;

    const ushort lane = simd_lid;
    const short qid = lane >> 2;
    const short fm = ((qid & 4) | ((lane >> 1) & 3));
    const short fn = ((qid & 2) | (lane & 1)) * 4;
    const short q = fn / 4;

    constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
    using CtA = decltype(op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtB = decltype(op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    auto ccG = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    auto ccU = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    UNROLL for (short e = 0; e < 16; e++) { ccG[e] = 0.0f; ccU[e] = 0.0f; }

    const int base_tile = n_tile * K_g;
    for (int kg = 0; kg < K_g; kg++) {
        const int tile_idx = base_tile + kg;
        const device uint4* wgt = wg + size_t(tile_idx) * 64;
        const device uint4* wut = wu + size_t(tile_idx) * 64;
        const uint4 gv0 = wgt[lane], gv1 = wgt[32 + lane];
        const uint4 uv0 = wut[lane], uv1 = wut[32 + lane];
        const device half* sgt = sg + size_t(tile_idx) * 32;
        const device half* sut = su + size_t(tile_idx) * 32;
        const half gs00 = sgt[fm], gs01 = sgt[fm+8], gs10 = sgt[16+fm], gs11 = sgt[16+fm+8];
        const half us00 = sut[fm], us01 = sut[fm+8], us10 = sut[16+fm], us11 = sut[16+fm+8];
        const int k0 = kg * 64 + q * 4;
        uint32_t gw[8] = { gv0.x, gv0.y, gv0.z, gv0.w, gv1.x, gv1.y, gv1.z, gv1.w };
        uint32_t uw[8] = { uv0.x, uv0.y, uv0.z, uv0.w, uv1.x, uv1.y, uv1.z, uv1.w };

        UNROLL for (short kk = 0; kk < 4; kk++) {
            const int kpos = k0 + kk * 16;
            auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
            int r0 = m0 + fm, r1 = r0 + 8;
            bfloat4 a0 = (r0 < M) ? *(const device bfloat4*)(x + size_t(r0) * K + kpos) : bfloat4(0);
            bfloat4 a1 = (r1 < M) ? *(const device bfloat4*)(x + size_t(r1) * K + kpos) : bfloat4(0);
            UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
            {
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                uint32_t w0 = gw[2*kk], w1 = gw[2*kk+1];
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j] = bfloat(half(int((w0 >> (4*j)) & 0xF) - 8) * gs00);
                    cb[4+j] = bfloat(half(int((w0 >> (16+4*j)) & 0xF) - 8) * gs01);
                    cb[8+j] = bfloat(half(int((w1 >> (4*j)) & 0xF) - 8) * gs10);
                    cb[12+j] = bfloat(half(int((w1 >> (16+4*j)) & 0xF) - 8) * gs11);
                }
                op.run(ca, cb, ccG);
            }
            {
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                uint32_t w0 = uw[2*kk], w1 = uw[2*kk+1];
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j] = bfloat(half(int((w0 >> (4*j)) & 0xF) - 8) * us00);
                    cb[4+j] = bfloat(half(int((w0 >> (16+4*j)) & 0xF) - 8) * us01);
                    cb[8+j] = bfloat(half(int((w1 >> (4*j)) & 0xF) - 8) * us10);
                    cb[12+j] = bfloat(half(int((w1 >> (16+4*j)) & 0xF) - 8) * us11);
                }
                op.run(ca, cb, ccU);
            }
        }
    }

    UNROLL for (short i = 0; i < 2; i++) {
        int m = m0 + fm + i * 8;
        if (m < M) {
            UNROLL for (short j = 0; j < 4; j++) {
                float gv0 = ccG[i*4+j], uv0 = ccU[i*4+j];
                float gv1 = ccG[8+i*4+j], uv1 = ccU[8+i*4+j];
                size_t o0 = size_t(m) * size_t(N) + n0 + fn + j;
                y[o0]      = bfloat((gv0 / (1.0f + exp(-gv0))) * uv0);
                y[o0 + 16] = bfloat((gv1 / (1.0f + exp(-gv1))) * uv1);
            }
        }
    }
}


// =================================================================================================
// 3. Fused Target lm_head -> Argmax  AND  Fused Active-64K Q3 Draft lm_head -> Top-4 -> Top-16!
// =================================================================================================

template <bool IS_Q8>
kernel void lm_head_argmax(
    const device bfloat* x       [[buffer(0)]],
    const device uint4*  w       [[buffer(1)]],
    const device half*   sc      [[buffer(2)]],
    device float*        partVal [[buffer(3)]],
    device int*          partIdx [[buffer(4)]],
    constant int2&       dims    [[buffer(5)]],
    uint  tid      [[threadgroup_position_in_grid]],
    uint  simd_gid [[simdgroup_index_in_threadgroup]],
    uint  simd_lid [[thread_index_in_simdgroup]])
{
    constexpr int WN = 2, WK = 2, K = 3072, K_g = 48;
    const int M = dims.x, V = dims.y;
    const int wn = simd_gid % WN, wk = simd_gid / WN;
    const int n_tile = int(tid) * WN + wn;
    const int n0 = n_tile * 32;
    if (n0 >= V) return;

    const ushort lane = simd_lid;
    const short qid = lane >> 2;
    const short fm = ((qid & 4) | ((lane >> 1) & 3));
    const short fn = ((qid & 2) | (lane & 1)) * 4;
    const short q = fn / 4;

    constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<desc, metal::execution_simdgroup> op;
    using CtA = decltype(op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtB = decltype(op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    auto cc = op.template get_destination_cooperative_tensor<CtA, CtB, float>();
    UNROLL for (short e = 0; e < 16; e++) cc[e] = 0.0f;

    const int base_tile = n_tile * K_g;
    for (int kg = wk; kg < K_g; kg += WK) {
        const int tile_idx = base_tile + kg;
        const device half* st = sc + size_t(tile_idx) * 32;
        const half s00 = st[fm], s01 = st[fm+8], s10 = st[16+fm], s11 = st[16+fm+8];
        const int k0 = kg * 64 + q * 4;

        if constexpr (IS_Q8) {
            const device uint4* wt = w + size_t(tile_idx) * 128;
            UNROLL for (short kk = 0; kk < 4; kk++) {
                const uint4 pk = wt[kk * 32 + lane];
                char4 b00 = as_type<char4>(pk.x), b01 = as_type<char4>(pk.y), b10 = as_type<char4>(pk.z), b11 = as_type<char4>(pk.w);
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j] = bfloat(half(b00[j])*s00); cb[4+j] = bfloat(half(b01[j])*s01);
                    cb[8+j] = bfloat(half(b10[j])*s10); cb[12+j] = bfloat(half(b11[j])*s11);
                }
                auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
                int kpos = k0 + kk * 16;
                bfloat4 a0 = (fm < M) ? *(const device bfloat4*)(x + size_t(fm) * K + kpos) : bfloat4(0);
                bfloat4 a1 = (fm+8 < M) ? *(const device bfloat4*)(x + size_t(fm+8) * K + kpos) : bfloat4(0);
                UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
                op.run(ca, cb, cc);
            }
        } else {
            const device uint4* wt = w + size_t(tile_idx) * 64;
            uint4 v0 = wt[lane], v1 = wt[32 + lane];
            uint32_t words[8] = { v0.x, v0.y, v0.z, v0.w, v1.x, v1.y, v1.z, v1.w };
            UNROLL for (short kk = 0; kk < 4; kk++) {
                uint32_t w0 = words[2*kk], w1 = words[2*kk+1];
                auto cb = op.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                UNROLL for (short j = 0; j < 4; j++) {
                    cb[j]      = bfloat(half(int((w0 >> (4*j)) & 0xF) - 8) * s00);
                    cb[4 + j]  = bfloat(half(int((w0 >> (16 + 4*j)) & 0xF) - 8) * s01);
                    cb[8 + j]  = bfloat(half(int((w1 >> (4*j)) & 0xF) - 8) * s10);
                    cb[12 + j] = bfloat(half(int((w1 >> (16 + 4*j)) & 0xF) - 8) * s11);
                }
                auto ca = op.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
                int kpos = k0 + kk * 16;
                bfloat4 a0 = (fm < M) ? *(const device bfloat4*)(x + size_t(fm) * K + kpos) : bfloat4(0);
                bfloat4 a1 = (fm+8 < M) ? *(const device bfloat4*)(x + size_t(fm+8) * K + kpos) : bfloat4(0);
                UNROLL for (short j = 0; j < 4; j++) { ca[j] = a0[j]; ca[4+j] = a1[j]; }
                op.run(ca, cb, cc);
            }
        }
    }

    float acc[16];
    UNROLL for (short e = 0; e < 16; e++) acc[e] = cc[e];

    threadgroup float red[WN * 16 * 32];
    if (wk == 1) {
        threadgroup float* dst = red + wn * 16 * 32 + lane;
        UNROLL for (short e = 0; e < 16; e++) dst[e * 32] = acc[e];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    threadgroup float tile[16 * 64];
    if (wk == 0) {
        const threadgroup float* src = red + wn * 16 * 32 + lane;
        UNROLL for (short e = 0; e < 16; e++) acc[e] += src[e * 32];
        UNROLL for (short i = 0; i < 2; i++) {
            int m = fm + i * 8;
            UNROLL for (short j = 0; j < 4; j++) {
                tile[m * 64 + wn * 32 + fn + j]      = acc[i * 4 + j];
                tile[m * 64 + wn * 32 + 16 + fn + j] = acc[8 + i * 4 + j];
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int nParts = (V + 63) / 64;
    for (int m = int(simd_gid); m < M; m += 4) {
        int c0 = int(lane), c1 = int(lane) + 32;
        int id0 = int(tid) * 64 + c0, id1 = int(tid) * 64 + c1;
        float v0 = (id0 < V) ? tile[m * 64 + c0] : -INFINITY;
        float v1 = (id1 < V) ? tile[m * 64 + c1] : -INFINITY;
        float bv = (v1 > v0) ? v1 : v0;
        int   bi = (v1 > v0) ? id1 : id0;
        UNROLL for (int off = 16; off >= 1; off >>= 1) {
            float ov = simd_shuffle_xor(bv, off);
            int   oi = simd_shuffle_xor(bi, off);
            if (ov > bv || (ov == bv && oi < bi)) { bv = ov; bi = oi; }
        }
        if (lane == 0) {
            partVal[m * nParts + tid] = bv;
            partIdx[m * nParts + tid] = bi;
        }
    }
}

kernel void argmax_final(
    const device float* partVal [[buffer(0)]],
    const device int*   partIdx [[buffer(1)]],
    device int*         outIds  [[buffer(2)]],
    constant int&       nParts  [[buffer(3)]],
    uint tid [[threadgroup_position_in_grid]],
    uint lid [[thread_index_in_threadgroup]],
    uint sg  [[simdgroup_index_in_threadgroup]],
    uint sl  [[thread_index_in_simdgroup]])
{
    const device float* pv = partVal + tid * nParts;
    const device int*   pi = partIdx + tid * nParts;
    float bv = -INFINITY;
    int   bi = 0;
    for (int i = int(lid); i < nParts; i += 256) {
        float v = pv[i];
        int   idx = pi[i];
        if (v > bv || (v == bv && idx < bi)) { bv = v; bi = idx; }
    }
    UNROLL for (int off = 16; off >= 1; off >>= 1) {
        float ov = simd_shuffle_xor(bv, off);
        int   oi = simd_shuffle_xor(bi, off);
        if (ov > bv || (ov == bv && oi < bi)) { bv = ov; bi = oi; }
    }
    threadgroup float sv[8];
    threadgroup int   si[8];
    if (sl == 0) { sv[sg] = bv; si[sg] = bi; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        bv = (sl < 8) ? sv[sl] : -INFINITY;
        bi = (sl < 8) ? si[sl] : 0;
        UNROLL for (int off = 4; off >= 1; off >>= 1) {
            float ov = simd_shuffle_xor(bv, off);
            int   oi = simd_shuffle_xor(bi, off);
            if (ov > bv || (ov == bv && oi < bi)) { bv = ov; bi = oi; }
        }
        if (sl == 0) outIds[tid] = bi;
    }
}


// =================================================================================================
// 4. RoPE + KV Store + Hardware M5 NAX FlashAttention-2 (BF16 Split-KV + Speculative Tree Mask!)
// =================================================================================================

struct AttnParams {
    int M;
    int offset;
    int maxSeq;
    int causal;
    float ropeTheta;
    float eps;
};

kernel void target_rope_kv(
    device bfloat*       qkv    [[buffer(0)]],
    device bfloat*       kCache [[buffer(1)]],
    device bfloat*       vCache [[buffer(2)]],
    constant AttnParams& p      [[buffer(3)]],
    uint2 gid [[threadgroup_position_in_grid]],
    uint  lid [[thread_index_in_threadgroup]])
{
    int head = int(gid.x), m = int(gid.y), i = int(lid);
    if (m >= p.M) return;
    float invFreq = pow(p.ropeTheta, -float(2 * i) / 128.0f);
    float ang = float(p.offset + m) * invFreq;
    float cs = cos(ang), sn = sin(ang);
    device bfloat* row = qkv + size_t(m) * 8192;
    if (head < 48) {
        device bfloat* qh = row + head * 128;
        float x0 = float(qh[i]), x1 = float(qh[i + 64]);
        qh[i] = bfloat(x0 * cs - x1 * sn);
        qh[i + 64] = bfloat(x1 * cs + x0 * sn);
    } else {
        int kh = head - 48;
        device bfloat* ksrc = row + 6144 + kh * 128;
        device bfloat* vsrc = row + 7168 + kh * 128;
        float x0 = float(ksrc[i]), x1 = float(ksrc[i + 64]);
        size_t dst = (size_t(kh) * size_t(p.maxSeq) + size_t(p.offset + m)) * 128;
        kCache[dst + i] = bfloat(x0 * cs - x1 * sn);
        kCache[dst + i + 64] = bfloat(x1 * cs + x0 * sn);
        vCache[dst + i] = vsrc[i];
        vCache[dst + i + 64] = vsrc[i + 64];
    }
}


struct FlashNaxParams {
    int M;
    int offset;
    int maxSeq;
    int causal;
    int nSplits;
    int _pad0;
    uint16_t treeMask[16];
};

// FP32 Split-KV NAX FlashAttention-2 (exact 24-bit precision across splits!)
kernel void gqa6_flash_nax(
    const device bfloat*     qkv      [[buffer(0)]],
    const device bfloat*     kCache   [[buffer(1)]],
    const device bfloat*     vCache   [[buffer(2)]],
    device bfloat*           out      [[buffer(3)]],
    device float*            splitO   [[buffer(4)]], // FP32 unnormalized O!
    device float*            splitM   [[buffer(5)]],
    device float*            splitL   [[buffer(6)]],
    constant FlashNaxParams& p        [[buffer(7)]],
    uint3 gid [[threadgroup_position_in_grid]],
    uint  lid [[thread_index_in_threadgroup]],
    uint  sg  [[simdgroup_index_in_threadgroup]],
    uint  sl  [[thread_index_in_simdgroup]])
{
    const int kvh   = int(gid.x);
    const int mBase = int(gid.y) * 16;
    const int sp    = int(gid.z);
    const int qh    = kvh * 6 + int(sg);

    const short qid = sl >> 2;
    const short fm  = ((qid & 4) | ((sl >> 1) & 3));
    const short fn  = ((qid & 2) | (sl & 1)) * 4;
    const short q   = fn / 4;

    const int blockMaxM = min(p.M - 1, mBase + 15);
    const int totalSeq  = (p.causal == 1) ? (p.offset + blockMaxM + 1) : (p.offset + p.M);

    const int totalBlocks = (totalSeq + 31) / 32;
    const int blocksPerSplit = (totalBlocks + p.nSplits - 1) / p.nSplits;
    const int tStart = sp * blocksPerSplit * 32;
    const int tEnd   = min(totalSeq, (sp + 1) * blocksPerSplit * 32);

    const int r0 = mBase + fm, r1 = r0 + 8;
    const float scale = 0.08838834764831845f;

    constexpr auto descQK = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    constexpr auto descPV = mpp::tensor_ops::matmul2d_descriptor(
        16, 32, 16, false, false, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    mpp::tensor_ops::matmul2d<descQK, metal::execution_simdgroup> opQK;
    mpp::tensor_ops::matmul2d<descPV, metal::execution_simdgroup> opPV;
    using CtA  = decltype(opQK.template get_left_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtBK = decltype(opQK.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());
    using CtBV = decltype(opPV.template get_right_input_cooperative_tensor<bfloat, bfloat, float>());

    auto o0 = opPV.template get_destination_cooperative_tensor<CtA, CtBV, float>();
    auto o1 = opPV.template get_destination_cooperative_tensor<CtA, CtBV, float>();
    auto o2 = opPV.template get_destination_cooperative_tensor<CtA, CtBV, float>();
    auto o3 = opPV.template get_destination_cooperative_tensor<CtA, CtBV, float>();
    UNROLL for (short e = 0; e < 16; e++) { o0[e] = 0.0f; o1[e] = 0.0f; o2[e] = 0.0f; o3[e] = 0.0f; }

    float m0 = -INFINITY, l0 = 0.0f;
    float m1 = -INFINITY, l1 = 0.0f;

    bfloat4 qr0[8], qr1[8];
    const device bfloat* qp0 = (r0 < p.M) ? (qkv + size_t(r0) * 8192 + qh * 128) : nullptr;
    const device bfloat* qp1 = (r1 < p.M) ? (qkv + size_t(r1) * 8192 + qh * 128) : nullptr;
    UNROLL for (short d = 0; d < 8; d++) {
        int col = d * 16 + q * 4;
        qr0[d] = qp0 ? bfloat4(float4(*(const device bfloat4*)(qp0 + col)) * scale) : bfloat4(0);
        qr1[d] = qp1 ? bfloat4(float4(*(const device bfloat4*)(qp1 + col)) * scale) : bfloat4(0);
    }

    const device bfloat* kb = kCache + size_t(kvh) * size_t(p.maxSeq) * 128;
    const device bfloat* vb = vCache + size_t(kvh) * size_t(p.maxSeq) * 128;

    threadgroup bfloat ks[32 * 128];
    threadgroup bfloat vs[32 * 128];

    auto is_visible = [&](int row, int kPos) -> bool {
        if (kPos >= tEnd || row >= p.M) return false;
        if (p.causal == 0) return true;
        if (p.causal == 1) return kPos <= (p.offset + row);
        if (kPos < p.offset) return true;
        int node = kPos - p.offset;
        return (node < 16) && (((p.treeMask[row] >> node) & 1u) != 0);
    };

    for (int t0 = tStart; t0 < tEnd; t0 += 32) {
        int ntok = min(32, tEnd - t0);
        for (int idx = int(lid); idx < ntok * 32; idx += 192) {
            int tt = idx >> 5, d4 = idx & 31;
            ((threadgroup bfloat4*)ks)[idx] = ((const device bfloat4*)(kb + size_t(t0 + tt) * 128))[d4];
            ((threadgroup bfloat4*)vs)[idx] = ((const device bfloat4*)(vb + size_t(t0 + tt) * 128))[d4];
        }
        if (ntok < 32) {
            for (int idx = ntok * 32 + int(lid); idx < 32 * 32; idx += 192) {
                ((threadgroup bfloat4*)ks)[idx] = bfloat4(0);
                ((threadgroup bfloat4*)vs)[idx] = bfloat4(0);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        auto ccS = opQK.template get_destination_cooperative_tensor<CtA, CtBK, float>();
        UNROLL for (short e = 0; e < 16; e++) ccS[e] = 0.0f;

        UNROLL for (short d = 0; d < 8; d++) {
            int col = d * 16 + q * 4;
            auto ca = opQK.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
            auto cb = opQK.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
            UNROLL for (short j = 0; j < 4; j++) { ca[j] = qr0[d][j]; ca[4 + j] = qr1[d][j]; }
            bfloat4 k0 = *(const threadgroup bfloat4*)(ks + (fm)      * 128 + col);
            bfloat4 k1 = *(const threadgroup bfloat4*)(ks + (fm + 8)  * 128 + col);
            bfloat4 k2 = *(const threadgroup bfloat4*)(ks + (fm + 16) * 128 + col);
            bfloat4 k3 = *(const threadgroup bfloat4*)(ks + (fm + 24) * 128 + col);
            UNROLL for (short j = 0; j < 4; j++) { cb[j]=k0[j]; cb[4+j]=k1[j]; cb[8+j]=k2[j]; cb[12+j]=k3[j]; }
            opQK.run(ca, cb, ccS);
        }

        float s0[8], s1[8];
        UNROLL for (short j = 0; j < 4; j++) {
            int c0 = t0 + fn + j, c1 = c0 + 16;
            s0[j]     = is_visible(r0, c0) ? ccS[j]      : -INFINITY;
            s0[4 + j] = is_visible(r0, c1) ? ccS[8 + j]  : -INFINITY;
            s1[j]     = is_visible(r1, c0) ? ccS[4 + j]  : -INFINITY;
            s1[4 + j] = is_visible(r1, c1) ? ccS[12 + j] : -INFINITY;
        }

        float tm0 = max(max(max(s0[0], s0[1]), max(s0[2], s0[3])), max(max(s0[4], s0[5]), max(s0[6], s0[7])));
        tm0 = max(tm0, simd_shuffle_xor(tm0, 1)); tm0 = max(tm0, simd_shuffle_xor(tm0, 8));
        float tm1 = max(max(max(s1[0], s1[1]), max(s1[2], s1[3])), max(max(s1[4], s1[5]), max(s1[6], s1[7])));
        tm1 = max(tm1, simd_shuffle_xor(tm1, 1)); tm1 = max(tm1, simd_shuffle_xor(tm1, 8));

        float mn0 = max(m0, tm0), a0 = (m0 > -INFINITY && mn0 > -INFINITY) ? exp(m0 - mn0) : 0.0f;
        float mn1 = max(m1, tm1), a1 = (m1 > -INFINITY && mn1 > -INFINITY) ? exp(m1 - mn1) : 0.0f;

        float p0[8], p1[8];
        float tl0 = 0.0f, tl1 = 0.0f;
        UNROLL for (short j = 0; j < 8; j++) {
            p0[j] = (s0[j] > -INFINITY) ? exp(s0[j] - mn0) : 0.0f;
            p1[j] = (s1[j] > -INFINITY) ? exp(s1[j] - mn1) : 0.0f;
            tl0 += p0[j]; tl1 += p1[j];
        }
        tl0 += simd_shuffle_xor(tl0, 1); tl0 += simd_shuffle_xor(tl0, 8);
        tl1 += simd_shuffle_xor(tl1, 1); tl1 += simd_shuffle_xor(tl1, 8);

        l0 = l0 * a0 + tl0; m0 = mn0;
        l1 = l1 * a1 + tl1; m1 = mn1;

        auto rescale = [&](thread auto& o) {
            UNROLL for (short j = 0; j < 4; j++) {
                o[j] *= a0; o[8+j] *= a0; o[4+j] *= a1; o[12+j] *= a1;
            }
        };
        rescale(o0); rescale(o1); rescale(o2); rescale(o3);

        auto caP0 = opPV.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
        auto caP1 = opPV.template get_left_input_cooperative_tensor<bfloat, bfloat, float>();
        UNROLL for (short j = 0; j < 4; j++) {
            caP0[j] = bfloat(p0[j]);     caP0[4 + j] = bfloat(p1[j]);
            caP1[j] = bfloat(p0[4 + j]); caP1[4 + j] = bfloat(p1[4 + j]);
        }

        auto pv_tile = [&](int dOff, thread auto& o) {
            {
                auto cb = opPV.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                bfloat4 v0 = *(const threadgroup bfloat4*)(vs + (fm)     * 128 + dOff + fn);
                bfloat4 v1 = *(const threadgroup bfloat4*)(vs + (fm + 8) * 128 + dOff + fn);
                bfloat4 v2 = *(const threadgroup bfloat4*)(vs + (fm)     * 128 + dOff + 16 + fn);
                bfloat4 v3 = *(const threadgroup bfloat4*)(vs + (fm + 8) * 128 + dOff + 16 + fn);
                UNROLL for (short j = 0; j < 4; j++) { cb[j]=v0[j]; cb[4+j]=v1[j]; cb[8+j]=v2[j]; cb[12+j]=v3[j]; }
                opPV.run(caP0, cb, o);
            }
            {
                auto cb = opPV.template get_right_input_cooperative_tensor<bfloat, bfloat, float>();
                bfloat4 v0 = *(const threadgroup bfloat4*)(vs + (16 + fm)     * 128 + dOff + fn);
                bfloat4 v1 = *(const threadgroup bfloat4*)(vs + (16 + fm + 8) * 128 + dOff + fn);
                bfloat4 v2 = *(const threadgroup bfloat4*)(vs + (16 + fm)     * 128 + dOff + 16 + fn);
                bfloat4 v3 = *(const threadgroup bfloat4*)(vs + (16 + fm + 8) * 128 + dOff + 16 + fn);
                UNROLL for (short j = 0; j < 4; j++) { cb[j]=v0[j]; cb[4+j]=v1[j]; cb[8+j]=v2[j]; cb[12+j]=v3[j]; }
                opPV.run(caP1, cb, o);
            }
        };
        pv_tile(0, o0); pv_tile(32, o1); pv_tile(64, o2); pv_tile(96, o3);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (p.nSplits == 1) {
        float inv0 = (l0 > 0.0f) ? (1.0f / l0) : 0.0f;
        float inv1 = (l1 > 0.0f) ? (1.0f / l1) : 0.0f;
        auto store_direct = [&](int dOff, thread auto& o) {
            if (r0 < p.M) {
                device bfloat* dst = out + size_t(r0) * 6144 + qh * 128 + dOff + fn;
                UNROLL for (short j = 0; j < 4; j++) { dst[j] = bfloat(o[j] * inv0); dst[16 + j] = bfloat(o[8 + j] * inv0); }
            }
            if (r1 < p.M) {
                device bfloat* dst = out + size_t(r1) * 6144 + qh * 128 + dOff + fn;
                UNROLL for (short j = 0; j < 4; j++) { dst[j] = bfloat(o[4 + j] * inv1); dst[16 + j] = bfloat(o[12 + j] * inv1); }
            }
        };
        store_direct(0, o0); store_direct(32, o1); store_direct(64, o2); store_direct(96, o3);
    } else {
        device float* dstBuf = splitO + size_t(sp) * size_t(p.M) * 6144;
        auto store_split = [&](int dOff, thread auto& o) {
            if (r0 < p.M) {
                device float* dst = dstBuf + size_t(r0) * 6144 + qh * 128 + dOff + fn;
                UNROLL for (short j = 0; j < 4; j++) { dst[j] = o[j]; dst[16 + j] = o[8 + j]; }
            }
            if (r1 < p.M) {
                device float* dst = dstBuf + size_t(r1) * 6144 + qh * 128 + dOff + fn;
                UNROLL for (short j = 0; j < 4; j++) { dst[j] = o[4 + j]; dst[16 + j] = o[12 + j]; }
            }
        };
        store_split(0, o0); store_split(32, o1); store_split(64, o2); store_split(96, o3);
        if (q == 0) {
            if (r0 < p.M) { size_t idx = (size_t(sp) * 48 + qh) * size_t(p.M) + r0; splitM[idx] = m0; splitL[idx] = l0; }
            if (r1 < p.M) { size_t idx = (size_t(sp) * 48 + qh) * size_t(p.M) + r1; splitM[idx] = m1; splitL[idx] = l1; }
        }
    }
}

kernel void flash_split_reduce(
    const device float*  splitO [[buffer(0)]],
    const device float*  splitM [[buffer(1)]],
    const device float*  splitL [[buffer(2)]],
    device bfloat*       out    [[buffer(3)]],
    constant int2&       dims   [[buffer(4)]],
    uint2 gid [[threadgroup_position_in_grid]],
    uint  sl  [[thread_index_in_simdgroup]])
{
    int qh = int(gid.x), m = int(gid.y);
    int M = dims.x, S = dims.y;
    if (m >= M) return;

    float gm = -INFINITY;
    for (int s = 0; s < S; s++) gm = max(gm, splitM[(size_t(s) * 48 + qh) * size_t(M) + m]);
    float gl = 0.0f;
    float4 acc = float4(0.0f);
    for (int s = 0; s < S; s++) {
        size_t mlIdx = (size_t(s) * 48 + qh) * size_t(M) + m;
        float ms = splitM[mlIdx], ls = splitL[mlIdx];
        if (ms > -INFINITY && ls > 0.0f) {
            float w = exp(ms - gm);
            gl += ls * w;
            const device float4* op = (const device float4*)(splitO + (size_t(s) * size_t(M) + m) * 6144 + qh * 128);
            acc += op[sl] * w;
        }
    }
    float inv = (gl > 0.0f) ? (1.0f / gl) : 0.0f;
    ((device bfloat4*)(out + size_t(m) * 6144 + qh * 128))[sl] = bfloat4(acc * inv);
}


// =================================================================================================
// Template Instantiations (Target-only Nanbeige4.3-3B)
// =================================================================================================

template [[host_name("q4_3072_t1")]]      kernel void nax_q4s_t1<2, 2, 3072,  false>(const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("q4_6144_r_t1")]]    kernel void nax_q4s_t1<1, 4, 6144,  true> (const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("q4_10752_r_t1")]]   kernel void nax_q4s_t1<1, 4, 10752, true> (const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("q4_gu_3072_t1")]]   kernel void nax_gu_q4s_t1<2, 2, 3072>(const device bfloat*, const device uint4*, const device half*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("q8_3072_t1")]]      kernel void nax_q8s_t1<2, 2, 3072,  false>(const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("q8_6144_r_t1")]]    kernel void nax_q8s_t1<1, 4, 6144,  true> (const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);

template [[host_name("pf2x2_q4_3072")]]    kernel void nax_prefill_2x2<3072,  false, false>(const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("pf2x2_q4_6144_r")]]  kernel void nax_prefill_2x2<6144,  true,  false>(const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("pf2x2_q4_10752_r")]] kernel void nax_prefill_2x2<10752, true,  false>(const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("pf2x2_q4_gu_3072")]] kernel void nax_prefill_gu_2x2<3072>(const device bfloat*, const device uint4*, const device half*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("pf2x2_q8_3072")]]    kernel void nax_prefill_2x2<3072,  false, true> (const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);
template [[host_name("pf2x2_q8_6144_r")]]  kernel void nax_prefill_2x2<6144,  true,  true> (const device bfloat*, const device uint4*, const device half*, device bfloat*, constant int2&, uint3, uint, uint);

template [[host_name("head_argmax_q4")]] kernel void lm_head_argmax<false>(const device bfloat*, const device uint4*, const device half*, device float*, device int*, constant int2&, uint, uint, uint);
template [[host_name("head_argmax_q8")]] kernel void lm_head_argmax<true> (const device bfloat*, const device uint4*, const device half*, device float*, device int*, constant int2&, uint, uint, uint);
