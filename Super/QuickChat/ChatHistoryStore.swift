//
//  ChatHistoryStore.swift
//  testing-chat
//
//  Disk-backed conversation history for the floating chat panel.
//

import Foundation
import Observation

@MainActor
@Observable
final class ChatHistoryStore {
    struct Conversation: Identifiable, Codable, Sendable {
        let id: UUID
        let startedAt: Date
        var updatedAt: Date
        var messages: [ChatMessage]
        var isSearchEnabled: Bool

        init(
            id: UUID,
            startedAt: Date,
            updatedAt: Date,
            messages: [ChatMessage],
            isSearchEnabled: Bool = false
        ) {
            self.id = id
            self.startedAt = startedAt
            self.updatedAt = updatedAt
            self.messages = messages
            self.isSearchEnabled = isSearchEnabled
        }

        private enum CodingKeys: String, CodingKey {
            case id, startedAt, updatedAt, messages, isSearchEnabled
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            startedAt = try container.decode(Date.self, forKey: .startedAt)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
            messages = try container.decode([ChatMessage].self, forKey: .messages)
            isSearchEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .isSearchEnabled
            ) ?? false
        }

        var title: String {
            guard let firstUserMessage = messages.first(where: { $0.role == .user }) else {
                return "Untitled chat"
            }
            let text = firstUserMessage.content.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !text.isEmpty {
                return text
            }
            if let firstAttachment = firstUserMessage.attachments.first {
                return firstAttachment.filename
            }
            return "Untitled chat"
        }

        var turnCount: Int {
            messages.lazy.filter { $0.role == .user }.count
        }

