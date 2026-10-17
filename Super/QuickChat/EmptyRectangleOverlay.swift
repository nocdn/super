//
//  EmptyRectangleOverlay.swift
//  testing-chat
//
//  Floating chat panel + Liquid Glass composer + provider streaming chat.
//

import AppKit
import Combine
import Observation
import SharedUI
import SwiftUI
import Textual
import UniformTypeIdentifiers

/// Bumps whenever the floating panel is shown so the composer can re-focus.
@MainActor
@Observable
final class OverlayComposerFocus {
    private(set) var generation: Int = 0
    private(set) var dismissalGeneration: Int = 0
    /// Bumped when the panel is shown after long inactivity so the chat can reset.
    private(set) var inactivityNewChatGeneration: Int = 0
    private(set) var promptContext = QuickChatCapturedPromptContext.empty

    private var lastHiddenAt: Date?

    func requestFocus(promptContext: QuickChatCapturedPromptContext) {
        self.promptContext = promptContext
        let inactivityNewChatThreshold = TimeInterval(
            QuickChatPreferences.shared.newChatTimeoutSeconds
        )
        if let lastHiddenAt,
           Date().timeIntervalSince(lastHiddenAt) >= inactivityNewChatThreshold {
            let hiddenSeconds = Int(Date().timeIntervalSince(lastHiddenAt))
            inactivityNewChatGeneration &+= 1
            HotkeyLogger.log(
                "inactivity new chat armed (panel hidden for \(hiddenSeconds)s, threshold=\(Int(inactivityNewChatThreshold))s)"
            )
        }
        generation &+= 1
    }

    func prepareForPanelHide() {
        lastHiddenAt = Date()
        dismissalGeneration &+= 1
    }
}

private struct PendingHistoryDeletion {
    let token: UUID
    let deletion: ChatHistoryStore.DeletedConversation
}

@MainActor
private final class UserBubbleMeasurements {
    var sizes: [UUID: CGSize] = [:]
}

@MainActor
private final class InlineMessageFocusRequest {
    var isConsumed = false
    var isActive = true
}

/// Floating chat surface with a bottom-anchored Liquid Glass message field.
struct EmptyRectangleOverlay: View {
    static var size: CGSize { QuickChatPreferences.shared.windowSize }
    /// Moderate continuous corner radius — a bit softer than a standard card.
    static let cornerRadius: CGFloat = 28

    private static let userBubbleBackground = Color(
        red: 246.0 / 255.0,
        green: 246.0 / 255.0,
        blue: 246.0 / 255.0
    )
    private static let userBubbleText = Color.black.opacity(0.88)
    private static let sendButtonBlue = Color.blue.opacity(0.9)
    private static let sendButtonIconWhite = Color.white

    /// Continuous / squircle-style corner radius for user bubbles (macOS).
    private static let bubbleCornerRadius: CGFloat = 18
    /// Slightly larger than the native macOS body size, shared across chat text.
    private static let chatBodyFont = Font.system(size: 14)
    private static let userBubbleFontSize: CGFloat = 14
    private static let userBubbleHorizontalPadding: CGFloat = 12
    /// Leaves room in the 400 pt user row for two actions and their gaps.
    private static let maximumUserBubbleWidth: CGFloat = 350
    private static let userMessageActionSlotWidth: CGFloat = 38
    private static let editedAttachmentLayoutAnimation = Animation.smooth(
        duration: 0.30,
        extraBounce: 0
    )
    private enum ContentIdentity: Hashable {
        case chat
        case history
    }

    private enum NewChatNoticePhase: Equatable {
        case hidden
        case visible
        case exiting
    }

    var composerFocus: OverlayComposerFocus
    var onRequestDismiss: () -> Void
    var onPreservePanelForExternalLink: (Bool) -> Void

    @State private var chat = ChatSession()
    @State private var historyStore = ChatHistoryStore()
    @ObservedObject private var quickChatPreferences = QuickChatPreferences.shared
    @State private var draftMessage = ""
    @State private var composerInputHeight: CGFloat = 26
    @State private var composerHasMarkedText = false
    @State private var composerResetGeneration = 0
    @State private var composerTextEditorController = ComposerTextEditorController()
    @State private var draftAttachments: [ChatAttachment] = []
    @State private var revealedDraftAttachmentIDs: Set<UUID> = []
    /// Attachments currently being converted (e.g. HEIC → JPEG).
    @State private var convertingAttachmentIDs: Set<UUID> = []
    /// In-flight conversion work, cancelled when the attachment is removed/cleared.
    @State private var conversionTasks: [UUID: Task<Void, Never>] = [:]
    @State private var promptHistory: [String] = []
    @State private var promptHistoryIndex: Int?
    @State private var draftBeforeHistoryNavigation = ""
    @State private var hoveredUserMessageID: UUID?
    @State private var agentActivityExpansionOverrides: [UUID: Bool] = [:]
    @State private var isTranscriptScrolling = false
    @State private var lastTranscriptPointerLocation: NSPoint?
    @State private var performanceMonitor = QuickChatPerformanceMonitor()
    @State private var editingUserMessageID: UUID?
    @State private var editFocusRequest = InlineMessageFocusRequest()
    @State private var originalUserMessage = ""
    @State private var originalUserAttachments: [ChatAttachment] = []
    @State private var editedUserMessage = ""
    @State private var editedUserAttachments: [ChatAttachment] = []
    @State private var revealedEditedAttachmentIDs: Set<UUID> = []
    @State private var convertingEditedAttachmentIDs: Set<UUID> = []
    @State private var editedAttachmentTasks: [UUID: Task<Void, Never>] = [:]
    @State private var editingUserBubbleMinimumSize = CGSize.zero
    @State private var userBubbleMeasurements = UserBubbleMeasurements()
    @State private var presentedSourcesMessageID: UUID?
    @State private var isShowingHistory = false
    @State private var historySearch = ""
    @State private var selectedHistoryID: UUID?
    @State private var historySelectionScrollGeneration = 0
    @State private var historyScrollPosition = ScrollPosition(edge: .top)
    @State private var lastHistoryPointerLocation: NSPoint?
    @State private var pendingHistoryDeletion: PendingHistoryDeletion?
    @State private var newChatNoticePhase = NewChatNoticePhase.hidden
    @State private var newChatNoticeTask: Task<Void, Never>?
    /// Armed while generating: current draft will send when the model finishes,
    /// unless the draft is edited or Escape is pressed.
    @State private var isSendQueued = false
    @State private var queuedSubmitIntent: QuickChatSubmitIntent?
    @State private var isCommandHeld = false
    /// When true, content-size growth should keep the transcript at the bottom.
    /// Cleared when the user scrolls away; re-armed near the bottom / on send.
    @State private var isPinnedToBottom = true
    @State private var transcriptScrollPosition = ScrollPosition(edge: .bottom)
    /// Bumped for intentional one-shot sticks (send / re-pin). Streaming does not bump this.
    @State private var forceStickGeneration = 0
    /// Coalesces rare force sticks to the next run-loop turn.
    @State private var isForceStickScheduled = false
    @State private var streamFollowTask: Task<Void, Never>?
    @State private var streamFollowGeneration = 0
    @State private var isInputFocused = false
    @FocusState private var isHistorySearchFocused: Bool

    /// Stable bottom sentinel for intentional `scrollTo` (send / load / re-pin).
    private static let transcriptBottomID = "transcript-bottom-anchor"
    /// Distance from bottom (pt) that re-arms pin after the user scrolled away.
    private static let transcriptRepinThreshold: CGFloat = 24

    /// Matches snap’s play↔pause icon motion (`MotionSpec.videoPlaybackIcon` = 0.30).
    private static let sendIconSpring = Animation.spring(duration: 0.30, bounce: 0)

