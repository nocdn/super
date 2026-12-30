// PP-OCRv6 medium on the GPU. ScreenTextNetwork.swift runs these in order.
//
// Features are half floats, channels last. "Flat" ones are one row per pixel:
// (pixels, channels). "Padded" ones have a border of zeros for the dense
// convolutions that read them: (height + 2 * pad, width + 2 * pad, channels).
//
// The reader works on all lines of text at once, side by side in one wide
// image. Its columns table says which line each column belongs to, so no line
// sees its neighbour and none is padded to the length of another.

#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

constant int ACTIVATION [[function_constant(0)]];
constant bool ADDS [[function_constant(1)]];      // Adds `extra` to the result.
constant bool PADS [[function_constant(2)]];      // `multiply_add` writes a padded result.
constant int KERNEL_X [[function_constant(3)]];
constant int KERNEL_Y [[function_constant(4)]];
constant bool SEGMENTED [[function_constant(5)]]; // Has a columns table.

enum { NONE = 0, GELU = 1, RELU = 2, SILU = 3 };

using Matrix = tensor<device half, dextents<int32_t, 2>, tensor_inline>;

struct MatrixSize { int rows, outputs, inputs, width, pad; };
struct ConvSize { int height, width, outputs, inputs, stride, inputWidth, inputPad, offset, outputPad; };
struct DepthwiseSize { int height, width, channels, inputHeight, inputWidth, strideX, strideY; };
struct Column { int start, end, line; };          // The line's columns; line < 0 in the gap after one.
struct Line { float2 origin, across, down; int start, width; };
struct Guess { float probability; int character; };

inline float gelu(float x)
{
    const float a = fabs(x) * M_SQRT1_2_F, t = 1.0f / (1.0f + 0.3275911f * a);
    const float e = 1.0f - ((((1.061405429f * t - 1.453152027f) * t + 1.421413741f) * t - 0.284496736f) * t + 0.254829592f) * t * exp(-a * a);
    return 0.5f * x * (1.0f + copysign(e, x));
}

inline float activate(float x)
{
    if (ACTIVATION == GELU) return gelu(x);
    if (ACTIVATION == RELU) return max(x, 0.0f);
    if (ACTIVATION == SILU) return x / (1.0f + exp(-x));
    return x;
}

// MARK: - Matrices

/// A 1x1 convolution or linear layer: activate(X * W' + bias) + extra.
template <int TM, int TN, int GROUPS>
kernel void multiply_add(device half *x [[buffer(0)]],
                         device half *weights [[buffer(1)]],
                         device const float *bias [[buffer(2)]],
                         device half *y [[buffer(3)]],
                         constant MatrixSize &s [[buffer(4)]],
                         device const half *extra [[buffer(5), function_constant(ADDS)]],
                         uint2 group [[threadgroup_position_in_grid]])
{
    const int n0 = group.x * TN, m0 = group.y * TM;
    Matrix tx(x, dextents<int32_t, 2>(s.inputs, s.rows)), tw(weights, dextents<int32_t, 2>(s.inputs, s.outputs));
    constexpr auto shape = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<shape, execution_simdgroups<GROUPS>> multiply;
    auto mx = tx.slice(0, m0);
    auto mw = tw.slice(0, n0);
    auto sum = multiply.template get_destination_cooperative_tensor<decltype(mx), decltype(mw), float>();
    multiply.run(mx, mw, sum);
    _Pragma("unroll")
    for (uint16_t i = 0; i < sum.get_capacity(); ++i) {
        if (!sum.is_valid_element(i)) continue;
        const auto at = sum.get_multidimensional_index(i);
        const int n = n0 + at[0], m = m0 + at[1];
        if (n >= s.outputs || m >= s.rows) continue;
        float v = activate(sum[i] + bias[n]);
        if (ADDS) v += extra[m * s.outputs + n];
        const int row = PADS ? (m / s.width + s.pad) * (s.width + 2 * s.pad) + m % s.width + s.pad : m;
        y[row * s.outputs + n] = half(v);
    }
}

#define MATRIX(M, N, G) template [[host_name("matrix_" #M "x" #N)]] kernel void multiply_add<M, N, G>( \
    device half *, device half *, device const float *, device half *, constant MatrixSize &, device const half *, uint2);
MATRIX(64, 64, 4)
MATRIX(64, 32, 4)

