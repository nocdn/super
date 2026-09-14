//
//  ChatSession.swift
//  testing-chat
//
//  Conversation state + provider streaming for the floating chat panel.
//

import AppKit
import Foundation
import Observation
import SwiftUI

enum ChatRole: String, Codable, Sendable {
    case user
    case assistant
    case system
}

/// A single streamed text fragment used for quick fade-in.
struct ChatToken: Identifiable, Codable, Sendable {
    let id: UUID
    let text: String
    var opacity: Double

    init(id: UUID = UUID(), text: String, opacity: Double = 0) {
        self.id = id
        self.text = text
        self.opacity = opacity
    }
}

struct ChatMessage: Identifiable, Codable, Sendable {
    let id: UUID
    let role: ChatRole
    /// Stable display time for the message action row.
    var timestamp: Date
    /// Full plain text (updated live while streaming).
    var content: String
    /// Local files included with a user turn.
    var attachments: [ChatAttachment]
    /// Per-token pieces for fade-in while this message is streaming.
    var tokens: [ChatToken]
    /// Public tool activity (search queries and pages read), kept with the reply.
    var agentActivities: [QuickChatClient.AgentActivity]
    /// Deduplicated public web sources consulted for this assistant turn.
    var sources: [QuickChatWebSource]
    /// Visible activity timer, ending when final-answer text starts.
    var agentWorkStartedAt: Date?
    var agentWorkEndedAt: Date?
    /// Provider-reported final-answer tokens and measured generation duration.
    var responseMetrics: QuickChatResponseMetrics?
    /// Transient startup phase for the local OpenCode server/session.
    var isPreparingOpenCode: Bool?
    var isStreaming: Bool
    var isError: Bool

    init(
        id: UUID = UUID(),
        role: ChatRole,
        timestamp: Date = Date(),
        content: String = "",
        attachments: [ChatAttachment] = [],
        tokens: [ChatToken] = [],
        agentActivities: [QuickChatClient.AgentActivity] = [],
        sources: [QuickChatWebSource] = [],
        agentWorkStartedAt: Date? = nil,
        agentWorkEndedAt: Date? = nil,
        responseMetrics: QuickChatResponseMetrics? = nil,
        isPreparingOpenCode: Bool? = nil,
        isStreaming: Bool = false,
        isError: Bool = false
    ) {
        self.id = id
        self.role = role
        self.timestamp = timestamp
        self.content = content
        self.attachments = attachments
        self.tokens = tokens
        self.agentActivities = agentActivities
        self.sources = sources
        self.agentWorkStartedAt = agentWorkStartedAt
        self.agentWorkEndedAt = agentWorkEndedAt
        self.responseMetrics = responseMetrics
        self.isPreparingOpenCode = isPreparingOpenCode
        self.isStreaming = isStreaming
        self.isError = isError
    }
}

@MainActor
@Observable
final class QuickChatStreamingAssistant {
    let id: UUID
    private(set) var displayedMessage: ChatMessage
    @ObservationIgnored private var buffer: QuickChatStreamPublicationBuffer<ChatMessage>

    init(message: ChatMessage) {
        id = message.id
        displayedMessage = message
        buffer = QuickChatStreamPublicationBuffer(message)
    }

    var materializedMessage: ChatMessage {
        buffer.value
    }

    @discardableResult
    func update<Result>(
        _ body: (inout ChatMessage) -> Result
    ) -> Result {
        buffer.update(body)
    }

    @discardableResult
    func publishPending() -> Bool {
        guard let message = buffer.flush() else { return false }
        displayedMessage = message
        return true
    }
}

@MainActor
@Observable
final class ChatSession {
    /// Keep the original conservative aggregate image budget used by testing-chat.
    private nonisolated static let maximumImagePayloadCharacters = 9_000_000

    private(set) var messages: [ChatMessage] = []
    private(set) var restoredMessageIDs: Set<UUID> = []
    private(set) var isGenerating = false
    private(set) var conversationID = UUID()
    /// Per-chat override initialized from the selected provider's saved default.
    private(set) var reasoningEffort: QuickChatReasoningEffort
    private var searchActivation = QuickChatSearchActivationState()

    var isSearchEnabled: Bool {
        searchActivation.isEnabled
    }

    /// Bumped when the transcript should scroll to the latest message.
    private(set) var scrollTick: Int = 0
    /// Cumulative streamed transcript publications, sampled by scroll diagnostics.
    @ObservationIgnored private(set) var streamedTranscriptUpdateCount: Int = 0
    /// Ephemeral high-frequency state observed only by the active assistant row.
    private(set) var streamingAssistant: QuickChatStreamingAssistant?

