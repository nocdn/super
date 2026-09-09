import Foundation

/// Explicit presentation DTOs deliberately exclude configuration, prompts, API
/// keys, image payloads and file URLs. Never encode ChatSession/preferences directly.
struct QuickChatWebAttachment: Encodable, Equatable {
    let id: UUID
    let filename: String
    let displayName: String
    let displayExtension: String
    let isImage: Bool
    let thumbnail: String?

    init(_ attachment: ChatAttachment) {
        id = attachment.id
        filename = attachment.filename
        displayName = attachment.displayName
        displayExtension = attachment.displayExtension
        isImage = attachment.isImage
        let version = attachment.previewThumbnailData?.count ?? attachment.imageData?.count ?? 0
        thumbnail = isImage ? "super-chat://app/thumbnail/\(id.uuidString)?v=\(version)" : nil
    }
}

struct QuickChatWebMessage: Encodable, Equatable {
    struct Activity: Encodable, Equatable {
        let id: String
        let kind: String
        let title: String
        let details: [String]
        let content: String
        let status: String
    }
    struct Source: Encodable, Equatable {
        let url: String
        let title: String
    }
    let id: UUID
    let role: String
    var content: String
    let timestamp: Double
    let attachments: [QuickChatWebAttachment]
    let activities: [Activity]
    let sources: [Source]
    let workStartedAt: Double?
    let workEndedAt: Double?
    let metrics: QuickChatResponseMetrics?
    let isStreaming: Bool
    let isError: Bool
    let restored: Bool

    init(_ message: ChatMessage, restored: Bool) {
        id = message.id
        role = message.role.rawValue
        content = message.content
        timestamp = message.timestamp.timeIntervalSince1970 * 1000
        attachments = message.attachments.map { QuickChatWebAttachment($0) }
        activities = message.agentActivities.map {
            Activity(id: $0.id, kind: String(describing: $0.kind), title: $0.title,
                     details: $0.details, content: $0.content, status: String(describing: $0.status))
        }
        sources = message.sources.map { Source(url: $0.url.absoluteString, title: $0.displayTitle) }
        workStartedAt = message.agentWorkStartedAt.map { $0.timeIntervalSince1970 * 1000 }
        workEndedAt = message.agentWorkEndedAt.map { $0.timeIntervalSince1970 * 1000 }
        metrics = message.responseMetrics
        isStreaming = message.isStreaming
        isError = message.isError
        self.restored = restored
    }
}

struct QuickChatWebControls: Encodable, Equatable {
    struct Option: Encodable, Equatable { let id: String; let title: String }
    struct HistoryRow: Encodable, Equatable { let id: UUID; let title: String; let subtitle: String }
    let draft: String
    let draftRevision: Int
    let draftAcknowledgement: Int
    let attachments: [QuickChatWebAttachment]
    let converting: [UUID]
    let editingID: UUID?
    let editedText: String
    let editedAttachments: [QuickChatWebAttachment]
    let editedConverting: [UUID]
    let canSubmitEdit: Bool
    let isShowingHistory: Bool
    let historySearch: String
    let history: [HistoryRow]
    let historyLoading: Bool
    let historyFailed: Bool
    let selectedHistoryID: UUID?
    let canUndoDelete: Bool
    let sendMode: String
    let sendEnabled: Bool
    let generating: Bool
    let initializing: Bool
    let searchVisible: Bool
    let searchEnabled: Bool
    let searchAvailable: Bool
    let provider: String
    let providers: [Option]
    let model: String
    let models: [Option]
    let effort: String
    let efforts: [Option]
    let autoCollapse: Bool
    let alwaysCollapse: Bool
    let promptHistoryActive: Bool
    let focusGeneration: Int
    let dismissalGeneration: Int
    let bottomGeneration: Int
    let notice: Bool
    let attachmentError: String?

    init(_ model: QuickChatWebModel) {
        let preferences = model.preferences
        draft = model.draft
        draftRevision = model.draftRevision
        draftAcknowledgement = model.draftAcknowledgement
        attachments = model.attachments.map { QuickChatWebAttachment($0) }
        converting = model.converting.sorted { $0.uuidString < $1.uuidString }
        editingID = model.editingID
        editedText = model.editedText
        editedAttachments = model.editedAttachments.map { QuickChatWebAttachment($0) }
        editedConverting = model.editedConverting.sorted { $0.uuidString < $1.uuidString }
        canSubmitEdit = model.canSubmitEdit
        isShowingHistory = model.isShowingHistory
        historySearch = model.historySearch
        // Only send the searchable result metadata, not every saved transcript.
        history = isShowingHistory ? model.filteredHistory.map { conversation in
            let count = conversation.turnCount
            return HistoryRow(id: conversation.id, title: conversation.title,
                              subtitle: "\(Self.started(conversation.startedAt)) · \(count) \(count == 1 ? "turn" : "turns")")
        } : []
        historyLoading = model.history.isLoading
        historyFailed = model.history.loadFailed
        selectedHistoryID = model.selectedHistoryID
        canUndoDelete = model.canUndoDelete
        sendMode = model.sendMode
        sendEnabled = model.sendEnabled
        generating = model.chat.isGenerating
        initializing = model.initializing
        searchVisible = model.searchVisible
        searchEnabled = model.chat.isSearchEnabled
        searchAvailable = preferences.isSearchToolEnabled
        provider = preferences.provider.rawValue
        providers = QuickChatProvider.allCases.map { Option(id: $0.rawValue, title: $0.displayName) }
        self.model = preferences.currentModelID
        models = preferences.modelsForCurrentProvider.map { Option(id: $0.id, title: $0.pickerDisplayName) }
        effort = model.chat.reasoningEffort.rawValue
        efforts = preferences.currentSupportedReasoningEfforts.map { Option(id: $0.rawValue, title: $0.title) }
        autoCollapse = preferences.automaticallyCollapsesAgentWork
        alwaysCollapse = preferences.alwaysCollapsesAgentWork
        promptHistoryActive = model.promptHistoryIndex != nil
        focusGeneration = model.focusGeneration
        dismissalGeneration = model.dismissalGeneration
        bottomGeneration = model.bottomGeneration
        notice = model.notice
        attachmentError = model.attachmentError
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private static func started(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Started today" }
        if calendar.isDateInYesterday(date) { return "Started yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: Date())).day ?? 0
        if days > 1, days < 14 { return "Started \(days) days ago" }
        return "Started \(relativeDateFormatter.localizedString(for: date, relativeTo: Date()))"
    }
}

struct QuickChatWebPacket: Encodable {
    struct Patch: Encodable {
        var message: QuickChatWebMessage
        let contentDelta: String?
        let baseLength: Int?
    }
    let sequence: Int
    let reset: Bool
    let conversationID: UUID
    let order: [UUID]
    let messages: [Patch]
    let controls: QuickChatWebControls?
}

struct QuickChatWebAction: Decodable {
    enum Kind: String, Decodable {
        case ready, resync, rendered, draft, submit, escape, newChat, history, historySearch
        case selectHistory, openHistory, deleteHistory, undoDelete, beginEdit, editText, cancelEdit, submitEdit
        case regenerate, copy, copyCode, branch, attach, removeAttachment, previousPrompt, nextPrompt
        case provider, model, effort, openLink, settings
    }
    let type: Kind
    var conversationID: UUID?
    var id: UUID?
    var text: String?
    var value: String?
    var command: Bool?
    var editing: Bool?
    var milliseconds: Double?
    var revision: Int?
}
