import Foundation

@MainActor
final class QuickChatPerformanceMonitor {
    var visibleRowIDs: Set<UUID> = []
    private struct TranscriptSummary {
        let messages: Int
        let assistantMessages: Int
        let characters: Int
        let attachments: Int

        init(messages: [ChatMessage]) {
            self.messages = messages.count
            assistantMessages = messages.lazy.filter { $0.role == .assistant }.count
            characters = messages.reduce(0) { $0 + $1.content.count }
            attachments = messages.reduce(0) { $0 + $1.attachments.count }
        }

        var logFields: String {
            "messages=\(messages) assistantMessages=\(assistantMessages) chars=\(characters) attachments=\(attachments)"
        }
    }

    private struct ScrollSession {
        let startedAtNanoseconds: UInt64
        let startOffset: Int
        let startStreamUpdates: Int
        let startContentHeight: Int
        var lastContentHeight: Int
        var minimumContentHeight: Int
        var maximumContentHeight: Int
        var contentHeightChanges = 0
        var heartbeatSamples = 0
        var maximumStallMilliseconds = 0
        var stallsOver16Milliseconds = 0
        var stallsOver33Milliseconds = 0
        var stallsOver50Milliseconds = 0
        var stallsOver100Milliseconds = 0
    }

    private struct LoadSession {
        let generation: Int
        let startedAtNanoseconds: UInt64
        let summary: TranscriptSummary
        var appearedRowIDs: Set<UUID> = []
        var contentHeight = 0
        var viewportHeight = 0
        var reportedFirstLayout = false
    }

    private static let heartbeatIntervalNanoseconds: UInt64 = 50_000_000

    private var scrollSession: ScrollSession?
    private var loadSession: LoadSession?
    private var heartbeatTask: Task<Void, Never>?
    private var loadSettleTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var loadSettleRevision = 0

    func beginTranscriptLoad(messages: [ChatMessage]) {
        loadSettleTask?.cancel()
        loadGeneration &+= 1
        loadSettleRevision &+= 1
        let summary = TranscriptSummary(messages: messages)
        loadSession = LoadSession(
            generation: loadGeneration,
            startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds,
            summary: summary
        )
        HotkeyLogger.log("perf.ui.transcript.load.begin \(summary.logFields)")
    }

    func noteTranscriptRowAppeared(_ id: UUID) {
        guard loadSession != nil else { return }
        loadSession?.appearedRowIDs.insert(id)
    }

