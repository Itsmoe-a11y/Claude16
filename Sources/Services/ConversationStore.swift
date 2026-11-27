import Foundation
import SwiftUI

@MainActor
final class ConversationStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var activeConversationID: UUID?

    private let fileURL: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("Claude16", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("conversations.json")
        load()
        if conversations.isEmpty {
            let initial = Conversation()
            conversations = [initial]
            activeConversationID = initial.id
        } else if activeConversationID == nil {
            activeConversationID = conversations.first?.id
        }
    }

    var activeConversation: Conversation? {
        guard let id = activeConversationID else { return conversations.first }
        return conversations.first(where: { $0.id == id })
    }

    func select(_ conversation: Conversation) {
        activeConversationID = conversation.id
    }

    @discardableResult
    func createNewChat(modelId: String) -> Conversation {
        // Reuse existing empty non-pinned draft if already open
        if let current = activeConversation, current.messages.isEmpty, !current.isPinned {
            var updated = current
            updated.modelId = modelId
            update(updated)
            return updated
        }
        let conv = Conversation(modelId: modelId)
        conversations.insert(conv, at: 0)
        activeConversationID = conv.id
        save()
        return conv
    }

    func update(_ conversation: Conversation) {
        if let idx = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[idx] = conversation
        } else {
            conversations.insert(conversation, at: 0)
        }
        sortConversations()
        save()
    }

    func appendMessage(_ message: ChatMessage, to conversationID: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[idx].messages.append(message)
        conversations[idx].updatedAt = Date()
        if conversations[idx].title == "New chat", message.role == .user {
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
                conversations[idx].title = String(singleLine.prefix(48))
            } else if let firstAttachment = message.attachments.first {
                conversations[idx].title = firstAttachment.filename
            }
        }
        sortConversations()
        save()
    }

    func updateMessage(id messageID: UUID, in conversationID: UUID, text: String? = nil, thinkingText: String? = nil, isError: Bool? = nil, persist: Bool = false) {
        guard let cIdx = conversations.firstIndex(where: { $0.id == conversationID }),
              let mIdx = conversations[cIdx].messages.firstIndex(where: { $0.id == messageID }) else { return }
        if let text { conversations[cIdx].messages[mIdx].text = text }
        if let thinkingText { conversations[cIdx].messages[mIdx].thinkingText = thinkingText }
        if let isError { conversations[cIdx].messages[mIdx].isError = isError }
        conversations[cIdx].updatedAt = Date()
        if persist { save() }
    }

    func togglePin(_ conversationID: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[idx].isPinned.toggle()
        sortConversations()
        save()
    }

    func rename(_ conversationID: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[idx].title = trimmed
        save()
    }

    func delete(_ conversationID: UUID) {
        conversations.removeAll { $0.id == conversationID }
        if conversations.isEmpty {
            let fresh = Conversation()
            conversations = [fresh]
            activeConversationID = fresh.id
        } else if activeConversationID == conversationID {
            activeConversationID = conversations.first?.id
        }
        save()
    }

    private func sortConversations() {
        conversations.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        conversations = decoded
        sortConversations()
    }

    func save() {
        let snapshot = conversations
        let targetURL = fileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: targetURL, options: .atomic)
            }
        }
    }
}