/// A dense convolution of a padded image. The pixels under one row of the
/// kernel lie side by side in memory, so a row of windows is a matrix whose
/// rows overlap, and each kernel row is one multiplication.
template <int TM, int TN>
kernel void dense(device half *x [[buffer(0)]],
                  device half *weights [[buffer(1)]],
                  device const float *bias [[buffer(2)]],
                  device half *y [[buffer(3)]],
                  constant ConvSize &s [[buffer(4)]],
                  device const half *extra [[buffer(5), function_constant(ADDS)]],
                  device const Column *columns [[buffer(6), function_constant(SEGMENTED)]],
                  uint3 group [[threadgroup_position_in_grid]])
{
    const int n0 = group.x * TN, x0 = group.y * TM, row = group.z;
    const int span = KERNEL_X * s.inputs, line = (s.inputWidth + 2 * s.inputPad) * s.inputs;
    const array<int32_t, 2> strides{1, s.stride * s.inputs};
    constexpr auto shape = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<shape, execution_simdgroup> multiply;
    device half *first = x + (row * s.stride + s.inputPad - s.offset) * line + (x0 * s.stride + s.inputPad - s.offset) * s.inputs;
    Matrix tx(first, dextents<int32_t, 2>(span, TM), strides), tw(weights, dextents<int32_t, 2>(span, s.outputs));
    auto mw = tw.slice(0, n0);
    auto sum = multiply.template get_destination_cooperative_tensor<decltype(tx), decltype(mw), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < sum.get_capacity(); ++i)
        if (sum.is_valid_element(i)) sum[i] = 0;
    for (int k = 0; k < KERNEL_Y; ++k) {
        Matrix rows(first + k * line, dextents<int32_t, 2>(span, TM), strides);
        Matrix all(weights + k * span * s.outputs, dextents<int32_t, 2>(span, s.outputs));
        auto part = all.slice(0, n0);
        multiply.run(rows, part, sum);
    }
    _Pragma("unroll")
    for (uint16_t i = 0; i < sum.get_capacity(); ++i) {
        if (!sum.is_valid_element(i)) continue;
        const auto at = sum.get_multidimensional_index(i);
        const int n = n0 + at[0], c = x0 + at[1];
        if (n >= s.outputs || c >= s.width) continue;
        const int to = ((row + s.outputPad) * (s.width + 2 * s.outputPad) + c + s.outputPad) * s.outputs + n;
        float v = activate(sum[i] + bias[n]);
        if (ADDS) v += extra[to];
        if (SEGMENTED && columns[c].line < 0) v = 0;
        y[to] = half(v);
    }
}

#define DENSE(M, N) template [[host_name("dense_" #M "x" #N)]] kernel void dense<M, N>( \
    device half *, device half *, device const float *, device half *, constant ConvSize &, device const half *, device const Column *, uint3);
DENSE(32, 64)
DENSE(32, 32)

/// Zeroes the border of a padded image: `at` counts along it.
kernel void clear_border(device half4 *y [[buffer(0)]],
                         constant int4 &s [[buffer(1)]], // height, width, pad, quads of channels
                         uint2 at [[thread_position_in_grid]])
{
    const int wide = s.y + 2 * s.z, ends = wide * s.z, i = at.y;
    int pixel;
    if (i < 2 * ends) {
        pixel = i < ends ? i : i + s.x * wide;
    } else {
        const int side = i - 2 * ends, row = side / (2 * s.z), c = side % (2 * s.z);
        pixel = (row + s.z) * wide + (c < s.z ? c : c + s.y);
    }
    y[pixel * s.w + at.x] = 0;
}

// MARK: - Per-channel layers

