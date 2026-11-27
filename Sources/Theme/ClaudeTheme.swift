import SwiftUI
import UIKit

enum ClaudeColors {
    static let accent = Color(hex: 0xD97757)
    static let accentPressed = Color(hex: 0xC46141)

    static let background = dynamicColor(light: 0xFAF9F5, dark: 0x1A1918)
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