        func matches(_ rawQuery: String) -> Bool {
            let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return true }
            return title.localizedCaseInsensitiveContains(query)
                || messages.contains {
                    $0.content.localizedCaseInsensitiveContains(query)
                        || $0.attachments.contains {
                            $0.filename.localizedCaseInsensitiveContains(query)
                        }
                }
        }
    }

    struct DeletedConversation: Sendable {
        let conversation: Conversation
        let index: Int
    }

    fileprivate struct LoadedHistory: Sendable {
        let conversations: [Conversation]
        let requiresMigrationSave: Bool
    }

    private nonisolated struct AttachmentMigrationSummary {
        var inlineImages = 0
        var externalizedImages = 0
        var storageFailures = 0
        var inputBytes = 0

        var requiresSave: Bool {
            inlineImages > 0
        }
    }

    private nonisolated enum HistoryPersistenceError: LocalizedError {
        case attachmentStorageFailed(Int)

        var errorDescription: String? {
            switch self {
            case .attachmentStorageFailed(let count):
                return "Could not store \(count) Quick Chat image attachment(s)."
            }
        }
    }

    private(set) var conversations: [Conversation] = []
    private(set) var isLoading = true
    private(set) var loadFailed = false

    init() {
        Self.persistence.load { [weak self] loaded in
            Task { @MainActor [weak self] in
                self?.finishLoading(loaded)
            }
        }
    }

    func upsert(
        id: UUID,
        messages: [ChatMessage],
        isSearchEnabled: Bool
    ) {
        let persistableMessages = messages.filter { message in
            guard message.role == .user || message.role == .assistant else {
                return false
            }
            return !message.content.isEmpty || !message.attachments.isEmpty
        }
        guard persistableMessages.contains(where: { $0.role == .user }) else {
            return
        }

        let firstUserDate = persistableMessages.first(where: { $0.role == .user })?
            .timestamp ?? Date()
        let updatedAt = persistableMessages.last?.timestamp ?? firstUserDate

        if let index = conversations.firstIndex(where: { $0.id == id }) {
            conversations[index].messages = persistableMessages
            conversations[index].updatedAt = updatedAt
            conversations[index].isSearchEnabled = isSearchEnabled
        } else {
            conversations.append(
                Conversation(
                    id: id,
                    startedAt: firstUserDate,
                    updatedAt: updatedAt,
                    messages: persistableMessages,
                    isSearchEnabled: isSearchEnabled
                )
            )
        }
        sortNewestFirst()
        save()
    }

    func conversation(id: UUID) -> Conversation? {
        conversations.first(where: { $0.id == id })
    }

    func delete(id: UUID) -> DeletedConversation? {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        let deleted = conversations.remove(at: index)
        save()
        return DeletedConversation(conversation: deleted, index: index)
    }

    func restore(_ deletion: DeletedConversation) {
        guard !conversations.contains(where: { $0.id == deletion.conversation.id }) else {
            return
        }
        conversations.insert(
            deletion.conversation,
            at: min(deletion.index, conversations.count)
        )
        save()
    }

    private func sortNewestFirst() {
        conversations.sort {
            if $0.updatedAt == $1.updatedAt {
                return $0.startedAt > $1.startedAt
            }
            return $0.updatedAt > $1.updatedAt
        }
    }

    private func save() {
        Self.persistence.enqueueSave(
            conversations,
            mergingLoadedHistory: isLoading
        )
    }

    private func finishLoading(_ loaded: [Conversation]?) {
        guard isLoading else { return }

        loadFailed = loaded == nil
        let loaded = loaded ?? []
        if conversations.isEmpty {
            conversations = loaded
        } else {
            conversations = Self.merged(loaded, with: conversations)
        }
        isLoading = false
    }

    nonisolated static func flushPendingWrites() {
        persistence.flush()
    }

    fileprivate nonisolated static func save(
        _ conversations: [Conversation]
    ) -> [Conversation]? {
        let saveStart = DispatchTime.now().uptimeNanoseconds
        do {
            var conversations = conversations
            let migrationStart = DispatchTime.now().uptimeNanoseconds
            let migration = migrateInlineImagePayloads(in: &conversations)
            logMigration(
                migration,
                milliseconds: milliseconds(since: migrationStart)
            )
            guard migration.storageFailures == 0 else {
                throw HistoryPersistenceError.attachmentStorageFailed(
                    migration.storageFailures
                )
            }
            let directory = Self.storeURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let encodeStart = DispatchTime.now().uptimeNanoseconds
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let data = try encoder.encode(conversations)
            let encodeMilliseconds = Self.milliseconds(since: encodeStart)
            let writeStart = DispatchTime.now().uptimeNanoseconds
            try data.write(to: Self.storeURL, options: .atomic)
            let writeMilliseconds = Self.milliseconds(since: writeStart)
            let messageCount = conversations.reduce(0) { $0 + $1.messages.count }
            log(
                "perf.ui.history.persist conversations=\(conversations.count) messages=\(messageCount) bytes=\(data.count) encodeMs=\(encodeMilliseconds) writeMs=\(writeMilliseconds) totalMs=\(Self.milliseconds(since: saveStart))"
            )
            return conversations
        } catch {
            log(
                "failed saving chat history: \(error.localizedDescription)"
            )
            return nil
        }
    }

    fileprivate nonisolated static func load() -> LoadedHistory? {
        let loadStart = DispatchTime.now().uptimeNanoseconds
        let data: Data
        do {
            data = try Data(contentsOf: storeURL)
        } catch where (error as? CocoaError)?.code == .fileReadNoSuchFile {
            let pruning = ChatAttachment.pruneManagedHistoryFiles(keeping: [])
            if pruning.removed > 0 || pruning.failed > 0 {
                log(
                    "history attachment cleanup removed=\(pruning.removed) failed=\(pruning.failed)"
                )
            }
            return LoadedHistory(
                conversations: [],
                requiresMigrationSave: false
            )
        } catch {
            log(
                "failed reading chat history: \(error.localizedDescription)"
            )
            return nil
        }

        do {
            let decodeStart = DispatchTime.now().uptimeNanoseconds
            let loaded = try JSONDecoder().decode([Conversation].self, from: data)
            let decodeMilliseconds = milliseconds(since: decodeStart)
            var sorted = merged([], with: loaded)
            let migrationStart = DispatchTime.now().uptimeNanoseconds
            let migration = migrateInlineImagePayloads(in: &sorted)
            let migrationMilliseconds = milliseconds(since: migrationStart)
            logMigration(migration, milliseconds: migrationMilliseconds)
            let referencedURLs = Set(
                sorted.flatMap(\.messages)
                    .flatMap(\.attachments)
                    .compactMap(\.url)
            )
            let pruning = ChatAttachment.pruneManagedHistoryFiles(
                keeping: referencedURLs
            )
            if pruning.removed > 0 || pruning.failed > 0 {
                log(
                    "history attachment cleanup removed=\(pruning.removed) failed=\(pruning.failed)"
                )
            }
            let messageCount = sorted.reduce(0) { $0 + $1.messages.count }
            log(
                "perf.ui.history.load conversations=\(sorted.count) messages=\(messageCount) bytes=\(data.count) decodeMs=\(decodeMilliseconds) migrationMs=\(migrationMilliseconds) totalMs=\(milliseconds(since: loadStart))"
            )
            return LoadedHistory(
                conversations: sorted,
                requiresMigrationSave: migration.requiresSave
            )
        } catch {
            log(
                "failed loading chat history: \(error.localizedDescription)"
            )
            return moveCorruptStoreAside()
                ? LoadedHistory(
                    conversations: [],
                    requiresMigrationSave: false
                )
                : nil
        }
    }

    private nonisolated static func migrateInlineImagePayloads(
        in conversations: inout [Conversation]
    ) -> AttachmentMigrationSummary {
        var summary = AttachmentMigrationSummary()

        for conversationIndex in conversations.indices {
            for messageIndex in conversations[conversationIndex].messages.indices {
                for attachmentIndex in conversations[conversationIndex]
                    .messages[messageIndex].attachments.indices {
                    let attachment = conversations[conversationIndex]
                        .messages[messageIndex].attachments[attachmentIndex]
                    guard attachment.hasInlineImagePayload,
                          let inputBytes = attachment.imageData?.count else {
                        continue
                    }

                    summary.inlineImages += 1
                    summary.inputBytes += inputBytes
                    do {
                        let externalized = try attachment.externalizedForHistory()
                        conversations[conversationIndex]
                            .messages[messageIndex].attachments[attachmentIndex] = externalized
                        summary.externalizedImages += 1
                    } catch {
                        summary.storageFailures += 1
                        log(
                            "history attachment externalization failed id=\(attachment.id.uuidString.prefix(8)) error=\(error.localizedDescription); preserving inline payload"
                        )
                    }
                }
            }
        }

        return summary
    }

    private nonisolated static func logMigration(
        _ summary: AttachmentMigrationSummary,
        milliseconds: Int
    ) {
        guard summary.inlineImages > 0 else { return }
        log(
            "perf.ui.history.attachments inline=\(summary.inlineImages) externalized=\(summary.externalizedImages) storageFailures=\(summary.storageFailures) payloadBytes=\(summary.inputBytes) ms=\(milliseconds)"
        )
    }

    fileprivate nonisolated static func merged(
        _ existing: [Conversation],
        with updates: [Conversation]
    ) -> [Conversation] {
        var conversationsByID: [UUID: Conversation] = [:]
        for conversation in existing {
            if let current = conversationsByID[conversation.id],
               !isNewer(conversation, than: current) {
                continue
            }
            conversationsByID[conversation.id] = conversation
        }

        var updatesByID: [UUID: Conversation] = [:]
        for conversation in updates {
            if let current = updatesByID[conversation.id],
               !isNewer(conversation, than: current) {
                continue
            }
            updatesByID[conversation.id] = conversation
        }
        for (id, conversation) in updatesByID {
            // In-memory updates win over loaded data even if their timestamps match.
            conversationsByID[id] = conversation
        }
        return conversationsByID.values.sorted {
            if $0.updatedAt == $1.updatedAt {
                if $0.startedAt == $1.startedAt {
                    return $0.id.uuidString > $1.id.uuidString
                }
                return $0.startedAt > $1.startedAt
            }
            return $0.updatedAt > $1.updatedAt
        }
    }

    private nonisolated static func isNewer(
        _ candidate: Conversation,
        than current: Conversation
    ) -> Bool {
        if candidate.updatedAt == current.updatedAt {
            return candidate.startedAt >= current.startedAt
        }
        return candidate.updatedAt > current.updatedAt
    }

    private nonisolated static func moveCorruptStoreAside() -> Bool {
        let backupURL = storeURL.deletingLastPathComponent().appendingPathComponent(
            "\(storeURL.deletingPathExtension().lastPathComponent).corrupt-\(UUID().uuidString).json",
            isDirectory: false
        )
        do {
            try FileManager.default.moveItem(at: storeURL, to: backupURL)
            log("moved corrupt chat history to \(backupURL.lastPathComponent)")
            return true
        } catch {
            log(
                "failed preserving corrupt chat history: \(error.localizedDescription)"
            )
            return false
        }
    }

    private nonisolated static let persistence = ChatHistoryPersistence()

    private nonisolated static let storeURL: URL = {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        let directoryName = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return root
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("chat-history-v1.json", isDirectory: false)
    }()

    private nonisolated static func milliseconds(since startedAtNanoseconds: UInt64) -> Int {
        let elapsed = DispatchTime.now().uptimeNanoseconds - startedAtNanoseconds
        return Int(elapsed / 1_000_000)
    }

    fileprivate nonisolated static func log(_ message: String) {
        Task { @MainActor in
            HotkeyLogger.log(message)
        }
    }
}

