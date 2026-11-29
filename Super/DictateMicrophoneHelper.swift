import Foundation

/// Runs Dictate's microphone capture in `SuperMicrophone`, a bare tool
/// embedded next to Super's executable. AirPods automatic switching rates an
/// app that starts recording above an iPhone playing music, so recording in
/// Super itself takes the AirPods off the iPhone; the tool is rated as
/// ambient audio, loses to the music, and the AirPods stay where they are.
/// See SuperMicrophone/main.swift for the protocol.
nonisolated final class DictateMicrophoneHelper: @unchecked Sendable {
    static let shared = DictateMicrophoneHelper()

    struct Started: Sendable {
        let sampleRate: Double
        let deviceName: String
    }

    enum Failure: Error {
        /// The tool is missing, exited or stopped answering; capture can
        /// fall back to recording in Super.
        case unavailable(String)
        /// The tool answered that the microphone couldn't start.
        case startFailed(code: UInt8, message: String)
    }

    enum FailureCode {
        static let noInputDevice: UInt8 = 1
        static let unsupportedInputFormat: UInt8 = 2
        static let engineDidNotStart: UInt8 = 3
    }

    /// Receives each recording's samples and its end on the reader thread.
    /// Samples that arrive before `attach` are buffered, so none are lost
    /// while the caller sets up for the sample rate.
    final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [[Float]] = []
        private var handler: (([Float]) -> Void)?
        private var invalidation: (() -> Void)?
        private var isClosed = false

        func attach(samples: @escaping ([Float]) -> Void, invalidated: @escaping () -> Void) {
            lock.lock()
            guard !isClosed else {
                lock.unlock()
                return
            }
            let buffered = pending
            pending.removeAll()
            handler = samples
            invalidation = invalidated
            lock.unlock()
            buffered.forEach(samples)
        }

        fileprivate func deliver(_ samples: [Float]) {
            lock.lock()
            guard !isClosed else {
                lock.unlock()
                return
            }
            guard let handler else {
                pending.append(samples)
                lock.unlock()
                return
            }
            lock.unlock()
            handler(samples)
        }

        fileprivate func invalidate() {
            lock.lock()
            let invalidation = isClosed ? nil : invalidation
            lock.unlock()
            invalidation?()
        }

        func close() {
            lock.lock()
            isClosed = true
            pending.removeAll()
            handler = nil
            invalidation = nil
            lock.unlock()
        }
    }

    private static let startTimeout: Duration = .seconds(3)
    private static let stopTimeout: Duration = .seconds(2)

    private let lock = NSLock()
    private var process: Process?
    private var commands: FileHandle?
    private var current: Session?
    private var pendingStartID: UUID?
    private var pendingStart: CheckedContinuation<Started, Error>?
    private var pendingStops: [CheckedContinuation<Void, Never>] = []
    private let executableOverride: URL?

    init(executableURL: URL? = nil) {
        executableOverride = executableURL
    }

    private var executableURL: URL? {
        if let executableOverride { return executableOverride }
        guard let url = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("SuperMicrophone"),
            FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    var isAvailable: Bool { executableURL != nil }

    /// Starts recording into `session`. Throws `.unavailable` when the tool
    /// can't be reached, so the caller can record in-process instead.
    func start(_ session: Session) async throws -> Started {
        try Task.checkCancellation()
        try launchIfNeeded()
        let id = UUID()
        return try await withTaskCancellationHandler {
            let timeout = Task { [weak self] in
                try await Task.sleep(for: Self.startTimeout)
                self?.failPendingStart(.unavailable("no reply within \(Self.startTimeout)"), restart: true, id: id)
            }
            defer { timeout.cancel() }
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !Task.isCancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pendingStart?.resume(throwing: CancellationError())
                pendingStart = continuation
                pendingStartID = id
                current?.close()
                current = session
                let commands = commands
                lock.unlock()
                send("start", to: commands)
            }
        } onCancel: { [weak self] in
            self?.cancelPendingStart(id: id)
        }
    }

    /// Stops the current recording. Samples stop reaching the session at
    /// once; this returns when the tool has released the microphone.
    func stop() async {
        lock.lock()
        current?.close()
        current = nil
        let commands = commands
        let running = process != nil
        lock.unlock()
        guard running else { return }
        let timeout = Task { [weak self] in
            try await Task.sleep(for: Self.stopTimeout)
            self?.resumePendingStops()
        }
        defer { timeout.cancel() }
        await withCheckedContinuation { continuation in
            lock.lock()
            pendingStops.append(continuation)
            lock.unlock()
            send("stop", to: commands)
        }
    }

    private func launchIfNeeded() throws {
        lock.lock()
        defer { lock.unlock() }
        guard process == nil else { return }
        guard let executableURL else { throw Failure.unavailable("SuperMicrophone is missing") }
        let child = Process()
        child.executableURL = executableURL
        let input = Pipe()
        let output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
        } catch {
            throw Failure.unavailable("launch failed: \(error.localizedDescription)")
        }
        process = child
        commands = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        let thread = Thread { [weak self] in
            self?.readFrames(from: reader, of: child)
        }
        thread.name = "Dictate microphone helper reader"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func send(_ command: String, to handle: FileHandle?) {
        try? handle?.write(contentsOf: Data((command + "\n").utf8))
    }

    private func readFrames(from reader: FileHandle, of child: Process) {
        // This thread lives as long as SuperMicrophone and has no run loop, so
        // nothing drains its autorelease pool. `FileHandle.read(upToCount:)`
        // returns autoreleased NSData; without a pool per frame every audio
        // buffer ever received stayed alive (3+ GB after a week).
        while autoreleasepool(invoking: { () -> Bool in
            guard let header = read(5, from: reader) else { return false }
            let kind = header[header.startIndex]
            let length = header.dropFirst().withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            guard let payload = length == 0 ? Data() : read(Int(length), from: reader) else { return false }
            lock.lock()
            let isCurrentProcess = process === child
            lock.unlock()
            guard isCurrentProcess else { return false }
            handleFrame(kind: kind, payload: payload)
            return true
        }) {}
        lock.lock()
        let exited = process === child
        if exited {
            process = nil
            commands = nil
        }
        let session = exited ? current : nil
        if exited { current = nil }
        lock.unlock()
        guard exited else { return }
        failPendingStart(.unavailable("SuperMicrophone exited"), restart: false)
        resumePendingStops()
        session?.invalidate()
        session?.close()
    }

    private func handleFrame(kind: UInt8, payload: Data) {
        switch kind {
        case 0x41: // A: audio
            let samples = payload.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            lock.lock()
            let session = current
            lock.unlock()
            session?.deliver(samples)
        case 0x46: // F: started
            guard payload.count >= 8 else { return }
            let rate = payload.prefix(8).withUnsafeBytes { Double(bitPattern: UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))) }
            let name = String(decoding: payload.dropFirst(8), as: UTF8.self)
            takePendingStart()?.resume(returning: Started(sampleRate: rate, deviceName: name))
        case 0x45: // E: start failed
            let code = payload.first ?? 0
            let message = String(decoding: payload.dropFirst(), as: UTF8.self)
            takePendingStart()?.resume(throwing: Failure.startFailed(code: code, message: message))
        case 0x43: // C: configuration changed
            let reason = String(decoding: payload, as: UTF8.self)
            DispatchQueue.main.async {
                SuperLog.warning("Dictate microphone helper configuration invalidated; \(reason)")
            }
            lock.lock()
            let session = current
            lock.unlock()
            session?.invalidate()
        case 0x52: // R: configuration recovered, with the same input and format
            let details = String(decoding: payload, as: UTF8.self)
            DispatchQueue.main.async {
                SuperLog.info("Dictate microphone helper configuration recovered; \(details)")
            }
        case 0x53: // S: stopped
            resumePendingStops()
        default:
            break
        }
    }

    private func takePendingStart() -> CheckedContinuation<Started, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let continuation = pendingStart
        pendingStart = nil
        pendingStartID = nil
        return continuation
    }

    private func failPendingStart(_ failure: Failure, restart: Bool, id: UUID? = nil) {
        finishPendingStart(throwing: failure, restart: restart, id: id)
    }

    private func cancelPendingStart(id: UUID) {
        finishPendingStart(throwing: CancellationError(), restart: true, id: id)
    }

    private func finishPendingStart(throwing error: Error, restart: Bool, id: UUID?) {
        lock.lock()
        guard let continuation = pendingStart, id == nil || pendingStartID == id else {
            lock.unlock()
            return
        }
        pendingStart = nil
        pendingStartID = nil
        let child = restart ? process : nil
        if restart {
            process = nil
            commands = nil
            current?.close()
            current = nil
        }
        lock.unlock()
        child?.terminate()
        continuation.resume(throwing: error)
    }

    private func resumePendingStops() {
        lock.lock()
        let stops = pendingStops
        pendingStops.removeAll()
        lock.unlock()
        stops.forEach { $0.resume() }
    }

    private func read(_ count: Int, from reader: FileHandle) -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = try? reader.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }
}