/// A depthwise convolution of a flat image, four channels to a thread.
kernel void depthwise(device const half4 *x [[buffer(0)]],
                      device const half4 *weights [[buffer(1)]],
                      device const float4 *bias [[buffer(2)]],
                      device half4 *y [[buffer(3)]],
                      constant DepthwiseSize &s [[buffer(4)]],
                      device const Column *columns [[buffer(6), function_constant(SEGMENTED)]],
                      uint3 at [[thread_position_in_grid]]) // quad of channels, column, row
{
    const int quads = s.channels / 4, c = at.x, cx = at.y * s.strideX, cy = at.z * s.strideY;
    int from = 0, to = s.inputWidth;
    if (SEGMENTED) {
        from = columns[cx].start;
        to = columns[cx].end;
    }
    float4 sum = bias[c];
    _Pragma("unroll")
    for (int ky = 0; ky < KERNEL_Y; ++ky) {
        const int yy = cy + ky - KERNEL_Y / 2;
        if (yy < 0 || yy >= s.inputHeight) continue;
        _Pragma("unroll")
        for (int kx = 0; kx < KERNEL_X; ++kx) {
            const int xx = cx + kx - KERNEL_X / 2;
            if (xx < from || xx >= to) continue;
            sum += float4(x[(yy * s.inputWidth + xx) * quads + c] * weights[(ky * KERNEL_X + kx) * quads + c]);
        }
    }
    const int out = (at.z * s.width + at.y) * quads + c;
    if (ACTIVATION == SILU) sum = sum / (1.0f + exp(-sum));
    y[out] = half4(ADDS ? sum + float4(x[out]) : sum);
}

/// Squeeze and excitation: each line's mean in every channel...
kernel void squeeze_rows(device const half4 *x [[buffer(0)]],
                         device float4 *sums [[buffer(1)]],
                         constant int4 &s [[buffer(2)]], // height, width, quads of channels, lines
                         device const Column *lines [[buffer(3)]],
                         uint3 at [[thread_position_in_grid]]) // quad, row, line
{
    float4 sum = 0;
    for (int c = lines[at.z].start; c < lines[at.z].end; ++c) sum += float4(x[(at.y * s.y + c) * s.z + at.x]);
    sums[(at.z * s.x + at.y) * s.z + at.x] = sum;
}

kernel void squeeze(device const float4 *sums [[buffer(0)]],
                    device half4 *means [[buffer(1)]],
                    constant int4 &s [[buffer(2)]],
                    device const Column *lines [[buffer(3)]],
                    uint2 at [[thread_position_in_grid]]) // quad, line
{
    float4 sum = 0;
    for (int row = 0; row < s.x; ++row) sum += sums[(at.y * s.x + row) * s.z + at.x];
    means[at.y * s.z + at.x] = half4(sum / float((lines[at.y].end - lines[at.y].start) * s.x));
}

/// ...through a small two-layer network...
kernel void excite(device const half4 *x [[buffer(0)]],
                   device const half4 *weights [[buffer(1)]],
                   device const half *bias [[buffer(2)]],
                   device half *y [[buffer(3)]],
                   constant int2 &s [[buffer(4)]], // outputs, quads of inputs
                   constant bool &gates [[buffer(5)]],
                   uint2 at [[thread_position_in_grid]]) // output, line
{
    float sum = bias[at.x];
    for (int k = 0; k < s.y; ++k) sum += dot(float4(x[at.y * s.y + k]), float4(weights[at.x * s.y + k]));
    y[at.y * s.x + at.x] = half(gates ? saturate(sum / 6.0f + 0.5f) : max(sum, 0.0f));
}

/// ...becomes a gain for each channel of the line.
kernel void gate(device half4 *x [[buffer(0)]],
                 device const half4 *gains [[buffer(1)]],
                 constant int4 &s [[buffer(2)]],
                 device const Column *columns [[buffer(6), function_constant(SEGMENTED)]],
                 uint3 at [[thread_position_in_grid]]) // quad, column, row
{
    const int line = SEGMENTED ? max(columns[at.y].line, 0) : 0;
    x[(at.z * s.y + at.y) * s.z + at.x] *= gains[line * s.z + at.x];
}

/// The end of the stem: a 2x2 maximum beside the convolved half.
kernel void stem_join(device const half4 *x [[buffer(0)]], // padded by 1
                      device const half4 *convolved [[buffer(1)]], // padded by 1
                      device half4 *y [[buffer(2)]], // padded by 1
                      constant int2 &s [[buffer(3)]], // height, width
                      device const Column *columns [[buffer(6), function_constant(SEGMENTED)]],
                      uint3 at [[thread_position_in_grid]]) // quad, column, row
{
    const int wide = s.y + 2, pixel = (at.z + 1) * wide + at.y + 1, quads = 16;
    const bool gap = SEGMENTED && columns[at.y].line < 0;
    device const half4 *p = x + pixel * quads + at.x;
    const half4 most = max(max(p[0], p[quads]), max(p[wide * quads], p[(wide + 1) * quads]));
    y[pixel * 2 * quads + at.x] = gap ? 0 : most;
    y[pixel * 2 * quads + quads + at.x] = gap ? 0 : convolved[pixel * quads + at.x];
}

