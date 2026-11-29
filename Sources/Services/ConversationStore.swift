import Foundation
import SwiftUI

@MainActor
final class ConversationStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var activeConversationID: UUID?
    @Published var isSyncingCloud = false
    @Published var isLoadingThread = false
    @Published var cloudSyncError: String?

    private let fileURL: URL
    private let defaultModelId: String

    init(
        filename: String = "conversations.json",
        defaultModelId: String = ClaudeModelOption.presets[0].id
    ) {
        self.defaultModelId = defaultModelId
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("Claude16", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent(filename)
        load()
        if conversations.isEmpty {
            let initial = Conversation(modelId: defaultModelId)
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
        if let current = activeConversation, current.messages.isEmpty, !current.isPinned, !current.isCloudSynced {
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

    func setCloudMetadata(
        for conversationID: UUID,
        remoteUUID: String? = nil,
        parentMessageUUID: String? = nil,
        isCloudSynced: Bool? = nil,
        needsHistoryFetch: Bool? = nil,
        persist: Bool = true
    ) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        if let remoteUUID { conversations[idx].remoteUUID = remoteUUID }
        if let parentMessageUUID { conversations[idx].parentMessageUUID = parentMessageUUID }
        if let isCloudSynced { conversations[idx].isCloudSynced = isCloudSynced }
        if let needsHistoryFetch { conversations[idx].needsHistoryFetch = needsHistoryFetch }
        if persist { save() }
    }

    func updateMessageRemoteUUID(id messageID: UUID, in conversationID: UUID, remoteUUID: String?) {
        guard let remoteUUID,
              let cIdx = conversations.firstIndex(where: { $0.id == conversationID }),
              let mIdx = conversations[cIdx].messages.firstIndex(where: { $0.id == messageID }) else { return }
        conversations[cIdx].messages[mIdx].remoteUUID = remoteUUID
    }

    func syncFromCloud(orgUUID: String) async {
        guard !orgUUID.isEmpty, !isSyncingCloud else { return }
        isSyncingCloud = true
        cloudSyncError = nil
        defer { isSyncingCloud = false }

        do {
            let remoteList = try await ClaudeAccountService.shared.listConversations(orgUUID: orgUUID)
            let existingByRemote = Dictionary(
                conversations.compactMap { conv in
                    conv.remoteUUID.map { ($0.lowercased(), conv) }
                },
                uniquingKeysWith: { first, _ in first }
            )

            // Preserve empty local "New chat" draft if active
            let activeEmptyDraft: Conversation? = {
                guard let current = activeConversation,
                      !current.isCloudSynced,
                      current.messages.isEmpty else { return nil }
                return current
            }()

            var merged: [Conversation] = []
            for remote in remoteList {
                let key = (remote.remoteUUID ?? remote.id.uuidString).lowercased()
                if let cached = existingByRemote[key] {
                    let remoteNewer = remote.updatedAt.timeIntervalSince(cached.updatedAt) > 1.5
                    var updated = cached
                    updated.title = remote.title
                    updated.isPinned = remote.isPinned
                    updated.updatedAt = remote.updatedAt
                    updated.modelId = remote.modelId
                    updated.parentMessageUUID = remote.parentMessageUUID ?? cached.parentMessageUUID
                    updated.isCloudSynced = true
                    if remoteNewer {
                        updated.needsHistoryFetch = true
                    }
                    merged.append(updated)
                } else {
                    merged.append(remote)
                }
            }

            if let draft = activeEmptyDraft {
                merged.insert(draft, at: 0)
            } else if merged.isEmpty {
                let fresh = Conversation(modelId: defaultModelId)
                merged = [fresh]
            }

            conversations = merged
            sortConversations()
            if activeConversationID == nil || !conversations.contains(where: { $0.id == activeConversationID }) {
                activeConversationID = conversations.first?.id
            }
            save()
        } catch {
            cloudSyncError = error.localizedDescription
        }
    }

    func ensureCloudHistoryLoaded(for conversationID: UUID, orgUUID: String, force: Bool = false) async {
        guard !orgUUID.isEmpty,
              let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let conv = conversations[idx]
        guard conv.isCloudSynced, let remoteUUID = conv.remoteUUID, !remoteUUID.isEmpty else { return }
        guard force || conv.needsHistoryFetch || conv.messages.isEmpty else { return }

        isLoadingThread = true
        defer { isLoadingThread = false }

        do {
            let details = try await ClaudeAccountService.shared.fetchConversation(orgUUID: orgUUID, convUUID: remoteUUID)
            guard let liveIdx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
            conversations[liveIdx].messages = details.messages
            conversations[liveIdx].parentMessageUUID = details.leafMessageUUID
            if let model = details.modelId, !model.isEmpty {
                conversations[liveIdx].modelId = model
            }
            if let title = details.title, !title.isEmpty {
                conversations[liveIdx].title = title
            }
            conversations[liveIdx].needsHistoryFetch = false
            save()
        } catch {
            cloudSyncError = error.localizedDescription
        }
    }

    func clearAll() {
        let fresh = Conversation(modelId: defaultModelId)
        conversations = [fresh]
        activeConversationID = fresh.id
        cloudSyncError = nil
        save()
    }

    func togglePin(_ conversationID: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[idx].isPinned.toggle()
        let newPinned = conversations[idx].isPinned
        let remoteUUID = conversations[idx].remoteUUID
        let isCloud = conversations[idx].isCloudSynced
        sortConversations()
        save()

        if isCloud, let remoteUUID, !ClaudeAccountStore.shared.activeOrgUUID.isEmpty {
            let orgUUID = ClaudeAccountStore.shared.activeOrgUUID
            Task {
                try? await ClaudeAccountService.shared.setStarred(orgUUID: orgUUID, convUUID: remoteUUID, isStarred: newPinned)
            }
        }
    }

    func rename(_ conversationID: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[idx].title = trimmed
        let remoteUUID = conversations[idx].remoteUUID
        let isCloud = conversations[idx].isCloudSynced
        save()

        if isCloud, let remoteUUID, !ClaudeAccountStore.shared.activeOrgUUID.isEmpty {
            let orgUUID = ClaudeAccountStore.shared.activeOrgUUID
            Task {
                try? await ClaudeAccountService.shared.renameConversation(orgUUID: orgUUID, convUUID: remoteUUID, title: trimmed)
            }
        }
    }

    func delete(_ conversationID: UUID) {
        let deleted = conversations.first(where: { $0.id == conversationID })
        conversations.removeAll { $0.id == conversationID }
        if conversations.isEmpty {
            let fresh = Conversation(modelId: defaultModelId)
            conversations = [fresh]
            activeConversationID = fresh.id
        } else if activeConversationID == conversationID {
            activeConversationID = conversations.first?.id
        }
        save()

        if let deleted, deleted.isCloudSynced, let remoteUUID = deleted.remoteUUID,
           !ClaudeAccountStore.shared.activeOrgUUID.isEmpty {
            let orgUUID = ClaudeAccountStore.shared.activeOrgUUID
            Task {
                try? await ClaudeAccountService.shared.deleteConversation(orgUUID: orgUUID, convUUID: remoteUUID)
            }
        }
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
