import SwiftUI
import UIKit

private enum MarkdownBlock: Identifiable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bullet(String)
    case numbered(index: String, text: String)
    case quote(String)
    case code(language: String, code: String)

    var id: String {
        switch self {
        case .heading(let l, let t): return "h\(l):\(t.hashValue)"
        case .paragraph(let t): return "p:\(t.hashValue)"
        case .bullet(let t): return "b:\(t.hashValue)"
        case .numbered(let i, let t): return "n:\(i):\(t.hashValue)"
        case .quote(let t): return "q:\(t.hashValue)"
        case .code(let lang, let code): return "c:\(lang):\(code.hashValue)"
        }
    }
}

struct MarkdownMessageView: View {
    let text: String
    let thinkingText: String
    let isStreaming: Bool

    @State private var showThinking = false
    @State private var thinkingPhraseIndex = 0

    private static let thinkingPhrases = [
        "thinking…",
        "thinking some more…",
        "almost done thinking…"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !thinkingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                thinkingDisclosure
            }

            let blocks = Self.parseBlocks(text)
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }

            if isStreaming && text.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.78)
                        .tint(ClaudeColors.accent)
                    Text(Self.thinkingPhrases[thinkingPhraseIndex])
                        .font(ClaudeFonts.sans(14))
                        .foregroundColor(ClaudeColors.textSecondary)
                }
                .padding(.vertical, 4)
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        if isStreaming && thinkingPhraseIndex == 0 {
                            thinkingPhraseIndex = 1
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                        if isStreaming && thinkingPhraseIndex <= 1 {
                            thinkingPhraseIndex = 2
                        }
                    }
                }
            }
        }
    }

    private var thinkingDisclosure: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showThinking.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showThinking ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Thought process")
                        .font(ClaudeFonts.sans(13, weight: .medium))
                }
                .foregroundColor(ClaudeColors.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ClaudeColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ClaudeColors.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)

            if showThinking {
                Text(thinkingText)
                    .font(ClaudeFonts.sans(13.5))
                    .foregroundColor(ClaudeColors.textSecondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClaudeColors.surface.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            inlineText(content)
                .font(ClaudeFonts.serif(level == 1 ? 21 : (level == 2 ? 18.5 : 16.5), weight: .semibold))
                .foregroundColor(ClaudeColors.textPrimary)
                .padding(.top, 4)

        case .paragraph(let content):
            inlineText(content)
                .font(ClaudeFonts.serif(16))
                .foregroundColor(ClaudeColors.textPrimary)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)

        case .bullet(let content):
            HStack(alignment: .top, spacing: 8) {
                Text("•")
                    .font(ClaudeFonts.serif(16, weight: .bold))
                    .foregroundColor(ClaudeColors.textSecondary)
                inlineText(content)
                    .font(ClaudeFonts.serif(16))
                    .foregroundColor(ClaudeColors.textPrimary)
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .numbered(let index, let content):
            HStack(alignment: .top, spacing: 8) {
                Text(index)
                    .font(ClaudeFonts.sans(14.5, weight: .medium))
                    .foregroundColor(ClaudeColors.textSecondary)
                    .padding(.top, 1)
                inlineText(content)
                    .font(ClaudeFonts.serif(16))
                    .foregroundColor(ClaudeColors.textPrimary)
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .quote(let content):
            HStack(alignment: .top, spacing: 10) {
                Rectangle()
                    .fill(ClaudeColors.accent)
                    .frame(width: 3)
                    .cornerRadius(1.5)
                inlineText(content)
                    .font(ClaudeFonts.serifItalicFont(15.5))
                    .foregroundColor(ClaudeColors.textSecondary)
                    .lineSpacing(3.5)
            }
            .padding(.vertical, 2)

        case .code(let language, let code):
            CodeBlockCard(language: language, code: code)
        }
    }

    private func inlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    private static func parseBlocks(_ input: String) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        let lines = input.components(separatedBy: "\n")
        var i = 0
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            result.append(.paragraph(paragraphBuffer.joined(separator: "\n")))
            paragraphBuffer.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                result.append(.code(language: lang, code: codeLines.joined(separator: "\n")))
                i += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                flushParagraph()
                result.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                result.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                result.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                result.append(.bullet(String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("> ") {
                flushParagraph()
                result.append(.quote(String(trimmed.dropFirst(2))))
            } else if let dotRange = trimmed.range(of: ". "),
                      let prefixNum = Int(trimmed[..<dotRange.lowerBound]),
                      prefixNum > 0 && prefixNum < 1000 {
                flushParagraph()
                let idxStr = String(trimmed[..<dotRange.lowerBound]) + "."
                let rest = String(trimmed[dotRange.upperBound...])
                result.append(.numbered(index: idxStr, text: rest))
            } else {
                paragraphBuffer.append(line)
            }
            i += 1
        }

        flushParagraph()
        return result
    }
}

private struct CodeBlockCard: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 6) {
                    Image(FileTypeIconMapper.iconAsset(forLanguage: language))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 15, height: 15)
                    Text(language.isEmpty ? "code" : language)
                        .font(ClaudeFonts.sans(12, weight: .medium))
                        .foregroundColor(Color(hex: 0xB8B4AC))
                }

                Spacer()

                Button {
                    UIPasteboard.general.string = code
                    withAnimation { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation { copied = false }
                    }
                } label: {
                    HStack(spacing: 4) {
                        ClaudeIconView(asset: copied ? "anthropicon_check" : "anthropicon_copy", size: 12)
                        Text(copied ? "Copied" : "Copy")
                            .font(ClaudeFonts.sans(12, weight: .medium))
                    }
                    .foregroundColor(copied ? ClaudeColors.accent : Color(hex: 0xD5D1C8))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ClaudeColors.codeHeader)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(ClaudeFonts.mono(13))
                    .foregroundColor(Color(hex: 0xF4F2EC))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(ClaudeColors.codeBackground)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
