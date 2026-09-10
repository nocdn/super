import AppKit
import Observation

/// Native capabilities and durable state. React owns presentation, selection,
/// layout, menus and animations; no credentials or local file paths cross over.
@MainActor @Observable
final class QuickChatWebModel {
    let chat = ChatSession()
    let history = ChatHistoryStore()
    let preferences = QuickChatPreferences.shared
    var draft = ""
    private(set) var draftRevision = 0
    private(set) var draftAcknowledgement = 0
    private(set) var attachments: [ChatAttachment] = []
    private(set) var converting: Set<UUID> = []
    private(set) var editingID: UUID?
    var editedText = ""
    private(set) var editedAttachments: [ChatAttachment] = []
    private(set) var editedConverting: Set<UUID> = []
    private(set) var isShowingHistory = false
    var historySearch = ""
    var selectedHistoryID: UUID?
    private(set) var queuedIntent: QuickChatSubmitIntent?
    private(set) var focusGeneration = 0
    private(set) var dismissalGeneration = 0
    private(set) var bottomGeneration = 0
    private(set) var notice = false
    private(set) var attachmentError: String?
    private(set) var commandGesture = QuickChatCommandSearchGestureState()
    private(set) var promptHistoryIndex: Int?
    private(set) var canUndoDelete = false
    @ObservationIgnored var onDismiss: () -> Void = {}
    @ObservationIgnored var onEscapeDismiss: () -> Void = {}
    @ObservationIgnored var onPreserveForLink: (Bool) -> Void = { _ in }
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var prompts: [String] = []
    @ObservationIgnored private var savedDraft = ""
    @ObservationIgnored private var undoDeletion: ChatHistoryStore.DeletedConversation?
    @ObservationIgnored private var undoTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var wasGenerating = false
    @ObservationIgnored private var previousProvider: QuickChatProvider
    @ObservationIgnored private var previousModel: String
    @ObservationIgnored private var previousModels: [QuickChatModel]

    init() {
        previousProvider = QuickChatPreferences.shared.provider
        previousModel = QuickChatPreferences.shared.currentModelID
        previousModels = QuickChatPreferences.shared.openCodeModels
    }

