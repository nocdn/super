import Metal

/// Tile shapes for matmuls with INT8 activations on the GPU's neural accelerators, chosen by row count from measurements
/// on an M5 Pro with 16 cores.
struct GemmShape {
    let rows: Int, cols: Int, simdgroups: Int, name: String

    static func flat(rows M: Int, N: Int, K: Int, bits: Int) -> GemmShape {
        if N > 2 * K {
            return M <= 16 ? .init(rows: 16, cols: 32, simdgroups: 2, name: "tile\(bits)_16x32_2") : .init(rows: 32, cols: 64, simdgroups: 2, name: "tile\(bits)_32x64_2")
        }
        // Few columns mean few threadgroups, so each one reads its long inputs in four parallel streams.
        if M <= 32 { return .init(rows: 32, cols: 16, simdgroups: 4, name: "split\(bits)_32x16_4") }
        if M <= 64 { return .init(rows: 64, cols: 16, simdgroups: 4, name: "split\(bits)_64x16_4") }
        return .init(rows: 32, cols: 32, simdgroups: 4, name: "split\(bits)_32x32_4")
    }

    /// Gated matrices: `cols` counts outputs, each made from a gate row and an up row.
    static func paired(rows M: Int, bits: Int) -> GemmShape {
        M <= 16 ? .init(rows: 16, cols: 32, simdgroups: 2, name: "pair\(bits)_16_2") : .init(rows: 32, cols: 32, simdgroups: 2, name: "pair\(bits)_32_2")
    }

    /// One row count per distinct choice, for compiling pipelines up front.
    static let sampleRows = [8, 24, 48, 100]

    func dispatch(_ c: MTLComputeCommandEncoder, M: Int, N: Int) {
        c.dispatchThreadgroups(MTLSize(width: (M + rows - 1) / rows, height: (N + cols - 1) / cols, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 32 * simdgroups, height: 1, depth: 1))
    }
}

extension GPU {
    func gemm(_ shape: GemmShape, _ epilogue: FastEncoder.Epilogue, bias: Bool) throws -> MTLComputePipelineState {
        try pipeline(shape.name, ints: [0: epilogue.rawValue], bools: [1: bias])
    }
}