    private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var streamPublicationTask: Task<Void, Never>?
    @ObservationIgnored private var streamPublicationSchedule =
        QuickChatStreamPublicationSchedule()
    /// The assistant message currently receiving stream tokens (if any).
    private var activeAssistantID: UUID?
    private var hasReasoningEffortOverride = false
    private var capturedPromptContext = QuickChatCapturedPromptContext.empty
    private var chatStartedAt: Date?
    @ObservationIgnored private var streamMutationCount = 0
    @ObservationIgnored private var streamMutationTotalNanoseconds: UInt64 = 0
    @ObservationIgnored private var streamMutationMaximumNanoseconds: UInt64 = 0
    @ObservationIgnored private var streamMutationShortestGapNanoseconds: UInt64?
    @ObservationIgnored private var previousStreamMutationStartedAt: UInt64?

    // Coalesce live Markdown parsing/layout; completion and stop still flush immediately.
    private static let streamPublicationInterval = Duration.milliseconds(50)

    init() {
        reasoningEffort = QuickChatPreferences.shared.currentDefaultReasoningEffort
    }

    func updateCapturedPromptContext(_ context: QuickChatCapturedPromptContext) {
        capturedPromptContext = context
    }

    func setReasoningEffort(_ effort: QuickChatReasoningEffort) {
        guard QuickChatPreferences.shared.currentSupportedReasoningEfforts.contains(effort) else {
            return
        }
        hasReasoningEffortOverride = true
        updateReasoningEffort(effort)
    }

    func resetReasoningEffort(_ effort: QuickChatReasoningEffort) {
        guard QuickChatPreferences.shared.currentSupportedReasoningEfforts.contains(effort) else {
            return
        }
        hasReasoningEffortOverride = false
        updateReasoningEffort(effort)
    }

    func reconcileReasoningEffort(default effort: QuickChatReasoningEffort) {
        let supported = QuickChatPreferences.shared.currentSupportedReasoningEfforts
        if hasReasoningEffortOverride, supported.contains(reasoningEffort) {
            return
        }
        guard supported.contains(effort) else { return }
        hasReasoningEffortOverride = false
        updateReasoningEffort(effort)
    }

    private func updateReasoningEffort(_ effort: QuickChatReasoningEffort) {
        guard reasoningEffort != effort else { return }
        reasoningEffort = effort
        HotkeyLogger.log("reasoning effort → \(effort.rawValue)")
    }

    /// Clears the transcript and cancels any in-flight generation (⌘N).
    func startNewChat() {
        cancelStreamTask()
        discardStreamingAssistant()
        activeAssistantID = nil
        conversationID = UUID()
        messages.removeAll()
        restoredMessageIDs.removeAll()
        isGenerating = false
        hasReasoningEffortOverride = false
        reasoningEffort = QuickChatPreferences.shared.currentDefaultReasoningEffort
        searchActivation.reset()
        chatStartedAt = nil
        bumpScroll()
        HotkeyLogger.log("startNewChat() — transcript cleared")
    }

    func loadConversation(
        id: UUID,
        messages: [ChatMessage],
        isSearchEnabled: Bool
    ) {
        cancelStreamTask()
        discardStreamingAssistant()
        activeAssistantID = nil
        conversationID = id
        searchActivation = QuickChatSearchActivationState(
            isEnabled: isSearchEnabled
        )
        chatStartedAt = messages.first?.timestamp
        restoredMessageIDs = Set(messages.map(\.id))
        self.messages = messages.map { message in
            var restored = message
            restored.tokens = []
            restored.isPreparingOpenCode = false
            restored.isStreaming = false
            return restored
        }
        isGenerating = false
        bumpScroll()
        HotkeyLogger.log(
            "loaded conversation id=\(id) messages=\(messages.count)"
        )
    }

    func requestScrollToBottom() {
        bumpScroll()
    }

    func historySnapshot() -> [ChatMessage] {
        let liveMessage = streamingAssistant?.materializedMessage
        return messages.compactMap { storedMessage in
            var message = storedMessage
            if let liveMessage, liveMessage.id == storedMessage.id {
                message = liveMessage
            }
            if message.role == .assistant,
               message.isStreaming,
               message.content.isEmpty {
                return nil
            }
            var snapshot = message
            snapshot.tokens = []
            snapshot.isPreparingOpenCode = false
            snapshot.isStreaming = false
            return snapshot
        }
    }

    func sendUserMessage(
        _ raw: String,
        attachments: [ChatAttachment] = [],
        intent: QuickChatSubmitIntent = .standard
    ) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        guard !isGenerating else {
            HotkeyLogger.log("sendUserMessage ignored — still generating (queue at UI layer)")
            return
        }

