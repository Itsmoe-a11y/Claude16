import SwiftUI

struct ContentView: View {
    @StateObject private var accountConversationStore = ConversationStore(
        filename: "account_conversations.json",
        defaultModelId: ClaudeModelOption.accountAutoModelId
    )
    @StateObject private var apiConversationStore = ConversationStore(
        filename: "conversations.json",
        defaultModelId: ClaudeModelOption.presets[0].id
    )
    @StateObject private var webController = ClaudeWebController()
    @ObservedObject private var modelCatalog = ModelCatalogStore.shared
    @ObservedObject private var accountStore = ClaudeAccountStore.shared

    @AppStorage("app_mode_v2") private var appModeRaw = AppMode.resolveInitialModeRaw()
    @AppStorage("appearance_pref") private var appearanceRaw = AppearancePreference.system.rawValue
    @AppStorage("web_ua_preset_v2") private var uaPresetRaw = WebUserAgentPreset.safari26.rawValue
    @AppStorage("web_compat_mode_v1") private var compatModeRaw = WebCompatMode.standard.rawValue
    @AppStorage("show_web_floating_pill") private var showFloatingPill = true

    @State private var showingSettings = false
    @State private var showSplash = true

    private var activeMode: AppMode {
        AppMode(rawValue: appModeRaw) ?? .claudeAccount
    }

    private var appearancePref: AppearancePreference {
        AppearancePreference(rawValue: appearanceRaw) ?? .system
    }

    private var uaPreset: WebUserAgentPreset {
        WebUserAgentPreset(rawValue: uaPresetRaw) ?? .safari26
    }

    private var compatMode: WebCompatMode {
        WebCompatMode(rawValue: compatModeRaw) ?? .standard
    }

    var body: some View {
        ZStack {
            ClaudeColors.background.ignoresSafeArea()

            Group {
                switch activeMode {
                case .claudeAccount:
                    NativeChatView(
                        store: accountConversationStore,
                        backend: .claudeAccount,
                        onSwitchToWeb: { appModeRaw = AppMode.webBrowser.rawValue },
                        onOpenSettings: { showingSettings = true }
                    )
                    .id(AppMode.claudeAccount)
                case .nativeAPI:
                    NativeChatView(
                        store: apiConversationStore,
                        backend: .nativeAPI,
                        onSwitchToWeb: { appModeRaw = AppMode.claudeAccount.rawValue },
                        onOpenSettings: { showingSettings = true }
                    )
                    .id(AppMode.nativeAPI)
                case .webBrowser:
                    ClaudeWebModeView(
                        controller: webController,
                        userAgentPreset: uaPreset,
                        selectedUAPresetRaw: $uaPresetRaw,
                        compatMode: compatMode,
                        selectedCompatModeRaw: $compatModeRaw,
                        showFloatingPill: showFloatingPill,
                        onOpenSettings: { showingSettings = true },
                        onSwitchToNative: { appModeRaw = AppMode.claudeAccount.rawValue }
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .claudeDeviceDidShake)) { _ in
                if !showFloatingPill && activeMode == .webBrowser {
                    showingSettings = true
                }
            }

            if showSplash {
                ZStack {
                    ClaudeColors.launchBackground.ignoresSafeArea()
                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            ClaudeStarburstShape()
                                .fill(ClaudeColors.accent)
                                .frame(width: 42, height: 42)
                            ClaudeWordmarkShape()
                                .fill(ClaudeColors.textPrimary, style: FillStyle(eoFill: true))
                                .frame(width: 32 * ClaudeWordmarkShape.aspectRatio, height: 32)
                        }
                        Spacer()
                        AnthropicWordmarkShape()
                            .fill(ClaudeColors.launchAnthropicTint, style: FillStyle(eoFill: true))
                            .frame(width: 17 * AnthropicWordmarkShape.aspectRatio, height: 17)
                            .padding(.bottom, 32)
                    }
                }
                .transition(.opacity)
                .zIndex(100)
            }
        }
        .preferredColorScheme(appearancePref.colorScheme)
        .sheet(isPresented: $showingSettings) {
            SettingsView(
                webController: webController,
                accountConversationStore: accountConversationStore
            )
            .preferredColorScheme(appearancePref.colorScheme)
        }
        .task {
            await modelCatalog.refreshIfNeeded()
            await accountStore.refreshIfSignedIn()
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                withAnimation(.easeOut(duration: 0.25)) {
                    showSplash = false
                }
            }
        }
    }
}
