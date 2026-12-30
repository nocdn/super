#!/usr/bin/env python3
"""Builds Shared/SharedUI/Sources/ScreenText/Resources/ScreenText.model from
PaddlePaddle's official PP-OCRv6 medium weights (Apache 2.0).

    pip install numpy safetensors
    hf download PaddlePaddle/PP-OCRv6_medium_det_safetensors --local-dir det
    hf download PaddlePaddle/PP-OCRv6_medium_rec_safetensors --local-dir rec
    python3 Scripts/build-screen-text-model.py det rec OUTPUT

It folds batch normalisation and parallel branches into plain convolutions,
and removes channels the network never uses: training left two thirds of the
detector's main layers, and a quarter of the reader's, at zero. That changes
the output by less than rounding to half precision does. Over 1,882 lines of
screen text, the result read all but one exactly as the original network did.
(Storing the matrices as 8-bit integers would save 20 MB, but changed 3.6% of
those lines: a space here, an l for an I there.)

File: "SCTX", a little-endian uint32 header length, a JSON header mapping each
tensor to its shape and offset, then the tensors, each at a multiple of 256
bytes from the start of the file. The app maps it straight into the GPU.
"""

import json
import math
from pathlib import Path
import struct
import sys

import numpy as np
from safetensors import safe_open

ALIGN = 16  # Channels are padded to this, which the GPU's matrix units prefer.
DEAD = 1e-3  # A weight this small beside its matrix's largest counts as zero.


def gelu(x):
    return 0.5 * x * (1 + np.vectorize(math.erf, otypes=[float])(x / math.sqrt(2)))


def padded(n):
    return (n + ALIGN - 1) // ALIGN * ALIGN


def alive(weights, axis):
    """Which slices along `axis` hold anything but (near) zeros."""
    size = np.abs(weights).max(axis=tuple(i for i in range(weights.ndim) if i != axis))
    return size > np.abs(weights).max() * DEAD


class Source:
    def __init__(self, folder):
        self.file = safe_open(str(Path(folder) / "model.safetensors"), "np")
        self.names = set(self.file.keys())

    def __call__(self, name):
        return self.file.get_tensor(name).astype(np.float64)

    def conv(self, prefix, norm="normalization"):
        """A convolution's weights (out, in, ky, kx) and bias, with its batch
        normalisation folded in."""
        base = prefix + ".convolution" if prefix + ".convolution.weight" in self.names else prefix
        weight = self(base + ".weight")
        bias = self(base + ".bias") if base + ".bias" in self.names else np.zeros(weight.shape[0])
        if f"{prefix}.{norm}.weight" in self.names:
            scale = self(f"{prefix}.{norm}.weight") / np.sqrt(self(f"{prefix}.{norm}.running_var") + 1e-5)
            bias = (bias - self(f"{prefix}.{norm}.running_mean")) * scale + self(f"{prefix}.{norm}.bias")
            weight = weight * scale[:, None, None, None]
        return weight, bias


