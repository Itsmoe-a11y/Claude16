import SwiftUI
import UIKit

enum ClaudeColors {
    static let accent = Color(hex: 0xD97757)
    static let accentPressed = Color(hex: 0xC46141)

    static let background = dynamicColor(light: 0xFAF9F5, dark: 0x1A1918)
    static let launchBackground = dynamicColor(light: 0xF9F9F7, dark: 0x151515)
    static let launchAnthropicTint = dynamicColor(light: 0x7B7974, dark: 0x97958D)
    static let surface = dynamicColor(light: 0xF0EEE6, dark: 0x262523)
    static let card = dynamicColor(light: 0xFFFFFF, dark: 0x2F2E2B)
    static let border = dynamicColor(light: 0xE5E2D9, dark: 0x3A3835)
    static let textPrimary = dynamicColor(light: 0x141413, dark: 0xFAF9F5)
    static let textSecondary = dynamicColor(light: 0x6B6860, dark: 0xA8A49B)
    static let userBubble = dynamicColor(light: 0xF0EEE6, dark: 0x2A2926)
    static let codeBackground = dynamicColor(light: 0x1E1D1B, dark: 0x121110)
    static let codeHeader = dynamicColor(light: 0x2B2926, dark: 0x1B1A18)

    static let uiBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(hex: 0x1A1918) : UIColor(hex: 0xFAF9F5)
    }

    private static func dynamicColor(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
    }
}

/// Renders an official monochrome template vector asset from the ClaudeIcons catalog.
struct ClaudeIconView: View {
    let asset: String
    var size: CGFloat = 16