    private var trimmedDraft: String {
        draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasComposerContent: Bool {
        !trimmedDraft.isEmpty || composerHasMarkedText || !draftAttachments.isEmpty
    }

    private var contentIdentity: ContentIdentity {
        isShowingHistory ? .history : .chat
    }

    private var isPreparingAttachments: Bool {
        !convertingAttachmentIDs.isEmpty
    }

    private var isProviderInitializing: Bool {
        quickChatPreferences.provider == .openCode
            && quickChatPreferences.isLoadingOpenCodeModels
    }

    /// Primary control mode for the trailing composer button.
    private var sendButtonMode: SendButtonMode {
        if isSendQueued {
            return .queued
        }
        if chat.isGenerating {
            // Text in the field takes priority over stop → queue send.
            return hasComposerContent ? .send : .stop
        }
        return .send
    }

    private var sendButtonEnabled: Bool {
        guard !isProviderInitializing else { return false }
        switch sendButtonMode {
        case .stop:
            return true
        case .queued:
            return true
        case .send:
            // Block send until HEIC→JPEG (and similar) conversions finish.
            return hasComposerContent && !isPreparingAttachments
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))

            ZStack {
                // Retain Textual's parsed content, highlighting, and layout when
                // history covers the current conversation.
                VStack(spacing: 0) {
                    chatTranscript
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    chatComposer
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .padding(.top, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(nil, value: chat.conversationID)
                .animation(nil, value: isShowingHistory)
                .disabled(isShowingHistory)
                .allowsHitTesting(!isShowingHistory)
                .accessibilityHidden(isShowingHistory)
                .opacity(isShowingHistory ? 0 : 1)
                .animation(QuickChatContentTransitionStyle.opacityAnimation, value: isShowingHistory)

                if isShowingHistory {
                    historyScreen
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id(ContentIdentity.history)
                        .transition(.quickChatContent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(
                QuickChatContentTransitionStyle.defaultAnimation,
                value: contentIdentity
            )

            // Hidden shortcut targets (panel has no menu chrome).
            shortcutButtons
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.03), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .background {
            HistoryBackspaceCapture(
                isEnabled: isShowingHistory && historySearch.isEmpty
                    && selectedHistoryID != nil,
                action: {
                    _ = deleteSelectedHistory()
                }
            )
            CommandModifierCapture(
                presentationGeneration: composerFocus.generation,
                onChange: { isHeld in
                    if isCommandHeld != isHeld {
                        isCommandHeld = isHeld
                    }
                }
            )
        }
        .onAppear {
            chat.updateCapturedPromptContext(composerFocus.promptContext)
            focusActiveSurface()
        }
        .onChange(of: composerFocus.generation) { _, _ in
            chat.updateCapturedPromptContext(composerFocus.promptContext)
            focusActiveSurface()
        }
        .onChange(of: composerFocus.inactivityNewChatGeneration) { _, _ in
            startNewChatAfterInactivity()
        }
        .onChange(of: quickChatPreferences.provider) { _, _ in
            chat.resetReasoningEffort(
                quickChatPreferences.currentDefaultReasoningEffort
            )
        }
        .onChange(of: quickChatPreferences.currentModelID) { _, _ in
            chat.resetReasoningEffort(
                quickChatPreferences.currentDefaultReasoningEffort
            )
        }
        .onChange(of: quickChatPreferences.openCodeModels) { _, _ in
            guard quickChatPreferences.provider == .openCode else { return }
            chat.reconcileReasoningEffort(
                default: quickChatPreferences.currentDefaultReasoningEffort
            )
        }
        .onChange(of: composerFocus.dismissalGeneration) { _, _ in
            presentedSourcesMessageID = nil
            isCommandHeld = false
            cancelNewChatNotice()
            performanceMonitor.cancel()
            cancelStreamingBottomFollow()
        }
        .onChange(of: isShowingHistory) { _, showing in
            if showing {
                resetTranscriptInteraction()
            }
        }
        .onChange(of: chat.conversationID) { _, _ in
            let messageIDs = Set(chat.messages.map(\.id))
            userBubbleMeasurements.sizes = userBubbleMeasurements.sizes.filter {
                messageIDs.contains($0.key)
            }
        }
        .onChange(of: draftMessage) { _, _ in
            // Any edit while queued cancels the pending send.
            if isSendQueued {
                clearQueuedSend()
                HotkeyLogger.log("queued send cancelled (draft edited)")
            }
        }
        // Cancel a queued send only when the set of attachments changes
        // (add/remove). In-place HEIC→JPEG replacement keeps the same IDs and
        // must not cancel an intentional queue.
        .onChange(of: draftAttachments.map(\.id)) { oldIDs, newIDs in
            if isSendQueued, oldIDs != newIDs {
                clearQueuedSend()
                HotkeyLogger.log("queued send cancelled (attachments edited)")
            }
        }
        .onChange(of: chat.isGenerating) { _, generating in
            guard !generating else { return }
            persistCurrentConversation()
            // Flush the queue as soon as the model becomes free.
            if isSendQueued {
                flushQueuedSend()
            }
        }
        .onKeyPress(.escape) {
            handleEscapeKey()
        }
    }

    /// Global shortcuts for the focused floating panel.
    private var shortcutButtons: some View {
        Group {
            Button("New Chat") {
                startNewChatFromShortcut()
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("History") {
                toggleHistory()
            }
            .keyboardShortcut("h", modifiers: .command)

            if isShowingHistory, pendingHistoryDeletion != nil {
                Button("Undo History Delete") {
                    undoHistoryDeletion()
                }
                .keyboardShortcut("z", modifiers: .command)
            }

            Button("Paste") {
                handlePasteShortcut()
            }
            .keyboardShortcut("v", modifiers: .command)

            Button("Settings") {
                dismissOverlay()
                SettingsNavigation.shared.open(.quickChat)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    // MARK: - History

    private var filteredHistory: [ChatHistoryStore.Conversation] {
        let query = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return historyStore.conversations }
        return historyStore.conversations.filter { $0.matches(query) }
    }

    private var historyScreen: some View {
        let conversations = filteredHistory
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search chats…", text: $historySearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($isHistorySearchFocused)
                    .onSubmit {
                        openSelectedHistory()
                    }
                    .onKeyPress(.upArrow, phases: [.down, .repeat]) { keyPress in
                        moveHistorySelection(for: keyPress, by: -1)
                    }
                    .onKeyPress(.downArrow, phases: [.down, .repeat]) { keyPress in
                        moveHistorySelection(for: keyPress, by: 1)
                    }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            ScrollViewReader { proxy in
                ScrollView {
                    if historyStore.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                    } else if historyStore.loadFailed {
                        Text("Chat history couldn’t be loaded")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                    } else if conversations.isEmpty {
                        Text(
                            historySearch.isEmpty
                                ? "No chat history yet"
                                : "No matching chats"
                        )
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    } else {
                        LazyVStack(spacing: 3) {
                            ForEach(conversations) { conversation in
                                historyRow(conversation)
                                    .id(conversation.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                }
                .scrollIndicators(.never)
                .scrollPosition($historyScrollPosition)
                .defaultScrollAnchor(.top, for: .initialOffset)
                .verticalScrollFade()
                .onChange(of: historySelectionScrollGeneration) { _, _ in
                    guard let selectedID = selectedHistoryID else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(selectedID, anchor: .center)
                    }
                }
            }
        }
        .onChange(of: historySearch) { _, _ in
            ensureValidHistorySelection()
        }
        .onChange(of: historyStore.conversations.map(\.id)) { _, _ in
            ensureValidHistorySelection()
        }
    }

    private func historyRow(
        _ conversation: ChatHistoryStore.Conversation
    ) -> some View {
        let isSelected = selectedHistoryID == conversation.id
        let title = conversation.title
        let subtitle = historySubtitle(for: conversation)

        return VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 15.5, weight: .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(subtitle)
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.095))
            }
        }
        .contentShape(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .onTapGesture {
            loadHistoryConversation(conversation)
        }
        .onContinuousHover { phase in
            guard case .active = phase else { return }
            selectHistoryOnPointerMovement(conversation.id)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(title), \(subtitle)"
        )
    }

    private func historySubtitle(
        for conversation: ChatHistoryStore.Conversation
    ) -> String {
        let turns = conversation.turnCount
        let turnLabel = turns == 1
            ? "1 turn"
            : "\(turns) turns"
        return "\(startedDescription(conversation.startedAt)) · \(turnLabel)"
    }

    private func startedDescription(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "Started today"
        }
        if calendar.isDateInYesterday(date) {
            return "Started yesterday"
        }

        let start = calendar.startOfDay(for: date)
        let today = calendar.startOfDay(for: Date())
        let days = calendar.dateComponents([.day], from: start, to: today).day ?? 0
        if days > 1, days < 14 {
            return "Started \(days) days ago"
        }

        return "Started \(Self.historyDateFormatter.localizedString(for: date, relativeTo: Date()))"
    }

    private static let historyDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private func toggleHistory() {
        if isShowingHistory {
            closeHistory(reason: "⌘H")
            return
        }

        finalizeComposerMarkedText()
        persistCurrentConversation()
        presentedSourcesMessageID = nil
        cancelNewChatNotice()
        historySearch = ""
        isShowingHistory = true
        selectedHistoryID = filteredHistory.first?.id
        positionHistoryAtTop()
        lastHistoryPointerLocation = NSEvent.mouseLocation
        HotkeyLogger.log(
            "history opened conversations=\(historyStore.conversations.count)"
        )
        focusHistorySearch()
    }

    private func positionHistoryAtTop() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        transaction.animation = nil
        withTransaction(transaction) {
            historyScrollPosition.scrollTo(edge: .top)
        }
    }

    private func closeHistory(reason: String) {
        isShowingHistory = false
        HotkeyLogger.log("history closed via \(reason)")
        focusComposer()
        pinTranscriptToBottom()
        DispatchQueue.main.async {
            chat.requestScrollToBottom()
        }
    }

    private func moveHistorySelection(
        for keyPress: KeyPress,
        by offset: Int
    ) -> KeyPress.Result {
        let modifiers = keyPress.modifiers
        guard modifiers.contains(.command),
              !modifiers.contains(.control),
              !modifiers.contains(.option)
        else {
            return moveHistorySelection(by: offset)
        }

        let endpoint = offset < 0 ? filteredHistory.first : filteredHistory.last
        guard let endpoint else { return .handled }

        lastHistoryPointerLocation = NSEvent.mouseLocation
        selectedHistoryID = endpoint.id
        historySelectionScrollGeneration &+= 1
        return .handled
    }

    private func moveHistorySelection(by offset: Int) -> KeyPress.Result {
        let conversations = filteredHistory
        guard !conversations.isEmpty else { return .handled }

        lastHistoryPointerLocation = NSEvent.mouseLocation

        if let selectedHistoryID,
           let currentIndex = conversations.firstIndex(
               where: { $0.id == selectedHistoryID }
           ) {
            let nextIndex = min(
                conversations.count - 1,
                max(0, currentIndex + offset)
            )
            self.selectedHistoryID = conversations[nextIndex].id
        } else {
            selectedHistoryID = offset < 0
                ? conversations.last?.id
                : conversations.first?.id
        }
        historySelectionScrollGeneration &+= 1
        return .handled
    }

    private func selectHistoryOnPointerMovement(_ conversationID: UUID) {
        let pointerLocation = NSEvent.mouseLocation
        guard pointerLocation != lastHistoryPointerLocation else { return }
        lastHistoryPointerLocation = pointerLocation
        selectedHistoryID = conversationID
    }

    private func ensureValidHistorySelection() {
        let visibleIDs = Set(filteredHistory.map(\.id))
        if let selectedHistoryID, visibleIDs.contains(selectedHistoryID) {
            return
        }
        selectedHistoryID = filteredHistory.first?.id
        historySelectionScrollGeneration &+= 1
    }

    private func openSelectedHistory() {
        guard
            let selectedHistoryID,
            let conversation = historyStore.conversation(id: selectedHistoryID)
        else {
            return
        }
        loadHistoryConversation(conversation)
    }

    private func loadHistoryConversation(
        _ selectedConversation: ChatHistoryStore.Conversation
    ) {
        cancelNewChatNotice()
        if editingUserMessageID != nil {
            discardUserMessageEdit()
        }
        // A response can finish before SwiftUI delivers its persistence callback.
        persistCurrentConversation()
        let conversation = selectedConversation.id == chat.conversationID
            ? historyStore.conversation(id: selectedConversation.id) ?? selectedConversation
            : selectedConversation
        clearQueuedSend()
        pendingHistoryDeletion = nil
        presentedSourcesMessageID = nil
        resetPromptHistoryNavigation()
        clearComposerDraft()
        draftAttachments = []
        revealedDraftAttachmentIDs = []
        cancelAllAttachmentConversions()
        if conversation.id != chat.conversationID || chat.isGenerating {
            agentActivityExpansionOverrides.removeAll()
            performanceMonitor.beginTranscriptLoad(messages: conversation.messages)
            chat.loadConversation(
                id: conversation.id,
                messages: conversation.messages,
                isSearchEnabled: conversation.isSearchEnabled
            )
        } else {
            HotkeyLogger.log("perf.ui.transcript.reuse messages=\(chat.messages.count)")
        }
        isShowingHistory = false
        pinTranscriptToBottom()
        HotkeyLogger.log("history selected id=\(conversation.id)")
        DispatchQueue.main.async {
            focusComposer()
        }
    }

    private func deleteSelectedHistory() -> KeyPress.Result {
        guard isShowingHistory else { return .handled }
        let visibleBeforeDelete = filteredHistory
        guard
            let selectedHistoryID,
            let visibleIndex = visibleBeforeDelete.firstIndex(
                where: { $0.id == selectedHistoryID }
            ),
            let deletion = historyStore.delete(id: selectedHistoryID)
        else {
            return .handled
        }

        if chat.conversationID == selectedHistoryID {
            chat.startNewChat()
        }

        let token = UUID()
        pendingHistoryDeletion = PendingHistoryDeletion(
            token: token,
            deletion: deletion
        )
        let visibleAfterDelete = filteredHistory
        if visibleAfterDelete.isEmpty {
            self.selectedHistoryID = nil
        } else {
            self.selectedHistoryID = visibleAfterDelete[
                min(visibleIndex, visibleAfterDelete.count - 1)
            ].id
        }
        HotkeyLogger.log("history deleted id=\(selectedHistoryID)")

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard pendingHistoryDeletion?.token == token else { return }
            pendingHistoryDeletion = nil
            HotkeyLogger.log("history undo expired id=\(selectedHistoryID)")
        }
        return .handled
    }

    private func undoHistoryDeletion() {
        guard let pendingHistoryDeletion else { return }
        historyStore.restore(pendingHistoryDeletion.deletion)
        self.pendingHistoryDeletion = nil
        selectedHistoryID = pendingHistoryDeletion.deletion.conversation.id
        HotkeyLogger.log(
            "history deletion undone id=\(pendingHistoryDeletion.deletion.conversation.id)"
        )
    }

    private func persistCurrentConversation() {
        historyStore.upsert(
            id: chat.conversationID,
            messages: chat.historySnapshot(),
            isSearchEnabled: chat.isSearchEnabled
        )
    }

    private func focusActiveSurface() {
        if isShowingHistory {
            focusHistorySearch()
        } else {
            focusComposer()
        }
    }

    private func focusHistorySearch() {
        isInputFocused = false
        DispatchQueue.main.async {
            guard isShowingHistory else { return }
            isHistorySearchFocused = true
        }
    }

    // MARK: - Transcript

    private var isTranscriptStatusVisible: Bool {
        switch newChatNoticePhase {
        case .hidden:
            return isProviderInitializing
        case .visible:
            return true
        case .exiting:
            return false
        }
    }

    @ViewBuilder
    private var transcriptStatusContent: some View {
        if newChatNoticePhase == .hidden {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(AssistantActionStyle.gray)
                Text(
                    "\(quickChatPreferences.provider.displayName) is still initialising"
                )
                .font(Self.chatBodyFont)
            }
        } else {
            Text("New chat started")
                .font(Self.chatBodyFont)
        }
    }

    private var transcriptStatus: some View {
        transcriptStatusContent
            .foregroundStyle(AssistantActionStyle.gray)
            .opacity(isTranscriptStatusVisible ? 1 : 0)
            .blur(
                radius: isTranscriptStatusVisible
                    ? 0
                    : StaggeredEntranceStyle.hiddenBlur
            )
            .scaleEffect(
                isTranscriptStatusVisible
                    ? 1
                    : StaggeredEntranceStyle.hiddenScale,
                anchor: .leading
            )
            .frame(height: isTranscriptStatusVisible ? 34 : 0, alignment: .center)
            .clipped()
            .allowsHitTesting(false)
            .animation(
                StaggeredEntranceStyle.animation,
                value: isTranscriptStatusVisible
            )
    }

    private var chatTranscript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if chat.messages.isEmpty || newChatNoticePhase != .hidden {
                        transcriptStatus
                    }

                    ForEach(chat.messages) { message in
                        VStack(alignment: .leading, spacing: 0) {
                            messageRow(
                                message,
                                streamingAssistant: chat.streamingAssistant
                            )
                        }
                            .id(message.id)
                            .onAppear {
                                performanceMonitor.noteTranscriptRowAppeared(message.id)
                            }
                            .onScrollVisibilityChange(threshold: 0.01) { visible in
                                if visible {
                                    performanceMonitor.visibleRowIDs.insert(message.id)
                                } else {
                                    performanceMonitor.visibleRowIDs.remove(message.id)
                                }
                            }
                            .onDisappear {
                                performanceMonitor.visibleRowIDs.remove(message.id)
                            }
                    }

                    // Sentinel for rare force sticks (send / load / re-pin).
                    // Streaming uses semantic positioning with a frame-coalesced
                    // correction rather than a scrollTo for every token.
                    Color.clear
                        .frame(height: 1)
                        .id(Self.transcriptBottomID)
                }
                .scrollTargetLayout()
                .padding(.horizontal, 22)
                .padding(.top, 22)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(
                    Self.editedAttachmentLayoutAnimation,
                    value: editingUserMessageID
                )
                .animation(
                    Self.editedAttachmentLayoutAnimation,
                    value: editedUserAttachments.map(\.id)
                )
            }
            .scrollIndicators(.automatic)
            // A semantic bottom position follows streaming growth until the user
            // scrolls, without globally anchoring unrelated size changes.
            .scrollPosition($transcriptScrollPosition)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .verticalScrollFade()
            .onScrollGeometryChange(for: TranscriptLayoutGeometry.self) { geometry in
                TranscriptLayoutGeometry(
                    conversationID: chat.conversationID,
                    contentHeight: Int(geometry.contentSize.height.rounded()),
                    viewportHeight: Int(geometry.containerSize.height.rounded())
                )
            } action: { _, geometry in
                guard !isShowingHistory else { return }
                performanceMonitor.noteTranscriptLayout(
                    contentHeight: geometry.contentHeight,
                    viewportHeight: geometry.viewportHeight
                )
                scheduleStreamingBottomFollow()
            }
            .onScrollPhaseChange { oldPhase, newPhase, context in
                handleTranscriptScrollPhase(
                    oldPhase: oldPhase,
                    newPhase: newPhase,
                    geometry: context.geometry
                )
            }
            // Discrete pin region only — continuous CGFloat distances fire every
            // pixel and are unnecessary for free-scroll smoothness.
            .onScrollGeometryChange(for: TranscriptPinRegion.self) { geometry in
                transcriptPinRegion(in: geometry)
            } action: { _, region in
                handleTranscriptPinRegion(region)
            }
            .onChange(of: forceStickGeneration) { _, _ in
                scheduleForceStickToBottom(proxy: proxy)
            }
            .onChange(of: chat.scrollTick) { _, _ in
                // Load / new-chat / explicit requestScrollToBottom while idle.
                // Never while streaming -- semantic positioning owns that path.
                guard isPinnedToBottom, !chat.isGenerating else { return }
                scheduleForceStickToBottom(proxy: proxy)
            }
            .onDisappear {
                resetTranscriptInteraction()
            }
        }
    }

    private func resetTranscriptInteraction() {
        cancelStreamingBottomFollow()
        isTranscriptScrolling = false
        lastTranscriptPointerLocation = nil
        hoveredUserMessageID = nil
        performanceMonitor.cancelScroll()
    }

    /// Coarse pin regions so geometry callbacks stay rare during free scroll.
    private enum TranscriptPinRegion: Equatable {
        /// Within re-pin distance of the bottom (including rubber-band past end).
        case nearBottom
        /// Anywhere else in the scrollable range.
        case awayFromBottom
    }

    private struct TranscriptLayoutGeometry: Equatable {
        let conversationID: UUID
        let contentHeight: Int
        let viewportHeight: Int
    }

    private func handleTranscriptScrollPhase(
        oldPhase: ScrollPhase,
        newPhase: ScrollPhase,
        geometry: ScrollGeometry
    ) {
        guard !isShowingHistory else { return }
        if newPhase == .tracking || newPhase == .interacting {
            transcriptScrollPosition.isPositionedByUser = true
            cancelStreamingBottomFollow()
        }

        let wasScrolling = oldPhase.isScrolling
        let isScrolling = newPhase.isScrolling
        guard wasScrolling != isScrolling else { return }
        isTranscriptScrolling = isScrolling

        let contentOffset = Int(
            (geometry.contentOffset.y + geometry.contentInsets.top).rounded()
        )
        let contentHeight = Int(geometry.contentSize.height.rounded())
        let viewportHeight = Int(geometry.containerSize.height.rounded())
        if isScrolling {
            lastTranscriptPointerLocation = NSEvent.mouseLocation
            hoveredUserMessageID = nil
            performanceMonitor.beginScroll(
                contentOffset: contentOffset,
                contentHeight: contentHeight,
                streamUpdates: chat.streamedTranscriptUpdateCount
            )
        } else {
            if transcriptDistanceFromBottom(in: geometry)
                <= Self.transcriptRepinThreshold {
                positionTranscriptAtBottom()
            }
            performanceMonitor.endScroll(
                messages: chat.messages,
                contentOffset: contentOffset,
                contentHeight: contentHeight,
                viewportHeight: viewportHeight,
                streamUpdates: chat.streamedTranscriptUpdateCount,
                isGenerating: chat.isGenerating
            )
        }
    }

    private func transcriptPinRegion(in geometry: ScrollGeometry) -> TranscriptPinRegion {
        let normalizedOffset = max(
            0,
            geometry.contentOffset.y + geometry.contentInsets.top
        )
        let maximumOffset = max(
            0,
            geometry.contentSize.height
                + geometry.contentInsets.top
                + geometry.contentInsets.bottom
                - geometry.containerSize.height
        )
        // Short content, or at/past the end — treat as bottom.
        guard maximumOffset > 1 else { return .nearBottom }
        let distance = max(0, maximumOffset - normalizedOffset)
        // Use unclamped distance so overscroll past the bottom stays "near".
        // (Clamping made rubber-band samples flap around the threshold.)
        return distance <= Self.transcriptRepinThreshold ? .nearBottom : .awayFromBottom
    }

    private func transcriptDistanceFromBottom(in geometry: ScrollGeometry) -> CGFloat {
        let normalizedOffset = max(
            0,
            geometry.contentOffset.y + geometry.contentInsets.top
        )
        let maximumOffset = max(
            0,
            geometry.contentSize.height
                + geometry.contentInsets.top
                + geometry.contentInsets.bottom
                - geometry.containerSize.height
        )
        return max(0, maximumOffset - normalizedOffset)
    }

    /// Pin bookkeeping only — no scrollTo, no logging on the scroll hot path.
    private func handleTranscriptPinRegion(_ region: TranscriptPinRegion) {
        switch region {
        case .awayFromBottom:
            // Content growth can transiently move the measured bottom without
            // any user input. Only genuine user positioning releases the pin.
            if isPinnedToBottom, transcriptScrollPosition.isPositionedByUser {
                isPinnedToBottom = false
            }
        case .nearBottom:
            if !isPinnedToBottom {
                isPinnedToBottom = true
            }
        }
    }

    /// One-shot stick for send / load / re-pin — not the streaming hot path.
    private func scheduleForceStickToBottom(proxy: ScrollViewProxy) {
        guard isPinnedToBottom else { return }
        guard !isForceStickScheduled else { return }
        isForceStickScheduled = true
        DispatchQueue.main.async {
            isForceStickScheduled = false
            guard isPinnedToBottom, !isShowingHistory else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            transaction.animation = nil
            withTransaction(transaction) {
                proxy.scrollTo(Self.transcriptBottomID, anchor: .bottom)
            }
        }
    }

    /// Jump to latest content (send / load / new chat) without re-entering the
    /// per-token scroll path.
    private func pinTranscriptToBottom() {
        isPinnedToBottom = true
        positionTranscriptAtBottom()
        forceStickGeneration &+= 1
    }

    private func positionTranscriptAtBottom() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        transaction.animation = nil
        withTransaction(transaction) {
            transcriptScrollPosition.scrollTo(edge: .bottom)
        }
    }

    private func scheduleStreamingBottomFollow() {
        guard !isShowingHistory, isPinnedToBottom, chat.isGenerating, !isTranscriptScrolling else {
            return
        }
        guard streamFollowTask == nil else { return }

        streamFollowGeneration &+= 1
        let generation = streamFollowGeneration
        streamFollowTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                return
            }
            guard !Task.isCancelled, generation == streamFollowGeneration else {
                return
            }
            streamFollowTask = nil
            guard !isShowingHistory, isPinnedToBottom, chat.isGenerating, !isTranscriptScrolling else {
                return
            }
            positionTranscriptAtBottom()
        }
    }

    private func cancelStreamingBottomFollow() {
        streamFollowGeneration &+= 1
        streamFollowTask?.cancel()
        streamFollowTask = nil
    }

    @ViewBuilder
    private func messageRow(
        _ message: ChatMessage,
        streamingAssistant: QuickChatStreamingAssistant?
    ) -> some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 7) {
                    let isEditing = editingUserMessageID == message.id
                    let attachments = isEditing
                        ? editedUserAttachments
                        : message.attachments
                    userMessageAttachmentStrip(
                        attachments,
                        isEditing: isEditing
                    )

                    if !message.content.isEmpty || editingUserMessageID == message.id {
                        HStack(alignment: .center, spacing: 12) {
                            userMessageActions(message)
                                .frame(
                                    width: Self.userMessageActionSlotWidth,
                                    alignment: .trailing
                                )
                            userMessageBubble(message)
                        }
                    } else if !attachments.isEmpty {
                        // Attachment-only turns still need an edit affordance.
                        userMessageActions(message)
                    }
                }
                .frame(maxWidth: 400, alignment: .trailing)
                .contentShape(Rectangle())
                .onHover { isHovering in
                    updateUserMessageHover(message.id, isHovering: isHovering)
                }
            }

        case .assistant:
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Group {
                        if let streamingAssistant,
                           streamingAssistant.id == message.id {
                            StreamingAssistantBody(
                                assistant: streamingAssistant,
                                expansionOverrides: $agentActivityExpansionOverrides,
                                automaticallyCollapsesAgentWork: quickChatPreferences
                                    .automaticallyCollapsesAgentWork,
                                alwaysCollapsesAgentWork: quickChatPreferences
                                    .alwaysCollapsesAgentWork,
                                onOpenLink: openSourceLink,
                                markdownResponse: { markdownResponse($0, isStreaming: true) }
                            )
                        } else {
                            assistantBody(message)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    Spacer(minLength: 24)
                }
                .padding(.trailing, 12)

                // Message actions only appear after the reply has fully finished.
                if !message.isStreaming, !message.content.isEmpty {
                    AssistantActionBar(
                        timestamp: message.timestamp,
                        responseMetrics: message.responseMetrics,
                        showsSearch: message.agentActivities.contains {
                            $0.kind == .search || $0.kind == .readPages
                        },
                        animatesEntrance: !chat.restoredMessageIDs.contains(message.id),
                        onCopy: { chat.copyMessage(message.id) },
                        onBranch: {
                            HotkeyLogger.log("branch action tapped id=\(message.id) (not wired)")
                        },
                        onSearch: {
                            HotkeyLogger.log(
                                "search action tapped id=\(message.id) sources=\(message.sources.count)"
                            )
                        },
                        sourcesPresented: Binding(
                            get: {
                                presentedSourcesMessageID == message.id
                            },
                            set: { isPresented in
                                if isPresented {
                                    presentedSourcesMessageID = message.id
                                } else if presentedSourcesMessageID == message.id {
                                    presentedSourcesMessageID = nil
                                }
                            }
                        ),
                        sources: message.sources,
                        onOpenSource: openSourceLink,
                        onRedo: {
                            pinTranscriptToBottom()
                            chat.regenerateMessage(message.id)
                            persistCurrentConversation()
                        }
                    )
                }
            }

        case .system:
            EmptyView()
        }
    }

    private func updateUserMessageHover(_ messageID: UUID, isHovering: Bool) {
        let pointerLocation = NSEvent.mouseLocation
        if isTranscriptScrolling {
            guard pointerLocation != lastTranscriptPointerLocation else { return }
        }
        lastTranscriptPointerLocation = pointerLocation

        if isHovering {
            hoveredUserMessageID = messageID
        } else if hoveredUserMessageID == messageID {
            hoveredUserMessageID = nil
        }
    }

    @ViewBuilder
    private func userMessageAttachmentStrip(
        _ attachments: [ChatAttachment],
        isEditing: Bool
    ) -> some View {
        if !attachments.isEmpty {
            let convertingIDs: Set<UUID> = isEditing
                ? convertingEditedAttachmentIDs
                : []
            let revealedIDs: Set<UUID> = isEditing
                ? revealedEditedAttachmentIDs
                : Set(attachments.map(\.id))
            let removeAction: ((UUID) -> Void)? = isEditing
                ? { id in removeEditedAttachment(id) }
                : nil

            AttachmentStrip(
                attachments: attachments,
                convertingIDs: convertingIDs,
                revealedIDs: revealedIDs,
                placement: .message,
                onRemove: removeAction
            )
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func userMessageActions(_ message: ChatMessage) -> some View {
        if editingUserMessageID == message.id {
            let retriesResponse = !hasUserMessageEditChanges
                && chat.shouldRetryUnchangedEdit(of: message.id)
            let canSubmit = hasUserMessageEditChanges || retriesResponse
            HStack(spacing: 12 * AssistantActionStyle.spacingScale) {
                Button {
                    submitUserMessageEdit(message.id)
                } label: {
                    UserMessageSystemActionIcon(systemName: "checkmark")
                }
                .buttonStyle(.plain)
                .disabled(
                    isProviderInitializing
                        || !convertingEditedAttachmentIDs.isEmpty
                )
                .help(
                    retriesResponse ? "Retry assistant response" : "Submit edit"
                )
                .accessibilityLabel(
                    retriesResponse
                        ? "Retry assistant response"
                        : "Submit edited message"
                )
                .opacity(canSubmit ? 1 : 0)
                .allowsHitTesting(canSubmit)
                .accessibilityHidden(!canSubmit)

                Button {
                    discardUserMessageEdit()
                } label: {
                    UserMessageSystemActionIcon(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("Discard edit")
                .accessibilityLabel("Discard message changes")
            }
        } else {
            let showsActions = hoveredUserMessageID == message.id
            let showsCopy = showsActions && !message.content.isEmpty
            HStack(spacing: 12 * AssistantActionStyle.spacingScale) {
                Button {
                    beginEditingUserMessage(message)
                } label: {
                    UserMessageSystemActionIcon(systemName: "pencil")
                }
                .buttonStyle(.plain)
                .help("Edit")
                .accessibilityLabel("Edit message")
                .opacity(showsActions ? 1 : 0)
                .blur(
                    radius: showsActions ? 0 : StaggeredEntranceStyle.hiddenBlur
                )
                .scaleEffect(
                    showsActions ? 1 : StaggeredEntranceStyle.hiddenScale
                )
                .animation(
                    StaggeredEntranceStyle.animation(index: 0),
                    value: showsActions
                )
                .allowsHitTesting(showsActions)

                Button {
                    chat.copyMessage(message.id)
                } label: {
                    AssistantActionIconView(icon: .copy)
                }
                .buttonStyle(.plain)
                .help("Copy")
                .accessibilityLabel("Copy message")
                .opacity(showsCopy ? 1 : 0)
                .blur(
                    radius: showsCopy ? 0 : StaggeredEntranceStyle.hiddenBlur
                )
                .scaleEffect(
                    showsCopy ? 1 : StaggeredEntranceStyle.hiddenScale
                )
                .animation(
                    StaggeredEntranceStyle.animation(index: 1),
                    value: showsCopy
                )
                .allowsHitTesting(showsCopy)
                .accessibilityHidden(!showsCopy)
            }
        }
    }

    @ViewBuilder
    private func userMessageBubble(_ message: ChatMessage) -> some View {
        if editingUserMessageID == message.id {
            InlineMessageEditor(
                text: $editedUserMessage,
                focusRequest: editFocusRequest,
                onPasteAttachments: pasteEditedMessageAttachments,
                onSubmit: { submitUserMessageEdit(message.id) },
                onCancel: discardUserMessageEdit
            )
                .frame(
                    width: editingUserBubbleWidth,
                    height: editingUserBubbleHeight,
                    alignment: .topLeading
                )
                .accessibilityLabel("Edit message")
                .clipped()
                .background {
                    RoundedRectangle(
                        cornerRadius: Self.bubbleCornerRadius,
                        style: .continuous
                    )
                    .fill(Self.userBubbleBackground)
                }
        } else {
            Text(message.content)
                .font(Self.chatBodyFont)
                .foregroundStyle(Self.userBubbleText)
                .multilineTextAlignment(.leading)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background {
                    RoundedRectangle(
                        cornerRadius: Self.bubbleCornerRadius,
                        style: .continuous
                    )
                    .fill(Self.userBubbleBackground)
                }
                .onGeometryChange(for: CGSize.self, of: \.size) { size in
                    userBubbleMeasurements.sizes[message.id] = size
                }
        }
    }

    private func beginEditingUserMessage(_ message: ChatMessage) {
        finalizeComposerMarkedText()
        cancelEditedAttachmentTasks()
        editFocusRequest.isActive = false
        editFocusRequest = InlineMessageFocusRequest()
        withAnimation(Self.editedAttachmentLayoutAnimation) {
            editingUserMessageID = message.id
            originalUserMessage = message.content
            originalUserAttachments = message.attachments
            editedUserMessage = message.content
            editedUserAttachments = message.attachments
            revealedEditedAttachmentIDs = Set(message.attachments.map(\.id))
            editingUserBubbleMinimumSize = userBubbleMeasurements.sizes[message.id] ?? .zero
        }
    }

    private func submitUserMessageEdit(_ messageID: UUID) {
        if !hasUserMessageEditChanges,
           !chat.shouldRetryUnchangedEdit(of: messageID) {
            discardUserMessageEdit()
            return
        }
        guard !isProviderInitializing,
              convertingEditedAttachmentIDs.isEmpty else {
            return
        }
        cancelEditedAttachmentTasks()
        let didSubmit = withAnimation(Self.editedAttachmentLayoutAnimation) {
            guard chat.editUserMessage(
                messageID,
                content: editedUserMessage,
                attachments: editedUserAttachments
            ) else { return false }
            persistCurrentConversation()
            resetUserMessageEditState()
            pinTranscriptToBottom()
            return true
        }
        if didSubmit {
            focusComposer()
        }
    }

    private var hasUserMessageEditChanges: Bool {
        editedUserMessage != originalUserMessage
            || editedUserAttachments.map(\.id)
                != originalUserAttachments.map(\.id)
    }

    private var preservedOriginalEditingBubbleSize: CGSize? {
        QuickChatUserMessageEditSizing.preservedSize(
            capturedSize: editingUserBubbleMinimumSize,
            originalText: originalUserMessage,
            editedText: editedUserMessage
        )
    }

    private var editingUserBubbleWidth: CGFloat {
        if let preservedOriginalEditingBubbleSize {
            return preservedOriginalEditingBubbleSize.width
        }
        let text = editedUserMessage.isEmpty ? " " : editedUserMessage
        let bounds = (text as NSString).boundingRect(
            with: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [
                .font: NSFont.systemFont(ofSize: Self.userBubbleFontSize)
            ]
        )
        let contentWidth = ceil(bounds.width)
            + 2 * Self.userBubbleHorizontalPadding
        return max(
            editingUserBubbleMinimumSize.width,
            min(Self.maximumUserBubbleWidth, contentWidth)
        )
    }

    private var editingUserBubbleHeight: CGFloat {
        if let preservedOriginalEditingBubbleSize {
            return preservedOriginalEditingBubbleSize.height
        }
        let text = editedUserMessage.isEmpty ? " " : editedUserMessage
        let contentWidth = max(
            1,
            editingUserBubbleWidth - 2 * Self.userBubbleHorizontalPadding
        )
        let bounds = (text as NSString).boundingRect(
            with: CGSize(
                width: contentWidth,
                height: CGFloat.greatestFiniteMagnitude
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [
                .font: NSFont.systemFont(ofSize: Self.userBubbleFontSize)
            ]
        )
        let contentHeight = ceil(bounds.height) + 16
        return max(editingUserBubbleMinimumSize.height, contentHeight)
    }

    private func discardUserMessageEdit() {
        cancelEditedAttachmentTasks()
        withAnimation(Self.editedAttachmentLayoutAnimation) {
            resetUserMessageEditState()
        }
        focusComposer()
    }

    private func resetUserMessageEditState() {
        editFocusRequest.isActive = false
        editingUserMessageID = nil
        originalUserMessage = ""
        originalUserAttachments = []
        editedUserMessage = ""
        editedUserAttachments = []
        revealedEditedAttachmentIDs = []
        editingUserBubbleMinimumSize = .zero
    }

    @ViewBuilder
    private func assistantBody(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            AgentActivityPanel(
                isExpanded: agentActivityExpandedBinding(for: message),
                activities: message.agentActivities,
                workStartedAt: message.agentWorkStartedAt ?? message.timestamp,
                workEndedAt: message.agentWorkEndedAt,
                isPreparingOpenCode: message.isPreparingOpenCode == true,
                automaticallyCollapses: quickChatPreferences.automaticallyCollapsesAgentWork,
                alwaysCollapses: quickChatPreferences.alwaysCollapsesAgentWork,
                hasResponse: message.isError || !message.content.isEmpty,
                onOpenLink: openSourceLink
            )

            if message.isError {
                Text(message.content)
                    .font(Self.chatBodyFont)
                    .foregroundStyle(.red.opacity(0.9))
                    .textSelection(.enabled)
            } else if !message.content.isEmpty {
                markdownResponse(message.content)
            }
        }
    }

    private struct StreamingAssistantBody<MarkdownContent: View>: View {
        let assistant: QuickChatStreamingAssistant
        @Binding var expansionOverrides: [UUID: Bool]
        let automaticallyCollapsesAgentWork: Bool
        let alwaysCollapsesAgentWork: Bool
        let onOpenLink: (URL) -> Void
        let markdownResponse: (String) -> MarkdownContent

        var body: some View {
            let message = assistant.displayedMessage
            VStack(alignment: .leading, spacing: 0) {
                AgentActivityPanel(
                    isExpanded: expandedBinding(for: message),
                    activities: message.agentActivities,
                    workStartedAt: message.agentWorkStartedAt ?? message.timestamp,
                    workEndedAt: message.agentWorkEndedAt,
                    isPreparingOpenCode: message.isPreparingOpenCode == true,
                    automaticallyCollapses: automaticallyCollapsesAgentWork,
                    alwaysCollapses: alwaysCollapsesAgentWork,
                    hasResponse: message.isError || !message.content.isEmpty,
                    onOpenLink: onOpenLink
                )

                if message.isError {
                    Text(verbatim: message.content)
                        .font(EmptyRectangleOverlay.chatBodyFont)
                        .foregroundStyle(.red.opacity(0.9))
                        .textSelection(.enabled)
                } else if !message.content.isEmpty {
                    markdownResponse(message.content)
                }
            }
        }

        private func expandedBinding(for message: ChatMessage) -> Binding<Bool> {
            Binding(
                get: {
                    if message.agentActivities.isEmpty,
                       message.agentWorkEndedAt == nil {
                        return true
                    }
                    return expansionOverrides[message.id]
                        ?? (!alwaysCollapsesAgentWork
                            && (message.agentWorkEndedAt == nil
                                || !automaticallyCollapsesAgentWork))
                },
                set: { isExpanded in
                    guard !message.agentActivities.isEmpty
                            || message.agentWorkEndedAt != nil else {
                        return
                    }
                    expansionOverrides[message.id] = isExpanded
                }
            )
        }
    }

    private func agentActivityExpandedBinding(
        for message: ChatMessage
    ) -> Binding<Bool> {
        Binding(
            get: {
                if message.agentActivities.isEmpty,
                   message.agentWorkEndedAt == nil {
                    return true
                }
                return agentActivityExpansionOverrides[message.id]
                    ?? (!quickChatPreferences.alwaysCollapsesAgentWork
                        && (message.agentWorkEndedAt == nil
                            || !quickChatPreferences.automaticallyCollapsesAgentWork))
            },
            set: {
                guard !message.agentActivities.isEmpty
                        || message.agentWorkEndedAt != nil else { return }
                agentActivityExpansionOverrides[message.id] = $0
            }
        )
    }

    private func markdownResponse(_ markdown: String, isStreaming: Bool = false) -> some View {
        Self.markdownContent(markdown, isStreaming: isStreaming) { url in
            openExternalLink(url, source: "markdown")
        }
    }

    private static func markdownContent(
        _ markdown: String,
        isStreaming: Bool,
        onOpenLink: @escaping (URL) -> Void
    ) -> some View {
        StructuredText(markdown, parser: QuickChatMarkdownParser(isStreaming: isStreaming))
            .font(Self.chatBodyFont)
            .foregroundStyle(.primary)
            .textual.structuredTextStyle(.gitHub)
            .textual.codeBlockStyle(QuickChatCodeBlockStyle())
            .textual.tableStyle(.overflow(relativeWidth: 1.8))
            .textual.overflowMode(.scroll)
            .textual.textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                onOpenLink(url)
                return .handled
            })
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    static func prewarmMarkdownRendering() {
        let host = NSHostingView(rootView: markdownContent(
            "# Heading\n\n**Text** and `code`.\n\n- Item\n\n```swift\nlet value = 1\n```",
            isStreaming: false,
            onOpenLink: { _ in }
        ))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 422)
        host.layoutSubtreeIfNeeded()
        // Let Textual's asynchronous highlighting finish before releasing the host.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            host.layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Composer

    /// Full-width input that grows vertically when files are attached.
    /// Slightly shorter chrome; text field keeps `.body` font size.
    /// See: https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:)
    private var chatComposer: some View {
        VStack(alignment: .leading, spacing: draftAttachments.isEmpty ? 0 : 8) {
            if !draftAttachments.isEmpty {
                AttachmentStrip(
                    attachments: draftAttachments,
                    convertingIDs: convertingAttachmentIDs,
                    revealedIDs: revealedDraftAttachmentIDs,
                    placement: .composer,
                    onRemove: removeAttachment
                )
            }

            ComposerControlRowLayout(spacing: 7) {
                Button(action: attachTapped) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Add files")
                .accessibilityLabel("Add files")

                ComposerTextEditor(
                    text: $draftMessage,
                    isFocused: isInputFocused,
                    isNavigatingPromptHistory: promptHistoryIndex != nil,
                    resetGeneration: composerResetGeneration,
                    controller: composerTextEditorController,
                    onFocusChange: { isInputFocused = $0 },
                    onMarkedTextChange: { composerHasMarkedText = $0 },
                    onHeightChange: updateComposerInputHeight,
                    onPasteAttachments: pasteAttachments,
                    onUserEdit: handleComposerUserEdit,
                    onSubmit: { intent in
                        handlePrimarySendAction(intent: intent)
                    },
                    onPreviousPrompt: recallPreviousPrompt,
                    onNextPrompt: recallNextPrompt,
                    onEscape: { _ = handleEscapeKey() }
                )
                .frame(maxWidth: .infinity)
                .frame(height: composerInputHeight)

                // A bit more space than the leading + inset so Max sits farther from send.
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: 6) {
                        SearchToolIndicator(
                            isVisible: quickChatPreferences.isSearchToolEnabled
                                && (chat.isSearchEnabled || isCommandHeld)
                        )
                        composerModelButton
                    }

                    Button {
                        handlePrimarySendAction(intent: .standard)
                    } label: {
                        sendButtonLabel
                    }
                    .buttonStyle(.plain)
                    .disabled(!sendButtonEnabled)
                    .help(sendButtonHelp)
                    .accessibilityLabel(sendButtonHelp)
                }
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .padding(.top, draftAttachments.isEmpty ? 6 : 0)
        .padding(.bottom, 6)
        .glassEffect(
            .regular.interactive(),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .animation(nil, value: draftMessage)
    }

    private var sendButtonHelp: String {
        switch sendButtonMode {
        case .send:
            if isPreparingAttachments {
                return "Converting attachments…"
            }
            return "Send"
        case .stop: return "Stop"
        case .queued: return "Queued — edit or Esc to cancel"
        }
    }

    /// Softer than body text, but not as washed out as placeholder/tertiary.
    private static let reasoningEffortLabelColor = Color.primary.opacity(0.42)

    private var composerModelButton: some View {
        ComposerModelButton(
            preferences: quickChatPreferences,
            reasoningEffort: Binding(
                get: { chat.reasoningEffort },
                set: { chat.setReasoningEffort($0) }
            ),
            dismissalGeneration: composerFocus.dismissalGeneration
        )
    }

    private struct SearchToolIndicator: View {
        let isVisible: Bool
        @Environment(\.isEnabled) private var isEnabled

        @State private var isPopoverPresented = false

        var body: some View {
            Image(systemName: "globe")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(EmptyRectangleOverlay.reasoningEffortLabelColor)
                .opacity(isVisible ? 1 : 0)
                .scaleEffect(isVisible ? 1 : 0.62)
                .blur(radius: isVisible ? 0 : 3)
                .frame(width: 14, height: 20)
                .contentShape(Rectangle())
                .allowsHitTesting(isVisible)
                .accessibilityHidden(!isVisible)
                .accessibilityLabel("Search tool enabled")
                .onHover { hovering in
                    isPopoverPresented = hovering && isVisible
                }
                .popover(
                    isPresented: $isPopoverPresented,
                    attachmentAnchor: .rect(.bounds),
                    arrowEdge: .bottom
                ) {
                    Text("Search tool enabled")
                        .font(.system(size: 13))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .animation(.smooth(duration: 0.18), value: isVisible)
                .onChange(of: isVisible) { _, visible in
                    if !visible {
                        isPopoverPresented = false
                    }
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { isPopoverPresented = false }
                }
        }
    }

    private struct ComposerModelButton: View {
        @Environment(\.isEnabled) private var isEnabled
        @ObservedObject var preferences: QuickChatPreferences
        @Binding var reasoningEffort: QuickChatReasoningEffort
        let dismissalGeneration: Int

        @State private var isPresented = false
        @State private var isHovering = false

        var body: some View {
            Button {
                isPresented.toggle()
            } label: {
                Text(reasoningEffort.title)
                    .font(EmptyRectangleOverlay.chatBodyFont)
                    .contentTransition(.numericText())
                    .animation(.easeOut(duration: 0.22), value: reasoningEffort)
                    .foregroundStyle(
                        isHovering
                            ? Color.primary
                            : EmptyRectangleOverlay.reasoningEffortLabelColor
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { isHovering = $0 }
            .popover(
                isPresented: $isPresented,
                attachmentAnchor: .rect(.bounds),
                arrowEdge: .bottom
            ) {
                ComposerModelPopover(
                    preferences: preferences,
                    reasoningEffort: $reasoningEffort
                )
            }
            .help("Provider, model, and reasoning effort")
            .accessibilityLabel(
                "Chat model settings, reasoning effort \(reasoningEffort.title)"
            )
            .onChange(of: dismissalGeneration) { _, _ in
                isPresented = false
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    isPresented = false
                    isHovering = false
                }
            }
        }
    }

    private struct ComposerModelPopover: View {
        @ObservedObject var preferences: QuickChatPreferences
        @Binding var reasoningEffort: QuickChatReasoningEffort

        private var providerBinding: Binding<String> {
            Binding(
                get: { preferences.provider.rawValue },
                set: {
                    if let provider = QuickChatProvider(rawValue: $0) {
                        preferences.provider = provider
                    }
                }
            )
        }

        private var effortBinding: Binding<String> {
            Binding(
                get: { reasoningEffort.rawValue },
                set: {
                    if let effort = QuickChatReasoningEffort(rawValue: $0) {
                        reasoningEffort = effort
                    }
                }
            )
        }

        private var modelBinding: Binding<String> {
            Binding(
                get: { preferences.currentModelID },
                set: { preferences.setModelID($0, for: preferences.provider) }
            )
        }

        var body: some View {
            VStack(spacing: 8) {
                settingRow("Provider") {
                    StableMenuPicker(
                        label: "Provider",
                        items: QuickChatProvider.allCases.map {
                            (id: $0.rawValue, title: $0.displayName)
                        },
                        selection: providerBinding
                    )
                    .frame(width: 180, alignment: .trailing)
                }

                settingRow("Model") {
                    if preferences.modelsForCurrentProvider.isEmpty {
                        Text(preferences.isLoadingOpenCodeModels ? "Loading…" : "Unavailable")
                            .foregroundStyle(.secondary)
                            .frame(width: 180, alignment: .trailing)
                    } else {
                        StableMenuPicker(
                            label: "Model",
                            items: preferences.modelsForCurrentProvider.map {
                                (id: $0.id, title: $0.pickerDisplayName)
                            },
                            selection: modelBinding
                        )
                        .frame(width: 180, alignment: .trailing)
                    }
                }

                settingRow("Effort") {
                    StableMenuPicker(
                        label: "Effort",
                        items: preferences.currentSupportedReasoningEfforts.map {
                            (id: $0.rawValue, title: $0.title)
                        },
                        selection: effortBinding
                    )
                    .frame(width: 180, alignment: .trailing)
                }
            }
            .padding(12)
            .frame(width: 280)
        }

        private func settingRow<Content: View>(
            _ label: String,
            @ViewBuilder content: () -> Content
        ) -> some View {
            HStack(spacing: 8) {
                Text(label)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                content()
            }
        }
    }

    private static let sendCircleSize: CGFloat = 25

    /// Fixed blue circle; only the inner glyph animates (snap play↔pause motion).
    private var sendButtonLabel: some View {
        ZStack {
            // Stable chrome — never resizes or moves with icon transitions.
            // Inactive is only slightly softer than full bubble blue (not aggressive).
            Circle()
                .fill(
                    (hasComposerContent && !isPreparingAttachments)
                        || sendButtonMode != .send
                        ? Self.sendButtonBlue
                        : Self.sendButtonBlue.opacity(0.78)
                )

            // Icons only — same spring + opacity/scale/blur as snap VideoPlaybackIcon.
            ZStack {
                switch sendButtonMode {
                case .send:
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Self.sendButtonIconWhite)
                        .transition(.sendButtonIcon)
                case .stop:
                    // Small rounded square stop glyph inside the same circle.
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Self.sendButtonIconWhite)
                        .transition(.sendButtonIcon)
                case .queued:
                    // Compact dark spinner that stays inside the fixed blue circle.
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.9)
                        .transition(.sendButtonIcon)
                }
            }
            // One box for every glyph, so none resizes the others mid-swap.
            .frame(width: Self.sendCircleSize, height: Self.sendCircleSize)
            .animation(Self.sendIconSpring, value: sendButtonMode)
        }
        .frame(width: Self.sendCircleSize, height: Self.sendCircleSize)
        .contentShape(Circle())
    }

    // MARK: - Actions

    private func handleEscapeKey() -> KeyPress.Result {
        if isSendQueued {
            clearQueuedSend()
            HotkeyLogger.log("queued send cancelled (Escape pressed)")
            return .handled
        }
        if editingUserMessageID != nil {
            discardUserMessageEdit()
            return .handled
        }
        if isShowingHistory {
            closeHistory(reason: "Escape")
            return .handled
        }
        HotkeyLogger.log("Escape pressed — hiding overlay")
        dismissOverlay()
        return .handled
    }

    private func updateComposerInputHeight(_ height: CGFloat) {
        guard abs(composerInputHeight - height) > 0.5 else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        transaction.animation = nil
        withTransaction(transaction) {
            composerInputHeight = height
        }
    }

    private func handleComposerUserEdit() {
        if isSendQueued {
            clearQueuedSend()
            HotkeyLogger.log("queued send cancelled (draft edited)")
        }
        if promptHistoryIndex != nil {
            resetPromptHistoryNavigation()
        }
    }

    private func clearComposerDraft() {
        draftMessage = ""
        composerHasMarkedText = false
        composerResetGeneration &+= 1
        updateComposerInputHeight(ComposerTextScrollView.minimumHeight)
    }

    private func clearQueuedSend() {
        isSendQueued = false
        queuedSubmitIntent = nil
    }

    private func finalizeComposerMarkedText() {
        guard let textView = composerTextEditorController.textView,
              textView.hasMarkedText() else { return }
        textView.commitMarkedTextForSubmission()
    }

    private func focusComposer() {
        guard !isShowingHistory else { return }
        isHistorySearchFocused = false
        isInputFocused = true
        DispatchQueue.main.async {
            guard !isShowingHistory,
                  let textView = composerTextEditorController.textView,
                  textView.isEditable,
                  let window = textView.window,
                  window.firstResponder !== textView else { return }
            window.makeFirstResponder(textView)
        }
    }

    private func attachTapped() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Attach"

        guard panel.runModal() == .OK else {
            focusComposer()
            return
        }
        addFileURLs(panel.urls)
        if !isInputFocused {
            focusComposer()
        }
    }

    private func handlePasteShortcut() {
        if editingUserMessageID != nil {
            guard pasteEditedMessageAttachments() else {
                NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                return
            }
            return
        }

        guard pasteAttachments() else {
            // Preserve ordinary text pasting by forwarding the standard action
            // to the focused field through AppKit's responder chain.
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            return
        }
        if isShowingHistory {
            closeHistory(reason: "attachment paste")
        } else if !isInputFocused {
            focusComposer()
        }
    }

    @discardableResult
    private func pasteAttachments() -> Bool {
        guard let payload = AttachmentPasteboardPayload.read() else {
            return false
        }

        switch payload {
        case .files(let fileURLs):
            HotkeyLogger.log(
                "attachment.paste files count=\(fileURLs.count) paths=\(fileURLs.map(\.lastPathComponent).joined(separator: ","))"
            )
            addFileURLs(fileURLs)
            return true

        case .image(let attachment):
            HotkeyLogger.log(
                "attachment.paste image-data \(attachment.runtimeLogSummary)"
            )
            appendDraftAttachments([attachment])
            return true
        }
    }

    private func deduplicatedFileAttachments(
        _ urls: [URL],
        excluding existingAttachments: [ChatAttachment]
    ) -> (attachments: [ChatAttachment], skippedDuplicates: [String]) {
        // `dedupeFileURL` survives HEIC→JPEG conversion, unlike `url`.
        let existingURLs = Set(
            existingAttachments.compactMap(\.dedupeFileURL)
        )
        let candidates = urls.filter(\.isFileURL).map(
            ChatAttachment.init(fileURL:)
        )
        var accepted: [ChatAttachment] = []
        var skippedDuplicates: [String] = []

        for attachment in candidates {
            if let url = attachment.dedupeFileURL,
               existingURLs.contains(url)
                || accepted.contains(where: { $0.dedupeFileURL == url }) {
                skippedDuplicates.append(url.lastPathComponent)
                continue
            }
            accepted.append(attachment)
        }
        return (accepted, skippedDuplicates)
    }

    private func addFileURLs(_ urls: [URL]) {
        let result = deduplicatedFileAttachments(
            urls,
            excluding: draftAttachments
        )
        let accepted = result.attachments

        if !result.skippedDuplicates.isEmpty {
            HotkeyLogger.log(
                "attachment.dedupe skipped=\(result.skippedDuplicates.joined(separator: ","))"
            )
        }

        appendDraftAttachments(accepted)
        HotkeyLogger.log(
            "attachment.add count=\(accepted.count) draftTotal=\(draftAttachments.count) converting=\(convertingAttachmentIDs.count)"
        )
        for attachment in accepted {
            HotkeyLogger.log("attachment.add.item \(attachment.runtimeLogSummary)")
        }
    }

    @discardableResult
    private func pasteEditedMessageAttachments() -> Bool {
        guard editingUserMessageID != nil,
              let payload = AttachmentPasteboardPayload.read() else {
            return false
        }

        switch payload {
        case .files(let urls):
            let result = deduplicatedFileAttachments(
                urls,
                excluding: editedUserAttachments
            )
            if !result.skippedDuplicates.isEmpty {
                HotkeyLogger.log(
                    "edit.attachment.dedupe skipped=\(result.skippedDuplicates.joined(separator: ","))"
                )
            }
            appendEditedAttachments(result.attachments)

        case .image(let attachment):
            appendEditedAttachments([attachment])
        }
        return true
    }

    private func appendEditedAttachments(_ attachments: [ChatAttachment]) {
        guard !attachments.isEmpty else { return }
        withAnimation(Self.editedAttachmentLayoutAnimation) {
            editedUserAttachments.append(contentsOf: attachments)
        }

        for (index, attachment) in attachments.enumerated() {
            DispatchQueue.main.asyncAfter(
                deadline: .now()
                    + StaggeredEntranceStyle.stagger * Double(index)
            ) {
                guard editedUserAttachments.contains(where: {
                    $0.id == attachment.id
                }) else { return }
                withAnimation(StaggeredEntranceStyle.animation) {
                    _ = revealedEditedAttachmentIDs.insert(attachment.id)
                }
            }

            if attachment.requiresJPEGConversion {
                startEditedAttachmentConversion(attachment)
            }
            HotkeyLogger.log(
                "edit.attachment.add \(attachment.runtimeLogSummary)"
            )
        }
    }

    private func startEditedAttachmentConversion(_ attachment: ChatAttachment) {
        let attachmentID = attachment.id
        editedAttachmentTasks[attachmentID]?.cancel()
        convertingEditedAttachmentIDs.insert(attachmentID)

        let task = Task { @MainActor in
            let result: Result<ChatAttachment, Error> = await Task.detached(
                priority: .userInitiated
            ) {
                Result {
                    try attachment.convertedToJPEGPreservingMetadata()
                }
            }.value

            guard !Task.isCancelled else { return }
            editedAttachmentTasks[attachmentID] = nil

            guard let attachmentIndex = editedUserAttachments.firstIndex(
                where: { $0.id == attachmentID }
            ) else {
                convertingEditedAttachmentIDs.remove(attachmentID)
                return
            }

            switch result {
            case .success(let converted):
                editedUserAttachments[attachmentIndex] = converted
                if let preview = converted.previewThumbnailData,
                   let image = NSImage(data: preview) {
                    AttachmentPreviewCache.store(
                        image,
                        forKey: converted.previewCacheKey
                    )
                }
                convertingEditedAttachmentIDs.remove(attachmentID)
                HotkeyLogger.log(
                    "edit.attachment.conversion.success \(converted.runtimeLogSummary)"
                )

            case .failure(let error):
                withAnimation(Self.editedAttachmentLayoutAnimation) {
                    editedUserAttachments.remove(at: attachmentIndex)
                    revealedEditedAttachmentIDs.remove(attachmentID)
                }
                convertingEditedAttachmentIDs.remove(attachmentID)
                HotkeyLogger.log(
                    "edit.attachment.conversion.failed id=\(attachmentID.uuidString.prefix(8)) error=\(error.localizedDescription)"
                )
            }
        }
        editedAttachmentTasks[attachmentID] = task
    }

    private func removeEditedAttachment(_ id: UUID) {
        guard let index = editedUserAttachments.firstIndex(where: {
            $0.id == id
        }) else { return }
        let attachment = editedUserAttachments[index]
        editedAttachmentTasks.removeValue(forKey: id)?.cancel()
        convertingEditedAttachmentIDs.remove(id)
        withAnimation(Self.editedAttachmentLayoutAnimation) {
            editedUserAttachments.remove(at: index)
            revealedEditedAttachmentIDs.remove(id)
        }
        HotkeyLogger.log(
            "edit.attachment.remove \(attachment.runtimeLogSummary) remaining=\(editedUserAttachments.count)"
        )
    }

    private func cancelEditedAttachmentTasks() {
        for task in editedAttachmentTasks.values {
            task.cancel()
        }
        editedAttachmentTasks.removeAll()
        convertingEditedAttachmentIDs.removeAll()
    }

    private func appendDraftAttachments(_ attachments: [ChatAttachment]) {
        guard !attachments.isEmpty else { return }
        draftAttachments.append(contentsOf: attachments)

        for (index, attachment) in attachments.enumerated() {
            DispatchQueue.main.asyncAfter(
                deadline: .now()
                    + StaggeredEntranceStyle.stagger * Double(index)
            ) {
                guard draftAttachments.contains(where: { $0.id == attachment.id }) else {
                    return
                }
                withAnimation(StaggeredEntranceStyle.animation) {
                    _ = revealedDraftAttachmentIDs.insert(attachment.id)
                }
            }

            if attachment.requiresJPEGConversion {
                startJPEGConversion(for: attachment)
                // Build a cheap HEIC tile preview under the spinner while the
                // full-resolution JPEG conversion continues off-main.
                if attachment.previewThumbnailData == nil {
                    ensurePreviewThumbnail(for: attachment.id)
                }
            } else {
                HotkeyLogger.log(
                    "attachment.ready \(attachment.runtimeLogSummary)"
                )
                // Non-HEIC images still need a small UI preview baked off-main
                // so scrolling the composer never re-decodes full files.
                if attachment.isImage, attachment.previewThumbnailData == nil {
                    ensurePreviewThumbnail(for: attachment.id)
                }
            }
        }
    }

    /// Generates `previewThumbnailData` off the main actor and merges it onto
    /// the **current** draft row (same id). Never replaces `url` / `imageData` /
    /// filename from a stale snapshot — that would clobber HEIC→JPEG results.
    private func ensurePreviewThumbnail(for attachmentID: UUID) {
        guard
            let attachment = draftAttachments.first(where: { $0.id == attachmentID }),
            attachment.isImage,
            attachment.previewThumbnailData == nil
        else {
            return
        }

        HotkeyLogger.log(
            "preview.generate.start id=\(attachmentID.uuidString.prefix(8)) name=\(attachment.filename)"
        )
        Task {
            let prepared = await Task.detached(priority: .userInitiated) {
                attachment.withGeneratedPreviewThumbnail()
            }.value

            await MainActor.run {
                guard
                    let index = draftAttachments.firstIndex(where: {
                        $0.id == attachmentID
                    })
                else {
                    HotkeyLogger.log(
                        "preview.generate.orphaned id=\(attachmentID.uuidString.prefix(8))"
                    )
                    return
                }

                let current = draftAttachments[index]
                // Another path already supplied a preview (e.g. conversion).
                if current.previewThumbnailData != nil {
                    HotkeyLogger.log(
                        "preview.generate.skipped id=\(attachmentID.uuidString.prefix(8)) reason=already-has-preview"
                    )
                    return
                }
                guard let preview = prepared.previewThumbnailData else {
                    HotkeyLogger.log(
                        "preview.generate.failed id=\(attachmentID.uuidString.prefix(8)) name=\(current.filename)"
                    )
                    return
                }

                // Merge preview only — keep whatever payload/filename is current
                // (may already be the converted JPEG while this HEIC task finishes).
                let merged = ChatAttachment(
                    id: current.id,
                    url: current.url,
                    imageData: current.imageData,
                    filename: current.filename,
                    isImage: current.isImage,
                    sourceFileURL: current.sourceFileURL,
                    previewThumbnailData: preview
                )
                draftAttachments[index] = merged
                if let image = NSImage(data: preview) {
                    AttachmentPreviewCache.store(
                        image,
                        forKey: merged.previewCacheKey
                    )
                }
                HotkeyLogger.log(
                    "preview.generate.done \(merged.runtimeLogSummary) previewBytes=\(preview.count)"
                )
            }
        }
    }

    /// Converts HEIC/HEIF drafts to full-resolution JPEG off the main thread,
    /// preserving metadata. The tile stays interactive (remove / middle-click)
    /// while a spinner overlays the thumbnail.
    private func startJPEGConversion(for attachment: ChatAttachment) {
        let attachmentID = attachment.id
        conversionTasks[attachmentID]?.cancel()
        convertingAttachmentIDs.insert(attachmentID)
        let inputBytes = attachment.payloadByteCount ?? -1
        HotkeyLogger.log(
            "conversion.start \(attachment.runtimeLogSummary) convertingCount=\(convertingAttachmentIDs.count)"
        )

        let startedAt = Date()
        let task = Task { @MainActor in
            let result: Result<(ChatAttachment, String), Error> = await Task.detached(
                priority: .userInitiated
            ) {
                Result {
                    let converted = try attachment.convertedToJPEGPreservingMetadata()
                    // Detailed ImageIO diagnostics stay off the main actor.
                    let detail = converted.runtimeLogSummaryDetailed()
                    return (converted, detail)
                }
            }.value

            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)

            // Cancelled via remove/clear — do not mutate draft state.
            if Task.isCancelled {
                HotkeyLogger.log(
                    "conversion.cancelled id=\(attachmentID.uuidString.prefix(8)) name=\(attachment.filename) elapsedMs=\(elapsedMs)"
                )
                return
            }

            conversionTasks[attachmentID] = nil

            // Dropped while converting — nothing left to update.
            guard draftAttachments.contains(where: { $0.id == attachmentID }) else {
                convertingAttachmentIDs.remove(attachmentID)
                HotkeyLogger.log(
                    "conversion.orphaned id=\(attachmentID.uuidString.prefix(8)) name=\(attachment.filename) elapsedMs=\(elapsedMs) (draft no longer has attachment)"
                )
                return
            }

            switch result {
            case .success(let (converted, detail)):
                if let index = draftAttachments.firstIndex(where: {
                    $0.id == attachmentID
                }) {
                    draftAttachments[index] = converted
                    if let preview = converted.previewThumbnailData,
                       let image = NSImage(data: preview) {
                        AttachmentPreviewCache.store(
                            image,
                            forKey: converted.previewCacheKey
                        )
                    }
                    let outBytes = converted.payloadByteCount ?? -1
                    HotkeyLogger.log(
                        "conversion.success \(detail) inBytes=\(inputBytes) outBytes=\(outBytes) elapsedMs=\(elapsedMs) hasPreview=\(converted.previewThumbnailData != nil) convertingRemaining=\(max(0, convertingAttachmentIDs.count - 1))"
                    )
                }
                convertingAttachmentIDs.remove(attachmentID)

            case .failure(let error):
                // Failed conversion must not leave a raw HEIC in the draft as
                // if it were ready. Drop the tile so the user can re-attach.
                HotkeyLogger.log(
                    "conversion.failed id=\(attachmentID.uuidString.prefix(8)) name=\(attachment.filename) elapsedMs=\(elapsedMs) error=\(error.localizedDescription)"
                )
                if let index = draftAttachments.firstIndex(where: {
                    $0.id == attachmentID
                }) {
                    draftAttachments.remove(at: index)
                }
                revealedDraftAttachmentIDs.remove(attachmentID)
                convertingAttachmentIDs.remove(attachmentID)
            }

            // Defensive: if a queue is still armed and nothing is preparing,
            // flush once generation is idle. (Attaching normally cancels the
            // queue via ID changes; this covers completion after generation.)
            if isSendQueued, !isPreparingAttachments, !chat.isGenerating {
                flushQueuedSend()
            }
        }
        conversionTasks[attachmentID] = task
    }

    private func cancelAllAttachmentConversions() {
        let cancelledIDs = conversionTasks.keys.map { String($0.uuidString.prefix(8)) }
        if !cancelledIDs.isEmpty {
            HotkeyLogger.log(
                "conversion.cancelAll count=\(cancelledIDs.count) ids=\(cancelledIDs.joined(separator: ","))"
            )
        }
        for (_, task) in conversionTasks {
            task.cancel()
        }
        conversionTasks.removeAll()
        convertingAttachmentIDs.removeAll()
    }

    private func removeAttachment(_ id: UUID) {
        guard let index = draftAttachments.firstIndex(where: { $0.id == id }) else {
            return
        }
        let attachment = draftAttachments[index]
        let wasConverting = convertingAttachmentIDs.contains(id)
        draftAttachments.remove(at: index)
        revealedDraftAttachmentIDs.remove(id)
        conversionTasks.removeValue(forKey: id)?.cancel()
        convertingAttachmentIDs.remove(id)
        HotkeyLogger.log(
            "attachment.remove \(attachment.runtimeLogSummary) wasConverting=\(wasConverting) draftRemaining=\(draftAttachments.count)"
        )
        focusComposer()
    }

    /// Shared by source pills and the sources popover so Command-click and
    /// panel dismissal always behave identically.
    private func openSourceLink(_ url: URL) {
        let keepsPanelOpen = NSEvent.modifierFlags.contains(.command)
        presentedSourcesMessageID = nil

        // Let AppKit tear down the native popover child window before opening
        // the browser or hiding its parent panel.
        DispatchQueue.main.async {
            openExternalLink(
                url,
                source: "source",
                keepsPanelOpen: keepsPanelOpen
            )
        }
    }

    private func openExternalLink(
        _ url: URL,
        source: String,
        keepsPanelOpen overrideKeepsPanelOpen: Bool? = nil
    ) {
        let keepsPanelOpen = overrideKeepsPanelOpen
            ?? NSEvent.modifierFlags.contains(.command)
        if keepsPanelOpen {
            onPreservePanelForExternalLink(true)
        }
        guard NSWorkspace.shared.open(url) else {
            if keepsPanelOpen {
                onPreservePanelForExternalLink(false)
            }
            HotkeyLogger.log("failed to open \(source) link host=\(url.host() ?? "?")")
            return
        }

        HotkeyLogger.log(
            "opened \(source) link host=\(url.host() ?? "?") keepPanel=\(keepsPanelOpen)"
        )
        if !keepsPanelOpen {
            dismissOverlay()
        }
    }

    private func dismissOverlay() {
        finalizeComposerMarkedText()
        presentedSourcesMessageID = nil
        onRequestDismiss()
    }

    private func startNewChatFromShortcut() {
        let isAlreadyInNewChat = !isShowingHistory
            && chat.messages.isEmpty
            && !hasComposerContent
            && editingUserMessageID == nil
        guard !isAlreadyInNewChat else {
            HotkeyLogger.log("⌘N ignored (already in a new chat)")
            return
        }
        startNewChat(reason: "⌘N", showsNotice: true)
    }

    private func startNewChat(reason: String, showsNotice: Bool) {
        if editingUserMessageID != nil {
            discardUserMessageEdit()
        }
        persistCurrentConversation()
        clearQueuedSend()
        presentedSourcesMessageID = nil
        pendingHistoryDeletion = nil
        isShowingHistory = false
        resetPromptHistoryNavigation()
        clearComposerDraft()
        draftAttachments = []
        revealedDraftAttachmentIDs = []
        cancelAllAttachmentConversions()
        agentActivityExpansionOverrides.removeAll()
        pinTranscriptToBottom()
        chat.startNewChat()
        if showsNotice {
            showNewChatStartedNotice()
        } else {
            cancelNewChatNotice()
        }
        focusComposer()
        HotkeyLogger.log("\(reason) new chat")
    }

    private func showNewChatStartedNotice() {
        newChatNoticeTask?.cancel()

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            newChatNoticePhase = .visible
        }

        newChatNoticeTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(450))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            newChatNoticePhase = .exiting

            do {
                try await Task.sleep(for: .seconds(StaggeredEntranceStyle.duration))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            newChatNoticePhase = .hidden
            newChatNoticeTask = nil
        }
    }

    private func cancelNewChatNotice() {
        newChatNoticeTask?.cancel()
        newChatNoticeTask = nil

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            newChatNoticePhase = .hidden
        }
    }

    /// Starts a fresh chat when the panel is reopened after long inactivity.
    private func startNewChatAfterInactivity() {
        let needsReset = !chat.messages.isEmpty
            || hasComposerContent
            || isShowingHistory
            || isSendQueued
        guard needsReset else {
            HotkeyLogger.log("auto inactivity new chat skipped (already empty)")
            return
        }
        startNewChat(reason: "auto inactivity", showsNotice: false)
    }

    private func handlePrimarySendAction(
        intent requestedIntent: QuickChatSubmitIntent
    ) {
        guard !isShowingHistory, !isProviderInitializing else { return }
        let canEnableSearch = quickChatPreferences.isSearchToolEnabled
            && (chat.isSearchEnabled || isCommandHeld)
        let intent = requestedIntent != .enableSearch || canEnableSearch
            ? requestedIntent
            : .standard
        switch sendButtonMode {
        case .stop:
            chat.stopGeneration()
            focusComposer()
        case .queued:
            if intent == .enableSearch {
                queuedSubmitIntent = .enableSearch
                HotkeyLogger.log("queued send upgraded to enable search")
            }
        case .send:
            if let textView = composerTextEditorController.textView,
               textView.hasMarkedText() {
                textView.commitMarkedTextForSubmission()
                DispatchQueue.main.async {
                    submitComposerContent(intent: intent)
                }
                return
            }
            submitComposerContent(intent: intent)
        }
    }

    private func submitComposerContent(intent: QuickChatSubmitIntent) {
        // Conversion gates immediate send; queue is only for "model busy".
        guard hasComposerContent, !isPreparingAttachments else { return }
        if chat.isGenerating {
            isSendQueued = true
            queuedSubmitIntent = intent
            HotkeyLogger.log("send queued while generating")
        } else {
            dispatchSend(
                trimmedDraft,
                attachments: draftAttachments,
                intent: intent
            )
        }
    }

    private func flushQueuedSend() {
        guard isSendQueued else { return }
        // Rare: conversion still running when generation ends (e.g. re-attached
        // and re-queued after an earlier conversion). Keep the queue armed.
        guard !isPreparingAttachments else {
            HotkeyLogger.log("queued send waiting for attachment conversion")
            return
        }
        isSendQueued = false
        let intent = queuedSubmitIntent ?? .standard
        queuedSubmitIntent = nil
        let text = trimmedDraft
        let attachments = draftAttachments
        guard !text.isEmpty || !attachments.isEmpty else {
            HotkeyLogger.log("queued send flushed but composer empty")
            return
        }
        HotkeyLogger.log("flushing queued send")
        dispatchSend(text, attachments: attachments, intent: intent)
    }

    private func dispatchSend(
        _ text: String,
        attachments: [ChatAttachment],
        intent: QuickChatSubmitIntent
    ) {
        // Sending always re-pins so the user sees their message and the reply.
        pinTranscriptToBottom()
        let imageCount = attachments.filter(\.isImage).count
        let fileCount = attachments.count - imageCount
        HotkeyLogger.log(
            "composer.send textChars=\(text.count) attachments=\(attachments.count) images=\(imageCount) files=\(fileCount) converting=\(convertingAttachmentIDs.count)"
        )
        for attachment in attachments {
            HotkeyLogger.log("composer.send.attachment \(attachment.runtimeLogSummary)")
        }

        if !text.isEmpty {
            promptHistory.append(text)
        }
        resetPromptHistoryNavigation()
        clearComposerDraft()
        draftAttachments = []
        revealedDraftAttachmentIDs = []
        cancelAllAttachmentConversions()
        // Clearing draft would cancel a queue via onChange — queue already cleared.
        chat.sendUserMessage(
            text,
            attachments: attachments,
            intent: intent
        )
        persistCurrentConversation()
        focusComposer()
    }

    /// Shell-style history: first Up snapshots the current draft, then walks older.
    private func recallPreviousPrompt() -> Bool {
        guard !promptHistory.isEmpty else { return false }

        if let currentIndex = promptHistoryIndex {
            promptHistoryIndex = max(0, currentIndex - 1)
        } else {
            draftBeforeHistoryNavigation = draftMessage
            promptHistoryIndex = promptHistory.count - 1
        }

        guard let promptHistoryIndex else { return false }
        draftMessage = promptHistory[promptHistoryIndex]
        return true
    }

    /// Down walks newer; moving past newest restores the pre-navigation draft.
    private func recallNextPrompt() -> Bool {
        guard let currentIndex = promptHistoryIndex else { return false }

        if currentIndex < promptHistory.count - 1 {
            promptHistoryIndex = currentIndex + 1
            if let promptHistoryIndex {
                draftMessage = promptHistory[promptHistoryIndex]
            }
        } else {
            promptHistoryIndex = nil
            draftMessage = draftBeforeHistoryNavigation
            draftBeforeHistoryNavigation = ""
        }
        return true
    }

    private func resetPromptHistoryNavigation() {
        promptHistoryIndex = nil
        draftBeforeHistoryNavigation = ""
    }
}