class Model:
    def __init__(self):
        self.tensors = {}
        self.numbers = {}

    def matrix(self, name, weight, bias):
        """(out, in), padded in both directions."""
        n, k = weight.shape
        full = np.zeros((padded(n), padded(k)))
        full[:n, :k] = weight
        self.tensors[name + ".w"] = full.astype(np.float16)
        self.tensors[name + ".b"] = np.pad(bias, (0, padded(n) - n)).astype(np.float32)

    def conv(self, name, weight, bias):
        """A dense convolution, one matrix per kernel row: (ky, out, kx * in)."""
        o, c, ky, kx = weight.shape
        full = np.zeros((padded(o), padded(c), ky, kx))
        full[:o, :c] = weight
        rows = full.transpose(2, 0, 3, 1).reshape(ky, padded(o), kx * padded(c))
        self.tensors[name + ".w"] = rows.astype(np.float16)
        self.tensors[name + ".b"] = np.pad(bias, (0, padded(o) - o)).astype(np.float32)

    def depthwise(self, name, weight, bias):
        c, _, ky, kx = weight.shape
        full = np.zeros((ky * kx, padded(c)))
        full[:, :c] = weight.reshape(c, ky * kx).T
        self.tensors[name + ".w"] = full.astype(np.float16)
        self.tensors[name + ".b"] = np.pad(bias, (0, padded(c) - c)).astype(np.float32)

    def half(self, name, value):
        self.tensors[name] = value.astype(np.float16)

    def index(self, name, value):
        self.tensors[name] = np.asarray(value, np.int32)

    def save(self, path, extra):
        header, offset, blobs = {}, 0, []
        for name, value in self.tensors.items():
            assert np.isfinite(value).all(), name
            data = value.tobytes()
            header[name] = {"shape": list(value.shape), "offset": offset, "bytes": len(data)}
            blobs.append(data + b"\0" * (-len(data) % 256))
            offset += len(blobs[-1])
        text = json.dumps({"tensors": header, "numbers": self.numbers, **extra}, ensure_ascii=False).encode()
        text += b" " * (-(len(text) + 8) % 256)
        Path(path).write_bytes(b"SCTX" + struct.pack("<I", len(text)) + text + b"".join(blobs))


def backbone(src, out, tag, readers):
    """The PP-LCNetV4 backbone. `readers` maps a stage to weights (n, channels)
    that read its output outside the backbone."""
    stem = "model.backbone.encoder.convolution."
    w, b = src.conv(stem + "stem1")
    out.conv(f"{tag}.stem1", w, b)
    for name in ("stem2a", "stem2b", "stem3"):
        out.conv(f"{tag}.{name}", *src.conv(stem + name))
    w, b = src.conv(stem + "stem4")
    stem4 = [w[..., 0, 0], b]

    stages = []
    for s in range(4):
        blocks = []
        while f"model.backbone.encoder.blocks.{s}.blocks.{len(blocks)}.channel_conv1.convolution.weight" in src.names:
            p = f"model.backbone.encoder.blocks.{s}.blocks.{len(blocks)}."
            token, w1, w2 = src.conv(p + "token_conv"), src.conv(p + "channel_conv1"), src.conv(p + "channel_conv2")
            block = {"token": list(token), "w1": w1[0][..., 0, 0], "b1": w1[1], "w2": w2[0][..., 0, 0], "b2": w2[1]}
            se = p + "token_squeeze_excitation.convolutions."
            if se + "0.weight" in src.names:
                block["se"] = [src(se + "0.weight")[..., 0, 0], src(se + "0.bias"), src(se + "2.weight")[..., 0, 0], src(se + "2.bias")]
            blocks.append(block)
        stages.append(blocks)

    # The first block of each stage but the first changes the channel count,
    # so it still works on the previous stage's channels until its last matrix.
    streams = [[(0, i) for i in range(len(stages[0]))]] + [[(s, i) for i in range(1, len(stages[s]))] for s in range(1, 4)]
    entry = {s: (s + 1, 0) for s in range(3)}

    def reads(block):
        need = alive(block["w1"], 1)
        return need | alive(block["se"][0], 1) if "se" in block else need

    changed = True
    while changed:
        changed = False
        for blocks in stages:
            for x in blocks:
                quiet = ~alive(x["w1"], 0)
                x["b2"] = x["b2"] + x["w2"][:, quiet] @ gelu(x["b1"][quiet])
                keep = ~quiet & alive(x["w2"], 1)
                if not keep.all():
                    x["w1"], x["b1"], x["w2"] = x["w1"][keep], x["b1"][keep], x["w2"][:, keep]
                    changed = True
        for s in range(4):
            inside = [stages[a][b] for a, b in streams[s]]
            after = [stages[entry[s][0]][0]] if s in entry else []
            need = np.zeros(inside[0]["token"][1].shape[0], bool)
            for x in inside + after:
                need |= reads(x)
            for weight in readers.get(s, []):
                need |= alive(weight[0], 1)
            if need.all():
                continue
            changed = True
            for x in inside + after:
                x["token"] = [x["token"][0][need], x["token"][1][need]]
                x["w1"] = x["w1"][:, need]
                if "se" in x:
                    x["se"] = [x["se"][0][:, need], x["se"][1], x["se"][2][need], x["se"][3][need]]
            writers = inside + ([stages[s][0]] if s else [])
            for x in writers:
                x["w2"], x["b2"] = x["w2"][need], x["b2"][need]
            if s == 0:
                stem4 = [stem4[0][need], stem4[1][need]]
            for weight in readers.get(s, []):
                weight[0] = weight[0][:, need]

    out.matrix(f"{tag}.stem4", *stem4)
    for s, blocks in enumerate(stages):
        out.numbers[f"{tag}.stage{s}.blocks"] = len(blocks)
        for i, x in enumerate(blocks):
            name = f"{tag}.{s}.{i}"
            out.depthwise(name + ".token", *x["token"])
            if "se" in x:
                a, ab, c, cb = x["se"]
                full = np.zeros((padded(a.shape[0]), padded(a.shape[1])))
                full[:a.shape[0], :a.shape[1]] = a
                back = np.zeros((padded(c.shape[0]), padded(c.shape[1])))
                back[:c.shape[0], :c.shape[1]] = c
                out.half(name + ".se1.w", full)
                out.half(name + ".se1.b", np.pad(ab, (0, padded(len(ab)) - len(ab))))
                out.half(name + ".se2.w", back)
                out.half(name + ".se2.b", np.pad(cb, (0, padded(len(cb)) - len(cb))))
            out.matrix(name + ".up", x["w1"], x["b1"])
            out.matrix(name + ".down", x["w2"], x["b2"])