private nonisolated final class ChatHistoryPersistence: @unchecked Sendable {
    typealias Conversation = ChatHistoryStore.Conversation

    private struct SaveRequest {
        let conversations: [Conversation]
        let mergingLoadedHistory: Bool
        let failedAttempts: Int

        var retry: SaveRequest {
            SaveRequest(
                conversations: conversations,
                mergingLoadedHistory: mergingLoadedHistory,
                failedAttempts: failedAttempts + 1
            )
        }
    }

    private let queue = DispatchQueue(
        label: "bartoszbak.org.Super.quick-chat-history",
        qos: .utility
    )
    private let condition = NSCondition()
    private var loadStarted = false
    private var loadFinished = false
    private var loadedConversations: [Conversation]?
    private var loadCompletions: [@Sendable ([Conversation]?) -> Void] = []
    private var pendingSave: SaveRequest?
    private var saveWorkerRunning = false

    func load(completion: @escaping @Sendable ([Conversation]?) -> Void) {
        condition.lock()
        if loadFinished {
            let conversations = loadedConversations
            condition.unlock()
            completion(conversations)
            return
        }
        loadCompletions.append(completion)
        let shouldStart = !loadStarted
        loadStarted = true
        condition.unlock()

        if shouldStart {
            queue.async { [self] in
                performLoad()
            }
        }
    }

    func enqueueSave(
        _ conversations: [Conversation],
        mergingLoadedHistory: Bool
    ) {
        condition.lock()
        pendingSave = SaveRequest(
            conversations: conversations,
            mergingLoadedHistory: mergingLoadedHistory,
            failedAttempts: 0
        )
        let shouldStartLoad = !loadStarted
        loadStarted = true
        let shouldStartWorker = loadFinished && !saveWorkerRunning
        saveWorkerRunning = true
        condition.unlock()

        if shouldStartLoad {
            queue.async { [self] in
                performLoad()
            }
        }
        if shouldStartWorker {
            queue.async { [self] in
                drainSaves()
            }
        }
    }

    func flush() {
        condition.lock()
        while saveWorkerRunning {
            condition.wait()
        }
        condition.unlock()
    }

    private func performLoad() {
        let loaded = ChatHistoryStore.load()
        let conversations = loaded?.conversations

        condition.lock()
        loadedConversations = conversations
        loadFinished = true
        let completions = loadCompletions
        loadCompletions.removeAll()
        if loaded?.requiresMigrationSave == true,
           pendingSave == nil,
           let conversations {
            pendingSave = SaveRequest(
                conversations: conversations,
                mergingLoadedHistory: false,
                failedAttempts: 0
            )
            saveWorkerRunning = true
        }
        let shouldDrainSaves = saveWorkerRunning && pendingSave != nil
        condition.broadcast()
        condition.unlock()

        for completion in completions {
            completion(conversations)
        }
        if shouldDrainSaves {
            drainSaves()
        }
    }

    private func drainSaves() {
        while true {
            condition.lock()
            guard let request = pendingSave else {
                saveWorkerRunning = false
                condition.broadcast()
                condition.unlock()
                return
            }
            pendingSave = nil
            let existing = loadedConversations
            condition.unlock()

            guard let existing else {
                ChatHistoryStore.log(
                    "skipped saving chat history because the existing file could not be loaded"
                )
                continue
            }
            let conversations = request.mergingLoadedHistory
                ? ChatHistoryStore.merged(existing, with: request.conversations)
                : request.conversations
            guard let savedConversations = ChatHistoryStore.save(conversations) else {
                condition.lock()
                let shouldRetry = pendingSave == nil && request.failedAttempts < 1
                if shouldRetry {
                    pendingSave = request.retry
                }
                condition.unlock()

                if shouldRetry {
                    ChatHistoryStore.log("retrying failed chat history save")
                    queue.asyncAfter(deadline: .now() + 0.5) { [self] in
                        drainSaves()
                    }
                    return
                }
                continue
            }

            condition.lock()
            loadedConversations = savedConversations
            condition.unlock()
        }
    }
}