// MARK: - Finding text

struct InputSize { float2 scale; int2 image; int2 size; float4 background; };

/// The screenshot, resized and normalised for the detector, padded by 1.
kernel void detector_input(texture2d<float, access::sample> image [[texture(0)]],
                           device half4 *y [[buffer(0)]],
                           constant InputSize &s [[buffer(1)]],
                           uint2 at [[thread_position_in_grid]])
{
    constexpr sampler linear(filter::linear, address::clamp_to_edge, coord::pixel);
    const float2 from = (float2(at) + 0.5f) * s.scale;
    const float3 rgb = all(from < float2(s.image)) ? image.sample(linear, from).rgb : s.background.rgb;
    const float3 v = (rgb.bgr - float3(0.485f, 0.456f, 0.406f)) / float3(0.229f, 0.224f, 0.225f);
    const int to = ((at.y + 1) * (s.size.x + 2) + at.x + 1) * 4;
    y[to] = half4(half3(v), 0);
    y[to + 1] = y[to + 2] = y[to + 3] = 0;
}

/// A level of the neck: its own features plus the coarser level's, doubled.
kernel void merge_levels(device half *x [[buffer(0)]],
                         device const half *coarser [[buffer(1)]],
                         device const int *above [[buffer(2)]],
                         constant int4 &s [[buffer(3)]], // width, stride, coarser stride
                         uint3 at [[thread_position_in_grid]]) // channel, column, row
{
    x[(at.z * s.x + at.y) * s.y + at.x] += coarser[((at.z / 2) * (s.x / 2) + at.y / 2) * s.z + above[at.x]];
}

/// The channels a convolution reads, packed into a padded image.
kernel void pick_channels(device const half *x [[buffer(0)]],
                          device half *y [[buffer(1)]],
                          device const int *picks [[buffer(2)]],
                          constant int4 &s [[buffer(3)]], // width, stride, picks, pad
                          uint3 at [[thread_position_in_grid]]) // pick, column, row
{
    const int from = picks[at.x];
    y[((at.z + s.w) * (s.x + 2 * s.w) + at.y + s.w) * s.z + at.x] = from < 0 ? 0 : x[(at.z * s.x + at.y) * s.y + from];
}

/// As above, from all four levels at the finest one's size.
kernel void pick_levels(device const half *l0 [[buffer(0)]],
                        device const half *l1 [[buffer(1)]],
                        device const half *l2 [[buffer(2)]],
                        device const half *l3 [[buffer(3)]],
                        device half *y [[buffer(4)]],
                        device const int *picks [[buffer(5)]],
                        constant int4 &s [[buffer(6)]], // width, picks, pad
                        uint3 at [[thread_position_in_grid]])
{
    const int from = picks[at.x], level = from / 64, channel = from % 64;
    const int pixel = ((at.z >> level) * (s.x >> level) + (at.y >> level)) * 64 + channel;
    half v = 0;
    if (from >= 0) v = level == 0 ? l0[pixel] : level == 1 ? l1[pixel] : level == 2 ? l2[pixel] : l3[pixel];
    y[((at.z + s.z) * (s.x + 2 * s.z) + at.y + s.z) * s.y + at.x] = v;
}

/// How likely each pixel is text, 0-255. Every quarter-size pixel holds four
/// half-size ones, whose last layer makes four full-size ones.
kernel void text_map(device const half4 *x [[buffer(0)]],
                     device const half4 *weights [[buffer(1)]],
                     device const float *bias [[buffer(2)]],
                     device uchar *y [[buffer(3)]],
                     constant int &width [[buffer(4)]], // quarter size
                     uint2 at [[thread_position_in_grid]])
{
    const uint2 half2x = at / 2 % 2, full = at % 2;
    const int pixel = (at.y / 4) * width + at.x / 4, part = half2x.y * 2 + half2x.x, output = full.y * 2 + full.x;
    device const half4 *from = x + (pixel * 4 + part) * 16;
    float sum = bias[output];
    _Pragma("unroll")
    for (int k = 0; k < 16; ++k) sum += dot(float4(from[k]), float4(weights[output * 16 + k]));
    y[at.y * width * 4 + at.x] = uchar(255.0f / (1.0f + exp(-sum)) + 0.5f);
}

