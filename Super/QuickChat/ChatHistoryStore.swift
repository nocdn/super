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
    struct Conversation: Identifiable, Codable {
        let id: UUID
        let startedAt: Date
        var updatedAt: Date
        var messages: [ChatMessage]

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

    struct DeletedConversation {
        let conversation: Conversation
        let index: Int
    }

    private(set) var conversations: [Conversation]

    init() {
        conversations = Self.load()
    }

    func upsert(id: UUID, messages: [ChatMessage]) {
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
        } else {
            conversations.append(
                Conversation(
                    id: id,
                    startedAt: firstUserDate,
                    updatedAt: updatedAt,
                    messages: persistableMessages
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
        let saveStart = DispatchTime.now().uptimeNanoseconds
        do {
            let directory = Self.storeURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let encodeStart = DispatchTime.now().uptimeNanoseconds
            let data = try JSONEncoder().encode(conversations)
            let encodeMilliseconds = Self.milliseconds(since: encodeStart)
            let writeStart = DispatchTime.now().uptimeNanoseconds
            try data.write(to: Self.storeURL, options: .atomic)
            let writeMilliseconds = Self.milliseconds(since: writeStart)
            let messageCount = conversations.reduce(0) { $0 + $1.messages.count }
            HotkeyLogger.log(
                "perf.ui.history.persist conversations=\(conversations.count) messages=\(messageCount) bytes=\(data.count) encodeMs=\(encodeMilliseconds) writeMs=\(writeMilliseconds) totalMs=\(Self.milliseconds(since: saveStart))"
            )
        } catch {
            HotkeyLogger.log(
                "failed saving chat history: \(error.localizedDescription)"
            )
        }
    }

    private static func load() -> [Conversation] {
        let loadStart = DispatchTime.now().uptimeNanoseconds
        do {
            let data = try Data(contentsOf: storeURL)
            let decodeStart = DispatchTime.now().uptimeNanoseconds
            let loaded = try JSONDecoder().decode([Conversation].self, from: data)
            let decodeMilliseconds = milliseconds(since: decodeStart)
            let sorted = loaded.sorted {
                if $0.updatedAt == $1.updatedAt {
                    return $0.startedAt > $1.startedAt
                }
                return $0.updatedAt > $1.updatedAt
            }
            let messageCount = sorted.reduce(0) { $0 + $1.messages.count }
            HotkeyLogger.log(
                "perf.ui.history.load conversations=\(sorted.count) messages=\(messageCount) bytes=\(data.count) decodeMs=\(decodeMilliseconds) totalMs=\(milliseconds(since: loadStart))"
            )
            return sorted
        } catch where (error as? CocoaError)?.code == .fileReadNoSuchFile {
            return []
        } catch {
            HotkeyLogger.log(
                "failed loading chat history: \(error.localizedDescription)"
            )
            return []
        }
    }

    private static let storeURL: URL = {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        let directoryName = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return root
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("chat-history-v1.json", isDirectory: false)
    }()

    private static func milliseconds(since startedAtNanoseconds: UInt64) -> Int {
        let elapsed = DispatchTime.now().uptimeNanoseconds - startedAtNanoseconds
        return Int(elapsed / 1_000_000)
    }
}
