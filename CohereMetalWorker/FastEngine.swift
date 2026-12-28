import Darwin
import Foundation
import Metal

/// Cohere Transcribe 2 from the compact INT4 package: a precompiled encoder, then a drafted transcript checked by the
/// decoder. Built for GPUs with neural accelerators (M5 and later), and also faster and lighter on the M2 family. Not thread-safe; one transcription at a time.
public final class FastEngine: SpeechEngine {
    let gpu: GPU
    public let model: Model
    public var device: MTLDevice { gpu.device }
    public let precision = "w4a8"
    let cfg: Model.Config, vocab: Detokenizer
    let maxFrames: Int, maxT1: Int, maxT2: Int, maxT3: Int

    // Shared by the encoder, the drafter and the decoder, which run one after another.
    private(set) var audio, x, h, qkv, attended, g, actQ8, actScale: MTLBuffer!
    private(set) var encoder: FastEncoder!, decoder: FastDecoder!
    private let event: MTLSharedEvent
    private let clocks: ClockHold
    private var ticket: UInt64 = 0

    /// The Macs this has been measured on: M5 and later, and the M2 family. DictateCohereFiles.runsCompact in the app
    /// must match.
    public static func isSupported(_ device: MTLDevice) -> Bool {
        guard #available(macOS 27, *) else { return false }
        return device.supportsFamily(.apple10) || (device.supportsFamily(.apple8) && !device.supportsFamily(.apple9))
    }

    public init(folder: URL, kernels: URL) throws {
        gpu = try GPU(kernels: kernels)
        guard Self.isSupported(gpu.device) else { throw EngineError.badModel("the compact package needs macOS 27 and an M2, or an M5 or later") }
        model = try Model(device: gpu.device, folder: folder, resident: true)
        cfg = model.config
        guard cfg.format == Model.compactFormat else { throw EngineError.badModel("not a compact package") }
        vocab = try Detokenizer(folder: folder)
        guard let event = gpu.device.makeSharedEvent() else { throw EngineError.allocation }
        self.event = event
        clocks = try ClockHold(gpu)

        maxFrames = Int(Engine.maxClipSeconds * 16000) / cfg.mel.hop + 1
        maxT1 = (maxFrames - 1) / 2 + 1; maxT2 = (maxT1 - 1) / 2 + 1; maxT3 = (maxT2 - 1) / 2 + 1
        let D = cfg.encoder.dim, F = cfg.encoder.ffn, rows = maxT3
        audio = try buffer(bytes: Int(Engine.maxClipSeconds * 16000 + 16000) * 4)
        x = try buffer(bytes: rows * D * 4); h = try buffer(bytes: rows * F * 2); qkv = try buffer(bytes: (rows + 32) * 3 * D * 2)
        attended = try buffer(bytes: rows * D * 2); g = try buffer(bytes: rows * D * 2)
        actQ8 = try buffer(bytes: rows * max(D, F)); actScale = try buffer(bytes: rows * 4)
        encoder = try FastEncoder(self); decoder = try FastDecoder(self)
        gpu.persistBinaryArchive()
    }

    func buffer(bytes: Int) throws -> MTLBuffer {
        guard let b = device.makeBuffer(length: max(bytes, 16), options: .storageModeShared) else { throw EngineError.allocation }
        return b
    }
    func buffer<T>(_ values: [T]) throws -> MTLBuffer {
        let b = try buffer(bytes: values.count * MemoryLayout<T>.stride)
        values.withUnsafeBytes { _ = memcpy(b.contents(), $0.baseAddress!, $0.count) }
        return b
    }
    func ropeTables(positions: Int, headDim: Int, theta: Double) throws -> (MTLBuffer, MTLBuffer) {
        let (cos, sin) = Engine.ropeTables(positions: positions, headDim: headDim, theta: theta)
        return (try buffer(cos), try buffer(sin))
    }

    /// Commits and waits, watching a shared event that the GPU updates directly for a few milliseconds: the usual
    /// completion callback adds ~0.1 ms, and one transcription waits several times.
    func finish(_ command: MTLCommandBuffer) throws {
        ticket += 1
        command.encodeSignalEvent(event, value: ticket)
        command.commit()
        let start = DispatchTime.now().uptimeNanoseconds
        while event.signaledValue < ticket {
            if DispatchTime.now().uptimeNanoseconds - start > 8_000_000 { command.waitUntilCompleted(); break }
        }
        // The event is signalled a moment before the status is final, and never after a GPU error.
        if command.status == .error || event.signaledValue < ticket {
            command.waitUntilCompleted()
            throw command.error ?? EngineError.badModel("GPU command did not finish")
        }
    }

