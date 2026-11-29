import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

struct NativeChatView: View {
    @ObservedObject var store: ConversationStore
    @ObservedObject private var modelCatalog = ModelCatalogStore.shared
    @ObservedObject private var accountStore = ClaudeAccountStore.shared

    let backend: AppMode
    @AppStorage("selected_model_id") private var selectedAPIModelId = ClaudeModelOption.presets[0].id
    @AppStorage("selected_account_model_id") private var selectedAccountModelId = ClaudeModelOption.accountAutoModelId
    @AppStorage("system_prompt") private var systemPrompt = ""
    @AppStorage("enable_thinking") private var enableThinking = false
    @AppStorage("enable_haptics") private var enableHaptics = true

    let onSwitchToWeb: () -> Void
    let onOpenSettings: () -> Void

    @State private var drawerOpen = false
    @State private var showAccountAuthSheet = false
    @State private var draftText = ""
    @State private var pendingAttachments: [ChatAttachment] = []
    @State private var showPhotoPicker = false
    @State private var showCameraPicker = false
    @State private var showFileImporter = false
    @State private var isStreaming = false
    @State private var streamTask: Task<Void, Never>?
    @State private var streamingMessageID: UUID?
    @FocusState private var composerFocused: Bool

    private var selectedModelId: String {
        backend == .claudeAccount ? selectedAccountModelId : selectedAPIModelId
    }

    private func setSelectedModelId(_ id: String) {
        if backend == .claudeAccount {
            selectedAccountModelId = id
        } else {
            selectedAPIModelId = id
        }
    }

    private var availableModels: [ClaudeModelOption] {
        backend == .claudeAccount ? modelCatalog.accountModels : modelCatalog.models
    }

    private var activeConversation: Conversation {
        store.activeConversation ?? Conversation(modelId: selectedModelId)
    }

    private var greetingText: String {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 12 { return "Good morning" }
        if hour < 17 { return "Good afternoon" }
        return "Good evening"
    }

