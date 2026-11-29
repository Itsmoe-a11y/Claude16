import Foundation
import SwiftUI

enum AppMode: String, CaseIterable, Identifiable, Codable {
    case webApp = "web"
    case nativeAPI = "api"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .webApp: return "Claude.ai Account"
        case .nativeAPI: return "Native API"
        }
    }

    var subtitle: String {
        switch self {
        case .webApp: return "Uses your claude.ai Free, Pro, or Max login"
        case .nativeAPI: return "Pure SwiftUI client using an Anthropic API key"
        }
    }
}

enum AppearancePreference: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum WebUserAgentPreset: String, CaseIterable, Identifiable {
    case safari26
    case safari18
    case desktop
    case chromeMobile

    var id: String { rawValue }

    var label: String {
        switch self {
        case .safari26: return "Mobile Safari (iOS 26)"
        case .safari18: return "Mobile Safari (iOS 18.7)"
        case .desktop: return "Desktop Safari (macOS 26)"
        case .chromeMobile: return "Chrome Mobile (iOS 26)"
        }
    }

    var isDesktop: Bool {
        self == .desktop
    }

    var userAgentString: String {
        switch self {
        case .safari26:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        case .safari18:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.7 Mobile/15E148 Safari/604.1"
        case .desktop:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        case .chromeMobile:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/142.0.7444.175 Mobile/15E148 Safari/604.1"
        }
    }
}

enum WebCompatMode: String, CaseIterable, Identifiable {
    case standard
    case noThirdParty
    case bootOnly
    case htmlOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "Standard (All Modules)"
        case .noThirdParty: return "No Captcha / Trackers"
        case .bootOnly: return "Boot Script Only"
        case .htmlOnly: return "HTML Only (No Loader)"
        }
    }
}

struct ClaudeModelOption: Identifiable, Hashable, Codable {
    let id: String
    let displayName: String
    let tagline: String
    let supportsThinking: Bool

    static let presets: [ClaudeModelOption] = [
        ClaudeModelOption(
            id: "claude-sonnet-5-5",
            displayName: "Claude Sonnet 5.5",
            tagline: "Best combination of speed and intelligence",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-opus-5-5",
            displayName: "Claude Opus 5.5",
            tagline: "Flagship capability for coding and complex reasoning",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-haiku-5-5",
            displayName: "Claude Haiku 5.5",
            tagline: "Fastest model for everyday & high-speed tasks",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-fable-5-2",
            displayName: "Claude Fable 5.2",
            tagline: "Deep reasoning and long-horizon workflows",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-opus-4-8",
            displayName: "Claude Opus 4.8",
            tagline: "High-capability Opus 4 series",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-opus-4-7",
            displayName: "Claude Opus 4.7",
            tagline: "Reasoning & agentic Opus 4.7 release",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-sonnet-4-6",
            displayName: "Claude Sonnet 4.6",
            tagline: "Balanced Sonnet 4 series",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-haiku-4-5",
            displayName: "Claude Haiku 4.5",
            tagline: "Lightweight Haiku 4 series",
            supportsThinking: true
        )
    ]

    static func modelSupportsThinking(_ modelId: String) -> Bool {
        let lower = modelId.lowercased()
        if lower.contains("claude-3-") && !lower.contains("3-7") && !lower.contains("3.7") {
            return false
        }
        return true
    }

    static func displayName(for id: String) -> String {
        if let match = presets.first(where: { $0.id == id }) {
            return match.displayName
        }
        return id
    }
}

@MainActor
final class ModelCatalogStore: ObservableObject {
    static let shared = ModelCatalogStore()

    @Published private(set) var models: [ClaudeModelOption]
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var syncStatusMessage: String?

    private let cacheKey = "claude16_cached_models_v2"
    private let syncDateKey = "claude16_models_synced_at_v2"
    private let migrationKey = "claude16_migrated_default_model_v102"