private struct QuickChatCodeBlockStyle: StructuredText.CodeBlockStyle {
    private static let background = DynamicColor(
        light: Color(red: 247 / 255, green: 247 / 255, blue: 249 / 255),
        dark: Color(red: 37 / 255, green: 38 / 255, blue: 42 / 255)
    )

    func makeBody(configuration: Configuration) -> some View {
        Overflow {
            configuration.label
                .textual.lineSpacing(.fontScaled(0.225))
                .textual.fontScale(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .monospaced()
                .padding(16)
                .background(
                    CodeBlockInteractionSurface(configuresScroller: true)
                )
        }
        .background(Self.background)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        // Textual excludes the rectangular overflow frame from its outer
        // selection overlay. Keep the clipped corners inside this panel.
        .background(CodeBlockInteractionSurface(configuresScroller: false))
        .textual.blockSpacing(.init(top: 0, bottom: 16))
    }
}

private struct CodeBlockInteractionSurface: NSViewRepresentable {
    let configuresScroller: Bool

    func makeNSView(context: Context) -> CodeBlockInteractionView {
        let view = CodeBlockInteractionView()
        view.configuresScroller = configuresScroller
        view.scheduleScrollerConfiguration()
        return view
    }

    func updateNSView(
        _ nsView: CodeBlockInteractionView,
        context: Context
    ) {
        nsView.configuresScroller = configuresScroller
        nsView.scheduleScrollerConfiguration()
    }
}

private final class CodeBlockInteractionView: NSView {
    var configuresScroller = false
    private weak var configuredScrollView: NSScrollView?
    private var isScrollerConfigurationScheduled = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleScrollerConfiguration()
    }

