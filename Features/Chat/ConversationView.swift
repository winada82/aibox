import Foundation
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

struct ConversationView: View {
    let conversationID: String

    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    @State private var draft = ""
    @State private var pendingAttachments: [ChatAttachment] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var isLoadingImages = false
    @State private var showModelPicker = false
    @State private var showCamera = false
    @State private var showTemplates = false
    @State private var showPersona = false
    @State private var showFileImporter = false
    @State private var voiceBase = ""
    @StateObject private var voice = VoiceInputManager()
    @ObservedObject private var speechPlayer = SpeechPlayer.shared
    @FocusState private var inputFocused: Bool

    private var conversation: Conversation? {
        chat.conversation(with: conversationID)
    }

    private var provider: ProviderProfile? {
        settings.settings.activeProvider
    }

    private var currentModel: String {
        chat.activeModel(for: conversationID)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            content
            Divider()
            if !pendingAttachments.isEmpty {
                attachmentPreviewBar
                Divider()
            }
            inputBar
        }
        .navigationTitle(conversation?.title ?? "对话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    showModelPicker = true
                } label: {
                    Label("模型", systemImage: "cpu")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showTemplates = true
                    } label: {
                        Label("提示词模板", systemImage: "text.badge.plus")
                    }
                    Button {
                        showPersona = true
                    } label: {
                        Label("会话人设", systemImage: "person.crop.circle")
                    }
                    Divider()
                    Button {
                        chat.regenerate(conversationID: conversationID)
                    } label: {
                        Label("重新生成回复", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        chat.clearMessages(conversationID)
                    } label: {
                        Label("清空消息", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet(conversationID: conversationID)
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { data in
                Task { @MainActor in
                    guard pendingAttachments.count < 6 else {
                        chat.errorMessage = "一个对话最多 6 张图片。"
                        return
                    }
                    if let attachment = chat.createAttachment(from: data) {
                        pendingAttachments.append(attachment)
                    } else {
                        chat.errorMessage = "照片处理失败，请重试。"
                    }
                }
            }
        }
        .sheet(isPresented: $showTemplates) {
            TemplatePickerSheet { template in
                insertTemplate(template)
            }
        }
        .sheet(isPresented: $showPersona) {
            PersonaSheet(conversationID: conversationID)
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.pdf, .plainText, .utf8PlainText, .text, .json, .commaSeparatedText, .xml],
                      allowsMultipleSelection: false) { result in
            handleFileImport(result)
        }
        .onDisappear {
            speechPlayer.stop()
            if voice.isRecording { voice.stop() }
        }
        .onChange(of: pickerItems) { _, items in
            handlePickerChange(items)
        }
        .alert("提示", isPresented: Binding(
            get: { chat.errorMessage != nil },
            set: { if !$0 { chat.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { chat.errorMessage = nil }
        } message: {
            Text(chat.errorMessage ?? "")
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            if let provider {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                Text("\(provider.name) · \(currentModel)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if settings.apiKey(for: provider).isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            if let conversation, !conversation.systemPrompt.isEmpty {
                Image(systemName: "person.crop.circle.fill")
                    .foregroundStyle(.purple)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.thinMaterial)
    }

    @ViewBuilder
    private var content: some View {
        if let conversation {
            if conversation.messages.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(conversation.messages) { message in
                                MessageBubble(message: message)
                                    .id(message.id)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                        }
                        .padding(16)
                    }
                    .onChange(of: conversation.messages.count) { _, _ in
                        scrollToBottom(proxy)
                    }
                    .onChange(of: conversation.messages.last?.content) { _, _ in
                        scrollToBottom(proxy)
                    }
                    .onAppear {
                        scrollToBottom(proxy)
                    }
                }
            }
        } else {
            VStack {
                Spacer()
                Text("会话已删除")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 42))
                .foregroundStyle(Color.accentColor)
            Text("开始新的对话")
                .font(.title3)
                .fontWeight(.semibold)
            if let provider {
                Text("\(provider.name) · \(currentModel)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("输入问题，或点击照片图标上传图片。支持 Markdown 与代码块。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    private var attachmentPreviewBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingAttachments) { attachment in
                    ThumbnailView(attachment: attachment)
                        .overlay(alignment: .topTrailing) {
                            Button {
                                removeAttachment(attachment)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .padding(4)
                        }
                }
            }
            .padding(12)
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            PhotosPicker(selection: $pickerItems, maxSelectionCount: 6, matching: .images) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 26))
            }
            .disabled(chat.isStreaming || pendingAttachments.count >= 6 || isLoadingImages)

            Button {
                showCamera = true
            } label: {
                Image(systemName: "camera.fill")
                    .font(.system(size: 24))
            }
            .disabled(chat.isStreaming || pendingAttachments.count >= 6)

            Button {
                showFileImporter = true
            } label: {
                Image(systemName: "doc.text")
                    .font(.system(size: 23))
            }
            .disabled(chat.isStreaming)

            Button {
                toggleVoice()
            } label: {
                Image(systemName: voice.isRecording ? "stop.circle.fill" : "mic.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(voice.isRecording ? Color.red : Color.primary)
            }

            TextField("输入消息…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($inputFocused)
                .padding(8)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))

            if chat.streamingConversationID == conversationID {
                Button {
                    chat.stopStreaming()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 34))
                }
                .buttonStyle(.plain)
                .disabled(
                    (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty) ||
                    chat.isStreaming
                )
            }
        }
        .padding(12)
        .background(.thinMaterial)
    }

    private func handlePickerChange(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        isLoadingImages = true
        Task {
            var loaded: [ChatAttachment] = []
            var failed = 0
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let attachment = await chat.createAttachment(from: data) {
                    loaded.append(attachment)
                } else {
                    failed += 1
                }
            }
            await MainActor.run {
                let capacity = max(0, 6 - pendingAttachments.count)
                let accepted = Array(loaded.prefix(capacity))
                let overflow = loaded.count - accepted.count
                pendingAttachments.append(contentsOf: accepted)
                pickerItems = []
                isLoadingImages = false
                if failed > 0 || overflow > 0 {
                    var msg = ""
                    if failed > 0 { msg += "\(failed) 张图片读取失败，请重试。" }
                    if overflow > 0 { msg += "一个对话最多 6 张图片，多余的 \(overflow) 张未添加。" }
                    chat.errorMessage = msg
                }
            }
        }
    }

    private func removeAttachment(_ attachment: ChatAttachment) {
        pendingAttachments.removeAll { $0.id == attachment.id }
        try? FileManager.default.removeItem(at: attachment.fileURL)
    }

    private func send() {
        let text = draft
        let attachments = pendingAttachments
        chat.send(text: text, attachments: attachments, in: conversationID)
        draft = ""
        pendingAttachments = []
    }

    private func insertTemplate(_ template: PromptTemplate) {
        let content = template.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        draft = draft.isEmpty ? content : draft + "\n\n" + content
        inputFocused = true
    }

    private func toggleVoice() {
        if voice.isRecording {
            voice.stop()
            return
        }
        voiceBase = draft
        Task {
            let ok = await voice.requestPermission()
            guard ok else {
                await MainActor.run {
                    chat.errorMessage = voice.errorMessage ?? "无法使用语音识别。"
                }
                return
            }
            await MainActor.run {
                voice.start { text in
                    draft = voiceBase.isEmpty ? text : voiceBase + " " + text
                }
            }
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        Task {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }
            do {
                var text = try FileTextExtractor.extractText(from: url)
                let name = url.lastPathComponent
                let maxChars = 30000
                var truncated = false
                if text.count > maxChars {
                    text = String(text.prefix(maxChars))
                    truncated = true
                }
                guard !text.isEmpty else {
                    await MainActor.run {
                        chat.errorMessage = "「\(name)」没有可提取的文字。"
                    }
                    return
                }
                let block = "【文件：\(name)\(truncated ? "，内容过长已截断" : "")】\n\(text)\n【文件结束】"
                await MainActor.run {
                    draft = draft.isEmpty ? block : block + "\n\n" + draft
                }
            } catch {
                await MainActor.run {
                    chat.errorMessage = "文件读取失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.25)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

