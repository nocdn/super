import Foundation
import os

// Stubs for what DictateCohereProcess.swift uses from the app.
enum SuperLog {
    static let lines = OSAllocatedUnfairLock(initialState: [String]())
    @MainActor static func info(_ message: String) { lines.withLock { $0.append(message) } }
    @MainActor static func warning(_ message: String) { lines.withLock { $0.append(message) } }
}

nonisolated enum DictateCohereModel: String, Sendable {
    case nano = "cohere-transcribe-2.0-nano"
    case full = "cohere-transcribe-2.0"
}

nonisolated enum DictateCohereFiles {
    static let assets: URL? = nil
    static func directory(_ model: DictateCohereModel) -> URL { FileManager.default.temporaryDirectory }
}

nonisolated enum DictateGraniteStream {
    static func floatPCM(fromWAV data: Data) throws -> Data { data }
}

@main
private enum DictateWorkerDeadlineTests {
    static func main() async throws {
        try await answerWithinLimitPassesThrough()
        try await stalledOperationFailsAtTheLimit()
        try await errorsPassThrough()
        try await cancellationReachesTheOperation()
        try await stallGateFailsFastUntilTheStuckCallReturns()
        try processWaitIsBounded()
        try await stalledCohereWorkerIsKilledAndNeverBlocksStop()
        try await cohereStopReturnsForAWorkerThatAlreadyExited()
        print("Dictate worker deadline tests passed")
    }

    private static func answerWithinLimitPassesThrough() async throws {
        let value = try await DictateWorkerDeadline.run("test", limit: .seconds(5)) { 42 }
        precondition(value == 42)
    }

    private static func stalledOperationFailsAtTheLimit() async throws {
        let stalls = OSAllocatedUnfairLock(initialState: 0)
        let started = ContinuousClock.now
        do {
            // A call that never answers, as a wedged serial queue would.
            _ = try await DictateWorkerDeadline.run("Stuck", limit: .milliseconds(200), onStall: {
                stalls.withLock { $0 += 1 }
            }) { () async throws -> Int in
                try? await Task.sleep(for: .seconds(600))
                return 0
            }
            preconditionFailure("a stalled call must throw")
        } catch let error as DictateWorkerStalled {
            precondition(error.worker == "Stuck")
            precondition(error.errorDescription == "Stuck stopped responding. Try again.")
        }
        let elapsed = started.duration(to: .now)
        precondition(elapsed < .seconds(2), "the caller must stop waiting at the limit, waited \(elapsed)")
        precondition(stalls.withLock { $0 } == 1, "onStall must run exactly once")
    }

    private static func errorsPassThrough() async throws {
        struct Failure: Error {}
        do {
            _ = try await DictateWorkerDeadline.run("test", limit: .seconds(5)) { () throws -> Int in throw Failure() }
            preconditionFailure("the operation's error must reach the caller")
        } catch is Failure {}
    }

