import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var modelCatalog = ModelCatalogStore.shared

    @AppStorage("app_mode") private var appModeRaw = AppMode.webApp.rawValue
    @AppStorage("appearance_pref") private var appearanceRaw = AppearancePreference.system.rawValue
    @AppStorage("web_ua_preset_v2") private var uaPresetRaw = WebUserAgentPreset.safari26.rawValue
    @AppStorage("web_compat_mode_v1") private var compatModeRaw = WebCompatMode.standard.rawValue
    @AppStorage("show_web_floating_pill") private var showFloatingPill = true
    @AppStorage("selected_model_id") private var selectedModelId = ClaudeModelOption.presets[0].id
    @AppStorage("system_prompt") private var systemPrompt = ""
    @AppStorage("enable_thinking") private var enableThinking = false
    @AppStorage("enable_haptics") private var enableHaptics = true
    @AppStorage("enable_sounds") private var enableSounds = true

    @ObservedObject var webController: ClaudeWebController
    @State private var apiKeyInput: String = KeychainStore.loadAPIKey()
    @State private var revealKey = false
    @State private var customModelInput: String = ""
    @State private var clearedWebNotice = false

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

                    Button("Clear Cookies & Web Cache", role: .destructive) {
                        Task {
                            await webController.clearWebsiteData()
                            clearedWebNotice = true
                        }
                    }
                } header: {
                    Text("Claude.ai Account Mode")
                } footer: {
                    Text("Uses modern Safari 26 compatibility profile with iOS 16 WebKit polyfills. If a sign-in flow prefers desktop mode, switch Browser Profile above. Shake your phone anytime to open Settings if the floating button is hidden.")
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
            }
            .alert("Web Data Cleared", isPresented: $clearedWebNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Cookies and cached web storage have been cleared.")
            }
        }
    }
}
