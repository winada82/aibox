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
                .buttonStyle(BouncyButtonStyle(scale: 0.88))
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

// MARK: - 消息气泡（ChatGPT 风格：用户右对齐灰色气泡，助手无气泡纯文本）

struct MessageBubble: View {
    let message: ChatMessage
    let conversationID: String

    @ObservedObject private var speechPlayer = SpeechPlayer.shared
    @EnvironmentObject private var chat: ChatStore

    private var isUser: Bool { message.role == .user }

    private var isLastAssistant: Bool {
        message.role == .assistant
            && chat.conversation(with: conversationID)?.messages.last?.id == message.id
    }

    var body: some View {
        if isUser {
            userRow
        } else {
            assistantRow
        }
    }

    // MARK: 用户消息

    private var userRow: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: 56)
            VStack(alignment: .leading, spacing: 8) {
                if !message.attachments.isEmpty {
                    ImageGrid(attachments: message.attachments)
                }
                if !message.content.isEmpty {
                    Text(message.content)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background {
                UnevenRoundedRectangle(
                    topLeadingRadius: 20,
                    bottomLeadingRadius: 20,
                    bottomTrailingRadius: 8,
                    topTrailingRadius: 20,
                    style: .continuous
                )
                .fill(ChatTheme.userBubble)
            }
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contextMenu { messageMenu }
    }

    // MARK: 助手消息

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            if message.content.isEmpty {
                HStack(spacing: 10) {
                    TypingDotsView(color: Color.accentColor, dotSize: 8)
                    Text("思考中…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                MarkdownText(text: message.content)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if message.isError {
                    Label("生成出错", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if !message.content.isEmpty && !message.isError
                    && chat.streamingConversationID != conversationID
                    && isLastAssistant {
                    actionRow
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: message.content.isEmpty)
        .contextMenu { messageMenu }
    }

    /// 最后一条助手消息下方的操作按钮（ChatGPT 风格）
    private var actionRow: some View {
        HStack(spacing: 16) {
            actionButton(icon: "doc.on.doc") {
                UIPasteboard.general.string = message.content
            }
            actionButton(
                icon: speechPlayer.speakingMessageID == message.id ? "stop.fill" : "speaker.wave.2",
                tint: speechPlayer.speakingMessageID == message.id ? Color.accentColor : Color.secondary
            ) {
                speechPlayer.toggleSpeak(message.content, messageID: message.id)
            }
            actionButton(icon: "arrow.clockwise") {
                chat.regenerate(conversationID: conversationID)
            }
        }
        .padding(.top, 2)
    }

    private func actionButton(icon: String, tint: Color = .secondary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(BouncyButtonStyle(scale: 0.8))
    }

    @ViewBuilder
    private var messageMenu: some View {
        if !message.content.isEmpty {
            Button {
                UIPasteboard.general.string = message.content
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }
        if message.role == .assistant && !message.content.isEmpty {
            Button {
                speechPlayer.toggleSpeak(message.content, messageID: message.id)
            } label: {
                Label(speechPlayer.speakingMessageID == message.id ? "停止朗读" : "朗读",
                      systemImage: speechPlayer.speakingMessageID == message.id ? "stop.fill" : "speaker.wave.2")
            }
            if isLastAssistant && chat.streamingConversationID != conversationID {
                Button {
                    chat.regenerate(conversationID: conversationID)
                } label: {
                    Label("重新生成", systemImage: "arrow.clockwise")
                }
            }
        }
        Button(role: .destructive) {
            chat.deleteMessage(message.id, in: conversationID)
        } label: {
            Label("删除", systemImage: "trash")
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
