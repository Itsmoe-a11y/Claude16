import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var modelCatalog = ModelCatalogStore.shared
    @ObservedObject private var accountStore = ClaudeAccountStore.shared

    @AppStorage("app_mode_v2") private var appModeRaw = AppMode.resolveInitialModeRaw()
    @AppStorage("appearance_pref") private var appearanceRaw = AppearancePreference.system.rawValue
    @AppStorage("web_ua_preset_v2") private var uaPresetRaw = WebUserAgentPreset.safari26.rawValue
    @AppStorage("web_compat_mode_v1") private var compatModeRaw = WebCompatMode.standard.rawValue
    @AppStorage("show_web_floating_pill") private var showFloatingPill = true
    @AppStorage("selected_model_id") private var selectedModelId = ClaudeModelOption.presets[0].id
    @AppStorage("selected_account_model_id") private var selectedAccountModelId = ClaudeModelOption.accountAutoModelId
    @AppStorage("system_prompt") private var systemPrompt = ""
    @AppStorage("enable_thinking") private var enableThinking = false
    @AppStorage("enable_haptics") private var enableHaptics = true
    @AppStorage("enable_sounds") private var enableSounds = true

    @ObservedObject var webController: ClaudeWebController
    @ObservedObject var accountConversationStore: ConversationStore
    @State private var apiKeyInput: String = KeychainStore.loadAPIKey()
    @State private var revealKey = false
    @State private var customModelInput: String = ""
    @State private var clearedWebNotice = false
    @State private var showAccountAuthSheet = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Active Mode", selection: $appModeRaw) {
                        ForEach(AppMode.allCases) { mode in
                            Text(mode.displayName).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)

                    if let mode = AppMode(rawValue: appModeRaw) {
                        Text(mode.subtitle)
                            .font(ClaudeFonts.sans(13))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }
                } header: {
                    Text("Experience Mode")
                }

                Section {
                    Picker("Theme", selection: $appearanceRaw) {
                        ForEach(AppearancePreference.allCases) { pref in
                            Text(pref.label).tag(pref.rawValue)
                        }
                    }
                    Toggle("Haptic Feedback", isOn: $enableHaptics)
                    Toggle("Claude UI Sounds", isOn: $enableSounds)
                } header: {
                    Text("Appearance")
                }

                Section {
                    if accountStore.isSignedIn {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(accountStore.accountEmail.isEmpty ? "Connected to claude.ai" : accountStore.accountEmail)
                                    .font(ClaudeFonts.sans(14.5, weight: .medium))
                                Text(accountStore.activeOrganization?.name ?? "Personal Workspace")
                                    .font(ClaudeFonts.sans(12))
                                    .foregroundColor(ClaudeColors.textSecondary)
                            }
                            Spacer()
                            Text(accountStore.activePlanLabel)
                                .font(ClaudeFonts.sans(12, weight: .semibold))
                                .foregroundColor(ClaudeColors.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(ClaudeColors.accent.opacity(0.14))
                                .clipShape(Capsule())
                        }

                        if accountStore.organizations.count > 1 {
                            Picker("Workspace", selection: Binding(
                                get: { accountStore.activeOrgUUID },
                                set: { newOrg in
                                    accountStore.selectOrganization(newOrg)
                                    Task { await accountConversationStore.syncFromCloud(orgUUID: newOrg) }
                                }
                            )) {
                                ForEach(accountStore.organizations) { org in
                                    Text("\(org.name) (\(org.planBadge))").tag(org.uuid)
                                }
                            }
                        }

                        Picker("Claude.ai Model", selection: $selectedAccountModelId) {
                            ForEach(modelCatalog.accountModels) { model in
                                Text(model.displayName).tag(model.id)
                            }
                            if !modelCatalog.accountModels.contains(where: { $0.id == selectedAccountModelId }) {
                                Text(selectedAccountModelId).tag(selectedAccountModelId)
                            }
                        }

                        Button("Sync Cloud Chats & Account") {
                            Task {
                                _ = try? await accountStore.validateAndLoadAccount()
                                if !accountStore.activeOrgUUID.isEmpty {
                                    await accountConversationStore.syncFromCloud(orgUUID: accountStore.activeOrgUUID)
                                }
                            }
                        }
                        .foregroundColor(ClaudeColors.accent)

                        Button("Reconnect / Switch Account") {
                            showAccountAuthSheet = true
                        }
                        .foregroundColor(ClaudeColors.accent)

                        Button("Sign Out of Claude.ai", role: .destructive) {
                            accountStore.signOut()
                            accountConversationStore.clearAll()
                        }
                    } else {
                        Button("Sign in to Claude.ai Account") {
                            showAccountAuthSheet = true
                        }
                        .foregroundColor(ClaudeColors.accent)
                    }

                    if let err = accountStore.lastErrorMessage, !err.isEmpty {
                        Text(err)
                            .font(ClaudeFonts.sans(12))
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("Claude.ai Account (Native Client)")
                } footer: {
                    Text("Uses claude.ai directly over HTTPS with native SwiftUI views—just like the official iOS app—without keeping a background WebView running.")
                }

                Section {
                    HStack {
                        Text("WebKit Engine")
                        Spacer()
                        Text(ClaudeWebController.webKitEngineSummary)
                            .font(ClaudeFonts.sans(12.5))
                            .foregroundColor(ClaudeColors.textSecondary)
                            .multilineTextAlignment(.trailing)
                    }

                    Picker("Browser Profile", selection: $uaPresetRaw) {
                        ForEach(WebUserAgentPreset.allCases) { preset in
                            Text(preset.label).tag(preset.rawValue)
                        }
                    }
                    Picker("Compatibility Mode", selection: $compatModeRaw) {
                        ForEach(WebCompatMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    Toggle("Show Floating Claude Button", isOn: $showFloatingPill)

                    Button("Reload claude.ai") {
                        webController.reload()
                        dismiss()
                    }

                    Button("Flush Script Cache (Keep Login)") {
                        Task {
                            await webController.clearCacheAndReload()
                            dismiss()
                        }
                    }

                    Button("Clear WebKit Cookies & Cache", role: .destructive) {
                        Task {
                            await webController.clearWebsiteData()
                            clearedWebNotice = true
                        }
                    }
                } header: {
                    Text("Web Fallback Browser (Advanced)")
                } footer: {
                    Text("Optional WebKit browser mode with iOS 16 compatibility polyfills. Shake your phone anytime to open Settings if the floating button is hidden.")
                }

                Section {
                    HStack {
                        Group {
                            if revealKey {
                                TextField("sk-ant-...", text: $apiKeyInput)
                            } else {
                                SecureField("sk-ant-...", text: $apiKeyInput)
                            }
                        }
                        .font(ClaudeFonts.mono(13))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                        Button {
                            revealKey.toggle()
                        } label: {
                            ClaudeIconView(
                                asset: revealKey ? "anthropicon_eye_slash" : "anthropicon_eye",
                                size: 16
                            )
                            .foregroundColor(ClaudeColors.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Button("Save API Key & Sync Models") {
                        KeychainStore.saveAPIKey(apiKeyInput)
                        Task {
                            await modelCatalog.refreshIfNeeded(force: true)
                        }
                    }
                    .foregroundColor(ClaudeColors.accent)

                    Picker("Model", selection: $selectedModelId) {
                        ForEach(modelCatalog.models) { model in
                            Text(model.displayName).tag(model.id)
                        }
                        if !modelCatalog.models.contains(where: { $0.id == selectedModelId }) {
                            Text(selectedModelId).tag(selectedModelId)
                        }
                    }

                    Button {
                        KeychainStore.saveAPIKey(apiKeyInput)
                        Task {
                            await modelCatalog.refreshIfNeeded(force: true)
                        }
                    } label: {
                        HStack {
                            Text("Refresh Live Models from API")
                                .foregroundColor(ClaudeColors.accent)
                            Spacer()
                            if modelCatalog.isRefreshing {
                                ProgressView()
                                    .scaleEffect(0.8)
                            } else {
                                ClaudeIconView(asset: "anthropicon_arrowClockwise", size: 13)
                                    .foregroundColor(ClaudeColors.accent)
                            }
                        }
                    }
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || modelCatalog.isRefreshing)

                    if let status = modelCatalog.syncStatusMessage {
                        Text(status)
                            .font(ClaudeFonts.sans(12))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }

                    HStack {
                        TextField("Custom model ID (optional)", text: $customModelInput)
                            .font(ClaudeFonts.mono(13))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !customModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("Use") {
                                selectedModelId = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                customModelInput = ""
                            }
                            .foregroundColor(ClaudeColors.accent)
                        }
                    }

                    Toggle("Extended Thinking (Supported Models)", isOn: $enableThinking)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("System Prompt")
                            .font(ClaudeFonts.sans(13))
                            .foregroundColor(ClaudeColors.textSecondary)
                        TextEditor(text: $systemPrompt)
                            .font(ClaudeFonts.sans(14))
                            .frame(minHeight: 76)
                    }
                } header: {
                    Text("Native API Mode (console.anthropic.com)")
                }
            }
            .scrollContentBackground(.hidden)
            .background(ClaudeColors.background)
            .navigationTitle("Claude Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        KeychainStore.saveAPIKey(apiKeyInput)
                        dismiss()
                    }
                    .font(ClaudeFonts.sans(15, weight: .semibold))
                    .foregroundColor(ClaudeColors.accent)
                }
            }
            .task {
                await modelCatalog.refreshIfNeeded()
                await accountStore.refreshIfSignedIn()
            }
            .sheet(isPresented: $showAccountAuthSheet) {
                ClaudeAccountAuthView {
                    if !accountStore.activeOrgUUID.isEmpty {
                        await accountConversationStore.syncFromCloud(orgUUID: accountStore.activeOrgUUID)
                    }
                }
            }
            .alert("Web Data Cleared", isPresented: $clearedWebNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Cookies and cached web storage have been cleared.")
            }
        }
    }
}
