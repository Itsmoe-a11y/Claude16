import SwiftUI

struct ContentView: View {
    @StateObject private var conversationStore = ConversationStore()
    @StateObject private var webController = ClaudeWebController()
    @ObservedObject private var modelCatalog = ModelCatalogStore.shared

    @AppStorage("app_mode") private var appModeRaw = AppMode.webApp.rawValue
    @AppStorage("appearance_pref") private var appearanceRaw = AppearancePreference.system.rawValue
    @AppStorage("web_ua_preset_v2") private var uaPresetRaw = WebUserAgentPreset.safari26.rawValue
    @AppStorage("web_compat_mode_v1") private var compatModeRaw = WebCompatMode.standard.rawValue
    @AppStorage("show_web_floating_pill") private var showFloatingPill = true

    @State private var showingSettings = false
    @State private var showSplash = true

    private var activeMode: AppMode {
        AppMode(rawValue: appModeRaw) ?? .webApp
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
                case .webApp:
                    ClaudeWebModeView(
                        controller: webController,
                        userAgentPreset: uaPreset,
                        selectedUAPresetRaw: $uaPresetRaw,
                        compatMode: compatMode,
                        selectedCompatModeRaw: $compatModeRaw,
                        showFloatingPill: showFloatingPill,
                        onOpenSettings: { showingSettings = true },
                        onSwitchToNative: { appModeRaw = AppMode.nativeAPI.rawValue }
                    )
                case .nativeAPI:
                    NativeChatView(
                        store: conversationStore,
                        onSwitchToWeb: { appModeRaw = AppMode.webApp.rawValue },
                        onOpenSettings: { showingSettings = true }
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .claudeDeviceDidShake)) { _ in
                if !showFloatingPill && activeMode == .webApp {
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
            SettingsView(webController: webController)
                .preferredColorScheme(appearancePref.colorScheme)
        }
        .task {
            await modelCatalog.refreshIfNeeded()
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
