@preconcurrency import Foundation
import Darwin

nonisolated enum DictateGraniteError: LocalizedError, Sendable {
    case needsSetup
    case unavailable(String)
    case invalidAudio
    case timedOut

    var errorDescription: String? {
        switch self {
        case .needsSetup: return "Set up Granite Speech 5.0 in Dictate settings first."
        case let .unavailable(detail): return "Granite Speech: \(detail)"
        case .invalidAudio: return "Granite Speech needs mono 16 kHz audio."
        case .timedOut: return "Granite Speech took too long. Try dictating again."
        }
    }
}

/// One owned subprocess, with recording leases so rapid successive holds cannot
/// mix their PCM or transcripts. No sockets, credentials, or app preferences.
actor DictateGraniteProcess {
    nonisolated struct Configuration: Sendable {
        let python: URL
        let script: URL
        let model: URL
        let vendor: URL
        var arguments = ["--interval", "0.5", "--segment-seconds", "25"]
        var startupTimeout: Duration = .seconds(60)
        var finishTimeout: Duration = .seconds(60)
    }

    private struct Request: Encodable, Sendable {
        let op: String
        var id: String?
        var pcm: String?
        var keywords: [String]?
    }

    nonisolated struct Event: Decodable, Sendable {
        let event: String
        var id: String?
        var text: String?
        var error: String?
    }

    private let configuration: Configuration
    private var process: Process?
    private var writer: Writer?
    private var reader: Reader?
    private var generation = UUID()
    private var eventsTask: Task<Void, Never>?
    private var startup: Task<Void, Error>?
    private var ready = false
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var beginWaiter: CheckedContinuation<Void, Error>?
    private var finishWaiter: CheckedContinuation<String, Error>?
    private var activeID: UUID?
    private var cancellingID: UUID?
    private var leases: [(UUID, CheckedContinuation<Void, Error>)] = []

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func isReady() -> Bool { ready && process?.isRunning == true }

    func prepare() async throws {
        if isReady() { return }
        if let startup { return try await startup.value }
        let task = Task { try await launch() }
        startup = task
        defer { startup = nil }
        try await task.value
    }

    private func launch() async throws {
        invalidate(DictateGraniteError.unavailable("Restarting the local worker."))
        guard FileManager.default.isExecutableFile(atPath: configuration.python.path),
              FileManager.default.fileExists(atPath: configuration.script.path) else {
            throw DictateGraniteError.needsSetup
        }
        let token = UUID()
        generation = token
        let child = Process()
        child.executableURL = configuration.python
        child.arguments = ["-u", configuration.script.path] + configuration.arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = configuration.vendor.path
        environment["SUPER_GRANITE_MODEL_DIR"] = configuration.model.path
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["HF_HUB_OFFLINE"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["TOKENIZERS_PARALLELISM"] = "false"
        child.environment = environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = errors
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        let reader = Reader(output: output.fileHandleForReading, errors: errors.fileHandleForReading, events: continuation)
        self.reader = reader
        writer = Writer(handle: input.fileHandleForWriting)
        eventsTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.receive(event, generation: token)
            }
        }
        child.terminationHandler = { _ in
            continuation.yield(Event(event: "terminated"))
        }
        process = child
        do {
            try child.run()
            reader.start()
        } catch {
            invalidate(error)
            throw error
        }
        let deadline = Task { [configuration] in
            do {
                try await Task.sleep(for: configuration.startupTimeout)
                timeout(generation: token)
            } catch {}
        }
        defer { deadline.cancel() }
        try await withCheckedThrowingContinuation { readyWaiter = $0 }
    }

    func begin(id: UUID, keywords: [String] = []) async throws {
        try Task.checkCancellation()
        try await prepare()
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if activeID == nil {
                    activeID = id
                    continuation.resume()
                } else {
                    leases.append((id, continuation))
                }
            }
            try Task.checkCancellation()
            let token = generation
            let deadline = Task { [configuration] in
                do {
                    try await Task.sleep(for: configuration.startupTimeout)
                    guard activeID == id, beginWaiter != nil else { return }
                    timeout(generation: token)
                } catch {}
            }
            defer { deadline.cancel() }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                beginWaiter = continuation
                Task {
                    guard activeID == id, cancellingID == nil else { return }
                    do { try await send(Request(op: "begin", id: id.uuidString, keywords: keywords)) }
                    catch { await cancel(id: id, error: error) }
                }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func append(_ pcm: Data, id: UUID) async throws {
        try Task.checkCancellation()
        guard activeID == id, cancellingID != id else { throw CancellationError() }
        try await send(Request(op: "append", pcm: pcm.base64EncodedString()))
    }

    func finish(id: UUID) async throws -> String {
        guard activeID == id else { throw CancellationError() }
        let token = generation
        let deadline = Task { [configuration] in
            do {
                try await Task.sleep(for: configuration.finishTimeout)
                guard activeID == id else { return }
                timeout(generation: token)
            } catch {}
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                finishWaiter = continuation
                Task {
                    guard activeID == id, cancellingID == nil else { return }
                    do { try await send(Request(op: "finish")) }
                    catch { await cancel(id: id, error: error) }
                }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func cancel(id: UUID, error: any Error = CancellationError()) async {
        if let index = leases.firstIndex(where: { $0.0 == id }) {
            leases.remove(at: index).1.resume(throwing: error)
            return
        }
        guard activeID == id, cancellingID != id else { return }
        cancellingID = id
        beginWaiter?.resume(throwing: error); beginWaiter = nil
        finishWaiter?.resume(throwing: error); finishWaiter = nil
        try? await send(Request(op: "abort"))
        guard activeID == id else { return }
        cancellingID = nil
        releaseLease()
    }

    func stop() {
        startup?.cancel()
        startup = nil
        invalidate(CancellationError())
    }

    private func send(_ request: Request) async throws {
        guard let writer, process?.isRunning == true else {
            throw DictateGraniteError.unavailable("The local worker stopped.")
        }
        var data = try JSONEncoder().encode(request)
        data.append(0x0a)
        try await writer.write(data)
    }

    private func receive(_ event: Event, generation token: UUID) async {
        guard generation == token else { return }
        switch event.event {
        case "ready":
            ready = true
            readyWaiter?.resume(); readyWaiter = nil
        case "begun":
            guard event.id == activeID?.uuidString, cancellingID == nil else { return }
            beginWaiter?.resume(); beginWaiter = nil
        case "final":
            guard event.id == activeID?.uuidString, cancellingID == nil else { return }
            finishWaiter?.resume(returning: event.text ?? ""); finishWaiter = nil
            releaseLease()
        case "error":
            let error = DictateGraniteError.unavailable(event.error ?? "Local transcription failed.")
            if !ready { invalidate(error) }
            else if let id = activeID, event.id == nil || event.id == id.uuidString {
                await cancel(id: id, error: error)
            }
        case "terminated", "malformed":
            invalidate(DictateGraniteError.unavailable("The local worker stopped. Try again."))
        default: break // Partial guesses are drafts, never pasted as final text.
        }
    }

    private func releaseLease() {
        activeID = nil
        guard !leases.isEmpty else { return }
        let next = leases.removeFirst()
        activeID = next.0
        next.1.resume()
    }

    private func timeout(generation token: UUID) {
        guard generation == token else { return }
        invalidate(DictateGraniteError.timedOut)
    }

    private func invalidate(_ error: any Error) {
        generation = UUID()
        ready = false
        readyWaiter?.resume(throwing: error); readyWaiter = nil
        beginWaiter?.resume(throwing: error); beginWaiter = nil
        finishWaiter?.resume(throwing: error); finishWaiter = nil
        for lease in leases { lease.1.resume(throwing: error) }
        leases.removeAll()
        activeID = nil; cancellingID = nil
        writer?.close(); writer = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        reader?.stop(); reader = nil
        eventsTask?.cancel(); eventsTask = nil
    }

    /// Blocking pipe writes run off the cooperative executor and audio queues.
    private nonisolated final class Writer: @unchecked Sendable {
        let handle: FileHandle
        let queue = DispatchQueue(label: "bartoszbak.org.Super.granite.stdin")
        init(handle: FileHandle) {
            self.handle = handle
            _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        func write(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [handle] in
                    do { try handle.write(contentsOf: data); continuation.resume() }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }
        func close() { queue.async { [handle] in try? handle.close() } }
    }

    private nonisolated final class Reader: @unchecked Sendable {
        let output: FileHandle
        let errors: FileHandle
        let events: AsyncStream<Event>.Continuation
        private var pending = Data()
        init(output: FileHandle, errors: FileHandle, events: AsyncStream<Event>.Continuation) {
            self.output = output; self.errors = errors; self.events = events
        }
        func start() {
            output.readabilityHandler = { [self] handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    events.yield(Event(event: "terminated")); events.finish()
                    return
                }
                pending.append(data)
                guard pending.count <= 1_048_576 else {
                    events.yield(Event(event: "malformed")); return
                }
                while let end = pending.firstIndex(of: 0x0a) {
                    let line = pending.prefix(upTo: end)
                    pending.removeSubrange(...end)
                    guard let event = try? JSONDecoder().decode(Event.self, from: line) else {
                        events.yield(Event(event: "malformed")); return
                    }
                    events.yield(event)
                }
            }
            // Tracebacks and optional library warnings must never fill the pipe.
            errors.readabilityHandler = { handle in
                if handle.availableData.isEmpty { handle.readabilityHandler = nil }
            }
        }
        func stop() {
            output.readabilityHandler = nil; errors.readabilityHandler = nil
            events.finish()
        }
    }
}