def detector(folder, out):
    src = Source(folder)
    neck = "model.neck."
    adjust = {s: [[src(f"{neck}input_channel_adjustment_convolution.{s}.weight")[..., 0, 0]]] for s in range(4)}
    project = [src.conv(f"{neck}input_feature_projection_convolution.{i}") for i in range(4)]
    # Channels each level hands to its projection, and those finer levels need.
    used = [alive(w, 1) for w, _ in project]
    needed = [np.logical_or.reduce(used[: i + 1]) for i in range(4)]
    for s in range(4):
        adjust[s][0][0] = adjust[s][0][0][needed[s]]
    backbone(src, out, "det", adjust)
    for i in range(4):
        where = np.flatnonzero(needed[i])
        out.matrix(f"det.adjust{i}", adjust[i][0][0], np.zeros(len(where)))
        if i < 3:
            # Where each of this level's channels is in the next, coarser one.
            out.index(f"det.above{i}", np.searchsorted(np.flatnonzero(needed[i + 1]), where))
        take = np.flatnonzero(used[i])
        picks = np.full(padded(len(take)), -1)
        picks[: len(take)] = np.searchsorted(where, take)
        out.index(f"det.pick{i}", picks)
        out.conv(f"det.project{i}", project[i][0][:, take], project[i][1])
        out.conv(f"det.lateral{i}", *src.conv(f"{neck}path_aggregation_lateral_convolution.{i}"))
        if i:
            out.conv(f"det.down{i}", *src.conv(f"{neck}path_aggregation_head_convolution.{i - 1}"))
        p = f"{neck}intraclass_blocks.{i}."
        w, b = src.conv(p + "conv_reduce_channel")
        out.matrix(f"det.mix{i}.in", w[..., 0, 0], b)
        for ratio, k in (("long", 7), ("mid", 5), ("short", 3)):
            # Square, tall and wide kernels on the same input add up to one.
            w, b = src.conv(f"{p}symmetric_conv_long_{ratio}ratio")
            tall, tb = src.conv(f"{p}vertical_long_to_small_conv_{ratio}ratio")
            wide, wb = src.conv(f"{p}horizontal_small_to_long_conv_{ratio}ratio")
            w = w.copy()
            w[:, :, :, k // 2] += tall[..., 0]
            w[:, :, k // 2, :] += wide[:, :, 0, :]
            out.conv(f"det.mix{i}.{k}", w, b + tb + wb)
        w, b = src.conv(p + "conv_final", norm="norm")
        out.matrix(f"det.mix{i}.out", w[..., 0, 0], b)
    # The head reads the four levels side by side, coarsest first.
    w, b = src.conv("head.conv_down", norm="norm")
    take = np.flatnonzero(alive(w, 1))
    picks = np.full(padded(len(take)), -1)
    picks[: len(take)] = [(3 - c // 64) * 64 + c % 64 for c in take]
    out.index("det.head.pick", picks)
    out.conv("det.head", w[:, take], b)
    # Doubling twice with 2x2 transposed convolutions is a matrix each time.
    out.matrix("det.head.up", *transposed(src, "head.conv_up"))
    w, b = src("head.conv_final.weight"), src("head.conv_final.bias")
    out.matrix("det.head.out", w[:, 0].reshape(64, 4).T, np.repeat(b, 4))


def transposed(src, prefix):
    """A 2x2 stride-2 transposed convolution (in, out, 2, 2) with its batch
    normalisation, as a matrix (4 * out, in): the four pixels in turn."""
    w, b = src(prefix + ".convolution.weight"), src(prefix + ".convolution.bias")
    scale = src(prefix + ".norm.weight") / np.sqrt(src(prefix + ".norm.running_var") + 1e-5)
    b = (b - src(prefix + ".norm.running_mean")) * scale + src(prefix + ".norm.bias")
    w = w * scale[None, :, None, None]
    n, o = w.shape[:2]
    return w.transpose(2, 3, 1, 0).reshape(4 * o, n), np.tile(b, 4)


def reader(folder, out):
    src = Source(folder)
    first, second = src.conv("head.encoder.conv_block.0"), src.conv("head.encoder.conv_block.1")
    enter = [[first[0][..., 0, 0]], [second[0][..., 0, 0]]]
    backbone(src, out, "rec", {3: enter})
    out.matrix("rec.skip", enter[0][0], first[1])
    out.matrix("rec.enter", enter[1][0], second[1])
    out.depthwise("rec.local", *src.conv("head.encoder.conv_block.2"))
    for i in range(2):
        p = f"head.encoder.svtr_block.{i}."
        for name, part in (("qkv", "self_attn.qkv"), ("join", "self_attn.projection"), ("up", "mlp.fc1"), ("down", "mlp.fc2")):
            out.matrix(f"rec.block{i}.{name}", src(p + part + ".weight"), src(p + part + ".bias"))
        for n in (1, 2):
            out.half(f"rec.block{i}.norm{n}.w", src(f"{p}layer_norm{n}.weight"))
            out.half(f"rec.block{i}.norm{n}.b", src(f"{p}layer_norm{n}.bias"))
    out.half("rec.norm.w", src("head.encoder.norm.weight"))
    out.half("rec.norm.b", src("head.encoder.norm.bias"))
    out.matrix("rec.head", src("head.head.weight"), src("head.head.bias"))
    # Rows past the last character must never win.
    out.tensors["rec.head.b"][src("head.head.bias").shape[0]:] = -1e4


def characters(folder):
    settings = json.loads((Path(folder) / "preprocessor_config.json").read_text())
    for value in settings.values():
        if isinstance(value, list) and len(value) > 10_000:
            return [str(c) for c in value]
    raise SystemExit("No character list in the reader's preprocessor_config.json")


def main():
    det, rec, path = sys.argv[1:4]
    out = Model()
    detector(det, out)
    reader(rec, out)
    chars = characters(rec)
    classes = Source(rec)("head.head.bias").shape[0]
    if chars[0] in ("blank", ""):
        chars = chars[1:]
    if len(chars) == classes - 2:
        chars.append(" ")
    if len(chars) != classes - 1:
        raise SystemExit(f"{len(chars)} characters for {classes} classes")
    out.save(path, {"characters": chars, "source": "PaddlePaddle PP-OCRv6 medium, Apache License 2.0"})
    print(f"{path}: {Path(path).stat().st_size / 1e6:.1f} MB, {len(out.tensors)} tensors, {len(chars)} characters")


if __name__ == "__main__":
    main()