    func noteTranscriptLayout(contentHeight: Int, viewportHeight: Int) {
        if var scrollSession {
            if contentHeight != scrollSession.lastContentHeight {
                scrollSession.contentHeightChanges += 1
                scrollSession.lastContentHeight = contentHeight
            }
            scrollSession.minimumContentHeight = min(
                scrollSession.minimumContentHeight,
                contentHeight
            )
            scrollSession.maximumContentHeight = max(
                scrollSession.maximumContentHeight,
                contentHeight
            )
            self.scrollSession = scrollSession
        }

        guard var session = loadSession else { return }
        session.contentHeight = contentHeight
        session.viewportHeight = viewportHeight
        if !session.reportedFirstLayout, contentHeight > 0, viewportHeight > 0 {
            session.reportedFirstLayout = true
            HotkeyLogger.log(
                "perf.ui.transcript.load.first_layout \(session.summary.logFields) ms=\(Self.milliseconds(since: session.startedAtNanoseconds))"
            )
        }
        loadSession = session

        loadSettleTask?.cancel()
        loadSettleRevision &+= 1
        let generation = session.generation
        let revision = loadSettleRevision
        loadSettleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            self?.finishTranscriptLoad(
                generation: generation,
                revision: revision
            )
        }
    }

    func beginScroll(
        contentOffset: Int,
        contentHeight: Int,
        streamUpdates: Int
    ) {
        guard scrollSession == nil else { return }
        scrollSession = ScrollSession(
            startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds,
            startOffset: contentOffset,
            startStreamUpdates: streamUpdates,
            startContentHeight: contentHeight,
            lastContentHeight: contentHeight,
            minimumContentHeight: contentHeight,
            maximumContentHeight: contentHeight
        )
        startHeartbeat()
    }

    func endScroll(
        messages: [ChatMessage],
        contentOffset: Int,
        contentHeight: Int,
        viewportHeight: Int,
        streamUpdates: Int,
        isGenerating: Bool
    ) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard var session = scrollSession else { return }
        if contentHeight != session.lastContentHeight {
            session.contentHeightChanges += 1
        }
        session.minimumContentHeight = min(session.minimumContentHeight, contentHeight)
        session.maximumContentHeight = max(session.maximumContentHeight, contentHeight)
        scrollSession = nil
        let summary = TranscriptSummary(messages: messages)

        HotkeyLogger.log(
            "perf.ui.scroll.done \(summary.logFields) durationMs=\(Self.milliseconds(since: session.startedAtNanoseconds)) startOffset=\(session.startOffset) endOffset=\(contentOffset) startContentHeight=\(session.startContentHeight) endContentHeight=\(contentHeight) minContentHeight=\(session.minimumContentHeight) maxContentHeight=\(session.maximumContentHeight) contentHeightChanges=\(session.contentHeightChanges) viewportHeight=\(viewportHeight) generating=\(isGenerating) streamUpdates=\(max(0, streamUpdates - session.startStreamUpdates)) heartbeatSamples=\(session.heartbeatSamples) maxStallMs=\(session.maximumStallMilliseconds) stallsOver16Ms=\(session.stallsOver16Milliseconds) stallsOver33Ms=\(session.stallsOver33Milliseconds) stallsOver50Ms=\(session.stallsOver50Milliseconds) stallsOver100Ms=\(session.stallsOver100Milliseconds)"
        )
    }

    func cancel() {
        cancelScroll()
        loadSettleTask?.cancel()
        loadSettleTask = nil
        loadSettleRevision &+= 1
        loadSession = nil
    }

    func cancelScroll() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        scrollSession = nil
    }

    private func finishTranscriptLoad(generation: Int, revision: Int) {
        guard let session = loadSession,
              session.generation == generation,
              loadSettleRevision == revision else {
            return
        }
        loadSession = nil
        loadSettleTask = nil
        HotkeyLogger.log(
            "perf.ui.transcript.load.done \(session.summary.logFields) ms=\(Self.milliseconds(since: session.startedAtNanoseconds)) appearedRows=\(session.appearedRowIDs.count) contentHeight=\(session.contentHeight) viewportHeight=\(session.viewportHeight)"
        )
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let before = DispatchTime.now().uptimeNanoseconds
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let elapsed = DispatchTime.now().uptimeNanoseconds - before
                let lateness = elapsed > Self.heartbeatIntervalNanoseconds
                    ? elapsed - Self.heartbeatIntervalNanoseconds
                    : 0
                guard let self else { return }
                self.recordHeartbeat(latenessNanoseconds: lateness)
            }
        }
    }

    private func recordHeartbeat(latenessNanoseconds: UInt64) {
        guard var session = scrollSession else { return }
        let milliseconds = Int(latenessNanoseconds / 1_000_000)
        session.heartbeatSamples += 1
        session.maximumStallMilliseconds = max(
            session.maximumStallMilliseconds,
            milliseconds
        )
        if milliseconds >= 16 {
            session.stallsOver16Milliseconds += 1
        }
        if milliseconds >= 33 {
            session.stallsOver33Milliseconds += 1
        }
        if milliseconds >= 50 {
            session.stallsOver50Milliseconds += 1
        }
        if milliseconds >= 100 {
            session.stallsOver100Milliseconds += 1
        }
        scrollSession = session
    }

    private static func milliseconds(since startedAtNanoseconds: UInt64) -> Int {
        let elapsed = DispatchTime.now().uptimeNanoseconds - startedAtNanoseconds
        return Int(elapsed / 1_000_000)
    }
}