        let conversionsRemaining = attachments.filter(\.requiresJPEGConversion).count
        HotkeyLogger.log(
            "chat.sendUserMessage textChars=\(text.count) attachments=\(attachments.count) stillNeedsJPEG=\(conversionsRemaining) conversation=\(conversationID.uuidString.prefix(8))"
        )
        for attachment in attachments {
            // Cheap summary on the main actor; avoid ImageIO during send setup.
            HotkeyLogger.log(
                "chat.sendUserMessage.attachment \(attachment.runtimeLogSummary)"
            )
        }
        if conversionsRemaining > 0 {
            HotkeyLogger.log(
                "chat.sendUserMessage.warning sending \(conversionsRemaining) attachment(s) that still require JPEG conversion"
            )
        }

        if messages.isEmpty {
            chatStartedAt = Date()
        }
        searchActivation.accept(intent)

        messages.append(
            ChatMessage(
                role: .user,
                content: text,
                attachments: attachments
            )
        )
        startAssistantStream()
    }

    /// Interrupts the in-flight model response; keeps any tokens already received.
    func stopGeneration() {
        guard isGenerating else { return }
        HotkeyLogger.log("stopGeneration()")
        cancelStreamTask()

        let assistantID = activeAssistantID
            ?? messages.first(where: { $0.isStreaming })?.id
        if let assistantID,
           let index = messages.firstIndex(where: { $0.id == assistantID }) {
            var message = materializedStreamingMessage(for: assistantID)
                ?? messages[index]
            message.isStreaming = false
            message.timestamp = Date()
            message.tokens = []
            message.isPreparingOpenCode = false
            cancelActiveActivities(in: &message)
            message.agentWorkEndedAt = message.agentWorkEndedAt ?? Date()
            if message.content.isEmpty, message.agentActivities.isEmpty {
                messages.remove(at: index)
            } else {
                messages[index] = message
            }
        }

        discardStreamingAssistant()
        activeAssistantID = nil
        isGenerating = false
        bumpScroll()
    }

    private func cancelActiveActivities(in message: inout ChatMessage) {
        for index in message.agentActivities.indices
        where message.agentActivities[index].status == .active {
            message.agentActivities[index].status = .cancelled
        }
    }

    /// Copies a user or finished assistant message to the pasteboard.
    @discardableResult
    func copyMessage(_ messageID: UUID, pasteboard: NSPasteboard = .general) -> Bool {
        guard let message = messages.first(where: { $0.id == messageID }),
              !message.content.isEmpty
        else { return false }
        // Don't copy a still-streaming assistant reply mid-generation.
        if message.role == .assistant, message.isStreaming {
            return false
        }

        pasteboard.clearContents()
        guard pasteboard.setString(message.content, forType: .string) else { return false }
        HotkeyLogger.log(
            "copied \(message.role.rawValue) message id=\(messageID) length=\(message.content.count)"
        )
        return true
    }

    /// Missing or failed replies can be retried by submitting an unchanged edit.
    func shouldRetryUnchangedEdit(of messageID: UUID) -> Bool {
        guard let userIndex = messages.firstIndex(where: {
            $0.id == messageID && $0.role == .user
        }) else { return false }

        let nextIndex = messages.index(after: userIndex)
        guard nextIndex < messages.endIndex else {
            return QuickChatUserTurnReplyState.missing.shouldRetryUnchangedEdit(
                hasLaterMessages: false
            )
        }

        let nextMessage = messages[nextIndex]
        guard nextMessage.role == .assistant else { return false }

        let replyState = QuickChatUserTurnReplyState.assistant(
            isStreaming: nextMessage.isStreaming,
            isError: nextMessage.isError,
            content: nextMessage.content
        )
        let hasLaterMessages = messages.index(after: nextIndex) < messages.endIndex
        return replyState.shouldRetryUnchangedEdit(
            hasLaterMessages: hasLaterMessages
        )
    }

    /// Replaces a user turn, drops the old response and later turns, then regenerates.
    @discardableResult
    func editUserMessage(
        _ messageID: UUID,
        content raw: String,
        attachments: [ChatAttachment]
    ) -> Bool {
        guard let userIndex = messages.firstIndex(where: {
            $0.id == messageID && $0.role == .user
        }) else { return false }

        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else {
            return false
        }

        if isGenerating {
            HotkeyLogger.log("edit user message cancelling active generation")
            cancelStreamTask()
            discardStreamingAssistant()
            activeAssistantID = nil
            isGenerating = false
        }

        messages[userIndex].content = text
        messages[userIndex].attachments = attachments
        if userIndex + 1 < messages.count {
            messages.removeSubrange((userIndex + 1)...)
        }
        HotkeyLogger.log(
            "edited user message id=\(messageID) index=\(userIndex) length=\(text.count)"
        )
        startAssistantStream()
        return true
    }

    /// Regenerates a finished assistant reply (drops that turn and any later ones).
    func regenerateMessage(_ messageID: UUID) {
        guard let assistantIndex = messages.firstIndex(where: {
            $0.id == messageID && $0.role == .assistant && !$0.isStreaming
        }) else { return }
        guard assistantIndex > 0, messages[assistantIndex - 1].role == .user else { return }

        if isGenerating {
            HotkeyLogger.log("regenerate cancelling active generation")
            cancelStreamTask()
            discardStreamingAssistant()
            activeAssistantID = nil
            isGenerating = false
        }

        messages.removeSubrange(assistantIndex...)
        HotkeyLogger.log("regenerate from index=\(assistantIndex)")
        startAssistantStream()
    }

    private func startAssistantStream() {
        cancelStreamTask()
        discardStreamingAssistant()
        let assistantID = UUID()
        let e2eStart = Date()
        let allowsWebSearch = searchActivation.isEnabled
        streamMutationCount = 0
        streamMutationTotalNanoseconds = 0
        streamMutationMaximumNanoseconds = 0
        streamMutationShortestGapNanoseconds = nil
        previousStreamMutationStartedAt = nil
        let assistantMessage = ChatMessage(
            id: assistantID,
            role: .assistant,
            content: "",
            tokens: [],
            agentWorkStartedAt: e2eStart,
            isPreparingOpenCode: QuickChatPreferences.shared.provider == .openCode,
            isStreaming: true
        )
        activeAssistantID = assistantID
        messages.append(assistantMessage)
        streamingAssistant = QuickChatStreamingAssistant(message: assistantMessage)
        isGenerating = true
        bumpScroll()

        let conversationSnapshot = messages
        let latestAttachments = conversationSnapshot
            .last(where: { $0.role == .user })?
            .attachments ?? []
        var attachmentNames = latestAttachments.prefix(100).map {
            String($0.filename.prefix(255))
        }
        if latestAttachments.count > attachmentNames.count {
            attachmentNames.append(
                "and \(latestAttachments.count - attachmentNames.count) more"
            )
        }
        let promptContext = QuickChatPromptRuntimeContext(
            captured: capturedPromptContext,
            clipboard: QuickChatPromptTemplate.boundedExternalText(
                NSPasteboard.general.string(forType: .string)
            ),
            attachmentCount: latestAttachments.count,
            attachmentNames: attachmentNames,
            chatStartedAt: chatStartedAt ?? e2eStart
        )
        let includeHistoricalImages = QuickChatPreferences.shared.provider != .openCode
        let userAttachmentCount = conversationSnapshot
            .last(where: { $0.role == .user })?
            .attachments.count ?? 0
        HotkeyLogger.log(
            "perf.e2e.start assistant=\(assistantID.uuidString.prefix(8)) conversation=\(conversationID.uuidString.prefix(8)) historyMessages=\(conversationSnapshot.count) lastUserAttachments=\(userAttachmentCount)"
        )
        streamTask = Task { [weak self] in
            let prepStart = Date()
            let history = await Task.detached(priority: .userInitiated) {
                Self.apiMessages(
                    from: conversationSnapshot,
                    includeHistoricalImages: includeHistoricalImages
                )
            }.value
            let prepMs = HotkeyLogger.ms(since: prepStart)
            let imageCount = history.reduce(0) { $0 + $1.imageDataURLs.count }
            let textChars = history.reduce(0) { $0 + $1.text.count }
            HotkeyLogger.log(
                "perf.e2e.prepare.done assistant=\(assistantID.uuidString.prefix(8)) ms=\(prepMs) apiMessages=\(history.count) textChars=\(textChars) images=\(imageCount) e2eMs=\(HotkeyLogger.ms(since: e2eStart))"
            )
            guard !Task.isCancelled else {
                HotkeyLogger.log(
                    "perf.e2e.cancelled assistant=\(assistantID.uuidString.prefix(8)) phase=after_prepare e2eMs=\(HotkeyLogger.ms(since: e2eStart))"
                )
                return
            }
            await self?.runStream(
                assistantID: assistantID,
                history: history,
                e2eStart: e2eStart,
                promptContext: promptContext,
                allowsWebSearch: allowsWebSearch
            )
        }
    }

    private func cancelStreamTask() {
        streamTask?.cancel()
        streamTask = nil
    }

    private func discardStreamingAssistant() {
        cancelStreamPublication()
        streamingAssistant = nil
    }

    private nonisolated static func apiMessages(
        from messages: [ChatMessage],
        includeHistoricalImages: Bool
    ) -> [QuickChatClient.Message] {
        var remainingImageCharacters = maximumImagePayloadCharacters
        let lastUserIndex = messages.lastIndex(where: { $0.role == .user })

        return messages.enumerated().compactMap { index, message in
            if message.role == .assistant, message.isStreaming, message.content.isEmpty {
                return nil
            }
            guard message.role == .user || message.role == .assistant else { return nil }
            guard !message.content.isEmpty
                || (message.role == .user && !message.attachments.isEmpty)
            else { return nil }

            let payload = apiPayload(
                for: message,
                includeImages: includeHistoricalImages || index == lastUserIndex,
                remainingImageCharacters: &remainingImageCharacters
            )
            return QuickChatClient.Message(
                role: message.role.rawValue,
                text: payload.text,
                imageDataURLs: payload.imageDataURLs
            )
        }
    }

    private nonisolated static func apiPayload(
        for message: ChatMessage,
        includeImages: Bool,
        remainingImageCharacters: inout Int
    ) -> (text: String, imageDataURLs: [String]) {
        guard !message.attachments.isEmpty else {
            return (message.content, [])
        }

        var textParts: [String] = []
        var imageDataURLs: [String] = []
        if !message.content.isEmpty {
            textParts.append(message.content)
        }

        for attachment in message.attachments {
            if attachment.isImage {
                guard includeImages else {
                    textParts.append("[Attached image: \(attachment.filename)]")
                    continue
                }
                let encodeStart = Date()
                guard let dataURL = attachment.modelImageDataURL() else {
                    HotkeyLogger.log(
                        "api.image.encode.failed \(attachment.runtimeLogSummary) ms=\(HotkeyLogger.ms(since: encodeStart))"
                    )
                    textParts.append(
                        "[Attached image \(attachment.filename) could not be decoded.]"
                    )
                    continue
                }
                let encodeMs = HotkeyLogger.ms(since: encodeStart)
                guard dataURL.count <= remainingImageCharacters else {
                    HotkeyLogger.log(
                        "api.image.encode.omitted \(attachment.runtimeLogSummary) dataURLChars=\(dataURL.count) remainingBudget=\(remainingImageCharacters) ms=\(encodeMs)"
                    )
                    textParts.append(
                        "[Attached image \(attachment.filename) was omitted because the conversation reached Quick Chat's image-size limit.]"
                    )
                    continue
                }

                remainingImageCharacters -= dataURL.count
                imageDataURLs.append(dataURL)
                textParts.append("[Attached image: \(attachment.filename)]")
                HotkeyLogger.log(
                    "api.image.encode.ok \(attachment.runtimeLogSummary) dataURLChars=\(dataURL.count) remainingBudget=\(remainingImageCharacters) ms=\(encodeMs)"
                )
                continue
            }

            let extractStart = Date()
            if let fileContents = attachment.modelTextContent() {
                HotkeyLogger.log(
                    "api.file.extract.ok \(attachment.runtimeLogSummary) extractedChars=\(fileContents.count) ms=\(HotkeyLogger.ms(since: extractStart))"
                )
                textParts.append(
                    """
                    [BEGIN ATTACHED FILE: \(attachment.filename)]
                    \(fileContents)
                    [END ATTACHED FILE: \(attachment.filename)]
                    """
                )
            } else {
                HotkeyLogger.log(
                    "api.file.extract.failed \(attachment.runtimeLogSummary) ms=\(HotkeyLogger.ms(since: extractStart))"
                )
                textParts.append(
                    "[Attached binary file: \(attachment.filename). Its contents could not be converted to model-readable text.]"
                )
            }
        }

        return (textParts.joined(separator: "\n\n"), imageDataURLs)
    }

    private func runStream(
        assistantID: UUID,
        history: [QuickChatClient.Message],
        e2eStart: Date,
        promptContext: QuickChatPromptRuntimeContext,
        allowsWebSearch: Bool
    ) async {
        let streamStart = Date()
        var firstActivityAt: Date?
        var firstTextAt: Date?
        var activityStarts: [String: Date] = [:]
        var activityCount = 0
        var textChunks = 0
        var textChars = 0

        do {
            HotkeyLogger.log(
                "perf.e2e.stream.begin assistant=\(assistantID.uuidString.prefix(8)) e2eMs=\(HotkeyLogger.ms(since: e2eStart))"
            )
            let configuration = QuickChatPreferences.shared.configuration(
                promptContext: promptContext,
                reasoningEffortOverride: reasoningEffort,
                allowsWebSearch: allowsWebSearch
            )
            let stream = QuickChatClient.streamChat(
                messages: history,
                configuration: configuration
            )
            for try await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .openCodePrepared:
                    finishOpenCodePreparation(in: assistantID)
                case .reasoningDelta(let piece):
                    let isFirst = appendReasoningDelta(piece, to: assistantID)
                    if isFirst {
                        HotkeyLogger.log(
                            "perf.e2e.first_reasoning assistant=\(assistantID.uuidString.prefix(8)) e2eMs=\(HotkeyLogger.ms(since: e2eStart)) streamMs=\(HotkeyLogger.ms(since: streamStart))"
                        )
                    }
                case .activityStarted(let activity):
                    // Tools interrupt an open CoT segment.
                    finishActiveReasoningActivities(in: assistantID)
                    if firstActivityAt == nil {
                        firstActivityAt = Date()
                        HotkeyLogger.log(
                            "perf.e2e.first_activity assistant=\(assistantID.uuidString.prefix(8)) kind=\(activity.kind) e2eMs=\(HotkeyLogger.ms(since: e2eStart)) streamMs=\(HotkeyLogger.ms(since: streamStart))"
                        )
                    }
                    activityStarts[activity.id] = Date()
                    activityCount += 1
                    HotkeyLogger.log(
                        "perf.activity.start assistant=\(assistantID.uuidString.prefix(8)) id=\(activity.id) kind=\(activity.kind) title=\(activity.title) details=\(activity.details.count)"
                    )
                    appendActivity(activity, to: assistantID)
                case .activityFinished(let id, let status):
                    let durationMs: Int = {
                        guard let started = activityStarts.removeValue(forKey: id) else {
                            return -1
                        }
                        return HotkeyLogger.ms(since: started)
                    }()
                    HotkeyLogger.log(
                        "perf.activity.done assistant=\(assistantID.uuidString.prefix(8)) id=\(id) status=\(status) ms=\(durationMs)"
                    )
                    finishActivity(id, status: status, in: assistantID)
                case .sourcesDiscovered(let sources):
                    HotkeyLogger.log(
                        "perf.sources.discovered assistant=\(assistantID.uuidString.prefix(8)) count=\(sources.count) e2eMs=\(HotkeyLogger.ms(since: e2eStart))"
                    )
                    appendSources(sources, to: assistantID)
                case .text(let piece):
                    if firstTextAt == nil {
                        firstTextAt = Date()
                        HotkeyLogger.log(
                            "perf.e2e.first_text assistant=\(assistantID.uuidString.prefix(8)) e2eMs=\(HotkeyLogger.ms(since: e2eStart)) streamMs=\(HotkeyLogger.ms(since: streamStart)) chunkChars=\(piece.count)"
                        )
                    }
                    textChunks += 1
                    textChars += piece.count
                    finishActiveReasoningActivities(in: assistantID)
                    finishAgentWorkIfNeeded(in: assistantID)
                    appendToken(piece, to: assistantID)
                case .textReplaced(let text):
                    textChars = text.count
                    guard let assistant = activeStreamingAssistant(for: assistantID) else { continue }
                    assistant.update { message in
                        message.content = text
                    }
                    scheduleStreamPublication(for: assistantID)
                case .responseMetrics(let metrics):
                    setResponseMetrics(metrics, in: assistantID)
                }
            }
            if Task.isCancelled {
                HotkeyLogger.log(
                    "perf.e2e.cancelled assistant=\(assistantID.uuidString.prefix(8)) phase=stream e2eMs=\(HotkeyLogger.ms(since: e2eStart)) streamMs=\(HotkeyLogger.ms(since: streamStart)) activities=\(activityCount) textChunks=\(textChunks)"
                )
                // stopGeneration() already finalized UI state.
                return
            }
            finishStreaming(
                assistantID: assistantID,
                e2eStart: e2eStart,
                streamStart: streamStart,
                firstTextAt: firstTextAt,
                activityCount: activityCount,
                textChunks: textChunks,
                textChars: textChars
            )
        } catch {
            if Task.isCancelled { return }
            HotkeyLogger.log(
                "perf.e2e.failed assistant=\(assistantID.uuidString.prefix(8)) e2eMs=\(HotkeyLogger.ms(since: e2eStart)) streamMs=\(HotkeyLogger.ms(since: streamStart)) error=\(error.localizedDescription)"
            )
            failStreaming(assistantID: assistantID, message: error.localizedDescription)
        }
    }

    private func appendToken(_ piece: String, to assistantID: UUID) {
        guard !piece.isEmpty,
              let assistant = activeStreamingAssistant(for: assistantID) else {
            return
        }
        assistant.update { message in
            message.content += piece
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func setResponseMetrics(
        _ metrics: QuickChatResponseMetrics,
        in assistantID: UUID
    ) {
        guard let assistant = activeStreamingAssistant(for: assistantID) else { return }
        assistant.update { message in
            message.responseMetrics = metrics
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func finishAgentWorkIfNeeded(in assistantID: UUID) {
        guard let assistant = activeStreamingAssistant(for: assistantID),
              assistant.materializedMessage.agentWorkEndedAt == nil else {
            return
        }
        assistant.update { message in
            message.agentWorkEndedAt = Date()
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func finishOpenCodePreparation(in assistantID: UUID) {
        guard let assistant = activeStreamingAssistant(for: assistantID),
              assistant.materializedMessage.isPreparingOpenCode == true else {
            return
        }
        assistant.update { message in
            message.isPreparingOpenCode = false
        }
        scheduleStreamPublication(for: assistantID)
    }

    /// Appends streamed CoT text. Starts a new reasoning step when none is active
    /// (e.g. after tools finish and the model thinks again). Returns whether this
    /// created a new reasoning activity.
    @discardableResult
    private func appendReasoningDelta(
        _ piece: String,
        to assistantID: UUID
    ) -> Bool {
        guard !piece.isEmpty,
              let assistant = activeStreamingAssistant(for: assistantID) else {
            return false
        }
        let createdActivity = assistant.update { message in
            if let activityIndex = message.agentActivities.firstIndex(where: {
                $0.kind == .reasoning && $0.status == .active
            }) {
                message.agentActivities[activityIndex].content += piece
                return false
            }

            message.agentActivities.append(
                QuickChatClient.AgentActivity(
                    id: "reasoning-\(UUID().uuidString)",
                    kind: .reasoning,
                    title: "Reasoning",
                    details: [],
                    content: piece,
                    status: .active
                )
            )
            return true
        }
        scheduleStreamPublication(for: assistantID)
        return createdActivity
    }

    private func finishActiveReasoningActivities(in assistantID: UUID) {
        guard let assistant = activeStreamingAssistant(for: assistantID),
              assistant.materializedMessage.agentActivities.contains(where: {
                  $0.kind == .reasoning && $0.status == .active
              }) else {
            return
        }
        assistant.update { message in
            for activityIndex in message.agentActivities.indices
            where message.agentActivities[activityIndex].kind == .reasoning
                && message.agentActivities[activityIndex].status == .active
            {
                message.agentActivities[activityIndex].status = .completed
            }
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func appendActivity(
        _ activity: QuickChatClient.AgentActivity,
        to assistantID: UUID
    ) {
        guard let assistant = activeStreamingAssistant(for: assistantID) else { return }
        assistant.update { message in
            if let activityIndex = message.agentActivities.firstIndex(where: {
                $0.id == activity.id
            }) {
                message.agentActivities[activityIndex] = activity
            } else {
                message.agentActivities.append(activity)
            }
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func finishActivity(
        _ activityID: String,
        status: QuickChatClient.ActivityStatus,
        in assistantID: UUID
    ) {
        guard let assistant = activeStreamingAssistant(for: assistantID),
              let activityIndex = assistant.materializedMessage.agentActivities.firstIndex(
                  where: { $0.id == activityID }
              ) else {
            return
        }
        assistant.update { message in
            message.agentActivities[activityIndex].status = status
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func appendSources(
        _ discoveredSources: [QuickChatWebSource],
        to assistantID: UUID
    ) {
        guard !discoveredSources.isEmpty,
              let assistant = activeStreamingAssistant(for: assistantID) else {
            return
        }
        assistant.update { message in
            var indexByURL = Dictionary(
                uniqueKeysWithValues: message.sources.enumerated().map {
                    ($0.element.url.absoluteString, $0.offset)
                }
            )
            for source in discoveredSources {
                let key = source.url.absoluteString
                if let index = indexByURL[key] {
                    if message.sources[index].title?.isEmpty != false,
                       source.title?.isEmpty == false {
                        message.sources[index].title = source.title
                    }
                } else {
                    indexByURL[key] = message.sources.count
                    message.sources.append(source)
                }
            }
        }
        scheduleStreamPublication(for: assistantID)
    }

    private func activeStreamingAssistant(
        for assistantID: UUID
    ) -> QuickChatStreamingAssistant? {
        guard activeAssistantID == assistantID,
              let streamingAssistant,
              streamingAssistant.id == assistantID else {
            return nil
        }
        return streamingAssistant
    }

    private func materializedStreamingMessage(
        for assistantID: UUID
    ) -> ChatMessage? {
        guard let streamingAssistant,
              streamingAssistant.id == assistantID else {
            return nil
        }
        return streamingAssistant.materializedMessage
    }

    private func scheduleStreamPublication(for assistantID: UUID) {
        guard activeStreamingAssistant(for: assistantID) != nil,
              streamPublicationTask == nil,
              let generation = streamPublicationSchedule.schedule() else {
            return
        }

        streamPublicationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.streamPublicationInterval)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.streamPublicationSchedule.consume(
                      generation: generation
                  ) else {
                return
            }
            self.streamPublicationTask = nil
            guard self.activeAssistantID == assistantID else { return }
            self.publishPendingStreamContent(for: assistantID)
        }
    }

    private func publishPendingStreamContent(for assistantID: UUID) {
        guard let assistant = activeStreamingAssistant(for: assistantID) else { return }
        let mutationStartedAt = DispatchTime.now().uptimeNanoseconds
        guard assistant.publishPending() else { return }

        streamedTranscriptUpdateCount &+= 1
        streamMutationCount += 1
        let duration = DispatchTime.now().uptimeNanoseconds - mutationStartedAt
        streamMutationTotalNanoseconds += duration
        streamMutationMaximumNanoseconds = max(streamMutationMaximumNanoseconds, duration)
        if let previousStreamMutationStartedAt {
            let gap = mutationStartedAt - previousStreamMutationStartedAt
            streamMutationShortestGapNanoseconds = min(
                streamMutationShortestGapNanoseconds ?? gap,
                gap
            )
        }
        previousStreamMutationStartedAt = mutationStartedAt
    }

    private func cancelStreamPublication() {
        streamPublicationSchedule.cancel()
        streamPublicationTask?.cancel()
        streamPublicationTask = nil
    }

    private func finishStreaming(
        assistantID: UUID,
        e2eStart: Date,
        streamStart: Date,
        firstTextAt: Date?,
        activityCount: Int,
        textChunks: Int,
        textChars: Int
    ) {
        guard activeAssistantID == assistantID || messages.contains(where: { $0.id == assistantID && $0.isStreaming }) else {
            return
        }
        cancelStreamPublication()
        var agentWorkMs = -1
        if let index = messages.firstIndex(where: { $0.id == assistantID }) {
            var message = materializedStreamingMessage(for: assistantID)
                ?? messages[index]
            message.isStreaming = false
            message.isPreparingOpenCode = false
            message.timestamp = Date()
            message.agentWorkEndedAt = message.agentWorkEndedAt ?? Date()
            for activityIndex in message.agentActivities.indices
            where message.agentActivities[activityIndex].status == .active {
                message.agentActivities[activityIndex].status = .completed
            }
            if let started = message.agentWorkStartedAt,
               let ended = message.agentWorkEndedAt {
                agentWorkMs = max(0, Int(ended.timeIntervalSince(started) * 1000))
            }
            if !message.content.isEmpty {
                message.tokens = []
            }
            messages[index] = message
        }
        if streamingAssistant?.id == assistantID {
            streamingAssistant = nil
        }
        if activeAssistantID == assistantID {
            activeAssistantID = nil
        }
        isGenerating = false
        streamTask = nil
        bumpScroll()
        let timeToFirstText = firstTextAt.map { HotkeyLogger.ms(since: e2eStart, until: $0) } ?? -1
        HotkeyLogger.log("assistant finished id=\(assistantID)")
        HotkeyLogger.log(
            "perf.e2e.done assistant=\(assistantID.uuidString.prefix(8)) e2eMs=\(HotkeyLogger.ms(since: e2eStart)) streamMs=\(HotkeyLogger.ms(since: streamStart)) agentWorkMs=\(agentWorkMs) timeToFirstTextMs=\(timeToFirstText) activities=\(activityCount) textChunks=\(textChunks) textChars=\(textChars)"
        )
        HotkeyLogger.log(
            "perf.ui.stream.done assistant=\(assistantID.uuidString.prefix(8)) publications=\(streamMutationCount) mutationTotalUs=\(streamMutationTotalNanoseconds / 1_000) mutationMaxUs=\(streamMutationMaximumNanoseconds / 1_000) shortestGapUs=\((streamMutationShortestGapNanoseconds ?? 0) / 1_000)"
        )
    }

    private func failStreaming(assistantID: UUID, message: String) {
        guard activeAssistantID == assistantID
                || messages.contains(where: { $0.id == assistantID && $0.isStreaming }) else {
            return
        }
        cancelStreamPublication()
        if let index = messages.firstIndex(where: { $0.id == assistantID }) {
            var msg = materializedStreamingMessage(for: assistantID)
                ?? messages[index]
            msg.isStreaming = false
            msg.isPreparingOpenCode = false
            msg.timestamp = Date()
            msg.agentWorkEndedAt = msg.agentWorkEndedAt ?? Date()
            for activityIndex in msg.agentActivities.indices
            where msg.agentActivities[activityIndex].status == .active {
                msg.agentActivities[activityIndex].status = .cancelled
            }
            msg.isError = true
            msg.content = message.isEmpty ? "Something went wrong." : message
            msg.tokens = []
            messages[index] = msg
        }
        if streamingAssistant?.id == assistantID {
            streamingAssistant = nil
        }
        if activeAssistantID == assistantID {
            activeAssistantID = nil
        }
        isGenerating = false
        streamTask = nil
        bumpScroll()
        HotkeyLogger.log("assistant failed id=\(assistantID) err=\(message)")
    }

    private func bumpScroll() {
        scrollTick &+= 1
    }
}