// MARK: - Reading it

inline float4 cubic_weights(float t)
{
    const float a = -0.75f, u = 1 - t;
    return float4(((a * (t + 1) - 5 * a) * (t + 1) + 8 * a) * (t + 1) - 4 * a,
                  ((a + 2) * t - (a + 3)) * t * t + 1,
                  ((a + 2) * u - (a + 3)) * u * u + 1,
                  ((a * (u + 1) - 5 * a) * (u + 1) + 8 * a) * (u + 1) - 4 * a);
}

/// Each line of text cut out, straightened and scaled to 48 pixels tall,
/// padded by 1: smoothly enlarged, or averaged when it was taller.
kernel void reader_input(texture2d<float, access::sample> image [[texture(0)]],
                         device half4 *y [[buffer(0)]],
                         device const Line *lines [[buffer(1)]],
                         constant int2 &s [[buffer(2)]], // height, width
                         device const Column *columns [[buffer(6)]],
                         uint2 at [[thread_position_in_grid]])
{
    const int to = ((at.y + 1) * (s.y + 2) + at.x + 1) * 4;
    y[to + 1] = y[to + 2] = y[to + 3] = 0;
    const int index = columns[at.x].line;
    if (index < 0) {
        y[to] = 0;
        return;
    }
    constexpr sampler linear(filter::linear, address::clamp_to_edge, coord::pixel);
    const Line line = lines[index];
    const float2 u = line.across / line.width, v = line.down / s.x;
    const float2 centre = line.origin + (at.x - line.start + 0.5f) * u + (at.y + 0.5f) * v;
    const float shrink = max(length(u), length(v));
    float3 rgb = 0;
    if (shrink > 1.0f) {
        const int n = min(int(ceil(shrink)), 8);
        for (int j = 0; j < n; ++j)
            for (int i = 0; i < n; ++i)
                rgb += image.sample(linear, centre + ((i + 0.5f) / n - 0.5f) * u + ((j + 0.5f) / n - 0.5f) * v).rgb;
        rgb /= n * n;
    } else {
        const float2 corner = floor(centre - 0.5f), t = centre - 0.5f - corner;
        const float4 wx = cubic_weights(t.x), wy = cubic_weights(t.y);
        const int2 last = int2(image.get_width(), image.get_height()) - 1;
        for (int j = 0; j < 4; ++j)
            for (int i = 0; i < 4; ++i)
                rgb += wx[i] * wy[j] * image.read(uint2(clamp(int2(corner) + int2(i - 1, j - 1), int2(0), last))).rgb;
        rgb = saturate(rgb);
    }
    y[to] = half4(half3(rgb.bgr * 2.0f - 1.0f), 0);
}

/// The backbone's last features averaged over their 3 rows and pairs of columns.
kernel void average_rows(device const half4 *x [[buffer(0)]],
                         device half4 *y [[buffer(1)]],
                         constant int2 &s [[buffer(2)]], // width, quads of channels
                         uint2 at [[thread_position_in_grid]])
{
    float4 sum = 0;
    for (int row = 0; row < 3; ++row)
        for (int c = 0; c < 2; ++c) sum += float4(x[(row * s.x + at.y * 2 + c) * s.y + at.x]);
    y[at.y * s.y + at.x] = half4(sum / 6.0f);
}

constant int WIDTH = 192, HEADS = 8, HEAD = WIDTH / HEADS;

kernel void normalise(device const half4 *x [[buffer(0)]],
                      device const half4 *gain [[buffer(1)]],
                      device const half4 *bias [[buffer(2)]],
                      device half4 *y [[buffer(3)]],
                      device const half4 *extra [[buffer(5), function_constant(ADDS)]],
                      uint row [[thread_position_in_grid]])
{
    constexpr int quads = WIDTH / 4;
    device const half4 *in = x + row * quads;
    float mean = 0, spread = 0;
    for (int i = 0; i < quads; ++i) mean += dot(float4(in[i]), 1.0f);
    mean /= WIDTH;
    for (int i = 0; i < quads; ++i) {
        const float4 d = float4(in[i]) - mean;
        spread += dot(d, d);
    }
    const float scale = rsqrt(spread / WIDTH + 1e-6f);
    for (int i = 0; i < quads; ++i) {
        float4 v = (float4(in[i]) - mean) * scale * float4(gain[i]) + float4(bias[i]);
        if (ADDS) v += float4(extra[row * quads + i]);
        y[row * quads + i] = half4(v);
    }
}