    var initializing: Bool { preferences.provider == .openCode && preferences.isLoadingOpenCodeModels }
    var queued: Bool { queuedIntent != nil }
    var hasContent: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }
    var sendMode: String { queued ? "queued" : chat.isGenerating && !hasContent ? "stop" : "send" }
    var sendEnabled: Bool { !initializing && (sendMode != "send" || hasContent && converting.isEmpty) }
    var searchVisible: Bool {
        preferences.isSearchToolEnabled && (chat.isSearchEnabled || commandGesture.isCommandHeldForSearch)
    }
    var filteredHistory: [ChatHistoryStore.Conversation] {
        let query = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? history.conversations : history.conversations.filter { $0.matches(query) }
    }
    var editChanged: Bool {
        guard let original = chat.messages.first(where: { $0.id == editingID }) else { return false }
        return original.content != editedText || original.attachments.map(\.id) != editedAttachments.map(\.id)
    }
    var canSubmitEdit: Bool {
        guard let editingID else { return false }
        return !initializing && editedConverting.isEmpty
            && (!editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !editedAttachments.isEmpty)
            && (editChanged || chat.shouldRetryUnchangedEdit(of: editingID))
    }

    /// Called after observation's will-change callback has completed its mutation.
    func reconcile() {
        if preferences.provider != previousProvider || preferences.currentModelID != previousModel {
            previousProvider = preferences.provider
            previousModel = preferences.currentModelID
            chat.resetReasoningEffort(preferences.currentDefaultReasoningEffort)
        } else if preferences.openCodeModels != previousModels, preferences.provider == .openCode {
            chat.reconcileReasoningEffort(default: preferences.currentDefaultReasoningEffort)
        }
        previousModels = preferences.openCodeModels
        let finished = wasGenerating && !chat.isGenerating
        wasGenerating = chat.isGenerating
        if finished {
            persist()
            flushQueue()
        }
        if isShowingHistory, !filteredHistory.contains(where: { $0.id == selectedHistoryID }) {
            selectedHistoryID = filteredHistory.first?.id
        }
    }

    func presented(context: QuickChatCapturedPromptContext, reset: Bool, commandHeld: Bool) {
        chat.updateCapturedPromptContext(context)
        commandGesture.resetForPresentation(commandIsHeld: commandHeld)
        if reset, !chat.messages.isEmpty || hasContent || isShowingHistory || queued {
            newChat(showsNotice: false)
        }
        focusGeneration &+= 1
    }

    func hidden() {
        dismissalGeneration &+= 1
        commandGesture.resetForPresentation(commandIsHeld: false)
        noticeTask?.cancel()
        notice = false
        persist()
    }

    func updateCommand(_ held: Bool) { commandGesture.update(commandIsHeld: held) }

    func updateDraft(_ text: String, revision: Int? = nil) {
        if let revision {
            guard revision >= draftAcknowledgement else { return }
            draftAcknowledgement = revision
        }
        guard draft != text else { return }
        draft = text
        queuedIntent = nil
        promptHistoryIndex = nil
        savedDraft = ""
    }

    func submit(text: String, requestsSearch: Bool, revision: Int? = nil) {
        guard !isShowingHistory, !initializing else { return }
        if let revision, revision < draftAcknowledgement { return }
        // The final DOM value is included with the action, avoiding an IPC race
        // between the last input/composition event and Enter/click.
        updateDraft(text, revision: revision)
        let enablesSearch = requestsSearch && preferences.isSearchToolEnabled
            && (chat.isSearchEnabled || commandGesture.isCommandHeldForSearch)
        let intent: QuickChatSubmitIntent = enablesSearch ? .enableSearch : .standard
        if queued {
            if enablesSearch { queuedIntent = .enableSearch }
        } else if chat.isGenerating && !hasContent {
            chat.stopGeneration()
            reconcile()
            focusGeneration &+= 1
        } else if hasContent && converting.isEmpty {
            if chat.isGenerating { queuedIntent = intent }
            else { send(intent) }
        }
    }

    private func send(_ intent: QuickChatSubmitIntent) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        guard !text.isEmpty || !files.isEmpty else { return }
        if !text.isEmpty { prompts.append(text) }
        clearDraft()
        chat.sendUserMessage(text, attachments: files, intent: intent)
        wasGenerating = chat.isGenerating
        bottomGeneration &+= 1
        focusGeneration &+= 1
        persist()
    }

    private func flushQueue() {
        guard !chat.isGenerating, converting.isEmpty, let intent = queuedIntent else { return }
        queuedIntent = nil
        send(intent)
    }

    func escape() {
        if queued { queuedIntent = nil }
        else if editingID != nil { cancelEdit() }
        else if isShowingHistory { toggleHistory() }
        else { onEscapeDismiss() }
    }

    func toggleHistory() {
        if isShowingHistory {
            isShowingHistory = false
        } else {
            persist()
            historySearch = ""
            selectedHistoryID = history.conversations.first?.id
            isShowingHistory = true
            notice = false
        }
        focusGeneration &+= 1
    }

    func loadConversation(_ id: UUID) {
        persist() // Also protects finish-before-observation and same-chat snapshots.
        guard let conversation = history.conversation(id: id) else { return }
        cancelEdit()
        clearDraft()
        undoTask?.cancel()
        undoDeletion = nil
        canUndoDelete = false
        if chat.conversationID != id || chat.isGenerating {
            chat.loadConversation(id: id, messages: conversation.messages, isSearchEnabled: conversation.isSearchEnabled)
        }
        wasGenerating = false
        isShowingHistory = false
        notice = false
        bottomGeneration &+= 1
        focusGeneration &+= 1
    }

    func newChat(showsNotice: Bool = true) {
        guard isShowingHistory || !chat.messages.isEmpty || hasContent || editingID != nil else { return }
        persist()
        cancelEdit()
        clearDraft()
        undoTask?.cancel()
        undoDeletion = nil
        canUndoDelete = false
        isShowingHistory = false
        chat.startNewChat()
        wasGenerating = false
        bottomGeneration &+= 1
        focusGeneration &+= 1
        noticeTask?.cancel()
        notice = showsNotice
        if showsNotice {
            noticeTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                self?.notice = false
            }
        }
    }

    func deleteHistory(_ id: UUID) {
        guard isShowingHistory, historySearch.isEmpty,
              let index = filteredHistory.firstIndex(where: { $0.id == id }),
              let deletion = history.delete(id: id) else { return }
        if chat.conversationID == id {
            chat.startNewChat()
            wasGenerating = false
            clearDraft()
            cancelEdit()
        }
        selectedHistoryID = filteredHistory.isEmpty ? nil : filteredHistory[min(index, filteredHistory.count - 1)].id
        undoTask?.cancel()
        undoDeletion = deletion
        canUndoDelete = true
        undoTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.undoDeletion = nil
            self?.canUndoDelete = false
        }
    }

    func undoHistoryDelete() {
        guard isShowingHistory, let deletion = undoDeletion else { return }
        history.restore(deletion)
        selectedHistoryID = deletion.conversation.id
        undoTask?.cancel()
        undoDeletion = nil
        canUndoDelete = false
    }

    func beginEdit(_ id: UUID) {
        guard !isShowingHistory, let message = chat.messages.first(where: { $0.id == id && $0.role == .user }) else { return }
        cancelEdit()
        editingID = id
        editedText = message.content
        editedAttachments = message.attachments
        focusGeneration &+= 1
    }

    func cancelEdit() {
        for id in editedAttachments.map(\.id) { tasks.removeValue(forKey: id)?.cancel() }
        editingID = nil
        editedText = ""
        editedAttachments = []
        editedConverting = []
        focusGeneration &+= 1
    }

    func submitEdit(_ id: UUID, text: String) {
        guard editingID == id, !isShowingHistory else { return }
        editedText = text
        if !editChanged && !chat.shouldRetryUnchangedEdit(of: id) { cancelEdit(); return }
        guard canSubmitEdit, chat.editUserMessage(id, content: text, attachments: editedAttachments) else { return }
        queuedIntent = nil
        wasGenerating = chat.isGenerating
        cancelEdit()
        bottomGeneration &+= 1
        persist()
    }

    func regenerate(_ id: UUID) {
        guard !isShowingHistory, !initializing,
              chat.messages.contains(where: { $0.id == id && $0.role == .assistant && !$0.isStreaming }) else { return }
        queuedIntent = nil
        chat.regenerateMessage(id)
        wasGenerating = chat.isGenerating
        bottomGeneration &+= 1
        persist()
    }

    func recallPrompt(previous: Bool) {
        guard !isShowingHistory, !prompts.isEmpty else { return }
        if previous {
            if let index = promptHistoryIndex { promptHistoryIndex = max(0, index - 1) }
            else { savedDraft = draft; promptHistoryIndex = prompts.count - 1 }
            draft = prompts[promptHistoryIndex!]
        } else if let index = promptHistoryIndex {
            if index + 1 < prompts.count { promptHistoryIndex = index + 1; draft = prompts[index + 1] }
            else { promptHistoryIndex = nil; draft = savedDraft; savedDraft = "" }
        } else { return }
        queuedIntent = nil
        draftRevision &+= 1
    }

    private func clearDraft() {
        for attachment in attachments { tasks.removeValue(forKey: attachment.id)?.cancel() }
        attachments = []
        converting = []
        draft = ""
        draftRevision &+= 1
        queuedIntent = nil
        promptHistoryIndex = nil
        savedDraft = ""
        attachmentError = nil
    }

    func persist() {
        history.upsert(id: chat.conversationID, messages: chat.historySnapshot(), isSearchEnabled: chat.isSearchEnabled)
    }

    func chooseAttachments(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        let conversationID = chat.conversationID
        let editor = editingID
        let completed: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, self.chat.conversationID == conversationID, self.editingID == editor else { return }
            if response == .OK { self.addFileURLs(panel.urls) }
            self.focusGeneration &+= 1
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: completed) }
        else { panel.begin(completionHandler: completed) }
    }

    @discardableResult
    func pasteAttachments(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let payload = AttachmentPasteboardPayload.read(from: pasteboard) else { return false }
        if isShowingHistory { isShowingHistory = false }
        switch payload {
        case .files(let urls): addFileURLs(urls)
        case .image(let attachment): appendAttachments([attachment])
        }
        focusGeneration &+= 1
        return true
    }

    func addFileURLs(_ urls: [URL]) {
        if isShowingHistory { isShowingHistory = false }
        var existing = Set((editingID == nil ? attachments : editedAttachments).compactMap(\.dedupeFileURL))
        let accepted = urls.filter(\.isFileURL).compactMap { url -> ChatAttachment? in
            guard existing.insert(url.standardizedFileURL).inserted else { return nil }
            return ChatAttachment(fileURL: url)
        }
        appendAttachments(accepted)
    }

    private func appendAttachments(_ files: [ChatAttachment]) {
        guard !files.isEmpty else { return }
        let editor = editingID
        queuedIntent = nil
        attachmentError = nil
        if editor == nil { attachments += files } else { editedAttachments += files }
        for file in files {
            let convert = file.requiresJPEGConversion
            if convert {
                if editor == nil { converting.insert(file.id) } else { editedConverting.insert(file.id) }
            }
            // Payload conversion and preview generation share one off-main task;
            // replacing a same-ID attachment cannot race a stale thumbnail merge.
            tasks[file.id] = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try convert ? file.convertedToJPEGPreservingMetadata() : file.withGeneratedPreviewThumbnail() }
                }.value
                guard !Task.isCancelled, let self else { return }
                if let editor, self.editingID != editor { return }
                self.tasks[file.id] = nil
                switch result {
                case .success(let prepared):
                    if editor == nil, let index = self.attachments.firstIndex(where: { $0.id == file.id }) {
                        self.attachments[index] = prepared
                    } else if editor != nil, let index = self.editedAttachments.firstIndex(where: { $0.id == file.id }) {
                        self.editedAttachments[index] = prepared
                    }
                case .failure:
                    self.removeAttachment(file.id, editing: editor != nil)
                    self.attachmentError = "Couldn’t convert \(file.filename). Please attach it again."
                }
                if editor == nil { self.converting.remove(file.id) } else { self.editedConverting.remove(file.id) }
                self.flushQueue()
            }
        }
    }

    func removeAttachment(_ id: UUID, editing: Bool) {
        if editing {
            guard editingID != nil, editedAttachments.contains(where: { $0.id == id }) else { return }
            editedAttachments.removeAll { $0.id == id }
            editedConverting.remove(id)
        } else {
            guard attachments.contains(where: { $0.id == id }) else { return }
            attachments.removeAll { $0.id == id }
            converting.remove(id)
            queuedIntent = nil
        }
        tasks.removeValue(forKey: id)?.cancel()
    }

    func openLink(_ value: String, command: Bool) {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme),
              scheme == "mailto" || url.host != nil else { return }
        if command { onPreserveForLink(true) }
        if NSWorkspace.shared.open(url) {
            if !command { onDismiss() }
        } else if command { onPreserveForLink(false) }
    }
}