    private init() {
        var initial = ClaudeModelOption.presets
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let decoded = try? JSONDecoder().decode([ClaudeModelOption].self, from: data),
           !decoded.isEmpty {
            initial = Self.merge(live: decoded, fallbacks: ClaudeModelOption.presets)
        }
        self.models = initial
        if let ts = UserDefaults.standard.object(forKey: syncDateKey) as? Date {
            self.lastSyncedAt = ts
        }

        // Migrate v1.0.1 default model ID cleanly on upgrade
        if !UserDefaults.standard.bool(forKey: migrationKey) {
            UserDefaults.standard.set(true, forKey: migrationKey)
            let current = UserDefaults.standard.string(forKey: "selected_model_id")
            if current == nil || current == "claude-sonnet-4-20250514" || current == "claude-opus-4-20250514" {
                UserDefaults.standard.set(ClaudeModelOption.presets[0].id, forKey: "selected_model_id")
            }
        }
    }

    func displayName(for id: String) -> String {
        models.first(where: { $0.id == id })?.displayName ?? ClaudeModelOption.displayName(for: id)
    }

    func refreshIfNeeded(force: Bool = false) async {
        let key = KeychainStore.loadAPIKey().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }

        if !force, let last = lastSyncedAt, Date().timeIntervalSince(last) < 3600 {
            return
        }
        guard !isRefreshing else { return }

        isRefreshing = true
        syncStatusMessage = nil
        do {
            let fetched = try await AnthropicAPIService.shared.fetchModels(apiKey: key)
            if !fetched.isEmpty {
                let merged = Self.merge(live: fetched, fallbacks: ClaudeModelOption.presets)
                self.models = merged
                self.lastSyncedAt = Date()
                self.syncStatusMessage = "Synced \(fetched.count) live models"
                if let encoded = try? JSONEncoder().encode(fetched) {
                    UserDefaults.standard.set(encoded, forKey: cacheKey)
                }
                UserDefaults.standard.set(self.lastSyncedAt, forKey: syncDateKey)
            }
        } catch {
            if force {
                self.syncStatusMessage = error.localizedDescription
            }
        }
        isRefreshing = false
    }

    private static func merge(live: [ClaudeModelOption], fallbacks: [ClaudeModelOption]) -> [ClaudeModelOption] {
        var result: [ClaudeModelOption] = []
        var seen: Set<String> = []
        for m in live {
            if seen.insert(m.id).inserted {
                let presetMatch = fallbacks.first(where: { $0.id == m.id })
                result.append(ClaudeModelOption(
                    id: m.id,
                    displayName: m.displayName.isEmpty ? (presetMatch?.displayName ?? m.id) : m.displayName,
                    tagline: presetMatch?.tagline ?? m.tagline,
                    supportsThinking: presetMatch?.supportsThinking ?? ClaudeModelOption.modelSupportsThinking(m.id)
                ))
            }
        }
        for p in fallbacks where seen.insert(p.id).inserted {
            result.append(p)
        }
        return result
    }
}

struct ChatAttachment: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case image
        case textFile
    }

    let id: UUID
    let kind: Kind
    let filename: String
    let mimeType: String
    let data: Data

    init(id: UUID = UUID(), kind: Kind, filename: String, mimeType: String, data: Data) {
        self.id = id
        self.kind = kind
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }
}

enum ChatRole: String, Codable {
    case user
    case assistant
}

struct ChatMessage: Identifiable, Codable, Equatable {
    let id: UUID
    let role: ChatRole
    var text: String
    var thinkingText: String
    var attachments: [ChatAttachment]
    let createdAt: Date
    var isError: Bool

    init(
        id: UUID = UUID(),
        role: ChatRole,
        text: String,
        thinkingText: String = "",
        attachments: [ChatAttachment] = [],
        createdAt: Date = Date(),
        isError: Bool = false
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.thinkingText = thinkingText
        self.attachments = attachments
        self.createdAt = createdAt
        self.isError = isError
    }
}

struct Conversation: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var messages: [ChatMessage]
    var modelId: String
    var isPinned: Bool
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String = "New chat",
        messages: [ChatMessage] = [],
        modelId: String = ClaudeModelOption.presets[0].id,
        isPinned: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.messages = messages
        self.modelId = modelId
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
