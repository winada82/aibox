import SwiftUI
import UIKit

// MARK: - 轻量 Markdown 解析与渲染

struct MarkdownBlock {
    enum Kind {
        case code(lang: String, code: String)
        case heading(level: Int, text: String)
        case list(text: String, ordered: Bool, number: String)
        case quote(text: String)
        case divider
        case paragraph(text: String)
    }
    let kind: Kind
}

private func parseMarkdown(_ text: String) -> [MarkdownBlock] {
    var blocks: [MarkdownBlock] = []
    let lines = text.components(separatedBy: "\n")
    var index = 0
    var inCode = false
    var codeLang = ""
    var codeLines: [String] = []
    var paragraphLines: [String] = []
    var quoteLines: [String] = []

    func flushParagraph() {
        if !paragraphLines.isEmpty {
            blocks.append(MarkdownBlock(kind: .paragraph(text: paragraphLines.joined(separator: "\n"))))
            paragraphLines = []
        }
    }
    func flushQuote() {
        if !quoteLines.isEmpty {
            blocks.append(MarkdownBlock(kind: .quote(text: quoteLines.joined(separator: " "))))
            quoteLines = []
        }
    }

    while index < lines.count {
        let line = lines[index]
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        if trimmed.hasPrefix("```") {
            if inCode {
                blocks.append(MarkdownBlock(kind: .code(lang: codeLang, code: codeLines.joined(separator: "\n"))))
                codeLines = []
                codeLang = ""
                inCode = false
            } else {
                flushParagraph()
                flushQuote()
                codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                inCode = true
            }
            index += 1
            continue
        }

        if inCode {
            codeLines.append(line)
            index += 1
            continue
        }

        if trimmed.isEmpty {
            flushParagraph()
            flushQuote()
            index += 1
            continue
        }

        if trimmed.hasPrefix("#") {
            let count = trimmed.prefix { $0 == "#" }.count
            if count >= 1 && count <= 6 {
                flushParagraph()
                flushQuote()
                let content = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
                blocks.append(MarkdownBlock(kind: .heading(level: count, text: content)))
                index += 1
                continue
            }
        }

        if trimmed == "---" || trimmed == "***" || trimmed == "___" {
            flushParagraph()
            flushQuote()
            blocks.append(MarkdownBlock(kind: .divider))
            index += 1
            continue
        }

        if trimmed.hasPrefix(">") {
            flushParagraph()
            var content = String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces)
            if content.hasPrefix(">") {
                content = String(content.dropFirst(1)).trimmingCharacters(in: .whitespaces)
            }
            quoteLines.append(content)
            index += 1
            continue
        }
        if !quoteLines.isEmpty { flushQuote() }

        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            flushParagraph()
            blocks.append(MarkdownBlock(kind: .list(text: String(trimmed.dropFirst(2)), ordered: false, number: "•")))
            index += 1
            continue
        }

        let parts = trimmed.split(separator: " ", maxSplits: 1)
        if let firstPart = parts.first, firstPart.count <= 3,
           firstPart.first?.isNumber == true,
           (firstPart.hasSuffix(".") || firstPart.hasSuffix(")")) {
            let number = String(firstPart.dropLast())
            let content = parts.count > 1 ? String(parts[1]) : ""
            if !content.isEmpty {
                flushParagraph()
                blocks.append(MarkdownBlock(kind: .list(text: content, ordered: true, number: number)))
                index += 1
                continue
            }
        }

        paragraphLines.append(trimmed)
        index += 1
    }

    if inCode {
        blocks.append(MarkdownBlock(kind: .code(lang: codeLang, code: codeLines.joined(separator: "\n"))))
    }
    flushParagraph()
    flushQuote()
    return blocks
}

struct MarkdownText: View {
    private let blocks: [MarkdownBlock]

    init(text: String) {
        self.blocks = parseMarkdown(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block.kind {
        case .code(let lang, let code):
            CodeBlockView(language: lang, code: code)
        case .heading(let level, let text):
            Text(inline(text))
                .font(headingFont(level))
                .fontWeight(.semibold)
        case .list(let text, let ordered, let number):
            HStack(alignment: .top, spacing: 6) {
                Text(ordered ? number + "." : "•")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(inline(text))
            }
        case .quote(let text):
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 3)
                Text(inline(text))
                    .italic()
                    .foregroundStyle(.secondary)
            }
        case .divider:
            Divider()
        case .paragraph(let text):
            Text(inline(text))
        }
    }

    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let attributed = try? AttributedString(markdown: text, options: options) {
            return attributed
        }
        return AttributedString(text)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2
        case 2: return .title3
        case 3: return .headline
        default: return .subheadline
        }
    }
}

struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "代码" : language)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05))

            ScrollView(.horizontal, showsIndicators: false) {
                Text(attributedCode())
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color.primary.opacity(0.07))
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.15), lineWidth: 0.5)
        )
    }

    private func attributedCode() -> AttributedString {
        var attr = AttributedString(code)
        attr.font = .system(.caption, design: .monospaced)
        attr.foregroundColor = .primary
        return attr
    }
}

// MARK: - 消息气泡

struct MessageBubble: View {
    let message: ChatMessage
    let conversationID: String

    @ObservedObject private var speechPlayer = SpeechPlayer.shared
    @EnvironmentObject private var chat: ChatStore

    private var isUser: Bool { message.role == .user }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if isUser { Spacer(minLength: 48) }

            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                if message.role == .assistant && message.content.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.75)
                        Text("正在生成…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
                        if !message.attachments.isEmpty {
                            ImageGrid(attachments: message.attachments)
                        }
                        Group {
                            if message.role == .assistant {
                                MarkdownText(text: message.content)
                            } else {
                                Text(message.content)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background {
                        if isUser {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color.accentColor.opacity(0.14))
                        }
                    }
                }

                if message.isError {
                    Label("生成出错", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if message.role == .assistant && !message.content.isEmpty && !message.isError
                    && chat.streamingConversationID != conversationID {
                    HStack(spacing: 20) {
                        Button {
                            UIPasteboard.general.string = message.content
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        Button {
                            speechPlayer.toggleSpeak(message.content, messageID: message.id)
                        } label: {
                            Image(systemName: speechPlayer.speakingMessageID == message.id ? "stop.circle.fill" : "speaker.wave.2")
                        }
                        Button {
                            chat.regenerate(conversationID: conversationID)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
            }

            if !isUser { Spacer(minLength: 16) }
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = message.content
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }
    }
}

// MARK: - 图片附件展示

struct ImageGrid: View {
    let attachments: [ChatAttachment]

    private let columns = [GridItem(.adaptive(minimum: 90, maximum: 140), spacing: 6)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(attachments) { attachment in
                ThumbnailView(attachment: attachment)
            }
        }
    }
}

struct ThumbnailView: View {
    let attachment: ChatAttachment

    var body: some View {
        Group {
            if let image = UIImage(contentsOfFile: attachment.fileURL.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.primary.opacity(0.08)
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 96, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
