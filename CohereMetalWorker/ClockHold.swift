import Foundation
import Metal

/// Keeps the GPU at full clocks while a recording is in progress. The GPU drops to a fifth of its speed within about 20 ms
/// of idling and needs about 40 ms of uninterrupted work to climb back, longer than a whole transcription, so pulses alone
/// leave it slow. One busy core is enough for the clock governor: about 1.6 W of GPU power on an M5 Pro.
final class ClockHold {
    private let gpu: GPU
    private let pipeline: MTLComputePipelineState
    private let stop: MTLBuffer, sink: MTLBuffer
    private let feeder = DispatchQueue(label: "bartoszbak.org.Super.cohere.clock", qos: .userInitiated)
    private let lock = NSLock()
    private var deadline: UInt64 = 0, heldSince: UInt64 = 0, running = false

    /// Longer recordings go back to pulses only.
    private static let longest: UInt64 = 60_000_000_000

    init(_ gpu: GPU) throws {
        self.gpu = gpu
        pipeline = try gpu.pipeline("clock_hold")
        guard let stop = gpu.device.makeBuffer(length: 16, options: .storageModeShared),
              let sink = gpu.device.makeBuffer(length: 256, options: .storageModeShared) else { throw EngineError.allocation }
        (self.stop, self.sink) = (stop, sink)
    }

    /// Holds the clocks for `milliseconds` from now. Without another call they fall back on their own.
    func extend(milliseconds: UInt64) {
        let process = ProcessInfo.processInfo, now = DispatchTime.now().uptimeNanoseconds
        guard !process.isLowPowerModeEnabled, process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        lock.lock(); defer { lock.unlock() }
        // A gap means a new recording.
        if now > deadline + 1_000_000_000 { heldSince = now }
        guard now - heldSince < Self.longest else { return }
        deadline = now + milliseconds * 1_000_000
        stop.contents().storeBytes(of: 0, as: UInt32.self)
        guard !running else { return }
        running = true
        feeder.async { [self] in feed() }
    }

    /// Frees the GPU within microseconds, for the transcription that is about to start.
    func release() {
        lock.lock(); defer { lock.unlock() }
        stop.contents().storeBytes(of: 1, as: UInt32.self)
        deadline = min(deadline, DispatchTime.now().uptimeNanoseconds)
    }

    private func feed() {
        var pending: [MTLCommandBuffer] = []
        while true {
            lock.lock()
            let more = DispatchTime.now().uptimeNanoseconds < deadline
            if !more { running = false }
            lock.unlock()
            guard more else { return }
            // Two in flight, so the GPU never sees a gap; about 30 ms each unless released.
            while pending.count < 2 {
                guard let command = gpu.queue.makeCommandBuffer(), let c = command.makeComputeCommandEncoder() else { return giveUp() }
                var rounds: UInt32 = 6_000
                c.setComputePipelineState(pipeline)
                c.setBuffer(stop, offset: 0, index: 0); c.setBuffer(sink, offset: 0, index: 1); c.setBytes(&rounds, length: 4, index: 2)
                c.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                c.endEncoding(); command.commit()
                pending.append(command)
            }
            let first = pending.removeFirst()
            first.waitUntilCompleted()
            if first.status == .error { return giveUp() }
        }
    }

    private func giveUp() { lock.lock(); running = false; deadline = 0; lock.unlock() }
}
