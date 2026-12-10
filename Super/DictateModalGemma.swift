import AppKit
import Foundation
import os

/// Experimental cleanup with Gemma 4 26B-A4B on a scale-to-zero Modal GPU
/// (server in Experiments/ModalGemmaCleanup). A hold that lasts
/// `wakeDelay` opens the socket, which restores the worker's GPU snapshot
/// while the user speaks; shorter dictations never wake (or pay for) a GPU. Once the
/// worker has the prompt context (app, window, dictionary, screen, recent,
/// field) cached, the pill gives a small bump: from then on the release
/// goes to the GPU. Partial transcripts are sent as local blocks finish so the worker
/// prefills them too. A release before the sound pastes the raw transcript
/// and drops the socket so the worker scales straight back down.
nonisolated final class DictateModalGemmaSession: @unchecked Sendable {
    static let endpoint = URL(string: "wss://kayetic--super-gemma-cleanup-gemmacleanup-web.us-east.modal.run/cleanup")!
    /// Past this after release the raw transcript is pasted instead.
    static let resultTimeout: Duration = .seconds(6)
    /// A cold restore takes 6 s or more, so a hold shorter than this could
    /// never use the GPU but would still pay for the restore.
    static let wakeDelay: Duration = .seconds(3)
    /// Lets the worker close a socket whose close never reached it.
    static let heartbeatInterval: Duration = .seconds(10)
    /// Posted on the main queue once the worker has the context cached.
    static let primedNotification = Notification.Name("DictateModalGemmaSession.primed")

    struct Result: Sendable {
        let text: String
        let serverMilliseconds: Int?
        let promptTokens: Int?
        let cachedTokens: Int?
        let completionTokens: Int?
    }

    enum Phase: String, Sendable {
        case connecting, connected, primed, closed
    }

    private struct State {
        var phase: Phase = .connecting
        var pending: [String: CheckedContinuation<Result?, Never>] = [:]
        var lastPartial = ""
    }

    private struct Slot {
        var session: DictateModalGemmaSession?
        /// Set while a hold waits out `wakeDelay`; cleared to call it off.
        var pendingStart: UUID?
    }

    private static let slot = OSAllocatedUnfairLock(initialState: Slot())

    /// This hold's session, if the Modal cleanup is in use and has woken.
    static var current: DictateModalGemmaSession? { slot.withLock { $0.session } }

    /// Opens a session once the hold has lasted `wakeDelay`, closing any
    /// previous one now. `endCurrent` before then calls it off.
    static func scheduleStart(context: Task<DictateSuperCleanupModel.PromptContext, Never>, token: DictateModalProxyToken) {
        let keyDownAt = CACurrentMediaTime()
        let wakeID = UUID()
        let previous = slot.withLock { slot in
            defer { slot = Slot(session: nil, pendingStart: wakeID) }
            return slot.session
        }
        previous?.close(reason: "replaced")
        Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: wakeDelay)
            let session = DictateModalGemmaSession(keyDownAt: keyDownAt, token: token)
            let started = slot.withLock { slot -> Bool in
                guard slot.pendingStart == wakeID else { return false }
                slot = Slot(session: session, pendingStart: nil)
                return true
            }
            if started { session.connect(context: context) }
        }
    }

    /// Calls off a pending wake and closes this hold's session so the
    /// worker can scale down.
    static func endCurrent(reason: String) {
        let session = slot.withLock { slot in
            defer { slot = Slot() }
            return slot.session
        }
        session?.close(reason: reason)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let urlSession: URLSession
    private let task: URLSessionWebSocketTask
    private let startedAt: CFTimeInterval

    private init(keyDownAt: CFTimeInterval, token: DictateModalProxyToken) {
        startedAt = keyDownAt
        let configuration = DictateURLSessionFactory.makeConfiguration()
        // The handshake waits for the GPU to restore; the release decides
        // whether that is still worth it, not this timeout.
        configuration.timeoutIntervalForRequest = 180
        urlSession = URLSession(configuration: configuration)
        var request = URLRequest(url: Self.endpoint)
        request.setValue(token.id, forHTTPHeaderField: "Modal-Key")
        request.setValue(token.secret, forHTTPHeaderField: "Modal-Secret")
        task = urlSession.webSocketTask(with: request)
    }

    var phase: Phase { state.withLock { $0.phase } }

    private var elapsedMilliseconds: Int { Int((CACurrentMediaTime() - startedAt) * 1000) }

    private func connect(context: Task<DictateSuperCleanupModel.PromptContext, Never>) {
        task.resume()
        receive()
        Task.detached(priority: .userInitiated) { [weak self] in
            let context = await context.value
            guard let self else { return }
            await self.waitUntilConnected()
            guard self.phase == .connected else { return }
            self.startHeartbeat()
            self.send([
                "type": "context",
                "app": context.app ?? "",
                "window": context.windowTitle ?? "",
                "dictionary": context.dictionary,
                "screen": context.screen ?? "",
                "recent": context.recent,
                "field": context.field ?? "",
            ])
        }
    }

    private func startHeartbeat() {
        Task.detached(priority: .utility) { [weak self] in
            while true {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard let self, self.phase != .closed else { return }
                self.send(["type": "ping"])
            }
        }
    }

    private func waitUntilConnected() async {
        while phase == .connecting {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func receive() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(.string(text)):
                self.handle(text)
                self.receive()
            case .success:
                self.receive()
            case let .failure(error):
                if self.phase != .closed {
                    DictateLog.warning("Dictate Modal Gemma socket failed; afterMilliseconds=\(self.elapsedMilliseconds); error=\(error.localizedDescription)")
                }
                self.close(reason: nil)
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = message["type"] as? String else { return }
        switch type {
        case "ready":
            state.withLock { if $0.phase == .connecting { $0.phase = .connected } }
            DictateLog.info("Dictate Modal Gemma worker ready; millisecondsSinceKeyDown=\(elapsedMilliseconds); device=\(message["device"] as? String ?? "")")
        case "context_ok":
            let primed = state.withLock { state -> Bool in
                guard state.phase == .connected else { return false }
                state.phase = .primed
                return true
            }
            guard primed else { return }
            DictateLog.info("Dictate Modal Gemma context cached; millisecondsSinceKeyDown=\(elapsedMilliseconds); prefixTokens=\(message["prefix_tokens"] ?? ""); prefillMilliseconds=\(message["prefill_ms"] ?? "")")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.primedNotification, object: nil)
            }
        case "result":
            guard let id = message["id"] as? String else { return }
            let result = Result(
                text: DictateCloudCleanup.cleaned(message["text"] as? String ?? ""),
                serverMilliseconds: message["server_ms"] as? Int,
                promptTokens: message["prompt_tokens"] as? Int,
                cachedTokens: message["cached_tokens"] as? Int,
                completionTokens: message["completion_tokens"] as? Int
            )
            let continuation = state.withLock { $0.pending.removeValue(forKey: id) }
            continuation?.resume(returning: result)
        case "error":
            DictateLog.warning("Dictate Modal Gemma worker error; message=\(message["message"] as? String ?? "")")
            if let id = message["id"] as? String {
                let continuation = state.withLock { $0.pending.removeValue(forKey: id) }
                continuation?.resume(returning: nil)
            }
        default:
            break
        }
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    /// The transcript so far, while the user speaks; prefilled on the GPU.
    func sendPartial(_ transcript: String) {
        let shouldSend = state.withLock { state -> Bool in
            guard state.phase == .primed, transcript != state.lastPartial else { return false }
            state.lastPartial = transcript
            return true
        }
        guard shouldSend else { return }
        send(["type": "partial", "transcript": transcript])
    }

    /// The rewrite, or nil to paste the raw transcript. A worker that was
    /// not ready by now is dropped so it stops costing money.
    func clean(_ transcript: String) async -> Result? {
        guard phase == .primed else {
            DictateLog.info("Dictate Modal Gemma skipped; worker not ready at release; phase=\(phase.rawValue); millisecondsSinceKeyDown=\(elapsedMilliseconds)")
            close(reason: "not ready at release")
            return nil
        }
        let id = UUID().uuidString
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.resultTimeout)
            guard !Task.isCancelled, let self else { return }
            let continuation = self.state.withLock { $0.pending.removeValue(forKey: id) }
            if continuation != nil {
                DictateLog.warning("Dictate Modal Gemma timed out; using raw text")
            }
            continuation?.resume(returning: nil)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            let open = state.withLock { state -> Bool in
                guard state.phase == .primed else { return false }
                state.pending[id] = continuation
                return true
            }
            guard open else {
                continuation.resume(returning: nil)
                return
            }
            send(["type": "final", "id": id, "transcript": transcript])
        }
    }

    private func close(reason: String?) {
        let closing = state.withLock { state -> (pending: [CheckedContinuation<Result?, Never>], open: Bool)? in
            guard state.phase != .closed else { return nil }
            let open = state.phase != .connecting
            state.phase = .closed
            defer { state.pending = [:] }
            return (Array(state.pending.values), open)
        }
        guard let closing else { return }
        closing.pending.forEach { $0.resume(returning: nil) }
        // "bye" lets the worker end the socket even if the close frame is
        // lost on the way; then a normal close, sent before the session goes.
        let task = task, urlSession = urlSession
        Task.detached {
            if closing.open {
                try? await task.send(.string(#"{"type":"bye"}"#))
            }
            task.cancel(with: .normalClosure, reason: nil)
            urlSession.finishTasksAndInvalidate()
        }
        if let reason {
            DictateLog.info("Dictate Modal Gemma socket closed; reason=\(reason); millisecondsSinceKeyDown=\(elapsedMilliseconds)")
        }
    }
}
