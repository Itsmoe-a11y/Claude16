import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    @AppStorage("app_mode") private var appModeRaw = AppMode.webApp.rawValue
    @AppStorage("appearance_pref") private var appearanceRaw = AppearancePreference.system.rawValue
    @AppStorage("web_ua_preset") private var uaPresetRaw = WebUserAgentPreset.safari16.rawValue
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
                    Picker("User-Agent", selection: $uaPresetRaw) {
                        ForEach(WebUserAgentPreset.allCases) { preset in
                            Text(preset.label).tag(preset.rawValue)
                        }
                    }
                    Toggle("Show Floating Claude Button", isOn: $showFloatingPill)

                    Button("Reload claude.ai") {
                        webController.reload()
                        dismiss()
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
                    Text("Use Claude.ai mode for Free, Pro, and Max subscriptions. If you hide the floating button, shake your phone to open Settings.")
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
                            Image(systemName: revealKey ? "eye.slash" : "eye")
                                .foregroundColor(ClaudeColors.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Button("Save API Key") {
                        KeychainStore.saveAPIKey(apiKeyInput)
                    }
                    .foregroundColor(ClaudeColors.accent)

                    Picker("Model", selection: $selectedModelId) {
                        ForEach(ClaudeModelOption.presets) { model in
                            Text(model.displayName).tag(model.id)
                        }
                        if !ClaudeModelOption.presets.contains(where: { $0.id == selectedModelId }) {
                            Text(selectedModelId).tag(selectedModelId)
                        }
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
            .alert("Web Data Cleared", isPresented: $clearedWebNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Cookies and cached web storage have been cleared.")
            }
        }
    }
}
