import Foundation

private struct Reply: Encodable {
    var event: String
    var error: String? = nil
    var text: String? = nil
    var device: String? = nil
    var encoderPrecision: String? = nil
    var milliseconds: Double? = nil
    var encoderGPU: Double? = nil
    var decoder: Double? = nil
    var encodeCPU: Double? = nil
    var tokens: Int? = nil
    var steps: Int? = nil
    var capped: Int? = nil
}

private func send(_ reply: Reply) throws {
    var data = try JSONEncoder().encode(reply)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private func read(_ count: Int) throws -> Data? {
    var result = Data()
    // One blocking bulk read in the usual case, even for long recordings.
    while result.count < count {
        guard let next = try FileHandle.standardInput.read(upToCount: count - result.count),
              !next.isEmpty else { return nil }
        if result.isEmpty, next.count == count { return next }
        result.append(next)
    }
    return result
}

private func run() throws {
    let args = CommandLine.arguments
    guard args.count == 4, ["cohere-transcribe-2.0-nano", "cohere-transcribe-2.0"].contains(args[3]) else {
        throw EngineError.badModel("missing worker arguments")
    }
    let loadStart = DispatchTime.now().uptimeNanoseconds
    let folder = URL(fileURLWithPath: args[1]), kernels = URL(fileURLWithPath: args[2])
    let compact = try Model.config(at: folder).format == Model.compactFormat
    let engine: SpeechEngine = compact ? try FastEngine(folder: folder, kernels: kernels) : try Engine(folder: folder, kernels: kernels)
    guard engine.model.config.model == args[3] else { throw EngineError.badModel("wrong checkpoint") }
    try send(Reply(event: "ready", device: engine.device.name,
                   encoderPrecision: engine.precision,
                   milliseconds: elapsed(from: loadStart)))
    // stdin requests are a little-endian UInt32 sample count and PCM32F.
    // A zero count runs a lightweight GPU clock pulse with no PCM payload.
    while let header = try read(4) {
        let count = Int(UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        if count == 0 {
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                try engine.warmPulse()
                try send(Reply(event: "warm", milliseconds: elapsed(from: start)))
            } catch {
                try send(Reply(event: "error", error: error.localizedDescription))
                return
            }
            continue
        }
        guard (1...(330 * 16_000)).contains(count),
              let pcm = try read(count * MemoryLayout<Float>.stride) else {
            throw EngineError.badModel("invalid worker PCM request")
        }
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            guard samples.allSatisfy(\.isFinite) else { throw EngineError.badModel("invalid PCM samples") }
            let (text, timing) = try engine.transcribe(samples, mode: .verbatim)
            try send(Reply(event: "text", text: text, milliseconds: elapsed(from: start),
                           encoderGPU: timing.encoder * 1_000, decoder: timing.decoder * 1_000,
                           encodeCPU: timing.cpuEncode * 1_000, tokens: timing.tokens,
                           steps: timing.steps, capped: timing.capped))
        } catch {
            try send(Reply(event: "error", error: error.localizedDescription))
            return
        }
    }
}

private func elapsed(from start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

do {
    try run()
} catch {
    try? send(Reply(event: "error", error: error.localizedDescription))
    exit(1)
}