    var body: some View {
        ZStack(alignment: .leading) {
            ClaudeColors.background.ignoresSafeArea()

            VStack(spacing: 0) {
                topNavigationBar
                Divider().overlay(ClaudeColors.border.opacity(0.6))

                if activeConversation.messages.isEmpty {
                    emptyHomeView
                } else {
                    messagesScrollView
                }

                composerBar
            }

            // Slide-out drawer scrim
            if drawerOpen {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.22)) {
                            drawerOpen = false
                        }
                    }
                    .transition(.opacity)
            }

            // Slide-out drawer
            if drawerOpen {
                SidebarDrawerView(
                    store: store,
                    backend: backend,
                    currentModelId: selectedModelId,
                    onSelectConversation: { conv in
                        store.select(conv)
                        if backend == .claudeAccount {
                            Task {
                                await store.ensureCloudHistoryLoaded(
                                    for: conv.id,
                                    orgUUID: accountStore.activeOrgUUID
                                )
                            }
                        }
                    },
                    onNewChat: {
                        store.createNewChat(modelId: selectedModelId)
                    },
                    onRefreshCloud: {
                        Task { await syncAccountWorkspace(force: true) }
                    },
                    onOpenAuth: {
                        showAccountAuthSheet = true
                    },
                    onSwitchToWeb: onSwitchToWeb,
                    onOpenSettings: {
                        drawerOpen = false
                        onOpenSettings()
                    },
                    onClose: {
                        withAnimation(.easeOut(duration: 0.22)) {
                            drawerOpen = false
                        }
                    }
                )
                .frame(width: min(UIScreen.main.bounds.width * 0.82, 310))
                .shadow(color: Color.black.opacity(0.22), radius: 16, x: 4, y: 0)
                .transition(.move(edge: .leading))
            }
        }
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if !drawerOpen && value.startLocation.x < 32 && value.translation.width > 60 {
                        composerFocused = false
                        withAnimation(.easeOut(duration: 0.22)) {
                            drawerOpen = true
                        }
                    } else if drawerOpen && value.translation.width < -60 {
                        withAnimation(.easeOut(duration: 0.22)) {
                            drawerOpen = false
                        }
                    }
                }
        )
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryPickerView { images in
                for img in images {
                    if let jpeg = img.jpegData(compressionQuality: 0.82) {
                        pendingAttachments.append(
                            ChatAttachment(
                                kind: .image,
                                filename: "image-\(pendingAttachments.count + 1).jpg",
                                mimeType: "image/jpeg",
                                data: jpeg
                            )
                        )
                    }
                }
            }
        }
        .sheet(isPresented: $showCameraPicker) {
            CameraCaptureView { image in
                if let jpeg = image.jpegData(compressionQuality: 0.82) {
                    pendingAttachments.append(
                        ChatAttachment(
                            kind: .image,
                            filename: "photo-\(Int(Date().timeIntervalSince1970)).jpg",
                            mimeType: "image/jpeg",
                            data: jpeg
                        )
                    )
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.plainText, .sourceCode, .json, .commaSeparatedText, .data],
            allowsMultipleSelection: true
        ) { result in
            handleImportedFiles(result)
        }
        .sheet(isPresented: $showAccountAuthSheet) {
            ClaudeAccountAuthView {
                await syncAccountWorkspace(force: true)
            }
        }
        .task {
            if backend == .claudeAccount {
                await syncAccountWorkspace()
            } else {
                await modelCatalog.refreshIfNeeded()
            }
        }
    }

    private func syncAccountWorkspace(force: Bool = false) async {
        guard backend == .claudeAccount, accountStore.isSignedIn else { return }
        if force || accountStore.organizations.isEmpty {
            _ = try? await accountStore.validateAndLoadAccount()
        }
        let orgUUID = accountStore.activeOrgUUID
        guard !orgUUID.isEmpty else { return }
        await store.syncFromCloud(orgUUID: orgUUID)
        if let active = store.activeConversation {
            await store.ensureCloudHistoryLoaded(for: active.id, orgUUID: orgUUID, force: force)
        }
    }

    // MARK: - Top Bar

    private var topNavigationBar: some View {
        HStack(spacing: 12) {
            Button {
                composerFocused = false
                withAnimation(.easeOut(duration: 0.22)) {
                    drawerOpen = true
                }
            } label: {
                ClaudeIconView(asset: "anthropicon_sidebar", size: 19)
                    .foregroundColor(ClaudeColors.textPrimary)
                    .padding(8)
            }

            Spacer()

            Menu {
                ForEach(availableModels) { option in
                    Button {
                        setSelectedModelId(option.id)
                    } label: {
                        HStack {
                            Text(option.displayName)
                            if selectedModelId == option.id {
                                Image("anthropicon_check")
                            }
                        }
                    }
                }
                if backend == .claudeAccount {
                    Divider()
                    if accountStore.isSignedIn {
                        Button {
                            Task { await syncAccountWorkspace(force: true) }
                        } label: {
                            Label("Sync Cloud Chats", image: "anthropicon_arrowClockwise")
                        }
                        if accountStore.organizations.count > 1 {
                            Menu("Organization (\(accountStore.activePlanLabel))") {
                                ForEach(accountStore.organizations) { org in
                                    Button {
                                        accountStore.selectOrganization(org.uuid)
                                        Task { await store.syncFromCloud(orgUUID: org.uuid) }
                                    } label: {
                                        HStack {
                                            Text("\(org.name) (\(org.planBadge))")
                                            if org.uuid == accountStore.activeOrgUUID {
                                                Image("anthropicon_check")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Button {
                            showAccountAuthSheet = true
                        } label: {
                            Label("Sign in to Claude.ai", image: "anthropicon_globe")
                        }
                    }
                    Button {
                        onOpenSettings()
                    } label: {
                        Label("Settings & Account", image: "anthropicon_settings")
                    }
                    Button {
                        onSwitchToWeb()
                    } label: {
                        Label("Open Web Browser Fallback", image: "anthropicon_globe")
                    }
                } else {
                    if !KeychainStore.loadAPIKey().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            Task { await modelCatalog.refreshIfNeeded(force: true) }
                        } label: {
                            Label("Refresh Live Models", image: "anthropicon_arrowClockwise")
                        }
                    }
                    Divider()
                    Button {
                        onSwitchToWeb()
                    } label: {
                        Label("Switch to Claude.ai Account", image: "anthropicon_globe")
                    }
                    Button {
                        onOpenSettings()
                    } label: {
                        Label("Settings & API Key", image: "anthropicon_settings")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(modelCatalog.displayName(for: selectedModelId))
                        .font(ClaudeFonts.sans(15, weight: .medium))
                        .foregroundColor(ClaudeColors.textPrimary)
                        .lineLimit(1)
                    if backend == .claudeAccount && accountStore.isSignedIn {
                        Text(accountStore.activePlanLabel)
                            .font(ClaudeFonts.sans(11, weight: .semibold))
                            .foregroundColor(ClaudeColors.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ClaudeColors.accent.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(ClaudeColors.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ClaudeColors.surface)
                .clipShape(Capsule())
            }

            Spacer()

            Button {
                stopStreamingIfNeeded()
                store.createNewChat(modelId: selectedModelId)
            } label: {
                ClaudeIconView(asset: "anthropicon_chatAdd", size: 19)
                    .foregroundColor(ClaudeColors.textPrimary)
                    .padding(8)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ClaudeColors.background)
    }

    // MARK: - Empty Home State

    private var emptyHomeView: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 48)

                if backend == .claudeAccount && (store.isLoadingThread || activeConversation.needsHistoryFetch) {
                    ProgressView("Loading conversation...")
                        .font(ClaudeFonts.sans(14))
                        .foregroundColor(ClaudeColors.textSecondary)
                        .padding(.top, 40)
                } else {
                    ClaudeStarburstShape()
                        .fill(ClaudeColors.accent)
                        .frame(width: 46, height: 46)

                    VStack(spacing: 8) {
                        Text(greetingText)
                            .font(ClaudeFonts.serif(30, weight: .regular))
                            .foregroundColor(ClaudeColors.textPrimary)

                        Text("How can I help you today?")
                            .font(ClaudeFonts.sans(15))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }

                    if backend == .claudeAccount && !accountStore.isSignedIn {
                        VStack(spacing: 10) {
                            Text("Sign in with your claude.ai account to chat natively with synced history, or add an API key in Settings.")
                                .font(ClaudeFonts.sans(13.5))
                                .foregroundColor(ClaudeColors.textSecondary)
                                .multilineTextAlignment(.center)

                            HStack(spacing: 10) {
                                Button {
                                    showAccountAuthSheet = true
                                } label: {
                                    Text("Sign in to Claude.ai")
                                        .font(ClaudeFonts.sans(13.5, weight: .semibold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(ClaudeColors.accent)
                                        .clipShape(Capsule())
                                }

                                Button {
                                    onOpenSettings()
                                } label: {
                                    Text("Settings / API Key")
                                        .font(ClaudeFonts.sans(13.5, weight: .medium))
                                        .foregroundColor(ClaudeColors.textPrimary)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 9)
                                        .background(ClaudeColors.surface)
                                        .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        .padding(14)
                        .background(ClaudeColors.card)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeColors.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .padding(.horizontal, 20)
                    } else if backend == .nativeAPI && KeychainStore.loadAPIKey().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        VStack(spacing: 10) {
                            Text("API Key mode requires an Anthropic console key, or use your Claude Pro / Free account in Claude.ai mode.")
                                .font(ClaudeFonts.sans(13.5))
                                .foregroundColor(ClaudeColors.textSecondary)
                                .multilineTextAlignment(.center)

                            HStack(spacing: 10) {
                                Button {
                                    onSwitchToWeb()
                                } label: {
                                    Text("Claude.ai Account")
                                        .font(ClaudeFonts.sans(13.5, weight: .medium))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(ClaudeColors.accent)
                                        .clipShape(Capsule())
                                }

                                Button {
                                    onOpenSettings()
                                } label: {
                                    Text("Add API Key")
                                        .font(ClaudeFonts.sans(13.5, weight: .medium))
                                        .foregroundColor(ClaudeColors.textPrimary)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(ClaudeColors.surface)
                                        .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        .padding(14)
                        .background(ClaudeColors.card)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeColors.border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .padding(.horizontal, 20)
                    }

                    VStack(spacing: 10) {
                        starterChip("Summarize a complex topic clearly", icon: "anthropicon_large_projects")
                        starterChip("Debug or refactor a Swift snippet", icon: "anthropicon_large_code")
                        starterChip("Draft a thoughtful reply or email", icon: "anthropicon_large_create")
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 24)
        }
        .onTapGesture { composerFocused = false }
    }

    private func starterChip(_ prompt: String, icon: String) -> some View {
        Button {
            draftText = prompt
            composerFocused = true
        } label: {
            HStack(spacing: 10) {
                ClaudeIconView(asset: icon, size: 17)
                    .foregroundColor(ClaudeColors.accent)
                Text(prompt)
                    .font(ClaudeFonts.sans(14.5))
                    .foregroundColor(ClaudeColors.textPrimary)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12))
                    .foregroundColor(ClaudeColors.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(ClaudeColors.card)
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeColors.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Conversation Thread

    private var messagesScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(activeConversation.messages) { msg in
                        messageRow(msg)
                            .id(msg.id)
                    }
                    Color.clear.frame(height: 8).id("BOTTOM_ANCHOR")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .onTapGesture { composerFocused = false }
            .onChange(of: activeConversation.messages.count) { _ in
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
            .onChange(of: activeConversation.messages.last?.text ?? "") { _ in
                if isStreaming {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: ChatMessage) -> some View {
        if msg.role == .user {
            VStack(alignment: .trailing, spacing: 8) {
                if !msg.attachments.isEmpty {
                    attachmentThumbnails(msg.attachments)
                }
                if !msg.attachmentSummaries.isEmpty {
                    attachmentSummaryChips(msg.attachmentSummaries)
                }

                if !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(msg.text)
                        .font(ClaudeFonts.sans(15.5))
                        .foregroundColor(ClaudeColors.textPrimary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(ClaudeColors.userBubble)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 42)
        } else {
            HStack(alignment: .top, spacing: 10) {
                ClaudeStarburstShape()
                    .fill(ClaudeColors.accent)
                    .frame(width: 20, height: 20)
                    .padding(.top, 3)

                VStack(alignment: .leading, spacing: 8) {
                    if msg.isError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(msg.text)
                                .font(ClaudeFonts.sans(14.5))
                                .foregroundColor(.red)
                            if backend == .claudeAccount {
                                Button("Sign in / Refresh Session") {
                                    showAccountAuthSheet = true
                                }
                                .font(ClaudeFonts.sans(13, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(ClaudeColors.accent)
                                .clipShape(Capsule())
                            }
                        }
                        .padding(12)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        MarkdownMessageView(
                            text: msg.text,
                            thinkingText: msg.thinkingText,
                            isStreaming: isStreaming && streamingMessageID == msg.id
                        )
                    }

                    if !(isStreaming && streamingMessageID == msg.id) && !msg.text.isEmpty {
                        HStack(spacing: 14) {
                            Button {
                                UIPasteboard.general.string = msg.text
                                triggerHaptic(.light)
                            } label: {
                                HStack(spacing: 4) {
                                    ClaudeIconView(asset: "anthropicon_copy", size: 12)
                                    Text("Copy")
                                }
                                .font(ClaudeFonts.sans(12))
                                .foregroundColor(ClaudeColors.textSecondary)
                            }
                            .buttonStyle(.plain)

                            if msg.id == activeConversation.messages.last?.id {
                                Button {
                                    regenerateLastAssistant()
                                } label: {
                                    HStack(spacing: 4) {
                                        ClaudeIconView(asset: "anthropicon_arrowClockwise", size: 12)
                                        Text("Retry")
                                    }
                                    .font(ClaudeFonts.sans(12))
                                    .foregroundColor(ClaudeColors.textSecondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func attachmentThumbnails(_ attachments: [ChatAttachment]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { att in
                    if att.kind == .image, let uiImg = UIImage(data: att.data) {
                        Image(uiImage: uiImg)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ClaudeColors.border, lineWidth: 1))
                    } else {
                        attachmentNameChip(att.filename)
                    }
                }
            }
        }
    }

    private func attachmentSummaryChips(_ names: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(names, id: \.self) { name in
                    attachmentNameChip(name)
                }
            }
        }
    }

    private func attachmentNameChip(_ filename: String) -> some View {
        HStack(spacing: 6) {
            Image(FileTypeIconMapper.iconAsset(forFilename: filename))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 15, height: 15)
            Text(filename)
                .font(ClaudeFonts.sans(12))
                .foregroundColor(ClaudeColors.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(ClaudeColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Composer Bar

    private var composerBar: some View {
        VStack(spacing: 8) {
            if !pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pendingAttachments) { att in
                            ZStack(alignment: .topTrailing) {
                                if att.kind == .image, let img = UIImage(data: att.data) {
                                    Image(uiImage: img)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                } else {
                                    HStack(spacing: 6) {
                                        Image(FileTypeIconMapper.iconAsset(forFilename: att.filename))
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(width: 15, height: 15)
                                        Text(att.filename)
                                            .font(ClaudeFonts.sans(12))
                                            .foregroundColor(ClaudeColors.textPrimary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(ClaudeColors.surface)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }

                                Button {
                                    pendingAttachments.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 16))
                                        .foregroundColor(ClaudeColors.textPrimary)
                                        .background(ClaudeColors.card.clipShape(Circle()))
                                }
                                .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                }
            }

            VStack(spacing: 8) {
                TextField("Message Claude", text: $draftText, axis: .vertical)
                    .font(ClaudeFonts.sans(16))
                    .foregroundColor(ClaudeColors.textPrimary)
                    .lineLimit(1...6)
                    .focused($composerFocused)
                    .padding(.horizontal, 4)
                    .padding(.top, 4)

                HStack(spacing: 10) {
                    Menu {
                        Button {
                            showPhotoPicker = true
                        } label: {
                            Label("Photo Library", image: "anthropicon_images")
                        }
                        if UIImagePickerController.isSourceTypeAvailable(.camera) {
                            Button {
                                showCameraPicker = true
                            } label: {
                                Label("Take Photo", image: "anthropicon_camera")
                            }
                        }
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Attach File", image: "anthropicon_attachment")
                        }
                    } label: {
                        ClaudeIconView(asset: "anthropicon_add", size: 15)
                            .foregroundColor(ClaudeColors.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(ClaudeColors.surface)
                            .clipShape(Circle())
                    }

                    Button {
                        enableThinking.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "brain.head.profile")
                                .font(.system(size: 12.5))
                            Text("Thinking")
                                .font(ClaudeFonts.sans(12.5, weight: .medium))
                        }
                        .foregroundColor(enableThinking ? ClaudeColors.accent : ClaudeColors.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(enableThinking ? ClaudeColors.accent.opacity(0.14) : ClaudeColors.surface)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if isStreaming {
                        Button {
                            stopStreamingIfNeeded()
                        } label: {
                            ClaudeIconView(asset: "anthropicon_stop_fill", size: 11)
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(ClaudeColors.textPrimary)
                                .clipShape(Circle())
                        }
                    } else {
                        let canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
                        Button {
                            sendMessage()
                        } label: {
                            ClaudeIconView(asset: "anthropicon_arrowUp", size: 14)
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(canSend ? ClaudeColors.accent : ClaudeColors.textSecondary.opacity(0.35))
                                .clipShape(Circle())
                        }
                        .disabled(!canSend)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudeColors.card)
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(ClaudeColors.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .shadow(color: Color.black.opacity(0.05), radius: 8, x: 0, y: 2)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .background(ClaudeColors.background)
    }

    // MARK: - Actions

    private func sendMessage() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return }

        if backend == .claudeAccount && !accountStore.isSignedIn {
            showAccountAuthSheet = true
            return
        }

        let conv = activeConversation
        if store.activeConversationID == nil {
            store.update(conv)
            store.select(conv)
        }

        let userMsg = ChatMessage(role: .user, text: trimmed, attachments: pendingAttachments)
        draftText = ""
        pendingAttachments = []
        composerFocused = false

        store.appendMessage(userMsg, to: conv.id)
        startAssistantResponse(for: conv.id)
    }

    private func regenerateLastAssistant() {
        guard !isStreaming else { return }
        var conv = activeConversation
        if conv.messages.last?.role == .assistant {
            conv.messages.removeLast()
        }
        // Rewind parent message pointer to before the last user turn so Claude.ai retries cleanly
        let beforeLastUser = conv.messages.dropLast().last?.remoteUUID
        conv.parentMessageUUID = beforeLastUser
        store.update(conv)
        startAssistantResponse(for: conv.id)
    }

    private func startAssistantResponse(for conversationID: UUID) {
        stopStreamingIfNeeded()
        triggerHaptic(.light)
        let model = selectedModelId
        let thinking = enableThinking
        if thinking && ClaudeModelOption.modelSupportsThinking(model) {
            SoundPlayer.shared.play("processing")
        } else {
            SoundPlayer.shared.play("enter")
        }

        let assistantMsg = ChatMessage(role: .assistant, text: "")
        store.appendMessage(assistantMsg, to: conversationID)
        streamingMessageID = assistantMsg.id
        isStreaming = true

        let snapshotConv = store.conversations.first(where: { $0.id == conversationID })
        let history = Array(snapshotConv?.messages.dropLast() ?? [])

        streamTask = Task {
            var accumText = ""
            var accumThinking = ""
            let applyDelta: @MainActor (StreamDelta) -> Void = { delta in
                switch delta {
                case .text(let chunk):
                    accumText += chunk
                case .thinking(let chunk):
                    accumThinking += chunk
                }
                store.updateMessage(
                    id: assistantMsg.id,
                    in: conversationID,
                    text: accumText,
                    thinkingText: accumThinking,
                    persist: false
                )
            }
            do {
                switch backend {
                case .claudeAccount, .webBrowser:
                    try await streamAccountResponse(
                        conversationID: conversationID,
                        snapshotConv: snapshotConv,
                        history: history,
                        assistantMsgID: assistantMsg.id,
                        model: model,
                        thinking: thinking,
                        onDelta: applyDelta
                    )
                case .nativeAPI:
                    let apiKey = KeychainStore.loadAPIKey()
                    let sys = systemPrompt
                    try await AnthropicAPIService.shared.streamMessage(
                        apiKey: apiKey,
                        model: model,
                        systemPrompt: sys,
                        messages: history,
                        enableThinking: thinking,
                        onDelta: applyDelta
                    )
                }

                store.updateMessage(
                    id: assistantMsg.id,
                    in: conversationID,
                    text: accumText,
                    thinkingText: accumThinking,
                    persist: true
                )
                triggerHaptic(.soft)
                SoundPlayer.shared.play("exit")
            } catch is CancellationError {
                store.updateMessage(
                    id: assistantMsg.id,
                    in: conversationID,
                    text: accumText,
                    thinkingText: accumThinking,
                    persist: true
                )
            } catch {
                SoundPlayer.shared.play("disconnected")
                store.updateMessage(
                    id: assistantMsg.id,
                    in: conversationID,
                    text: error.localizedDescription,
                    isError: true,
                    persist: true
                )
            }

            isStreaming = false
            streamingMessageID = nil
        }
    }

    private func streamAccountResponse(
        conversationID: UUID,
        snapshotConv: Conversation?,
        history: [ChatMessage],
        assistantMsgID: UUID,
        model: String,
        thinking: Bool,
        onDelta: @escaping @MainActor (StreamDelta) -> Void
    ) async throws {
        guard accountStore.isSignedIn else {
            throw ClaudeAccountError.notSignedIn
        }
        if accountStore.activeOrgUUID.isEmpty {
            try await accountStore.validateAndLoadAccount()
        }
        let orgUUID = accountStore.activeOrgUUID
        guard !orgUUID.isEmpty else {
            throw ClaudeAccountError.missingOrganization
        }

        var convUUID = snapshotConv?.remoteUUID ?? ""
        if convUUID.isEmpty {
            convUUID = conversationID.uuidString.lowercased()
            try await ClaudeAccountService.shared.createConversation(
                orgUUID: orgUUID,
                convUUID: convUUID,
                modelId: model
            )
            store.setCloudMetadata(
                for: conversationID,
                remoteUUID: convUUID,
                isCloudSynced: true,
                needsHistoryFetch: false
            )
        }

        guard let lastHuman = history.last(where: { $0.role == .user }) else {
            throw ClaudeAccountError.invalidResponse
        }
        let promptText = lastHuman.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? " "
            : lastHuman.text
        let parentUUID = snapshotConv?.parentMessageUUID

        try await ClaudeAccountService.shared.streamCompletion(
            orgUUID: orgUUID,
            convUUID: convUUID,
            prompt: promptText,
            parentMessageUUID: parentUUID,
            modelId: model,
            enableThinking: thinking,
            attachments: lastHuman.attachments,
            onMessageIDs: { assistantRemoteUUID, humanRemoteUUID in
                store.updateMessageRemoteUUID(id: lastHuman.id, in: conversationID, remoteUUID: humanRemoteUUID)
                store.updateMessageRemoteUUID(id: assistantMsgID, in: conversationID, remoteUUID: assistantRemoteUUID)
                if let assistantRemoteUUID, !assistantRemoteUUID.isEmpty {
                    store.setCloudMetadata(
                        for: conversationID,
                        parentMessageUUID: assistantRemoteUUID,
                        persist: false
                    )
                }
            },
            onDelta: onDelta
        )
    }

    private func stopStreamingIfNeeded() {
        let wasStreamingAccount = isStreaming && backend == .claudeAccount
        let orgUUID = accountStore.activeOrgUUID
        let remoteUUID = activeConversation.remoteUUID

        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
        streamingMessageID = nil

        if wasStreamingAccount, !orgUUID.isEmpty, let remoteUUID, !remoteUUID.isEmpty {
            Task {
                await ClaudeAccountService.shared.stopResponse(orgUUID: orgUUID, convUUID: remoteUUID)
            }
        }
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard enableHaptics else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            if let img = UIImage(data: data), let jpeg = img.jpegData(compressionQuality: 0.82) {
                pendingAttachments.append(
                    ChatAttachment(kind: .image, filename: url.lastPathComponent, mimeType: "image/jpeg", data: jpeg)
                )
            } else {
                pendingAttachments.append(
                    ChatAttachment(kind: .textFile, filename: url.lastPathComponent, mimeType: "text/plain", data: data)
                )
            }
        }
    }
}

private struct CameraCaptureView: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (UIImage) -> Void
        let dismiss: DismissAction

        init(onCapture: @escaping (UIImage) -> Void, dismiss: DismissAction) {
            self.onCapture = onCapture
            self.dismiss = dismiss
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage {
                onCapture(img)
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}

private struct PhotoLibraryPickerView: UIViewControllerRepresentable {
    let onSelect: ([UIImage]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 4
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onSelect: ([UIImage]) -> Void
        let dismiss: DismissAction

        init(onSelect: @escaping ([UIImage]) -> Void, dismiss: DismissAction) {
            self.onSelect = onSelect
            self.dismiss = dismiss
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            dismiss()
            guard !results.isEmpty else { return }
            let group = DispatchGroup()
            var loaded: [UIImage] = []
            let lock = NSLock()
            for res in results where res.itemProvider.canLoadObject(ofClass: UIImage.self) {
                group.enter()
                res.itemProvider.loadObject(ofClass: UIImage.self) { obj, _ in
                    if let img = obj as? UIImage {
                        lock.lock()
                        loaded.append(img)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) { [onSelect] in
                if !loaded.isEmpty {
                    onSelect(loaded)
                }
            }
        }
    }
}
