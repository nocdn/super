@preconcurrency import Foundation
import Darwin
import os

nonisolated enum DictateCohereError: LocalizedError {
    case unavailable
    case needsDownload(String)
    case badDownload(String)
    case worker(String)
    case invalidAudio
    case truncated
    case timedOut

    var errorDescription: String? {
        switch self {
        case .unavailable: "Cohere Metal needs an Apple silicon Mac with the Super speech worker installed."
        case .needsDownload(let model): "Download \(model) in Dictate settings first."
        case .badDownload(let detail): "Cohere model setup failed: \(detail)"
        case .worker(let detail): "Cohere Metal: \(detail)"
        case .invalidAudio: "Cohere Metal needs mono 16 kHz audio."
        case .truncated: "Cohere could not finish this recording. Try a shorter dictation or a different model."
        case .timedOut: "Cohere Metal took too long. Try dictating again."
        }
    }
}

/// One resident worker for either checkpoint. Pipe I/O and process lifetime are
/// serialized away from the UI and recording threads.
nonisolated final class DictateCohereProcess: @unchecked Sendable {
    struct Reply: Decodable, Sendable {
        let event: String
        var error: String?
        var text: String?
        var device: String?
        var encoderPrecision: String?
        var milliseconds: Double?
        var encoderGPU: Double?
        var decoder: Double?
        var encodeCPU: Double?
        var tokens: Int?
        var steps: Int?
        var capped: Int?
    }

    private let queue = DispatchQueue(label: "bartoszbak.org.Super.cohere", qos: .userInitiated)
    private let executable: URL?
    private let kernels: URL?
    private let directory: @Sendable (DictateCohereModel) -> URL
    private var child: Child?
    private var lastGPUWork: ContinuousClock.Instant?

    init(
        executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "SuperCohere"),
        kernels: URL? = DictateCohereFiles.assets?.appendingPathComponent("Kernels.metal"),
        directory: @escaping @Sendable (DictateCohereModel) -> URL = { DictateCohereFiles.directory($0) }
    ) {
        self.executable = executable
        self.kernels = kernels
        self.directory = directory
    }

    func prepare(_ model: DictateCohereModel) async throws {
        try await perform { _ = try self.load(model) }
    }

    /// Only warm a process that is already resident. If it exited or a model
    /// switch intervened, the actual request will load the correct model.
    func warm(_ model: DictateCohereModel) async throws -> Bool {
        try await perform {
            guard let child = self.child, child.model == model, child.process.isRunning else { return false }
            let reply = try self.warmRequest(child)
            return reply.event == "warm"
        }
    }

    func transcribe(_ model: DictateCohereModel, wav: Data, recordingID: UUID?, phase: String = "final") async throws -> String {
        try await transcribe(model, audio: .wav(wav), recordingID: recordingID, phase: phase)
    }

    /// Mono 16 kHz Float32 samples. `phase` labels the log line, e.g.
    /// "release" for the transcription started at key release.
    func transcribe(_ model: DictateCohereModel, pcm: Data, recordingID: UUID?, phase: String) async throws -> String {
        try await transcribe(model, audio: .pcm(pcm), recordingID: recordingID, phase: phase)
    }

    private enum Audio: Sendable {
        case wav(Data)
        case pcm(Data)
    }

    private func transcribe(_ model: DictateCohereModel, audio input: Audio, recordingID: UUID?, phase: String) async throws -> String {
        let queuedAt = ContinuousClock.now
        return try await perform {
            let started = ContinuousClock.now
            let identifier = recordingID.map(\.uuidString) ?? "-"
            do {
                let pcm: Data
                switch input {
                case .pcm(let samples):
                    guard !samples.isEmpty, samples.count % 4 == 0 else { throw DictateCohereError.invalidAudio }
                    pcm = samples
                case .wav(let wav):
                    do { pcm = try DictateGraniteStream.floatPCM(fromWAV: wav) }
                    catch { throw DictateCohereError.invalidAudio }
                }
                let converted = ContinuousClock.now
                let loaded = try self.load(model)
                let ready = ContinuousClock.now
                let idle = self.lastGPUWork.map { Self.ms($0.duration(to: ready)) } ?? "-"
                let result = try self.request(loaded, pcm: pcm)
                let text = result.text ?? ""
                let wall = ready.duration(to: .now)
                let audio = Double(pcm.count) / Double(4 * 16_000)
                var timing = "model=\(model.rawValue); recording=\(identifier); phase=\(phase); audioSeconds=\(String(format: "%.3f", audio))"
                timing += "; queueMs=\(Self.ms(queuedAt.duration(to: started))); pcmMs=\(Self.ms(started.duration(to: converted)))"
                timing += "; loadWaitMs=\(Self.ms(converted.duration(to: ready))); gpuIdleMs=\(idle); requestMs=\(Self.ms(wall))"
                timing += "; workerMs=\(Self.ms(result.milliseconds)); encoderGPUMs=\(Self.ms(result.encoderGPU))"
                timing += "; decoderMs=\(Self.ms(result.decoder)); cpuEncodeMs=\(Self.ms(result.encodeCPU))"
                timing += "; tokens=\(result.tokens ?? 0); steps=\(result.steps ?? 0); cappedChunks=\(result.capped ?? 0); chars=\(text.count)"
                if (result.capped ?? 0) > 0 {
                    Self.log(warning: true, "Dictate Cohere generation reached its limit; \(timing)")
                    throw DictateCohereError.truncated
                } else if wall > .milliseconds(Int64(200 + audio * 20)) {
                    Self.log(warning: true, "Dictate Cohere slow transcription; \(timing)")
                } else {
                    Self.log("Dictate Cohere transcribed; \(timing)")
                }
                return text
            } catch {
                Self.log(warning: true, "Dictate Cohere failed; model=\(model.rawValue); recording=\(identifier); phase=\(phase); elapsedMs=\(Self.ms(queuedAt.duration(to: .now))); error=\(error.localizedDescription)")
                throw error
            }
        }
    }

    func isReady(_ model: DictateCohereModel) async -> Bool {
        (try? await perform { self.child?.model == model && self.child?.process.isRunning == true }) ?? false
    }

    func stop(_ model: DictateCohereModel? = nil, reason: String) async {
        try? await perform {
            guard let child = self.child, model == nil || model == child.model else { return }
            self.close(reason: reason)
        }
    }

    private func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            let result: Value = try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                        continuation.resume(returning: try operation())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func load(_ model: DictateCohereModel) throws -> Child {
        if let child, child.model == model, child.process.isRunning { return child }
        close(reason: "switch or exited")
        guard let executable, let kernels else { throw DictateCohereError.unavailable }
        let started = ContinuousClock.now
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(atPath: kernels.path) else {
            throw DictateCohereError.unavailable
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [directory(model).path, kernels.path, model.rawValue]
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let child = Child(model: model, process: process, input: input.fileHandleForWriting,
                          output: output.fileHandleForReading, errors: errors.fileHandleForReading)
        do {
            try process.run()
            self.child = child
            let ready = try child.withTimeout(.seconds(20)) { try child.nextReply() }
            guard ready.event == "ready" else { throw DictateCohereError.worker("unexpected startup response") }
            Self.log("Dictate Cohere ready; model=\(model.rawValue); backend=Metal; encPrecision=\(ready.encoderPrecision ?? "fp16"); decoderBits=4; device=\(ready.device ?? "unknown"); pid=\(process.processIdentifier); loadMs=\(Self.ms(started.duration(to: .now))); engineLoadMs=\(Self.ms(ready.milliseconds))")
            return child
        } catch {
            if self.child == nil { child.close() }
            close(reason: "startup error")
            Self.log(warning: true, "Dictate Cohere load failed; model=\(model.rawValue); elapsedMs=\(Self.ms(started.duration(to: .now))); error=\(error.localizedDescription)")
            throw error
        }
    }

    private func warmRequest(_ child: Child) throws -> Reply {
        do {
            let reply = try child.withTimeout(.seconds(10)) {
                var zero = UInt32(0).littleEndian
                let header = withUnsafeBytes(of: &zero) { Data($0) }
                try child.input.write(contentsOf: header)
                return try child.nextReply()
            }
            guard reply.event == "warm" else { throw DictateCohereError.worker("unexpected warmup response") }
            lastGPUWork = .now
            return reply
        } catch {
            close(reason: "warmup error")
            throw error
        }
    }

    private func request(_ child: Child, pcm: Data) throws -> Reply {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 4), pcm.count <= 330 * 16_000 * 4 else {
            throw DictateCohereError.invalidAudio
        }
        do {
            let reply = try child.withTimeout(.seconds(20)) {
                var count = UInt32(pcm.count / 4).littleEndian
                let header = withUnsafeBytes(of: &count) { Data($0) }
                try child.input.write(contentsOf: header)
                try child.input.write(contentsOf: pcm)
                return try child.nextReply()
            }
            guard reply.event == "text", reply.text != nil else { throw DictateCohereError.worker("unexpected inference response") }
            lastGPUWork = .now
            return reply
        } catch {
            close(reason: "inference error")
            throw error
        }
    }

    private func close(reason: String) {
        guard let child else { return }
        self.child = nil
        lastGPUWork = nil
        child.close()
        Self.log("Dictate Cohere worker stopped; model=\(child.model.rawValue); reason=\(reason); status=\(child.process.terminationStatus)")
    }

    private static func log(warning: Bool = false, _ message: String) {
        Task { @MainActor in
            if warning { SuperLog.warning(message) }
            else { SuperLog.info(message) }
        }
    }

    private static func ms(_ duration: Duration) -> String {
        let components = duration.components
        return ms(Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15)
    }

    private static func ms(_ number: Double?) -> String {
        number.map { String(format: "%.1f", $0) } ?? "-"
    }

    private final class Child: @unchecked Sendable {
        let model: DictateCohereModel
        let process: Process
        let input: FileHandle
        private let output: FileHandle
        private let errors: FileHandle
        private var pending = Data()

        init(model: DictateCohereModel, process: Process, input: FileHandle, output: FileHandle, errors: FileHandle) {
            self.model = model
            self.process = process
            self.input = input
            self.output = output
            self.errors = errors
            _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
            errors.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                else {
                    let diagnostic = String(decoding: data.prefix(1024), as: UTF8.self)
                        .split(whereSeparator: \.isNewline).joined(separator: " ")
                    DictateCohereProcess.log(warning: true, "Dictate Cohere worker stderr; model=\(model.rawValue); detail=\(diagnostic)")
                }
            }
        }

        func nextReply() throws -> Reply {
            while pending.count <= 1 << 20 {
                if let newline = pending.firstIndex(of: 10) {
                    let reply = try JSONDecoder().decode(Reply.self, from: pending[..<newline])
                    pending.removeSubrange(...newline)
                    if let error = reply.error { throw DictateCohereError.worker(error) }
                    return reply
                }
                // POSIX read returns once bytes are available on a pipe.
                var buffer = [UInt8](repeating: 0, count: 8192)
                let count = buffer.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw DictateCohereError.worker("the speech worker stopped responding") }
                pending.append(contentsOf: buffer.prefix(count))
            }
            throw DictateCohereError.worker("oversized worker response")
        }

        func withTimeout<Value>(_ delay: DispatchTimeInterval, _ operation: () throws -> Value) throws -> Value {
            let state = OSAllocatedUnfairLock(initialState: (completed: false, expired: false))
            let deadline = DispatchWorkItem { [process] in
                state.withLock { state in
                    guard !state.completed else { return }
                    state.expired = true
                    if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: deadline)
            let result = Result { try operation() }
            let expired = state.withLock { state in
                state.completed = true
                return state.expired
            }
            deadline.cancel()
            guard !expired else { throw DictateCohereError.timedOut }
            return try result.get()
        }

        func close() {
            try? input.close()
            if process.isRunning {
                process.terminate()
                let force = DispatchWorkItem { [process] in
                    if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(1), execute: force)
                process.waitUntilExit()
                force.cancel()
            }
            errors.readabilityHandler = nil
        }
    }
}
