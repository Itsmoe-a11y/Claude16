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
    case safari16
    case safari17
    case desktop

    var id: String { rawValue }

    var label: String {
        switch self {
        case .safari16: return "Mobile Safari (iOS 16)"
        case .safari17: return "Mobile Safari (iOS 17.5)"
        case .desktop: return "Desktop Safari (macOS)"
        }
    }

    var userAgentString: String {
        switch self {
        case .safari16:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
        case .safari17:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        case .desktop:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
        }
    }
}

struct ClaudeModelOption: Identifiable, Hashable {
    let id: String
    let displayName: String
    let tagline: String
    let supportsThinking: Bool

    static let presets: [ClaudeModelOption] = [
        ClaudeModelOption(
            id: "claude-sonnet-4-20250514",
            displayName: "Claude Sonnet 4",
            tagline: "Best balance of intelligence and speed",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-opus-4-20250514",
            displayName: "Claude Opus 4",
            tagline: "Most capable for complex reasoning",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-3-7-sonnet-20250219",
            displayName: "Claude 3.7 Sonnet",
            tagline: "Hybrid reasoning with extended thinking",
            supportsThinking: true
        ),
        ClaudeModelOption(
            id: "claude-3-5-haiku-20241022",
            displayName: "Claude 3.5 Haiku",
            tagline: "Fastest responses for everyday tasks",
            supportsThinking: false
        )
    ]

    static func displayName(for id: String) -> String {
        if let match = presets.first(where: { $0.id == id }) {
            return match.displayName
        }
        return id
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