    private static func cancellationReachesTheOperation() async throws {
        let task = Task {
            try await DictateWorkerDeadline.run("test", limit: .seconds(30)) {
                try await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let started = ContinuousClock.now
        do {
            _ = try await task.value
            preconditionFailure("a cancelled call must throw")
        } catch is CancellationError {}
        precondition(started.duration(to: .now) < .seconds(2))
    }

    private static func stallGateFailsFastUntilTheStuckCallReturns() async throws {
        let gate = DictateWorkerStallGate(worker: "Cleanup")
        let release = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        do {
            _ = try await gate.run(limit: .milliseconds(100)) { () async throws -> Int in
                await withCheckedContinuation { continuation in release.withLock { $0 = continuation } }
                return 0
            }
            preconditionFailure("the stuck call must stall")
        } catch is DictateWorkerStalled {}
        precondition(gate.isStuck)

        let started = ContinuousClock.now
        do {
            _ = try await gate.run(limit: .seconds(30)) { 1 }
            preconditionFailure("a call behind a stuck one must fail at once")
        } catch is DictateWorkerStalled {}
        precondition(started.duration(to: .now) < .milliseconds(500))

        // The stuck call returns at last: the gate opens again.
        release.withLock { $0 }?.resume()
        for _ in 0..<200 where gate.isStuck { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!gate.isStuck)
        let reopened = try await gate.run(limit: .seconds(5)) { 7 }
        precondition(reopened == 7)
    }

    private static func processWaitIsBounded() throws {
        let quick = try launch("/bin/sleep", ["0.05"])
        precondition(quick.waitForExit(timeout: .seconds(5)))
        precondition(quick.exitStatusIfKnown == 0)

        let slow = try launch("/bin/sleep", ["30"])
        let started = ContinuousClock.now
        precondition(!slow.waitForExit(timeout: .milliseconds(200)), "a running process must time out")
        precondition(started.duration(to: .now) < .seconds(2))
        precondition(slow.exitStatusIfKnown == nil)
        slow.terminate()
        precondition(slow.waitForExit(timeout: .seconds(5)))
    }

    /// A worker that reports ready, then never answers a request.
    private static func stalledCohereWorkerIsKilledAndNeverBlocksStop() async throws {
        let (worker, pidFile) = try fakeWorker("""
        echo $$ > "$PIDFILE"
        printf '{"event":"ready"}\\n'
        exec sleep 600
        """)
        let process = DictateCohereProcess(
            executable: worker,
            kernels: worker,
            directory: { _ in FileManager.default.temporaryDirectory },
            limits: .init(load: .seconds(10), transcription: .milliseconds(500), warm: .seconds(5), short: .seconds(5))
        )
        try await process.prepare(.full)
        let ready = await process.isReady(.full)
        precondition(ready)
        let pid = try readPID(pidFile)

        let started = ContinuousClock.now
        do {
            _ = try await process.transcribe(.full, pcm: Data(count: 1_600 * 4), recordingID: nil, phase: "test")
            preconditionFailure("a worker that never answers must stall")
        } catch is DictateWorkerStalled {}
        precondition(started.duration(to: .now) < .seconds(3))
        // The stall kills the worker, which unblocks the queue.
        try await waitUntil { kill(pid, 0) != 0 }

        let stopStarted = ContinuousClock.now
        await process.stop(reason: "test")
        precondition(stopStarted.duration(to: .now) < .seconds(5))
        let stillReady = await process.isReady(.full)
        precondition(!stillReady)

        process.abandon()
        do {
            try await process.prepare(.full)
            preconditionFailure("an abandoned worker must refuse work")
        } catch DictateCohereError.worker {}
    }

    /// The worker exits on its own before stop() closes it.
    private static func cohereStopReturnsForAWorkerThatAlreadyExited() async throws {
        let (worker, pidFile) = try fakeWorker("""
        echo $$ > "$PIDFILE"
        printf '{"event":"ready"}\\n'
        exit 0
        """)
        let process = DictateCohereProcess(
            executable: worker, kernels: worker, directory: { _ in FileManager.default.temporaryDirectory }
        )
        try await process.prepare(.full)
        let pid = try readPID(pidFile)
        try await waitUntil { kill(pid, 0) != 0 }
        let started = ContinuousClock.now
        await process.stop(reason: "test")
        precondition(started.duration(to: .now) < .seconds(5))
    }

    private static func launch(_ path: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        return process
    }

    private static func fakeWorker(_ body: String) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("super-worker-deadline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pidFile = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("worker")
        try "#!/bin/bash\nPIDFILE=\"\(pidFile.path)\"\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, pidFile)
    }

    private static func readPID(_ file: URL) throws -> pid_t {
        for _ in 0..<200 {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            usleep(10_000)
        }
        preconditionFailure("the fake worker never wrote its pid")
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("condition not met in time")
    }
}