    override func mouseDown(with event: NSEvent) {}

    func scheduleScrollerConfiguration() {
        guard configuresScroller,
              !(configuredScrollView?.horizontalScroller is ThinCodeBlockScroller),
              !isScrollerConfigurationScheduled else { return }
        isScrollerConfigurationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isScrollerConfigurationScheduled = false
            guard self.configuresScroller else { return }
            self.configureEnclosingScroller()
        }
    }

    private func configureEnclosingScroller() {
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? NSScrollView,
               let existingScroller = scrollView.horizontalScroller {
                if existingScroller is ThinCodeBlockScroller {
                    configuredScrollView = scrollView
                    return
                }

                let scroller = ThinCodeBlockScroller(frame: existingScroller.frame)
                scroller.controlSize = existingScroller.controlSize
                scroller.knobStyle = existingScroller.knobStyle
                scrollView.horizontalScroller = scroller
                scrollView.tile()
                configuredScrollView = scrollView
                return
            }
            ancestor = view.superview
        }
    }
}

private final class ThinCodeBlockScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func drawKnob() {
        var knobRect = rect(for: .knob).insetBy(dx: 1, dy: 0)
        guard knobRect.width > 0, knobRect.height > 0 else { return }

        let thickness: CGFloat = 3
        knobRect.origin.y = knobRect.midY - thickness / 2
        knobRect.size.height = thickness

