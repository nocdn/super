import Metal

final class Pass {
    private let encoder: MTLComputeCommandEncoder

    init(_ command: MTLCommandBuffer) throws {
        guard let encoder = command.makeComputeCommandEncoder() else { throw EngineError.allocation }
        self.encoder = encoder
    }

    func begin(_ category: String) -> MTLComputeCommandEncoder { encoder }
    func end() { encoder.endEncoding() }
}