    var body: some View {
        Image(asset)
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

/// Maps code block languages and file names to official full-color FileTypeIcon vector assets.
enum FileTypeIconMapper {
    private static let languageMap: [String: String] = [
        "swift": "FileTypeIconSwift",
        "py": "FileTypeIconPython",
        "python": "FileTypeIconPython",
        "python3": "FileTypeIconPython",
        "js": "FileTypeIconJavascript",
        "javascript": "FileTypeIconJavascript",
        "mjs": "FileTypeIconJavascript",
        "cjs": "FileTypeIconJavascript",
        "ts": "FileTypeIconTypescript",
        "typescript": "FileTypeIconTypescript",
        "jsx": "FileTypeIconReact",
        "tsx": "FileTypeIconReact",
        "react": "FileTypeIconReact",
        "sh": "FileTypeIconBash",
        "bash": "FileTypeIconBash",
        "zsh": "FileTypeIconBash",
        "shell": "FileTypeIconBash",
        "console": "FileTypeIconBash",
        "json": "FileTypeIconJson",
        "jsonc": "FileTypeIconJson",
        "json5": "FileTypeIconJson",
        "html": "FileTypeIconHtml",
        "htm": "FileTypeIconHtml",
        "xml": "FileTypeIconHtml",
        "css": "FileTypeIconCss",
        "scss": "FileTypeIconSass",
        "sass": "FileTypeIconSass",
        "md": "FileTypeIconMarkdown",
        "markdown": "FileTypeIconMarkdown",
        "mdx": "FileTypeIconMarkdown",
        "rs": "FileTypeIconRust",
        "rust": "FileTypeIconRust",
        "go": "FileTypeIconGo",
        "golang": "FileTypeIconGo",
        "c": "FileTypeIconC",
        "objc": "FileTypeIconC",
        "cpp": "FileTypeIconCpp",
        "c++": "FileTypeIconCpp",
        "cxx": "FileTypeIconCpp",
        "cc": "FileTypeIconCpp",
        "hpp": "FileTypeIconCpp",
        "rb": "FileTypeIconRuby",
        "ruby": "FileTypeIconRuby",
        "yml": "FileTypeIconYml",
        "yaml": "FileTypeIconYml",
        "sql": "FileTypeIconDatabase",
        "postgres": "FileTypeIconDatabase",
        "postgresql": "FileTypeIconDatabase",
        "sqlite": "FileTypeIconDatabase",
        "mysql": "FileTypeIconDatabase",
        "docker": "FileTypeIconDocker",
        "dockerfile": "FileTypeIconDocker",
        "svelte": "FileTypeIconSvelte",
        "vue": "FileTypeIconVue",
        "astro": "FileTypeIconAstro",
        "graphql": "FileTypeIconGraphql",
        "gql": "FileTypeIconGraphql",
        "tf": "FileTypeIconTerraform",
        "hcl": "FileTypeIconTerraform",
        "terraform": "FileTypeIconTerraform",
        "wasm": "FileTypeIconWasm",
        "wat": "FileTypeIconWasm",
        "zig": "FileTypeIconZig",
        "svg": "FileTypeIconSvg",
        "csv": "FileTypeIconTable",
        "tsv": "FileTypeIconTable",
        "txt": "FileTypeIconText",
        "text": "FileTypeIconText",
        "plaintext": "FileTypeIconText",
        "diff": "FileTypeIconGit",
        "git": "FileTypeIconGit",
        "postcss": "FileTypeIconPostcss",
        "tailwind": "FileTypeIconTailwind"
    ]

    private static let extensionMap: [String: String] = [
        "swift": "FileTypeIconSwift",
        "py": "FileTypeIconPython",
        "pyw": "FileTypeIconPython",
        "js": "FileTypeIconJavascript",
        "mjs": "FileTypeIconJavascript",
        "cjs": "FileTypeIconJavascript",
        "ts": "FileTypeIconTypescript",
        "mts": "FileTypeIconTypescript",
        "jsx": "FileTypeIconReact",
        "tsx": "FileTypeIconReact",
        "sh": "FileTypeIconBash",
        "bash": "FileTypeIconBash",
        "zsh": "FileTypeIconBash",
        "json": "FileTypeIconJson",
        "html": "FileTypeIconHtml",
        "htm": "FileTypeIconHtml",
        "plist": "FileTypeIconHtml",
        "xml": "FileTypeIconHtml",
        "css": "FileTypeIconCss",
        "scss": "FileTypeIconSass",
        "sass": "FileTypeIconSass",
        "md": "FileTypeIconMarkdown",
        "markdown": "FileTypeIconMarkdown",
        "mdx": "FileTypeIconMarkdown",
        "rs": "FileTypeIconRust",
        "go": "FileTypeIconGo",
        "c": "FileTypeIconC",
        "h": "FileTypeIconC",
        "m": "FileTypeIconC",
        "cpp": "FileTypeIconCpp",
        "cc": "FileTypeIconCpp",
        "cxx": "FileTypeIconCpp",
        "hpp": "FileTypeIconCpp",
        "mm": "FileTypeIconCpp",
        "rb": "FileTypeIconRuby",
        "yml": "FileTypeIconYml",
        "yaml": "FileTypeIconYml",
        "sql": "FileTypeIconDatabase",
        "db": "FileTypeIconDatabase",
        "sqlite": "FileTypeIconDatabase",
        "svelte": "FileTypeIconSvelte",
        "vue": "FileTypeIconVue",
        "astro": "FileTypeIconAstro",
        "graphql": "FileTypeIconGraphql",
        "gql": "FileTypeIconGraphql",
        "tf": "FileTypeIconTerraform",
        "tfvars": "FileTypeIconTerraform",
        "wasm": "FileTypeIconWasm",
        "zig": "FileTypeIconZig",
        "pdf": "FileTypeIconPdf",
        "doc": "FileTypeIconWord",
        "docx": "FileTypeIconWord",
        "csv": "FileTypeIconTable",
        "tsv": "FileTypeIconTable",
        "xlsx": "FileTypeIconTable",
        "ppt": "FileTypeIconSlides",
        "pptx": "FileTypeIconSlides",
        "key": "FileTypeIconSlides",
        "zip": "FileTypeIconZip",
        "tar": "FileTypeIconZip",
        "gz": "FileTypeIconZip",
        "tgz": "FileTypeIconZip",
        "svg": "FileTypeIconSvg",
        "png": "FileTypeIconImage",
        "jpg": "FileTypeIconImage",
        "jpeg": "FileTypeIconImage",
        "webp": "FileTypeIconImage",
        "gif": "FileTypeIconImage",
        "heic": "FileTypeIconImage",
        "ttf": "FileTypeIconFont",
        "otf": "FileTypeIconFont",
        "woff": "FileTypeIconFont",
        "woff2": "FileTypeIconFont",
        "txt": "FileTypeIconText",
        "log": "FileTypeIconText",
        "rtf": "FileTypeIconText"
    ]

    static func iconAsset(forLanguage rawLanguage: String) -> String {
        let key = rawLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.isEmpty { return "FileTypeIconDefault" }
        return languageMap[key] ?? "FileTypeIconDefault"
    }

    static func iconAsset(forFilename rawName: String) -> String {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "dockerfile" || lower.hasSuffix(".dockerfile") { return "FileTypeIconDocker" }
        if lower == "package.json" || lower == "package-lock.json" { return "FileTypeIconNpm" }
        if lower == "bun.lockb" || lower == "bun.lock" || lower == "bunfig.toml" { return "FileTypeIconBun" }
        if lower.hasPrefix(".gitignore") || lower.hasPrefix(".gitattributes") { return "FileTypeIconGit" }
        if lower.hasPrefix(".prettierrc") { return "FileTypeIconPrettier" }
        if lower.hasPrefix("eslint") || lower.hasPrefix(".eslint") { return "FileTypeIconEslint" }
        if lower.hasPrefix("vite.config") { return "FileTypeIconVite" }
        if lower.hasPrefix("webpack.config") { return "FileTypeIconWebpack" }
        if lower.hasPrefix("tailwind.config") { return "FileTypeIconTailwind" }
        if lower.hasPrefix("biome.json") { return "FileTypeIconBiome" }
        if lower == "claude.md" { return "FileTypeIconClaude" }

        let ext = (lower as NSString).pathExtension
        if !ext.isEmpty, let match = extensionMap[ext] {
            return match
        }
        return "FileTypeIconDefault"
    }
}

enum ClaudeFonts {
    private static let sansRegular = "AnthropicSansMobileVariable-TextRegular"
    private static let sansItalic = "AnthropicSansMobileVariable-TextRegularItalic"
    private static let serifRegular = "AnthropicSerifMobileVariable-TextRegular"
    private static let serifItalic = "AnthropicSerifMobileVariable-TextRegularItalic"
    private static let monoRegular = "JetBrainsMono-Regular"

    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if UIFont(name: sansRegular, size: size) != nil {
            return Font.custom(sansRegular, size: size).weight(weight)
        }
        return .system(size: size, weight: weight, design: .default)
    }

    static func sansItalicFont(_ size: CGFloat) -> Font {
        if UIFont(name: sansItalic, size: size) != nil {
            return Font.custom(sansItalic, size: size)
        }
        return .system(size: size, weight: .regular, design: .default).italic()
    }

    static func serif(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if UIFont(name: serifRegular, size: size) != nil {
            return Font.custom(serifRegular, size: size).weight(weight)
        }
        return .system(size: size, weight: weight, design: .serif)
    }

    static func serifItalicFont(_ size: CGFloat) -> Font {
        if UIFont(name: serifItalic, size: size) != nil {
            return Font.custom(serifItalic, size: size)
        }
        return .system(size: size, weight: .regular, design: .serif).italic()
    }

    static func mono(_ size: CGFloat) -> Font {
        if UIFont(name: monoRegular, size: size) != nil {
            return Font.custom(monoRegular, size: size)
        }
        return .system(size: size, weight: .regular, design: .monospaced)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: alpha)
    }
}