        NSColor.tertiaryLabelColor
            .withAlphaComponent(isHighlighted ? 0.78 : 0.58)
            .setFill()
        NSBezierPath(
            roundedRect: knobRect,
            xRadius: thickness / 2,
            yRadius: thickness / 2
        ).fill()
    }
}

private final class ComposerTextEditorController {
    weak var textView: ComposerNSTextView?
}

private struct ComposerTextEditor: NSViewRepresentable {
    @Binding var text: String

    let isFocused: Bool
    let isNavigatingPromptHistory: Bool
    let resetGeneration: Int
    let controller: ComposerTextEditorController
    let onFocusChange: (Bool) -> Void
    let onMarkedTextChange: (Bool) -> Void
    let onHeightChange: (CGFloat) -> Void
    let onPasteAttachments: () -> Bool
    let onUserEdit: () -> Void
    let onSubmit: (QuickChatSubmitIntent) -> Void
    let onPreviousPrompt: () -> Bool
    let onNextPrompt: () -> Bool
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            modelText: text,
            resetGeneration: resetGeneration,
            controller: controller
        )
    }

    func makeNSView(context: Context) -> ComposerTextScrollView {
        let scrollView = ComposerTextScrollView()
        controller.textView = scrollView.textView
        context.coordinator.scrollView = scrollView
        scrollView.textView.delegate = context.coordinator
        context.coordinator.isApplyingExternalText = true
        scrollView.textView.string = text
        context.coordinator.isApplyingExternalText = false
        scrollView.textView.setSelectedRange(
            NSRange(location: (text as NSString).length, length: 0)
        )
        updateConfiguration(
            scrollView,
            coordinator: context.coordinator
        )
        scrollView.invalidateTextLayout()
        return scrollView
    }

    func updateNSView(
        _ scrollView: ComposerTextScrollView,
        context: Context
    ) {
        scrollView.textView.isEditable = context.environment.isEnabled
        scrollView.textView.isSelectable = context.environment.isEnabled
        let modelTextChanged = context.coordinator.modelText != text
        let resetRequested = context.coordinator.resetGeneration
            != resetGeneration
        context.coordinator.text = $text
        updateConfiguration(
            scrollView,
            coordinator: context.coordinator
        )

        let shouldReplaceText = (
            scrollView.textView.string != text || resetRequested
        ) && (
            !scrollView.textView.hasMarkedText()
                || modelTextChanged
                || resetRequested
        )
        if shouldReplaceText {
            context.coordinator.isApplyingExternalText = true
            if scrollView.textView.hasMarkedText() {
                scrollView.textView.discardMarkedTextForReplacement()
            }
            scrollView.textView.string = text
            context.coordinator.isApplyingExternalText = false
            scrollView.textView.setSelectedRange(
                NSRange(location: (text as NSString).length, length: 0)
            )
            scrollView.textView.needsDisplay = true
            scrollView.invalidateTextLayout()
            scrollView.scrollSelectionToVisible()
        }
        context.coordinator.modelText = text
        context.coordinator.resetGeneration = resetGeneration
        scrollView.synchronizeFocus(isFocused && context.environment.isEnabled)
    }

    static func dismantleNSView(
        _ scrollView: ComposerTextScrollView,
        coordinator: Coordinator
    ) {
        scrollView.textView.delegate = nil
        scrollView.clearCallbacks()
        if coordinator.controller?.textView === scrollView.textView {
            coordinator.onMarkedTextChange?(false)
            coordinator.controller?.textView = nil
        }
        coordinator.scrollView = nil
    }

    private func updateConfiguration(
        _ scrollView: ComposerTextScrollView,
        coordinator: Coordinator
    ) {
        coordinator.onUserEdit = onUserEdit
        coordinator.onMarkedTextChange = onMarkedTextChange
        scrollView.onHeightChange = onHeightChange
        scrollView.textView.isNavigatingPromptHistory = isNavigatingPromptHistory
        scrollView.textView.onFocusChange = onFocusChange
        scrollView.textView.onPasteAttachments = onPasteAttachments
        scrollView.textView.onSubmit = onSubmit
        scrollView.textView.onPreviousPrompt = onPreviousPrompt
        scrollView.textView.onNextPrompt = onNextPrompt
        scrollView.textView.onEscape = onEscape
        scrollView.textView.onMarkedTextChange = {
            [weak coordinator, weak scrollView] textView, isMarked in
            coordinator?.onMarkedTextChange?(isMarked)
            if isMarked {
                coordinator?.onUserEdit?()
            } else {
                coordinator?.synchronizeText(from: textView)
            }
            textView.needsDisplay = true
            scrollView?.invalidateTextLayout()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var modelText: String
        var resetGeneration: Int
        weak var controller: ComposerTextEditorController?
        weak var scrollView: ComposerTextScrollView?
        var onUserEdit: (() -> Void)?
        var onMarkedTextChange: ((Bool) -> Void)?
        var isApplyingExternalText = false

        init(
            text: Binding<String>,
            modelText: String,
            resetGeneration: Int,
            controller: ComposerTextEditorController
        ) {
            self.text = text
            self.modelText = modelText
            self.resetGeneration = resetGeneration
            self.controller = controller
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if !textView.hasMarkedText() {
                synchronizeText(from: textView)
            }
            textView.needsDisplay = true
            scrollView?.invalidateTextLayout()
        }

        func synchronizeText(from textView: NSTextView) {
            guard !isApplyingExternalText,
                  text.wrappedValue != textView.string else { return }
            text.wrappedValue = textView.string
            modelText = textView.string
            onUserEdit?()
        }
    }
}

private final class ComposerTextScrollView: NSScrollView {
    static let minimumHeight: CGFloat = 26
    private static let maximumLineCount = 4

    let textView = ComposerNSTextView()
    var onHeightChange: ((CGFloat) -> Void)?

    private var needsTextLayout = true
    private var lastMeasuredWidth: CGFloat?
    private var pendingHeight: CGFloat?
    private var lastReportedHeight: CGFloat?
    private var isFocusSynchronizationScheduled = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .overlay
        hasHorizontalScroller = false
        hasVerticalScroller = false
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none