/// Self-attention within each line, one head of one position to a thread.
kernel void attend(device const half4 *qkv [[buffer(0)]],
                   device half4 *y [[buffer(1)]],
                   device const Column *columns [[buffer(6)]],
                   uint2 at [[thread_position_in_grid]]) // head, position
{
    constexpr int quads = HEAD / 4, row = 3 * WIDTH / 4;
    const Column line = columns[at.y];
    const int head = at.x * quads;
    float4 sum[quads];
    for (int i = 0; i < quads; ++i) sum[i] = 0;
    if (line.line >= 0) {
        const float scale = rsqrt(float(HEAD));
        float4 query[quads];
        for (int i = 0; i < quads; ++i) query[i] = float4(qkv[at.y * row + head + i]) * scale;
        float most = -INFINITY, total = 0;
        for (int pass = 0; pass < 2; ++pass) {
            for (int c = line.start; c < line.end; ++c) {
                device const half4 *key = qkv + c * row + WIDTH / 4 + head;
                float score = 0;
                for (int i = 0; i < quads; ++i) score += dot(query[i], float4(key[i]));
                if (pass == 0) {
                    most = max(most, score);
                    continue;
                }
                const float weight = exp(score - most);
                total += weight;
                for (int i = 0; i < quads; ++i) sum[i] += weight * float4(key[WIDTH / 4 + i]);
            }
        }
        for (int i = 0; i < quads; ++i) sum[i] /= total;
    }
    for (int i = 0; i < quads; ++i) y[at.y * (WIDTH / 4) + head + i] = half4(sum[i]);
}

struct Partial { float most, total; int character; };

/// The likeliest of 64 characters at 32 positions, and the sum for a softmax.
kernel void classify(device half *x [[buffer(0)]],
                     device half *weights [[buffer(1)]],
                     device const float *bias [[buffer(2)]],
                     device Partial *y [[buffer(3)]],
                     constant MatrixSize &s [[buffer(4)]],
                     threadgroup float *scores [[threadgroup(0)]],
                     uint2 group [[threadgroup_position_in_grid]],
                     uint lane [[thread_index_in_threadgroup]])
{
    constexpr int TM = 32, TN = 64;
    const int n0 = group.x * TN, m0 = group.y * TM;
    Matrix tx(x, dextents<int32_t, 2>(s.inputs, s.rows)), tw(weights, dextents<int32_t, 2>(s.inputs, s.outputs));
    constexpr auto shape = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false, matmul2d_descriptor::mode::multiply);
    matmul2d<shape, execution_simdgroup> multiply;
    auto mx = tx.slice(0, m0);
    auto mw = tw.slice(0, n0);
    auto sum = multiply.template get_destination_cooperative_tensor<decltype(mx), decltype(mw), float>();
    multiply.run(mx, mw, sum);
    _Pragma("unroll")
    for (uint16_t i = 0; i < sum.get_capacity(); ++i) {
        if (!sum.is_valid_element(i)) continue;
        const auto at = sum.get_multidimensional_index(i);
        scores[at[1] * TN + at[0]] = sum[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int m = m0 + lane;
    if (int(lane) >= TM || m >= s.rows) return;
    Partial best{-INFINITY, 0, 0};
    for (int n = 0; n < TN && n0 + n < s.outputs; ++n) {
        const float score = scores[lane * TN + n] + bias[n0 + n];
        best.total += exp(score);
        if (score > best.most) {
            best.most = score;
            best.character = n0 + n;
        }
    }
    y[m * ((s.outputs + TN - 1) / TN) + group.x] = best;
}

kernel void decide(device const Partial *x [[buffer(0)]],
                   device Guess *y [[buffer(1)]],
                   constant int &parts [[buffer(2)]],
                   uint row [[thread_position_in_grid]])
{
    Partial best = x[row * parts];
    for (int i = 1; i < parts; ++i) {
        const Partial p = x[row * parts + i];
        best.total += p.total;
        if (p.most > best.most) {
            best.most = p.most;
            best.character = p.character;
        }
    }
    y[row] = Guess{exp(best.most) / best.total, best.character};
}
