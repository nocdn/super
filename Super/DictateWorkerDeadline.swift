import Foundation
import Darwin
import os

/// A local model worker that did not answer within its time limit.
nonisolated struct DictateWorkerStalled: LocalizedError, Equatable {
    let worker: String
    let limit: Duration

    var errorDescription: String? { "\(worker) stopped responding. Try again." }
}

/// Bounds how long a caller waits on a local model worker (a serial queue,
/// an actor, or a child process). A worker that hangs (a wedged queue, a GPU
/// call that never returns, an exit Foundation never reports) must fail the
/// dictation, not leave it, every later dictation, and app termination
/// waiting forever.
nonisolated enum DictateWorkerDeadline {
    /// Runs `operation`, but throws `DictateWorkerStalled` once `limit`
    /// passes without an answer. A stuck operation cannot be force-stopped
    /// from here, so `onStall` is where its owner frees it (kills the worker
    /// process) or abandons the worker for a fresh one; either way the caller
    /// stops waiting. Cancelling the caller cancels the operation as before.
    static func run<Value: Sendable>(
        _ worker: String,
        limit: Duration,
        onStall: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let task = Task { try await operation() }
        let waiter = OSAllocatedUnfairLock<CheckedContinuation<Value, Error>?>(initialState: nil)
        @Sendable func take() -> CheckedContinuation<Value, Error>? {
            waiter.withLock { state in
                let continuation = state
                state = nil
                return continuation
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.withLock { $0 = continuation }
                let alarm = DispatchWorkItem {
                    guard let continuation = take() else { return }
                    onStall()
                    continuation.resume(throwing: DictateWorkerStalled(worker: worker, limit: limit))
                }
                DispatchQueue.global(qos: .userInitiated)
                    .asyncAfter(deadline: .now() + dispatchInterval(limit), execute: alarm)
                Task {
                    let result = await task.result
                    alarm.cancel()
                    take()?.resume(with: result)
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// A limit for transcribing `wavByteCount` bytes of audio: a fixed
    /// allowance for loading plus a generous per-second budget. Assumes
    /// 16-bit 16 kHz mono, so richer formats only get more time.
    static func transcriptionLimit(wavByteCount: Int, base: Duration = .seconds(30), perAudioSecond: Duration = .milliseconds(200)) -> Duration {
        let audioSeconds = Double(max(wavByteCount, 0)) / 32_000
        return base + perAudioSecond * audioSeconds
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let milliseconds = duration / .milliseconds(1)
        return .milliseconds(Int(min(max(milliseconds, 0), Double(Int32.max))))
    }
}

/// Remembers that a worker stalled until its stuck call returns, so later
/// calls fail at once instead of queueing behind it, for a worker that cannot
/// be replaced or killed (an in-process actor).
nonisolated final class DictateWorkerStallGate: Sendable {
    private let worker: String
    private let stuck = OSAllocatedUnfairLock(initialState: false)

    init(worker: String) {
        self.worker = worker
    }

    var isStuck: Bool { stuck.withLock { $0 } }

    func run<Value: Sendable>(
        limit: Duration,
        onStall: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard !isStuck else { throw DictateWorkerStalled(worker: worker, limit: .zero) }
        return try await DictateWorkerDeadline.run(worker, limit: limit, onStall: { [stuck] in
            stuck.withLock { $0 = true }
            onStall()
        }) { [stuck] in
            // Runs when the call really returns, however late.
            defer { stuck.withLock { $0 = false } }
            return try await operation()
        }
    }
}

extension Process {
    /// A bounded `waitUntilExit()`. That call once never returned for a
    /// worker that had already exited and been reaped, wedging its queue and
    /// app termination. Foundation's view can lag or miss the exit, so the
    /// kernel decides too: ESRCH means the pid is gone. Returns whether the
    /// exit was confirmed; read `terminationStatus` only when `isRunning` is
    /// false, because it raises otherwise.
    nonisolated func waitForExit(timeout: Duration) -> Bool {
        let pid = processIdentifier
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var goneSince: ContinuousClock.Instant?
        while isRunning {
            let now = clock.now
            if goneSince == nil, pid > 0, kill(pid, 0) != 0, errno == ESRCH {
                goneSince = now
            }
            // Foundation reaps the child before it records the exit, so give
            // it a moment to catch up and report the status.
            if let goneSince, goneSince.duration(to: now) > .milliseconds(250) { return true }
            guard now < deadline else { return goneSince != nil }
            usleep(10_000)
        }
        return true
    }

    /// The exit status once Foundation has recorded it, else nil.
    nonisolated var exitStatusIfKnown: Int32? {
        isRunning ? nil : terminationStatus
    }
}