        let font = NSFont.systemFont(ofSize: 14)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        textView.font = font
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: Self.minimumHeight)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainerInset = NSSize(
            width: 2,
            height: max(0, (Self.minimumHeight - lineHeight) / 2)
        )
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.setAccessibilityLabel("Message")
        documentView = textView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateTextLayout()
    }

    func invalidateTextLayout() {
        needsTextLayout = true
        updateTextLayout()
    }

    func updateTextLayout() {
        let width = contentSize.width
        guard width > 0,
               let font = textView.font,
               let textContainer = textView.textContainer,
               let layoutManager = textView.layoutManager else { return }
        let widthChanged = lastMeasuredWidth.map { abs($0 - width) > 0.5 } ?? true
        guard needsTextLayout || widthChanged else { return }
        needsTextLayout = false
        lastMeasuredWidth = width

        if abs(textView.frame.width - width) > 0.5 {
            textView.setFrameSize(
                NSSize(width: width, height: max(textView.frame.height, contentSize.height))
            )
        }
        textContainer.containerSize = NSSize(
            width: max(1, width - textView.textContainerInset.width * 2),
            height: CGFloat.greatestFiniteMagnitude
        )
        layoutManager.ensureLayout(for: textContainer)

        let lineHeight = layoutManager.defaultLineHeight(for: font)
        var contentBottom = layoutManager.usedRect(for: textContainer).maxY
        var lineFragmentBottoms: [CGFloat] = []
        var glyphIndex = 0
        while glyphIndex < layoutManager.numberOfGlyphs,
              lineFragmentBottoms.count < Self.maximumLineCount {
            var effectiveRange = NSRange()
            let lineRect = layoutManager.lineFragmentRect(
                forGlyphAt: glyphIndex,
                effectiveRange: &effectiveRange
            )
            lineFragmentBottoms.append(lineRect.maxY)
            let nextGlyphIndex = NSMaxRange(effectiveRange)
            guard nextGlyphIndex > glyphIndex else { break }
            glyphIndex = nextGlyphIndex
        }

        if layoutManager.extraLineFragmentTextContainer === textContainer {
            let extraLineRect = layoutManager.extraLineFragmentRect
            contentBottom = max(contentBottom, extraLineRect.maxY)
            if lineFragmentBottoms.count < Self.maximumLineCount {
                lineFragmentBottoms.append(extraLineRect.maxY)
            }
        }

        let contentHeight = ceil(max(lineHeight, contentBottom))
        let verticalInsets = textView.textContainerInset.height * 2
        let fullHeight = ceil(contentHeight + verticalInsets)
        let maximumHeight = lineFragmentBottoms.count == Self.maximumLineCount
            ? ceil(
                lineFragmentBottoms[Self.maximumLineCount - 1]
                    + verticalInsets
            )
            : fullHeight
        let viewportHeight = min(
            maximumHeight,
            max(Self.minimumHeight, fullHeight)
        )
        let documentHeight = max(viewportHeight, fullHeight)

        if abs(textView.frame.height - documentHeight) > 0.5 {
            textView.setFrameSize(NSSize(width: width, height: documentHeight))
        }
        scheduleHeightChange(viewportHeight)
    }

    func scrollSelectionToVisible() {
        DispatchQueue.main.async { [weak textView] in
            guard let textView else { return }
            textView.scrollRangeToVisible(textView.selectedRange())
        }
    }

    func synchronizeFocus(_ focused: Bool) {
        textView.shouldBeFocused = focused && textView.isEditable
        guard let window = textView.window,
              (window.firstResponder === textView) != textView.shouldBeFocused,
              !isFocusSynchronizationScheduled else { return }
        isFocusSynchronizationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isFocusSynchronizationScheduled = false
            let textView = self.textView
            guard let window = textView.window else { return }
            if textView.shouldBeFocused && textView.isEditable {
                if window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
            } else if window.firstResponder === textView {
                window.makeFirstResponder(nil)
            }
        }
    }

    func clearCallbacks() {
        onHeightChange = nil
        textView.onFocusChange = nil
        textView.onPasteAttachments = nil
        textView.onSubmit = nil
        textView.onPreviousPrompt = nil
        textView.onNextPrompt = nil
        textView.onEscape = nil
        textView.onMarkedTextChange = nil
    }

    private func scheduleHeightChange(_ height: CGFloat) {
        if let lastReportedHeight,
           abs(lastReportedHeight - height) <= 0.5 {
            pendingHeight = nil
            return
        }
        if let pendingHeight, abs(pendingHeight - height) <= 0.5 {
            return
        }
        pendingHeight = height
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let pendingHeight = self.pendingHeight,
                  abs(pendingHeight - height) <= 0.5 else { return }
            self.pendingHeight = nil
            self.lastReportedHeight = height
            self.onHeightChange?(height)
        }
    }
}

private final class ComposerNSTextView: NSTextView {
    var shouldBeFocused = false
    var isNavigatingPromptHistory = false
    var onFocusChange: ((Bool) -> Void)?
    var onPasteAttachments: (() -> Bool)?
    var onSubmit: ((QuickChatSubmitIntent) -> Void)?
    var onPreviousPrompt: (() -> Bool)?
    var onNextPrompt: (() -> Bool)?
    var onEscape: (() -> Void)?
    var onMarkedTextChange: ((ComposerNSTextView, Bool) -> Void)?

    override var acceptsFirstResponder: Bool { isEditable && super.acceptsFirstResponder }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard isEditable, shouldBeFocused else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isEditable, self.shouldBeFocused else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard isEditable else { return false }
        let becameFirstResponder = super.becomeFirstResponder()
        if becameFirstResponder {
            onFocusChange?(true)
        }
        return becameFirstResponder
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFocusChange?(false)
        }
        return resigned
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func setMarkedText(
        _ string: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        super.setMarkedText(
            string,
            selectedRange: selectedRange,
            replacementRange: replacementRange
        )
        onMarkedTextChange?(self, hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChange?(self, hasMarkedText())
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let wasMarked = hasMarkedText()
        super.insertText(insertString, replacementRange: replacementRange)
        if wasMarked {
            onMarkedTextChange?(self, hasMarkedText())
        }
    }

    func commitMarkedTextForSubmission() {
        guard hasMarkedText() else { return }
        super.unmarkText()
        onMarkedTextChange?(self, false)
        inputContext?.discardMarkedText()
    }

    func discardMarkedTextForReplacement() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        super.unmarkText()
        onMarkedTextChange?(self, false)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), let font else { return }
        ("Message" as NSString).draw(
            at: textContainerOrigin,
            withAttributes: [
                .font: font,
                .foregroundColor: NSColor.placeholderTextColor,
            ]
        )
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let modifiers = event.modifierFlags.intersection([
            .shift,
            .control,
            .option,
            .command,
        ])
        switch event.keyCode {
        case 36, 76:
            if modifiers == .shift {
                insertNewline(nil)
            } else if modifiers.isEmpty {
                onSubmit?(.standard)
            } else if modifiers == .command {
                onSubmit?(.enableSearch)
            } else {
                super.keyDown(with: event)
            }
        case 126:
            guard modifiers.isEmpty else {
                super.keyDown(with: event)
                return
            }
            let selection = selectedRange()
            let textLength = (string as NSString).length
            let canContinueHistory = isNavigatingPromptHistory
                && NSMaxRange(selection) == textLength
            if selection.length == 0,
               (canContinueHistory || selection.location == 0),
               onPreviousPrompt?() == true {
                return
            }
            super.keyDown(with: event)
        case 125:
            guard modifiers.isEmpty else {
                super.keyDown(with: event)
                return
            }
            let selection = selectedRange()
            let textLength = (string as NSString).length
            if selection.length == 0,
               NSMaxRange(selection) == textLength,
               onNextPrompt?() == true {
                return
            }
            super.keyDown(with: event)
        case 48:
            guard let window else {
                super.keyDown(with: event)
                return
            }
            if modifiers.isEmpty {
                window.selectNextKeyView(self)
            } else if modifiers == .shift {
                window.selectPreviousKeyView(self)
            } else {
                super.keyDown(with: event)
            }
        case 53:
            onEscape?()
        default:
            super.keyDown(with: event)
        }
    }

    override func paste(_ sender: Any?) {
        guard onPasteAttachments?() != true else { return }
        super.paste(sender)
    }
}

/// Keeps the attachment button on the first input line while pinning the model
/// and send controls to the composer's bottom edge as the input grows.
private struct ComposerControlRowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard subviews.count == 3 else { return .zero }

        let leadingSize = subviews[0].sizeThatFits(.unspecified)
        let trailingSize = subviews[2].sizeThatFits(.unspecified)
        let idealInputSize = subviews[1].sizeThatFits(.unspecified)
        let width = proposal.width
            ?? leadingSize.width + idealInputSize.width + trailingSize.width
                + spacing * 2
        let inputWidth = max(
            0,
            width - leadingSize.width - trailingSize.width - spacing * 2
        )
        let inputSize = subviews[1].sizeThatFits(
            ProposedViewSize(width: inputWidth, height: nil)
        )

        return CGSize(
            width: width,
            height: max(
                leadingSize.height,
                max(inputSize.height, trailingSize.height)
            )
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count == 3 else { return }

        let leadingSize = subviews[0].sizeThatFits(.unspecified)
        let trailingSize = subviews[2].sizeThatFits(.unspecified)
        let inputWidth = max(
            0,
            bounds.width - leadingSize.width - trailingSize.width - spacing * 2
        )

        subviews[0].place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(
                width: leadingSize.width,
                height: leadingSize.height
            )
        )
        subviews[1].place(
            at: CGPoint(
                x: bounds.minX + leadingSize.width + spacing,
                y: bounds.minY
            ),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: inputWidth, height: nil)
        )
        subviews[2].place(
            at: CGPoint(x: bounds.maxX, y: bounds.maxY),
            anchor: .bottomTrailing,
            proposal: ProposedViewSize(
                width: trailingSize.width,
                height: trailingSize.height
            )
        )
    }
}

private struct HistoryBackspaceCapture: NSViewRepresentable {
    let isEnabled: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> HistoryBackspaceCaptureView {
        let view = HistoryBackspaceCaptureView()
        view.isEnabled = isEnabled
        view.action = action
        return view
    }

    func updateNSView(
        _ nsView: HistoryBackspaceCaptureView,
        context: Context
    ) {
        nsView.isEnabled = isEnabled
        nsView.action = action
    }

    static func dismantleNSView(
        _ nsView: HistoryBackspaceCaptureView,
        coordinator: ()
    ) {
        nsView.stopMonitoring()
    }
}

private struct CommandModifierCapture: NSViewRepresentable {
    let presentationGeneration: Int
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> CommandModifierCaptureView {
        let view = CommandModifierCaptureView()
        view.onChange = onChange
        view.resetForPresentation(generation: presentationGeneration)
        return view
    }

    func updateNSView(
        _ nsView: CommandModifierCaptureView,
        context: Context
    ) {
        nsView.onChange = onChange
        nsView.resetForPresentation(generation: presentationGeneration)
    }

    static func dismantleNSView(
        _ nsView: CommandModifierCaptureView,
        coordinator: ()
    ) {
        nsView.stopMonitoring()
    }
}

private final class CommandModifierCaptureView: NSView {
    var onChange: (Bool) -> Void = { _ in }

    private var eventMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var presentationGeneration: Int?
    private var gestureState = QuickChatCommandSearchGestureState()

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            stopMonitoring()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        startMonitoring()
    }

    func resetForPresentation(generation: Int) {
        guard presentationGeneration != generation else { return }
        presentationGeneration = generation
        gestureState.resetForPresentation(
            commandIsHeld: NSEvent.modifierFlags.contains(.command)
        )
        onChange(false)
    }

    func stopMonitoring() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        gestureState.resetForPresentation(commandIsHeld: false)
        onChange(false)
    }

    private func startMonitoring() {
        guard eventMonitor == nil, let window else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .flagsChanged
        ) { [weak self] event in
            guard let self,
                  self.window?.isVisible == true,
                  self.window?.isKeyWindow == true else {
                return event
            }
            self.updateCommandState(
                event.modifierFlags.contains(.command)
            )
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.updateCommandState(false)
        }
    }

    private func updateCommandState(_ isHeld: Bool) {
        let oldValue = gestureState.isCommandHeldForSearch
        gestureState.update(commandIsHeld: isHeld)
        let newValue = gestureState.isCommandHeldForSearch
        guard oldValue != newValue else { return }
        onChange(newValue)
    }
}

private final class HistoryBackspaceCaptureView: NSView {
    var isEnabled = false
    var action: () -> Void = {}
    private var eventMonitor: Any?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            stopMonitoring()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        startMonitoring()
    }

    func stopMonitoring() {
        guard let eventMonitor else { return }
        NSEvent.removeMonitor(eventMonitor)
        self.eventMonitor = nil
    }

    private func startMonitoring() {
        guard eventMonitor == nil else { return }

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown
        ) { [weak self] event in
            let deletionModifiers = event.modifierFlags.intersection(
                [.command, .control, .option]
            )
            guard
                let self,
                self.isEnabled,
                event.keyCode == 51,
                event.window === self.window,
                self.window?.isVisible == true,
                !self.isHidden,
                deletionModifiers.isEmpty || deletionModifiers == .command
            else {
                return event
            }

            HotkeyLogger.log("history Backspace captured for selected chat")
            self.action()
            return nil
        }
    }
}

// MARK: - Attachments

enum AttachmentPasteboardPayload {
    case files([URL])
    case image(ChatAttachment)

    static func read(
        from pasteboard: NSPasteboard = .general
    ) -> AttachmentPasteboardPayload? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        let fileURLs = (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) ?? []).compactMap { object -> URL? in
            if let url = object as? URL {
                return url
            }
            if let url = object as? NSURL {
                return url as URL
            }
            return nil
        }
        if !fileURLs.isEmpty {
            return .files(fileURLs)
        }
        guard let image = NSImage(pasteboard: pasteboard) else {
            return nil
        }
        guard let attachment = ChatAttachment(pastedImage: image) else {
            return nil
        }
        return .image(attachment)
    }
}

private enum AttachmentTilePresentation {
    case composer
    case sent
}

private enum EditableAttachmentStripPlacement: Equatable {
    case composer
    case message
}

private struct AttachmentStrip: View {
    let attachments: [ChatAttachment]
    let convertingIDs: Set<UUID>
    let revealedIDs: Set<UUID>
    let placement: EditableAttachmentStripPlacement
    let onRemove: ((UUID) -> Void)?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: placement == .message ? 9 : 2) {
                ForEach(attachments) { attachment in
                    AttachmentTile(
                        attachment: attachment,
                        size: 88,
                        presentation: placement == .composer
                            ? .composer
                            : .sent,
                        isConverting: convertingIDs.contains(attachment.id),
                        reservesRemovalOutset: placement == .composer,
                        onRemove: onRemove.map { remove in
                            { remove(attachment.id) }
                        }
                    )
                    .opacity(revealedIDs.contains(attachment.id) ? 1 : 0)
                    .blur(
                        radius: revealedIDs.contains(attachment.id)
                            ? 0
                            : StaggeredEntranceStyle.hiddenBlur
                    )
                    .scaleEffect(
                        revealedIDs.contains(attachment.id)
                            ? 1
                            : StaggeredEntranceStyle.hiddenScale
                    )
                    .allowsHitTesting(revealedIDs.contains(attachment.id))
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }
            }
            .frame(
                minWidth: placement == .message ? 400 : nil,
                alignment: placement == .message ? .trailing : .leading
            )
            .padding(.top, placement == .composer ? 2 : 0)
            .padding(.leading, placement == .composer ? 6 : 0)
            .padding(.trailing, placement == .composer ? 2 : 0)
        }
        .scrollIndicators(.never)
        .frame(
            maxWidth: placement == .message ? 400 : nil,
            alignment: .trailing
        )
        .horizontalScrollFade()
    }
}

private struct AttachmentTile: View {
    private static let removeButtonSize: CGFloat = 18
    private static let removeButtonOutset: CGFloat = 10
    private static let tileCornerRadius: CGFloat = 12
    private static let darkBorderColor = Color(
        red: 76.0 / 255.0,
        green: 76.0 / 255.0,
        blue: 76.0 / 255.0
    )
    private static let lightBorderColor = Color(
        red: 229.0 / 255.0,
        green: 229.0 / 255.0,
        blue: 230.0 / 255.0
    )
    private static let borderWidth: CGFloat = 1

    let attachment: ChatAttachment
    let size: CGFloat
    let presentation: AttachmentTilePresentation
    var isConverting: Bool = false
    var reservesRemovalOutset = true
    let onRemove: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    /// Resolved once per `previewCacheKey` so scroll/hover never re-decodes.
    @State private var resolvedPreview: NSImage?
    /// True when off-main generation could not produce a tile image.
    @State private var previewLoadFailed = false

