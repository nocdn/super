import Accelerate
import Foundation

/// Uses resampled 16 kHz PCM before the WAV's final edge-silence trim. Pipe I/O
/// happens in the consumer task, never on the capture/preparation queue.
nonisolated final class DictateGraniteStream: DictateLocalAudioSession, @unchecked Sendable {
    private let id = UUID()
    private let lock = NSLock()
    private var closed = false
    private var sampleCount = 0
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let task: Task<String, Error>
    private let worker: DictateGraniteProcess
    let keywords: [String]
    var hasBlocks: Bool { true }

    init(
        worker: DictateGraniteProcess,
        keywords: [String] = [],
        prepare: @escaping @Sendable () async throws -> Void = {},
        onComplete: @escaping @Sendable () -> Void = {}
    ) {
        self.worker = worker
        self.keywords = keywords
        let id = id
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.continuation = continuation
        task = Task.detached(priority: .userInitiated) {
            defer { onComplete() }
            do {
                try await prepare()
                try await worker.begin(id: id, keywords: keywords)
                for try await packet in stream {
                    try Task.checkCancellation()
                    try await worker.append(packet, id: id)
                }
                try Task.checkCancellation()
                return try await worker.finish(id: id)
            } catch {
                await worker.cancel(id: id)
                throw error
            }
        }
    }
    deinit { cancel() }

    func append(_ samples: UnsafeBufferPointer<Float>) { appendPCM(Data(buffer: samples)) }

    func appendPCM(_ pcm: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        guard pcm.count.isMultiple(of: MemoryLayout<Float>.size),
              sampleCount + pcm.count / 4 <= 330 * 16_000 else {
            closed = true
            continuation.finish(throwing: DictateGraniteError.invalidAudio)
            return
        }
        sampleCount += pcm.count / 4
        let maximumPacketBytes = 10 * 16_000 * 4
        var offset = 0
        while offset < pcm.count {
            let end = min(pcm.count, offset + maximumPacketBytes)
            continuation.yield(pcm.subdata(in: offset..<end))
            offset = end
        }
    }

    func finish() async throws -> String {
        lock.withLock { closed = true; continuation.finish() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { cancel() }
    }
    func cancel() {
        lock.withLock { closed = true; continuation.finish() }
        task.cancel()
        Task { [worker, id] in await worker.cancel(id: id) }
    }

    /// PCM16 RIFF parsing without temporary files or another converter.
    static func floatPCM(fromWAV data: Data) throws -> Data {
        guard data.count >= 44, data.count <= 64 * 1024 * 1024,
              data.prefix(4) == Data("RIFF".utf8),
              data.subdata(in: 8..<12) == Data("WAVE".utf8) else {
            throw DictateGraniteError.invalidAudio
        }
        func u16(_ offset: Int) -> Int { Int(data[offset]) | Int(data[offset + 1]) << 8 }
        func u32(_ offset: Int) -> Int { u16(offset) | u16(offset + 2) << 16 }
        var offset = 12
        var formatValid = false
        var audio: Range<Int>?
        while offset + 8 <= data.count {
            let length = u32(offset + 4), start = offset + 8
            guard length <= data.count - start else { throw DictateGraniteError.invalidAudio }
            let name = data.subdata(in: offset..<(offset + 4))
            if name == Data("fmt ".utf8) {
                guard length >= 16 else { throw DictateGraniteError.invalidAudio }
                formatValid = u16(start) == 1 && u16(start + 2) == 1
                    && u32(start + 4) == 16_000 && u16(start + 14) == 16
            } else if name == Data("data".utf8) {
                audio = start..<(start + length)
            }
            offset = start + length + length % 2
        }
        guard formatValid, let audio, audio.count.isMultiple(of: 2),
              !audio.isEmpty, audio.count / 2 <= 330 * 16_000 else {
            throw DictateGraniteError.invalidAudio
        }
        let sampleCount = audio.count / 2
        var samples = [Float](repeating: 0, count: sampleCount)
        samples.withUnsafeMutableBufferPointer { destination in
            guard let dst = destination.baseAddress else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let pcmPtr = base.advanced(by: audio.lowerBound)
                if Int(bitPattern: pcmPtr).isMultiple(of: MemoryLayout<Int16>.alignment) {
                    let int16Ptr = pcmPtr.assumingMemoryBound(to: Int16.self)
                    vDSP_vflt16(int16Ptr, 1, dst, 1, vDSP_Length(sampleCount))
                } else {
                    var aligned = [Int16](repeating: 0, count: sampleCount)
                    _ = aligned.withUnsafeMutableBytes { memcpy($0.baseAddress!, pcmPtr, audio.count) }
                    vDSP_vflt16(aligned, 1, dst, 1, vDSP_Length(sampleCount))
                }
            }
            var scale: Float = 1.0 / 32_768.0
            vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(sampleCount))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