    // MARK: - transcription

    public func transcribe(_ samples: [Float], mode: Engine.Mode = .verbatim) throws -> (text: String, timing: Engine.Timing) {
        clocks.release()
        return try Engine.transcribeChunks(samples, config: cfg.mel) { try transcribeChunk($0, mode: mode) }
    }

    private func subsampled(_ samples: Int) -> (T: Int, T1: Int, T2: Int, T3: Int) {
        let T = samples / cfg.mel.hop, T1 = (T - 1) / 2 + 1, T2 = (T1 - 1) / 2 + 1
        return (T, T1, T2, (T2 - 1) / 2 + 1)
    }

    private func transcribeChunk(_ samples: [Float], mode: Engine.Mode) throws -> (String, Engine.Timing) {
        var timing = Engine.Timing()
        let started = Date(), (T, T1, T2, S) = subsampled(samples.count)
        guard T >= 2 else { return ("", timing) }
        guard T <= maxFrames, let prompt = cfg.prompts[mode.rawValue] else { throw EngineError.badModel("chunk length or prompt") }
        samples.withUnsafeBytes { _ = memcpy(audio.contents(), $0.baseAddress!, $0.count) }
        timing.mel = Date().timeIntervalSince(started)

        // The GPU gets the frontend and first layers at once and runs them while the CPU encodes the rest.
        let encoding = Date(), split = min(4, encoder.layerCount)
        guard let first = gpu.queue.makeCommandBuffer(), let second = gpu.queue.makeCommandBuffer() else { throw EngineError.allocation }
        try encode(first) { c in
            try encoder.encodeFrontend(c, samples: samples.count, T: T, T1: T1, T2: T2, T3: S)
            try encoder.encodeLayers(c, 0..<split, T3: S)
        }
        first.commit()
        do {
            try encode(second) { c in
                try encoder.encodeLayers(c, split..<encoder.layerCount, T3: S)
                encoder.encodeOutput(c, T3: S)
                decoder.encodeCrossKV(c, frames: S)
                try decoder.encodeDraft(c, frames: S)
            }
        } catch { first.waitUntilCompleted(); throw error }
        timing.cpuEncode = Date().timeIntervalSince(encoding)
        try finish(second)
        if let error = first.error { throw error }

        let result = try decoder.decode(prompt: prompt.map(Int32.init), draft: decoder.draft(frames: S), frames: S)
        second.waitUntilCompleted()  // already finished; its GPU times are final only now
        timing.encoder = second.gpuEndTime - first.gpuStartTime
        timing.decoder = Date().timeIntervalSince(encoding) - timing.encoder
        timing.tokens = result.tokens.count + 1; timing.steps = result.passes; timing.capped = result.capped ? 1 : 0
        return (vocab.decode(result.tokens.map(Int.init)), timing)
    }

    private func encode(_ command: MTLCommandBuffer, _ body: (MTLComputeCommandEncoder) throws -> Void) throws {
        guard let c = command.makeComputeCommandEncoder() else { throw EngineError.allocation }
        defer { c.endEncoding() }
        try body(c)
    }

    /// Sent every 200 ms while recording: keeps the model's memory wired and the clocks up until the next one.
    public func warmPulse() throws {
        try warmPulse(layers: 2)
        clocks.extend(milliseconds: 300)
    }

    /// The frontend and first layers on 0.2 s of silence.
    func warmPulse(layers: Int) throws {
        let count = 3_200, (T, T1, T2, S) = subsampled(count)
        memset(audio.contents(), 0, count * MemoryLayout<Float>.stride)
        guard let command = gpu.queue.makeCommandBuffer() else { throw EngineError.allocation }
        try encode(command) { c in
            try encoder.encodeFrontend(c, samples: count, T: T, T1: T1, T2: T2, T3: S)
            try encoder.encodeLayers(c, 0..<min(layers, encoder.layerCount), T3: S)
        }
        command.commit(); command.waitUntilCompleted()
        if let error = command.error { throw error }
    }
}
