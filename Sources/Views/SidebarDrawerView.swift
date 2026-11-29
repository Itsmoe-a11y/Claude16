import SwiftUI

struct SidebarDrawerView: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject private var accountStore = ClaudeAccountStore.shared

    let backend: AppMode
    let currentModelId: String
    let onSelectConversation: (Conversation) -> Void
    let onNewChat: () -> Void
    let onRefreshCloud: () -> Void
    let onOpenAuth: () -> Void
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
                    ClaudeIconView(asset: "anthropicon_sidebar", size: 18)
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
                    ClaudeIconView(asset: "anthropicon_add", size: 14)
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

            // Search box + cloud sync
            HStack(spacing: 8) {
                ClaudeIconView(asset: "anthropicon_search", size: 13)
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
                } else if backend == .claudeAccount && accountStore.isSignedIn {
                    Button {
                        onRefreshCloud()
                    } label: {
                        if store.isSyncingCloud {
                            ProgressView()
                                .scaleEffect(0.7)
                        } else {
                            ClaudeIconView(asset: "anthropicon_arrowClockwise", size: 13)
                                .foregroundColor(ClaudeColors.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSyncingCloud)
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

            // Bottom account / mode + settings footer
            VStack(spacing: 8) {
                if backend == .claudeAccount {
                    if accountStore.isSignedIn {
                        Button {
                            onOpenSettings()
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(ClaudeColors.accent.opacity(0.16))
                                    .frame(width: 32, height: 32)
                                    .overlay(
                                        ClaudeStarburstShape()
                                            .fill(ClaudeColors.accent)
                                            .frame(width: 16, height: 16)
                                    )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(accountStore.accountEmail.isEmpty ? (accountStore.activeOrganization?.name ?? "Claude.ai Account") : accountStore.accountEmail)
                                        .font(ClaudeFonts.sans(13.5, weight: .medium))
                                        .foregroundColor(ClaudeColors.textPrimary)
                                        .lineLimit(1)
                                    Text("\(accountStore.activePlanLabel) plan · Native Sync")
                                        .font(ClaudeFonts.sans(11.5))
                                        .foregroundColor(ClaudeColors.textSecondary)
                                }
                                Spacer()
                                ClaudeIconView(asset: "anthropicon_settings", size: 15)
                                    .foregroundColor(ClaudeColors.textSecondary)
                            }
                            .padding(10)
                            .background(ClaudeColors.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            onOpenAuth()
                            onClose()
                        } label: {
                            HStack(spacing: 10) {
                                ClaudeIconView(asset: "anthropicon_globe", size: 16)
                                    .foregroundColor(.white)
                                Text("Sign in to Claude.ai")
                                    .font(ClaudeFonts.sans(14, weight: .semibold))
                                    .foregroundColor(.white)
                                Spacer()
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 12))
                                    .foregroundColor(.white.opacity(0.9))
                            }
                            .padding(10)
                            .background(ClaudeColors.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)

                        Button {
                            onOpenSettings()
                        } label: {
                            HStack(spacing: 10) {
                                ClaudeIconView(asset: "anthropicon_settings", size: 15)
                                    .foregroundColor(ClaudeColors.textSecondary)
                                Text("Settings & Modes")
                                    .font(ClaudeFonts.sans(14, weight: .medium))
                                    .foregroundColor(ClaudeColors.textPrimary)
                                Spacer()
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Button {
                        onSwitchToWeb()
                        onClose()
                    } label: {
                        HStack(spacing: 10) {
                            ClaudeIconView(asset: "anthropicon_globe", size: 16)
                                .foregroundColor(ClaudeColors.accent)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Claude.ai Account Mode")
                                    .font(ClaudeFonts.sans(14, weight: .medium))
                                    .foregroundColor(ClaudeColors.textPrimary)
                                Text("Use your claude.ai Pro / Free account")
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
                            ClaudeIconView(asset: "anthropicon_settings", size: 15)
                                .foregroundColor(ClaudeColors.textSecondary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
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
                    ClaudeIconView(asset: "anthropicon_pin_fill", size: 11)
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
                Label(conv.isPinned ? "Unpin" : "Pin", image: conv.isPinned ? "anthropicon_pin_fill" : "anthropicon_pin")
            }

            Button {
                renameDraft = conv.title
                renamingConv = conv
            } label: {
                Label("Rename", image: "anthropicon_edit")
            }

            Divider()

            Button(role: .destructive) {
                store.delete(conv.id)
            } label: {
                Label("Delete", image: "anthropicon_trash")
            }
        }
    }
}