    var body: some View {
        let removeButtonOutset = onRemove != nil && reservesRemovalOutset
            ? Self.removeButtonOutset
            : 0

        ZStack(alignment: .topLeading) {
            attachmentBody
                .frame(width: size, height: size)
                .clipShape(tileShape)
                .overlay {
                    if isConverting {
                        conversionOverlay
                    }
                }
                .overlay {
                    tileShape
                        .strokeBorder(
                            colorScheme == .dark
                                ? Self.darkBorderColor
                                : Self.lightBorderColor,
                            lineWidth: Self.borderWidth
                        )
                        .allowsHitTesting(false)
                }
                .offset(y: removeButtonOutset)

            // Remove stays available during conversion (hover X + middle-click).
            if isHovered, let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(removeButtonForeground)
                        .frame(
                            width: Self.removeButtonSize,
                            height: Self.removeButtonSize
                        )
                        .background {
                            Circle()
                                .fill(removeButtonBackground)
                        }
                }
                .buttonStyle(.plain)
                .help("Remove \(attachment.filename)")
                .accessibilityLabel("Remove \(attachment.filename)")
                .offset(
                    x: reservesRemovalOutset
                        ? size - Self.removeButtonSize / 2 - 2
                        : size - Self.removeButtonSize - 4,
                    y: reservesRemovalOutset
                        ? Self.removeButtonOutset + 2
                            - Self.removeButtonSize / 2
                        : 4
                )
            }
        }
        .frame(
            width: size + removeButtonOutset,
            height: size + removeButtonOutset,
            alignment: .topLeading
        )
        .background {
            if let onRemove {
                AttachmentMiddleClickCapture(action: onRemove)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(
            isConverting
                ? "Converting \(attachment.filename)…"
                : attachment.filename
        )
        .accessibilityValue(isConverting ? "Converting" : "")
        .task(id: attachment.previewCacheKey) {
            await resolvePreviewIfNeeded()
        }
    }

    private var tileShape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: Self.tileCornerRadius,
            style: .continuous
        )
    }

    private var conversionOverlay: some View {
        ZStack {
            Color.black.opacity(0.48)
            ProgressView()
                .controlSize(.regular)
                .tint(.white)
        }
        .clipShape(tileShape)
        .allowsHitTesting(false)
        .accessibilityLabel("Converting image")
    }

    private var removeButtonBackground: Color {
        colorScheme == .dark ? .white : .black
    }

    private var removeButtonForeground: Color {
        colorScheme == .dark ? .black : .white
    }

    @ViewBuilder
    private var attachmentBody: some View {
        if attachment.isImage {
            if let resolvedPreview {
                Image(nsImage: resolvedPreview)
                    .resizable()
                    .scaledToFill()
            } else {
                // Lightweight placeholder while the off-main preview is built.
                // Never call ImageIO / full-file decode from `body`.
                RoundedRectangle(
                    cornerRadius: Self.tileCornerRadius,
                    style: .continuous
                )
                .fill(genericFileBackground)
                .overlay {
                    if previewLoadFailed {
                        Image(systemName: "photo")
                            .font(.system(size: size >= 80 ? 22 : 16, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.7))
                    } else if !isConverting {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(attachment.displayName)
                    .font(.system(size: size >= 80 ? 11.5 : 10.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(size >= 80 ? 3 : 2)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 0)

                Text(attachment.displayExtension)
                    .font(.system(size: size >= 80 ? 10 : 9, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.72))
                    .lineLimit(1)
            }
            .padding(size >= 80 ? 10 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(genericFileBackground)
        }
    }

    private var genericFileBackground: Color {
        switch presentation {
        case .composer:
            // Light mode: match sent-tile gray (#F3F3F3) so chips read against
            // the glass/white composer chrome. Dark keeps the control fill.
            if colorScheme == .light {
                return Color(
                    red: 243.0 / 255.0,
                    green: 243.0 / 255.0,
                    blue: 243.0 / 255.0
                )
            }
            return Color(nsColor: .controlBackgroundColor).opacity(0.78)
        case .sent:
            return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.055)
        }
    }

    @MainActor
    private func resolvePreviewIfNeeded() async {
        previewLoadFailed = false
        guard attachment.isImage else {
            resolvedPreview = nil
            return
        }

        let key = attachment.previewCacheKey
        if let cached = AttachmentPreviewCache.image(forKey: key) {
            resolvedPreview = cached
            return
        }

        // Fast path: already-baked small JPEG on the model (no ImageIO).
        if let data = attachment.previewThumbnailData,
           let image = NSImage(data: data) {
            AttachmentPreviewCache.store(image, forKey: key)
            resolvedPreview = image
            return
        }

        // History / legacy attachments without a baked preview: decode once
        // off the main actor, then cache for the rest of the process lifetime.
        let snapshot = attachment
        let generated = await Task.detached(priority: .utility) {
            snapshot.withGeneratedPreviewThumbnail()
        }.value

        guard !Task.isCancelled else { return }

        if let data = generated.previewThumbnailData,
           let image = NSImage(data: data) {
            AttachmentPreviewCache.store(image, forKey: key)
            // Also cache under the generated key if payload identity differs.
            AttachmentPreviewCache.store(image, forKey: generated.previewCacheKey)
            resolvedPreview = image
            previewLoadFailed = false
        } else {
            resolvedPreview = nil
            previewLoadFailed = true
        }
    }
}

private struct AttachmentMiddleClickCapture: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> AttachmentMiddleClickView {
        let view = AttachmentMiddleClickView()
        view.action = action
        view.isInteractionEnabled = context.environment.isEnabled
        return view
    }

    func updateNSView(
        _ nsView: AttachmentMiddleClickView,
        context: Context
    ) {
        nsView.action = action
        nsView.isInteractionEnabled = context.environment.isEnabled
    }

    static func dismantleNSView(
        _ nsView: AttachmentMiddleClickView,
        coordinator: ()
    ) {
        nsView.stopMonitoring()
    }
}

private final class AttachmentMiddleClickView: NSView {
    var action: () -> Void = {}
    var isInteractionEnabled = true
    private var eventMonitor: Any?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            stopMonitoring()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        startMonitoring()
    }

    func stopMonitoring() {
        guard let eventMonitor else { return }
        NSEvent.removeMonitor(eventMonitor)
        self.eventMonitor = nil
    }

    private func startMonitoring() {
        guard eventMonitor == nil else { return }

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .otherMouseDown
        ) { [weak self] event in
            guard
                let self,
                self.isInteractionEnabled,
                event.buttonNumber == 2,
                event.window === self.window,
                self.window?.isVisible == true,
                !self.isHidden
            else {
                return event
            }

            let location = self.convert(event.locationInWindow, from: nil)
            guard
                self.bounds.contains(location),
                self.visibleRect.contains(location)
            else {
                return event
            }

            HotkeyLogger.log("middle-click captured inside editable attachment")
            self.action()
            return nil
        }
    }
}

// MARK: - Scroll fade

/// Native SwiftUI counterpart to shadcn's `scroll-fade` utility.
///
/// The edge masks grow over the first/last 96 points of scroll and use the
/// same default fade depth as shadcn: the smaller of 12% or 40 points.
///
/// Mask progress is frozen while the native scroll view is moving. Rebuilding
/// a SwiftUI mask during AppKit's rubber-band animation makes both edges hitch,
/// especially at 120Hz. We sample the settled geometry once scrolling becomes
/// idle instead, leaving the entire gesture and spring-back on the native path.
private struct VerticalScrollFadeModifier: ViewModifier {
    private static let revealDistance: CGFloat = 96

    @State private var progress = VerticalScrollFadeProgress()
    @State private var isScrollActive = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: VerticalScrollFadeProgress.self) { geometry in
                // A constant transform value also suppresses the geometry action
                // itself while tracking, decelerating, and springing at an edge.
                guard !isScrollActive else { return progress }
                return Self.fadeProgress(in: geometry)
            } action: { oldProgress, newProgress in
                guard !isScrollActive, oldProgress != newProgress else { return }
                progress = newProgress
            }
            .onScrollPhaseChange { oldPhase, newPhase, context in
                let wasActive = oldPhase.isScrolling
                let isActive = newPhase.isScrolling
                guard wasActive != isActive else { return }

                isScrollActive = isActive
                guard !isActive else { return }

                let settledProgress = Self.fadeProgress(in: context.geometry)
                guard progress != settledProgress else { return }
                progress = settledProgress
            }
            .mask {
                VerticalScrollFadeMask(progress: progress)
            }
    }

    private static func fadeProgress(in geometry: ScrollGeometry) -> VerticalScrollFadeProgress {
        let normalizedOffset = geometry.contentOffset.y + geometry.contentInsets.top
        let maximumOffset =
            geometry.contentSize.height
            + geometry.contentInsets.top
            + geometry.contentInsets.bottom
            - geometry.containerSize.height

        guard maximumOffset > 1 else {
            return VerticalScrollFadeProgress()
        }

        return VerticalScrollFadeProgress(
            top: min(1, max(0, normalizedOffset / revealDistance)),
            bottom: min(
                1,
                max(0, (maximumOffset - normalizedOffset) / revealDistance)
            )
        )
    }
}

private struct VerticalScrollFadeProgress: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

private struct VerticalScrollFadeMask: View {
    let progress: VerticalScrollFadeProgress

    var body: some View {
        GeometryReader { geometry in
            let fadeDepth = min(40, geometry.size.height * 0.12)

            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(1 - progress.top), location: 0),
                        .init(color: .black, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: fadeDepth)

                Rectangle()
                    .fill(.black)

                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(1 - progress.bottom), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: fadeDepth)
            }
        }
        .allowsHitTesting(false)
    }
}

private extension View {
    func verticalScrollFade() -> some View {
        modifier(VerticalScrollFadeModifier())
    }

    func horizontalScrollFade() -> some View {
        modifier(HorizontalScrollFadeModifier())
    }
}

/// Horizontal counterpart used by attachment strips. Each edge fades only
/// while more content remains hidden in that direction.
private struct HorizontalScrollFadeModifier: ViewModifier {
    private static let revealDistance: CGFloat = 96
    private static let progressSteps: CGFloat = 20

    @State private var progress = HorizontalScrollFadeProgress()

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: HorizontalScrollFadeProgress.self) { geometry in
                let normalizedOffset =
                    geometry.contentOffset.x + geometry.contentInsets.leading
                let maximumOffset =
                    geometry.contentSize.width
                    + geometry.contentInsets.leading
                    + geometry.contentInsets.trailing
                    - geometry.containerSize.width

                guard maximumOffset > 1 else {
                    return HorizontalScrollFadeProgress()
                }

                let leadingRaw = min(
                    1,
                    max(0, normalizedOffset / Self.revealDistance)
                )
                let trailingRaw = min(
                    1,
                    max(0, (maximumOffset - normalizedOffset) / Self.revealDistance)
                )
                return HorizontalScrollFadeProgress(
                    leading: quantizeFadeProgress(leadingRaw),
                    trailing: quantizeFadeProgress(trailingRaw)
                )
            } action: { oldProgress, newProgress in
                guard oldProgress != newProgress else { return }
                progress = newProgress
            }
            .mask(alignment: .center) {
                HorizontalScrollFadeMask(progress: progress)
            }
    }

    private func quantizeFadeProgress(_ value: CGFloat) -> CGFloat {
        (value * Self.progressSteps).rounded() / Self.progressSteps
    }
}

private struct HorizontalScrollFadeProgress: Equatable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
}

private struct HorizontalScrollFadeMask: View {
    let progress: HorizontalScrollFadeProgress

    var body: some View {
        GeometryReader { geometry in
            let fadeDepth = min(40, geometry.size.width * 0.12)

            HStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(
                            color: .black.opacity(1 - progress.leading),
                            location: 0
                        ),
                        .init(color: .black, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: fadeDepth)

                Rectangle()
                    .fill(.black)

                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(
                            color: .black.opacity(1 - progress.trailing),
                            location: 1
                        ),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: fadeDepth)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Agent activity

/// Header verb for the live work timer (`Reasoning for 2s`, `Searching for 2s`, …).
private enum AgentWorkPhase: Equatable {
    case preparingOpenCode
    case preparing
    case reasoning
    case searching
    case reading

    var progressiveLabel: String {
        switch self {
        case .preparingOpenCode: return "Preparing"
        case .preparing: return "Preparing"
        case .reasoning: return "Reasoning"
        case .searching: return "Searching"
        case .reading: return "Reading"
        }
    }

    static func current(
        activities: [QuickChatClient.AgentActivity],
        isPreparingOpenCode: Bool
    ) -> AgentWorkPhase {
        if let active = activities.last(where: { $0.status == .active }) {
            return phase(for: active.kind)
        }
        if let last = activities.last {
            return phase(for: last.kind)
        }
        return isPreparingOpenCode ? .preparingOpenCode : .preparing
    }

    private static func phase(
        for kind: QuickChatClient.ActivityKind
    ) -> AgentWorkPhase {
        switch kind {
        case .reasoning: return .reasoning
        case .search: return .searching
        case .readPages: return .reading
        }
    }
}

/// Step-by-step agent activity: tools + streamed model chain-of-thought.
private struct AgentActivityPanel: View {
    @Binding var isExpanded: Bool
    let activities: [QuickChatClient.AgentActivity]
    let workStartedAt: Date
    let workEndedAt: Date?
    let isPreparingOpenCode: Bool
    let automaticallyCollapses: Bool
    let alwaysCollapses: Bool
    let hasResponse: Bool
    let onOpenLink: (URL) -> Void

    init(
        isExpanded: Binding<Bool>,
        activities: [QuickChatClient.AgentActivity],
        workStartedAt: Date,
        workEndedAt: Date?,
        isPreparingOpenCode: Bool,
        automaticallyCollapses: Bool,
        alwaysCollapses: Bool,
        hasResponse: Bool,
        onOpenLink: @escaping (URL) -> Void
    ) {
        _isExpanded = isExpanded
        self.activities = activities
        self.workStartedAt = workStartedAt
        self.workEndedAt = workEndedAt
        self.isPreparingOpenCode = isPreparingOpenCode
        self.automaticallyCollapses = automaticallyCollapses
        self.alwaysCollapses = alwaysCollapses
        self.hasResponse = hasResponse
        self.onOpenLink = onOpenLink
    }

    private var workPhase: AgentWorkPhase {
        AgentWorkPhase.current(
            activities: activities,
            isPreparingOpenCode: isPreparingOpenCode && workEndedAt == nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            activityHeader

            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    if activities.isEmpty {
                        AgentActivityPlaceholder(
                            isStreaming: workEndedAt == nil,
                            isPreparingOpenCode: isPreparingOpenCode
                        )
                    } else {
                        ForEach(Array(activities.enumerated()), id: \.element.id) { index, activity in
                            AgentActivityStep(
                                activity: activity,
                                showsConnector: index < activities.count - 1,
                                onOpenLink: onOpenLink
                            )
                        }
                    }
                }
                .padding(.top, 12)
                // Tool/CoT row inserts stay non-animated; header verb animates itself.
                .transaction { transaction in
                    if !activities.isEmpty {
                        transaction.disablesAnimations = true
                        transaction.animation = nil
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.bottom, hasResponse ? 16 : 0)
        .onChange(of: workEndedAt) { oldValue, newValue in
            guard automaticallyCollapses || alwaysCollapses,
                  oldValue == nil,
                  newValue != nil else { return }
            setExpanded(false)
        }
        .onChange(of: alwaysCollapses) { _, isAlwaysCollapsed in
            guard isAlwaysCollapsed else { return }
            setExpanded(false)
        }
    }

    @ViewBuilder
    private var activityHeader: some View {
        if let workEndedAt {
            activityHeaderButton(
                phase: workPhase,
                finished: true,
                seconds: elapsedSeconds(at: workEndedAt)
            )
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                activityHeaderButton(
                    phase: workPhase,
                    finished: false,
                    seconds: elapsedSeconds(at: context.date)
                )
            }
        }
    }

    private func activityHeaderButton(
        phase: AgentWorkPhase,
        finished: Bool,
        seconds: Int
    ) -> some View {
        let timingLabel = finished ? "Answered in " : "\(phase.progressiveLabel) for "
        let accessibilityTitle = "\(timingLabel)\(seconds)s"

        return Button {
            setExpanded(!isExpanded)
        } label: {
            HStack(spacing: 7) {
                HStack(spacing: 0) {
                    Text(timingLabel)
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.22), value: timingLabel)
                    Text("\(seconds)")
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(seconds)))
                        .animation(.easeOut(duration: 0.22), value: seconds)
                    Text("s")
                }
                ZStack {
                    Image(systemName: "chevron.down")
                        .opacity(isExpanded ? 1 : 0)
                    Image(systemName: "chevron.right")
                        .opacity(isExpanded ? 0 : 1)
                }
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 12, height: 18)
                .offset(y: isExpanded ? 1 : 0.25)
            }
            .font(.system(size: 13.5))
            .foregroundStyle(Color.secondary.opacity(0.72))
            .frame(height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }

    private func elapsedSeconds(at date: Date) -> Int {
        Int(max(0, date.timeIntervalSince(workStartedAt)).rounded(.down))
    }

    private func setExpanded(_ expanded: Bool) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        transaction.scrollContentOffsetAdjustmentBehavior = .disabled
        withTransaction(transaction) {
            isExpanded = expanded
        }
    }
}

private struct AgentActivityPlaceholder: View {
    let isStreaming: Bool
    let isPreparingOpenCode: Bool

    private var label: String {
        guard isStreaming else { return "Response prepared" }
        return "Preparing"
    }

    var body: some View {
        HStack(spacing: 9) {
            if isStreaming {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(1.4)
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 14, weight: .regular))
                    .frame(width: 18, height: 18)
            }

            Text(label)
                .font(.system(size: 13.5))
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.22), value: label)
        }
        .foregroundStyle(.secondary)
    }
}

