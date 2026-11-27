import SwiftUI

struct SidebarDrawerView: View {
    @ObservedObject var store: ConversationStore
    let currentModelId: String
    let onSelectConversation: (Conversation) -> Void
    let onNewChat: () -> Void
    let onSwitchToWeb: () -> Void
    let onOpenSettings: () -> Void
    let onClose: () -> Void

    @State private var searchText = ""
    @State private var renamingConv: Conversation?
    @State private var renameDraft = ""

    private var filtered: [Conversation] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.conversations }
        return store.conversations.filter { conv in
            conv.title.lowercased().contains(q) ||
            conv.messages.contains { $0.text.lowercased().contains(q) }
        }
    }

    private var pinnedList: [Conversation] {
        filtered.filter(\.isPinned)
    }

    private var recentGroups: [(String, [Conversation])] {
        let cal = Calendar.current
        let unpinned = filtered.filter { !$0.isPinned }
        var today: [Conversation] = []
        var yesterday: [Conversation] = []
        var week: [Conversation] = []
        var older: [Conversation] = []

        let sevenDaysAgo = cal.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        for conv in unpinned {
            if cal.isDateInToday(conv.updatedAt) {
                today.append(conv)
            } else if cal.isDateInYesterday(conv.updatedAt) {
                yesterday.append(conv)
            } else if conv.updatedAt >= sevenDaysAgo {
                week.append(conv)
            } else {
                older.append(conv)
            }
        }
        var sections: [(String, [Conversation])] = []
        if !today.isEmpty { sections.append(("Today", today)) }
        if !yesterday.isEmpty { sections.append(("Yesterday", yesterday)) }
        if !week.isEmpty { sections.append(("Previous 7 Days", week)) }
        if !older.isEmpty { sections.append(("Older", older)) }
        return sections
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 9) {
                ClaudeStarburstShape()
                    .fill(ClaudeColors.accent)
                    .frame(width: 24, height: 24)
                ClaudeWordmarkShape()
                    .fill(ClaudeColors.textPrimary, style: FillStyle(eoFill: true))
                    .frame(width: 21 * ClaudeWordmarkShape.aspectRatio, height: 21)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 17))
                        .foregroundColor(ClaudeColors.textSecondary)
                        .padding(6)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            // New chat button
            Button {
                onNewChat()
                onClose()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                    Text("New chat")
                        .font(ClaudeFonts.sans(15, weight: .medium))
                    Spacer()
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(ClaudeColors.accent)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            // Search box
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundColor(ClaudeColors.textSecondary)
                TextField("Search chats", text: $searchText)
                    .font(ClaudeFonts.sans(14))
                    .foregroundColor(ClaudeColors.textPrimary)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(ClaudeColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            // Conversations list
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !pinnedList.isEmpty {
                        sectionHeader("Pinned")
                        ForEach(pinnedList) { conv in
                            conversationRow(conv)
                        }
                    }

                    ForEach(recentGroups, id: \.0) { title, items in
                        sectionHeader(title)
                        ForEach(items) { conv in
                            conversationRow(conv)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 16)
            }

            Divider().overlay(ClaudeColors.border)

            // Bottom mode switcher + settings footer
            VStack(spacing: 8) {
                Button {
                    onSwitchToWeb()
                    onClose()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "globe")
                            .font(.system(size: 15))
                            .foregroundColor(ClaudeColors.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Claude.ai Account Mode")
                                .font(ClaudeFonts.sans(14, weight: .medium))
                                .foregroundColor(ClaudeColors.textPrimary)
                            Text("Use your claude.ai Pro / Free login")
                                .font(ClaudeFonts.sans(11.5))
                                .foregroundColor(ClaudeColors.textSecondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }
                    .padding(10)
                    .background(ClaudeColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                Button {
                    onOpenSettings()
                } label: {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(ClaudeColors.accent.opacity(0.16))
                            .frame(width: 30, height: 30)
                            .overlay(
                                ClaudeStarburstShape()
                                    .fill(ClaudeColors.accent)
                                    .frame(width: 15, height: 15)
                            )
                        Text("Settings & API Key")
                            .font(ClaudeFonts.sans(14, weight: .medium))
                            .foregroundColor(ClaudeColors.textPrimary)
                        Spacer()
                        Image(systemName: "gearshape")
                            .font(.system(size: 15))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeColors.background)
        .alert("Rename Chat", isPresented: Binding(
            get: { renamingConv != nil },
            set: { if !$0 { renamingConv = nil } }
        )) {
            TextField("Chat title", text: $renameDraft)
            Button("Cancel", role: .cancel) { renamingConv = nil }
            Button("Save") {
                if let conv = renamingConv {
                    store.rename(conv.id, title: renameDraft)
                }
                renamingConv = nil
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(ClaudeFonts.sans(11.5, weight: .semibold))
            .foregroundColor(ClaudeColors.textSecondary)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func conversationRow(_ conv: Conversation) -> some View {
        let isSelected = store.activeConversationID == conv.id
        return Button {
            onSelectConversation(conv)
            onClose()
        } label: {
            HStack(spacing: 8) {
                if conv.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundColor(ClaudeColors.accent)
                }
                Text(conv.title)
                    .font(ClaudeFonts.sans(14.5, weight: isSelected ? .medium : .regular))
                    .foregroundColor(ClaudeColors.textPrimary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(isSelected ? ClaudeColors.surface : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                store.togglePin(conv.id)
            } label: {
                Label(conv.isPinned ? "Unpin" : "Pin", systemImage: conv.isPinned ? "pin.slash" : "pin")
            }

            Button {
                renameDraft = conv.title
                renamingConv = conv
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive) {
                store.delete(conv.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}