private struct AgentActivityStep: View {
    let activity: QuickChatClient.AgentActivity
    let showsConnector: Bool
    let onOpenLink: (URL) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(iconColor)
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(activity.title)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)

                    if activity.status == .active {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }

                if activity.kind == .reasoning, !activity.content.isEmpty {
                    Text(activity.content)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary.opacity(0.92))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !activity.details.isEmpty {
                    AgentActivityFlowLayout(spacing: 6) {
                        ForEach(Array(activity.details.enumerated()), id: \.offset) { _, detail in
                            detailBadge(detail)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, showsConnector ? 22 : 0)
        .overlay(alignment: .topLeading) {
            if showsConnector {
                GeometryReader { geometry in
                    Rectangle()
                        .fill(Color.secondary.opacity(0.22))
                        .frame(
                            width: 1,
                            height: max(0, geometry.size.height - 38)
                        )
                        // Ten-point gaps below this icon and above the next.
                        .offset(x: 8.5, y: 28)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var iconName: String {
        if activity.status == .failed {
            return "exclamationmark.triangle"
        }
        switch activity.kind {
        case .search:
            return "magnifyingglass"
        case .readPages:
            return "doc.text.magnifyingglass"
        case .reasoning:
            return "brain"
        }
    }

    private var iconColor: Color {
        activity.status == .failed ? .red.opacity(0.78) : .secondary
    }

    @ViewBuilder
    private func detailBadge(_ detail: String) -> some View {
        if let url = webURL(detail) {
            Button {
                onOpenLink(url)
            } label: {
                detailBadgeLabel(detailLabel(detail))
            }
            .buttonStyle(.plain)
            .help(url.absoluteString)
            .accessibilityLabel("Open \(detailLabel(detail))")
        } else {
            detailBadgeLabel(detail)
                .help(detail)
        }
    }

    private func detailBadgeLabel(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 12.25, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            }
            .contentShape(Capsule(style: .continuous))
    }

    private func webURL(_ detail: String) -> URL? {
        guard
            let url = URL(string: detail),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            url.host() != nil
        else {
            return nil
        }
        return url
    }

    private func detailLabel(_ detail: String) -> String {
        guard
            let url = URL(string: detail),
            let host = url.host(),
            !host.isEmpty
        else {
            return detail
        }
        return host
    }
}

/// Small wrapping layout for query and source badges.
private struct AgentActivityFlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maximumWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0, currentX + size.width > maximumWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }

        let width = maximumWidth.isFinite
            ? maximumWidth
            : max(0, currentX - spacing)
        return CGSize(width: width, height: currentY + rowHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX, currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Send button modes / transitions

private enum SendButtonMode: Equatable {
    case send
    case stop
    case queued
}

/// Snap `VideoPlaybackIconTransition`: fade + scale 0.25 + blur 4.
private struct SendButtonIconTransition: ViewModifier {
    let isVisible: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .scaleEffect(isVisible ? 1 : 0.25)
            .blur(radius: isVisible ? 0 : 4)
    }
}

private enum QuickChatContentTransitionStyle {
    static let opacityAnimation = Animation.timingCurve(
        0.26,
        0.08,
        0.25,
        1,
        duration: 0.08
    )
    static let defaultAnimation = Animation.timingCurve(
        0.26,
        0.08,
        0.25,
        1,
        duration: 0.16
    )
}

private extension AnyTransition {
    static var quickChatContent: AnyTransition {
        .opacity
            .animation(QuickChatContentTransitionStyle.opacityAnimation)
    }

    static var sendButtonIcon: AnyTransition {
        .modifier(
            active: SendButtonIconTransition(isVisible: false),
            identity: SendButtonIconTransition(isVisible: true)
        )
    }
}

// MARK: - Panel

/// Borderless panels are not keyable by default; override so the TextField can focus.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Borderless floating panel that sits above other apps, with no traffic lights.
@MainActor
final class OverlayPanelController {
    private var panel: NSPanel?
    private var webController: QuickChatWebController?
    private var lastInactivityGeneration = 0
    private var panelDidBecomeKeyObserver: NSObjectProtocol?
    private var panelDidResignKeyObserver: NSObjectProtocol?
    private var externalLinkFocusPolicy = ExternalLinkFocusPolicy.none
    private var externalLinkFocusArmTask: Task<Void, Never>?
    private var externalLinkFocusArmGeneration = 0
    private let composerFocus = OverlayComposerFocus()
    private var panelSizeObservation: AnyCancellable?
    private var lastForeignPromptContext = QuickChatCapturedPromptContext.empty
    var onRequestDismiss: (() -> Void)?

    init() {
        let preferences = QuickChatPreferences.shared
        panelSizeObservation = Publishers.CombineLatest(
            preferences.$windowWidth,
            preferences.$windowHeight
        )
        .dropFirst()
        .sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let panel = self.panel else { return }
                self.positionCentered(panel)
            }
        }
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func shouldDismissAfterApplicationResign() -> Bool {
        !QuickChatPreferences.shared.keepsWindowOpenForDebugging
            && !preservesVisibilityForFocusLoss()
    }

    /// Debug keep-open ignores indirect UI dismissal requests. Cmd+Cmd bypasses
    /// this method, while Escape has its own focused-window path below.
    func requestDismiss() {
        guard !QuickChatPreferences.shared.keepsWindowOpenForDebugging else { return }
        onRequestDismiss?()
    }

    func requestEscapeDismiss() {
        guard panel?.isKeyWindow == true else { return }
        onRequestDismiss?()
    }

    deinit {
        externalLinkFocusArmTask?.cancel()
        if let panelDidBecomeKeyObserver {
            NotificationCenter.default.removeObserver(panelDidBecomeKeyObserver)
        }
        if let panelDidResignKeyObserver {
            NotificationCenter.default.removeObserver(panelDidResignKeyObserver)
        }
    }

    func prewarm() {
        let startedAt = Date()
        _ = makePanelIfNeeded()
        HotkeyLogger.log(
            "perf.ui.panel.prewarm ms=\(HotkeyLogger.ms(since: startedAt))"
        )
    }

    func show() {
        let showStartedAt = Date()
        HotkeyLogger.log("OverlayPanelController.show()")
        let foregroundApplication = NSWorkspace.shared.frontmostApplication
        let panel = makePanelIfNeeded()
        positionCentered(panel)
        // This is a nonactivating panel, so the user's current app and any
        // background Super Settings window keep their existing ordering.
        panel.orderFrontRegardless()
        let orderMilliseconds = HotkeyLogger.ms(since: showStartedAt)
        if let capturedContext = QuickChatPromptContextCapture.capture(
            application: foregroundApplication
        ) {
            lastForeignPromptContext = capturedContext
        }
        panel.makeKeyAndOrderFront(nil)
        if let webView = webController?.webView {
            panel.makeFirstResponder(webView)
        }
        composerFocus.requestFocus(promptContext: lastForeignPromptContext)
        webController?.presented(
            context: lastForeignPromptContext,
            reset: composerFocus.inactivityNewChatGeneration != lastInactivityGeneration,
            commandHeld: NSEvent.modifierFlags.contains(.command)
        )
        lastInactivityGeneration = composerFocus.inactivityNewChatGeneration
        HotkeyLogger.log(
            "Panel ordered front. isVisible=\(panel.isVisible) frame=\(NSStringFromRect(panel.frame)) level=\(panel.level.rawValue) focusGen=\(composerFocus.generation) orderMs=\(orderMilliseconds) ms=\(HotkeyLogger.ms(since: showStartedAt))"
        )
    }

    func hide() {
        HotkeyLogger.log("OverlayPanelController.hide() isVisible=\(panel?.isVisible == true)")
        setPreservesVisibilityAfterExternalLink(false)
        composerFocus.prepareForPanelHide()
        webController?.hidden()
        panel?.childWindows?.forEach { $0.orderOut(nil) }
        panel?.orderOut(nil)
    }

    func setVisible(_ visible: Bool) {
        HotkeyLogger.log("OverlayPanelController.setVisible(\(visible))")
        if visible {
            show()
        } else {
            hide()
        }
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel {
            HotkeyLogger.log("Reusing existing NSPanel")
            return panel
        }

        HotkeyLogger.log("Creating KeyablePanel")
        let hosting = QuickChatWebController()
        hosting.model.onDismiss = { [weak self] in self?.requestDismiss() }
        hosting.model.onEscapeDismiss = { [weak self] in self?.requestEscapeDismiss() }
        hosting.model.onPreserveForLink = { [weak self] preserves in
            self?.setPreservesVisibilityAfterExternalLink(preserves)
        }
        webController = hosting
        hosting.view.frame = NSRect(origin: .zero, size: EmptyRectangleOverlay.size)
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor

        let panel = KeyablePanel(
            contentRect: hosting.view.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = hosting
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.worksWhenModal = true
        panel.animationBehavior = .none
        panelDidBecomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.setPreservesVisibilityAfterExternalLink(false)
            }
        }
        // A nonactivating panel does not produce an app-resign notification
        // when the user clicks away, so dismiss it when the panel loses key.
        panelDidResignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            DispatchQueue.main.async {
                self?.webController?.model.updateCommand(false)
                guard let self,
                      let panel,
                      panel.isVisible,
                      !panel.isKeyWindow,
                      panel.attachedSheet == nil,
                      NSApp.modalWindow == nil,
                      panel.childWindows?.contains(where: \.isKeyWindow) != true else {
                    return
                }
                guard self.shouldDismissAfterApplicationResign() else { return }
                self.requestDismiss()
            }
        }

        if let contentView = panel.contentView {
            contentView.wantsLayer = true
            contentView.layer?.backgroundColor = NSColor.clear.cgColor
            contentView.layer?.cornerRadius = EmptyRectangleOverlay.cornerRadius
            contentView.layer?.masksToBounds = true
            contentView.layer?.cornerCurve = .continuous
        }

        self.panel = panel
        return panel
    }

    private func setPreservesVisibilityAfterExternalLink(_ preserves: Bool) {
        externalLinkFocusArmGeneration &+= 1
        externalLinkFocusArmTask?.cancel()
        externalLinkFocusArmTask = nil
        guard preserves else {
            externalLinkFocusPolicy = .none
            return
        }

        externalLinkFocusPolicy = .armed
        let generation = externalLinkFocusArmGeneration
        externalLinkFocusArmTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  externalLinkFocusArmGeneration == generation else { return }
            externalLinkFocusArmTask = nil
            if externalLinkFocusPolicy == .armed {
                externalLinkFocusPolicy = .none
            }
        }
    }

    private func preservesVisibilityForFocusLoss() -> Bool {
        switch externalLinkFocusPolicy {
        case .none:
            return false
        case .armed:
            externalLinkFocusArmGeneration &+= 1
            externalLinkFocusArmTask?.cancel()
            externalLinkFocusArmTask = nil
            externalLinkFocusPolicy = .preserving
            return true
        case .preserving:
            return true
        }
    }

    private enum ExternalLinkFocusPolicy {
        case none
        case armed
        case preserving
    }

    private func positionCentered(_ panel: NSPanel) {
        guard let screen = NSScreen.main else {
            panel.center()
            HotkeyLogger.log("Centered via panel.center() (no main screen)")
            return
        }

        let visible = screen.visibleFrame
        let size = EmptyRectangleOverlay.size
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2
        )
        let frame = NSRect(origin: origin, size: size)
        guard panel.frame != frame else { return }
        if panel.frame.size == size {
            panel.setFrameOrigin(origin)
        } else {
            panel.setFrame(frame, display: false)
        }
        HotkeyLogger.log("Centered on \(screen.localizedName) visible=\(NSStringFromRect(visible))")
    }
}

@MainActor
private enum QuickChatPromptContextCapture {
    static func capture(
        application: NSRunningApplication?
    ) -> QuickChatCapturedPromptContext? {
        guard let application,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return nil }

        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        let window = elementAttribute(
            kAXFocusedWindowAttribute as CFString,
            from: appElement
        ) ?? elementAttribute(
            kAXMainWindowAttribute as CFString,
            from: appElement
        )
        let focusedElement = elementAttribute(
            kAXFocusedUIElementAttribute as CFString,
            from: appElement
        ) ?? elementAttribute(
            kAXFocusedUIElementAttribute as CFString,
            from: AXUIElementCreateSystemWide()
        )
        let selectedText = focusedElement.flatMap {
            stringAttribute(kAXSelectedTextAttribute as CFString, from: $0)
        }

        return QuickChatCapturedPromptContext(
            app: application.localizedName
                ?? application.bundleIdentifier
                ?? "Unavailable",
            window: window.flatMap {
                stringAttribute(kAXTitleAttribute as CFString, from: $0)
            } ?? "",
            selectedText: QuickChatPromptTemplate.boundedExternalText(selectedText)
        )
    }

    private static func elementAttribute(
        _ attribute: CFString,
        from element: AXUIElement
    ) -> AXUIElement? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func stringAttribute(
        _ attribute: CFString,
        from element: AXUIElement
    ) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success,
              let string = value as? String,
              !string.isEmpty else { return nil }
        return string
    }
}

// MARK: - Assistant actions

private enum StaggeredEntranceStyle {
    static let duration = 0.18
    static let stagger = 0.05
    static let hiddenBlur: CGFloat = 1.2
    static let hiddenScale: CGFloat = 0.98

    static var animation: Animation {
        .easeOut(duration: duration)
    }

    static func animation(index: Int) -> Animation {
        animation.delay(stagger * Double(index))
    }
}

private enum AssistantActionStyle {
    /// Uniformly scales the hand-tuned 12 / 11 / 14 pt visual gaps.
    static let spacingScale: CGFloat = 0.60
    static let gray = Color(
        red: 0x99 / 255,
        green: 0x99 / 255,
        blue: 0x99 / 255
    )
}

/// Actions under a finished assistant reply.
/// Uses the supplied SVG geometry, hand-tuned spacing, and staggered entrance.
private struct AssistantActionBar: View {
    @Environment(\.isEnabled) private var isEnabled
    var timestamp: Date
    var responseMetrics: QuickChatResponseMetrics?
    var showsSearch: Bool
    var animatesEntrance: Bool
    var onCopy: () -> Void
    var onBranch: () -> Void
    var onSearch: () -> Void
    @Binding var sourcesPresented: Bool
    var sources: [QuickChatWebSource]
    var onOpenSource: (URL) -> Void
    var onRedo: () -> Void

    @State private var hasAppeared = false
    @State private var infoPresented = false

    private var actionsVisible: Bool { !animatesEntrance || hasAppeared }

    var body: some View {
        HStack(spacing: 0) {
            actionButton(
                icon: .copy,
                action: onCopy
            )
            Spacer()
                .frame(width: 12 * AssistantActionStyle.spacingScale)
            actionButton(
                icon: .branch,
                action: onBranch
            )
            Spacer()
                .frame(width: 11 * AssistantActionStyle.spacingScale)
            if showsSearch {
                sourceButton
                Spacer()
                    .frame(width: 14 * AssistantActionStyle.spacingScale)
            }
            actionButton(
                icon: .regenerate,
                action: onRedo
            )
            Spacer()
                .frame(width: 14 * AssistantActionStyle.spacingScale)
            infoButton
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
        .onAppear {
            if animatesEntrance { hasAppeared = true }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { infoPresented = false }
        }
    }

    private var timestampText: String {
        let components = Calendar.current.dateComponents([.hour, .minute], from: timestamp)
        return String(
            format: "%02d:%02d",
            components.hour ?? 0,
            components.minute ?? 0
        )
    }

    private var sourceButton: some View {
        actionButton(
            icon: .search,
            action: {
                onSearch()
                sourcesPresented.toggle()
            }
        )
        .popover(
            isPresented: $sourcesPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .bottom
        ) {
            AssistantSourcesPopover(
                sources: sources,
                onOpenSource: onOpenSource
            )
        }
    }

    private var infoButton: some View {
        actionButton(
            icon: .info,
            action: { infoPresented.toggle() }
        )
        .popover(
            isPresented: $infoPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .bottom
        ) {
            AssistantMessageDetailsPopover(
                timestamp: timestampText,
                metrics: responseMetrics
            )
        }
    }

    private func actionButton(
        icon: AssistantActionIcon,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            AssistantActionIconView(icon: icon)
        }
        .buttonStyle(.plain)
        .help(icon.help)
        .accessibilityLabel(icon.help)
        .opacity(actionsVisible ? 1 : 0)
        .blur(radius: actionsVisible ? 0 : StaggeredEntranceStyle.hiddenBlur)
        .scaleEffect(actionsVisible ? 1 : StaggeredEntranceStyle.hiddenScale)
        .animation(
            animatesEntrance ? StaggeredEntranceStyle.animation(index: icon.entranceIndex) : nil,
            value: hasAppeared
        )
        .allowsHitTesting(actionsVisible)
    }
}

private struct AssistantMessageDetailsPopover: View {
    let timestamp: String
    let metrics: QuickChatResponseMetrics?

    private var tokenCount: String {
        metrics.map { String($0.outputTokenCount) } ?? "—"
    }

    private var tokensPerSecond: String {
        guard let value = metrics?.tokensPerSecond, value.isFinite else { return "—" }
        return String(Int(value.rounded()))
    }

    var body: some View {
        VStack(spacing: 8) {
            detailRow("Timestamp", value: timestamp)
            if metrics != nil {
                detailRow("Tokens", value: tokenCount)
                detailRow("Tok/s", value: tokensPerSecond)
            }
        }
        .padding(14)
        .frame(width: 190)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(spacing: 20) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .frame(minWidth: 56, alignment: .trailing)
        }
    }
}

/// Native macOS popover listing the public links consulted for one response.
private struct AssistantSourcesPopover: View {
    let sources: [QuickChatWebSource]
    let onOpenSource: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sources")
                .font(.headline.weight(.medium))

            if sources.isEmpty {
                Text("No web sources were used for this response.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(sources, id: \.url.absoluteString) { source in
                            Button {
                                onOpenSource(source.url)
                            } label: {
                                Text(source.displayTitle)
                                    .font(.callout)
                                    .foregroundStyle(.blue)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(source.url.absoluteString)
                            .accessibilityLabel("Open source \(source.displayTitle)")
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .verticalScrollFade()
                .frame(maxHeight: 240)
            }
        }
        .padding(16)
        .frame(width: 380, alignment: .leading)
    }
}

private enum AssistantActionIcon {
    case copy
    case branch
    case search
    case regenerate
    case info

    var entranceIndex: Int {
        switch self {
        case .copy: 0
        case .branch: 1
        case .search: 2
        case .regenerate: 3
        case .info: 4
        }
    }

    var assetName: String {
        switch self {
        case .copy: "AssistantCopy"
        case .branch: "AssistantBranch"
        case .search: "AssistantSearch"
        case .regenerate: "AssistantRotateLeft"
        case .info: "AssistantInfo"
        }
    }

    var help: String {
        switch self {
        case .copy: "Copy"
        case .branch: "Branch"
        case .search: "Search"
        case .regenerate: "Regenerate"
        case .info: "Message info"
        }
    }

    var size: CGSize {
        switch self {
        case .copy: CGSize(width: 27, height: 26)
        case .branch: CGSize(width: 32, height: 32)
        case .search: CGSize(width: 27, height: 27)
        case .regenerate: CGSize(width: 28, height: 28)
        case .info: CGSize(width: 28, height: 28)
        }
    }

    var scale: CGFloat {
        switch self {
        case .branch: 0.97
        case .search: 1.055
        case .regenerate: 1.08
        case .copy, .info: 1
        }
    }

    var rotation: Angle {
        switch self {
        case .branch: .degrees(90)
        case .copy, .search, .regenerate, .info: .zero
        }
    }
}

private struct AssistantActionIconView: View {
    let icon: AssistantActionIcon

    private static let presentationScale: CGFloat = 0.55

    var body: some View {
        Image(icon.assetName)
            .resizable()
            .renderingMode(.template)
            .aspectRatio(contentMode: .fit)
            .foregroundStyle(AssistantActionStyle.gray)
            .frame(width: icon.size.width, height: icon.size.height)
            // Scale the rendered result so SVG non-scaling strokes shrink too.
            .scaleEffect(icon.scale * Self.presentationScale)
            .rotationEffect(icon.rotation)
            .frame(
                width: icon.size.width * Self.presentationScale,
                height: icon.size.height * Self.presentationScale
            )
            .contentShape(Rectangle())
    }
}

private struct UserMessageSystemActionIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(AssistantActionStyle.gray)
            .frame(width: 15.4, height: 15.4)
            .contentShape(Rectangle())
    }
}

private struct InlineMessageEditor: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: InlineMessageFocusRequest
    var onPasteAttachments: () -> Bool
    var onSubmit: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> InlineMessageTextView {
        let textView = InlineMessageTextView()
        textView.focusRequest = focusRequest
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = .systemFont(ofSize: 14)
        textView.textColor = NSColor.black.withAlphaComponent(0.88)
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.textContainerInset = NSSize(width: 12, height: 8)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textView.onPasteAttachments = onPasteAttachments
        textView.onSubmit = onSubmit
        textView.onCancel = onCancel
        return textView
    }

    func updateNSView(_ textView: InlineMessageTextView, context: Context) {
        textView.focusRequest = focusRequest
        textView.isEditable = context.environment.isEnabled
        textView.isSelectable = context.environment.isEnabled
        if textView.string != text {
            textView.string = text
        }
        textView.onPasteAttachments = onPasteAttachments
        textView.onSubmit = onSubmit
        textView.onCancel = onCancel
        textView.requestInitialFocus()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding private var text: String

        init(text: Binding<String>) {
            _text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView,
                  text != textView.string else { return }
            text = textView.string
        }
    }
}

private final class InlineMessageTextView: NSTextView {
    var onPasteAttachments: (() -> Bool)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var focusRequest: InlineMessageFocusRequest?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        requestInitialFocus()
    }

    func requestInitialFocus() {
        guard isEditable, window != nil, let focusRequest,
              focusRequest.isActive, !focusRequest.isConsumed else { return }
        focusRequest.isConsumed = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isEditable, focusRequest.isActive,
                  self.focusRequest === focusRequest,
                  let window = self.window else { return }
            window.makeFirstResponder(self)
            let end = (self.string as NSString).length
            let endRange = NSRange(location: end, length: 0)
            self.setSelectedRange(endRange)
            self.scrollRangeToVisible(endRange)
        }
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        switch event.keyCode {
        case 36, 76:
            if event.modifierFlags.contains(.shift) {
                super.keyDown(with: event)
            } else {
                onSubmit?()
            }
        case 53:
            onCancel?()
        default:
            super.keyDown(with: event)
        }
    }

    override func paste(_ sender: Any?) {
        guard onPasteAttachments?() != true else { return }
        super.paste(sender)
    }
}

#Preview {
    EmptyRectangleOverlay(
        composerFocus: OverlayComposerFocus(),
        onRequestDismiss: {},
        onPreservePanelForExternalLink: { _ in }
    )
}
