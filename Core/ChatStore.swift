import Foundation
import SwiftUI
import UIKit

@MainActor
final class ChatStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var streamingConversationID: String? = nil
    @Published var errorMessage: String? = nil

    private var streamTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    /// 流式轮次计数：停止后立刻再发时，旧 Task 的收尾不会清掉新 Task 的状态
    private var streamGeneration = 0

    var isStreaming: Bool { streamingConversationID != nil }

    private var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AiBox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("chats.json")
    }

    @discardableResult
    func createAttachment(from data: Data) -> ChatAttachment? {
        guard let image = UIImage(data: data) else { return nil }
        let resized = downscale(image, maxDimension: 1280)
        guard let jpeg = resized.jpegData(compressionQuality: 0.82) else { return nil }
        let attachment = ChatAttachment(fileName: UUID().uuidString + ".jpg")
        let dir = attachment.fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try jpeg.write(to: attachment.fileURL, options: .atomic)
        } catch {
            return nil
        }
        return attachment
    }

    private func downscale(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    init() {
        let hadFile = FileManager.default.fileExists(atPath: storeURL.path)
        loadConversations()
        if conversations.isEmpty {
            conversations = [Conversation.fresh()]
            // 文件存在但解码失败时不写回，避免覆盖刚备份的损坏文件
            if !hadFile {
                saveNow()
            }
        }
    }

    // MARK: - 持久化

    private func loadConversations() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        do {
            conversations = try JSONDecoder().decode([Conversation].self, from: data)
                .sorted { $0.updatedAt > $1.updatedAt }
        } catch {
            // 文件损坏：先备份再提示，绝不让 saveNow 覆盖掉全部历史
            let backup = storeURL.deletingLastPathComponent()
                .appendingPathComponent("chats.corrupt.\(Int(Date().timeIntervalSince1970)).json")
            try? data.write(to: backup, options: .atomic)
            errorMessage = "历史会话读取失败，已备份为 \(backup.lastPathComponent)。"
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func saveNow() {
        if let data = try? JSONEncoder().encode(conversations) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    // MARK: - 会话管理

    @discardableResult
    func createConversation() -> Conversation {
        let conversation = Conversation.fresh()
        conversations.insert(conversation, at: 0)
        scheduleSave()
        return conversation
    }

    func deleteConversation(_ id: String) {
        if let conv = conversations.first(where: { $0.id == id }) {
            for msg in conv.messages { removeAttachmentFiles(msg.attachments) }
        }
        conversations.removeAll { $0.id == id }
        if conversations.isEmpty {
            conversations = [Conversation.fresh()]
        }
        scheduleSave()
    }

    func renameConversation(_ id: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].title = trimmed
        scheduleSave()
    }

    func clearMessages(_ id: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        for msg in conversations[idx].messages { removeAttachmentFiles(msg.attachments) }
        conversations[idx].messages = []
        conversations[idx].title = "新对话"
        conversations[idx].updatedAt = Date()
        scheduleSave()
    }

    func deleteMessage(_ messageID: String, in conversationID: String) {
        guard let cIdx = conversations.firstIndex(where: { $0.id == conversationID }),
              let msg = conversations[cIdx].messages.first(where: { $0.id == messageID }) else { return }
        removeAttachmentFiles(msg.attachments)
        conversations[cIdx].messages.removeAll { $0.id == messageID }
        conversations[cIdx].updatedAt = Date()
        scheduleSave()
    }

    func conversation(with id: String) -> Conversation? {
        conversations.first { $0.id == id }
    }

    /// 删除消息/会话时同步删除磁盘上的图片文件，避免孤儿文件堆积
    private func removeAttachmentFiles(_ attachments: [ChatAttachment]) {
        for a in attachments {
            try? FileManager.default.removeItem(at: a.fileURL)
            Self.attachmentDataCache.withLock { Self.attachmentDataCacheStore.removeValue(forKey: a.fileName) }
        }
    }

    /// 图片内容缓存（文件名 → 数据）：同一会话重复发送不再反复读盘 + base64 编码
    private static var attachmentDataCache = NSLock()
    private static var attachmentDataCacheStore: [String: Data] = [:]

    private func cachedAttachmentData(_ attachment: ChatAttachment) -> Data? {
        Self.attachmentDataCache.lock()
        let cached = Self.attachmentDataCacheStore[attachment.fileName]
        Self.attachmentDataCache.unlock()
        if let cached { return cached }
        guard let data = try? Data(contentsOf: attachment.fileURL) else { return nil }
        Self.attachmentDataCache.lock()
        Self.attachmentDataCacheStore[attachment.fileName] = data
        Self.attachmentDataCache.unlock()
        return data
    }

    // MARK: - 发送与流式生成

    /// 返回是否受理；被拒时已设置 errorMessage，调用方据此保留草稿/附件
    @discardableResult
    func send(text: String, attachments: [ChatAttachment], in conversationID: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }
        guard !isStreaming else {
            errorMessage = "另一个会话正在生成中，请等待完成或先停止。"
            return false
        }
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return false }
        guard let provider = SettingsStore.shared.settings.activeProvider else {
            errorMessage = "还没有配置服务商，请先到「设置」添加一个。"
            return false
        }
        let apiKey = SettingsStore.shared.apiKey(for: provider)

        let needsAutoTitle = conversations[idx].title == "新对话"
        conversations[idx].messages.append(ChatMessage(role: .user, content: trimmed, attachments: attachments))
        var provisionalTitle = conversations[idx].title
        if needsAutoTitle {
            let titleSource = trimmed.isEmpty ? "图片对话" : trimmed
            conversations[idx].title = String(titleSource.prefix(24))
            provisionalTitle = conversations[idx].title
        }
        let assistantID = UUID().uuidString
        conversations[idx].messages.append(ChatMessage(id: assistantID, role: .assistant, content: ""))
        conversations[idx].updatedAt = Date()
        scheduleSave()

        startStream(conversationID: conversationID, assistantID: assistantID, provider: provider, apiKey: apiKey,
                    autoTitle: needsAutoTitle, provisionalTitle: provisionalTitle, userText: trimmed)
        return true
    }

    private func startStream(conversationID: String, assistantID: String, provider: ProviderProfile, apiKey: String,
                             autoTitle: Bool = false, provisionalTitle: String = "", userText: String = "") {
        guard let conv = conversation(with: conversationID) else { return }
        let payload = buildPayload(provider: provider, conversation: conv)

        streamTask?.cancel()
        streamGeneration += 1
        let generation = streamGeneration
        streamingConversationID = conversationID

        streamTask = Task { [weak self] in
            guard let self else { return }
            var accumulated = ""
            do {
                let url = try AIService.completionsURL(baseURL: provider.baseURL)
                for try await delta in AIService.streamChat(url: url, apiKey: apiKey, payload: payload) {
                    accumulated += delta
                    self.updateMessage(conversationID, assistantID) { msg in
                        msg.content = accumulated
                    }
                }
                if accumulated.isEmpty {
                    self.updateMessage(conversationID, assistantID) { msg in
                        msg.content = "（空回复）"
                        msg.isError = true
                    }
                }
            } catch is CancellationError {
                // 用户手动停止：保留已生成的部分内容
            } catch let urlError as URLError where urlError.code == .cancelled {
                // 用户手动停止：保留已生成的部分内容
            } catch {
                var description = error.localizedDescription
                let hasImages = self.conversations.first(where: { $0.id == conversationID })?
                    .messages.contains { $0.role == .user && !$0.attachments.isEmpty } ?? false
                let lowered = description.lowercased()
                if hasImages && (lowered.contains("image") || lowered.contains("media_type") || lowered.contains("vision") || description.contains("图片")) {
                    description += "\n\n提示：当前模型可能不支持图片输入，请在「模型」中选择支持视觉的模型（如 gpt-4o、GLM-4V、Qwen-VL）后重试。"
                }
                self.updateMessage(conversationID, assistantID) { msg in
                    if msg.content.isEmpty {
                        msg.content = description
                        msg.isError = true
                    } else {
                        msg.content += "\n\n" + description
                        msg.isError = true
                    }
                }
            }
            // 已被新轮次取代（停止后立刻再发）：旧 Task 不再收尾
            guard generation == self.streamGeneration else { return }
            self.finishStreaming(conversationID)
            self.scheduleSave()
            if autoTitle, !accumulated.isEmpty {
                self.generateAutoTitle(conversationID: conversationID, provider: provider, apiKey: apiKey,
                                       provisionalTitle: provisionalTitle, userText: userText, assistantText: accumulated)
            }
        }
    }

    private func finishStreaming(_ conversationID: String) {
        if streamingConversationID == conversationID {
            streamingConversationID = nil
        }
        if let idx = conversations.firstIndex(where: { $0.id == conversationID }) {
            conversations[idx].updatedAt = Date()
        }
        // 不在此清 streamTask：旧 Task 收尾时新轮次可能已经开始
    }

    func stopStreaming() {
        streamGeneration += 1
        streamTask?.cancel()
        streamTask = nil
        streamingConversationID = nil
        scheduleSave()
    }

    func regenerate(conversationID: String) {
        guard !isStreaming,
              let idx = conversations.firstIndex(where: { $0.id == conversationID }),
              let last = conversations[idx].messages.last,
              last.role == .assistant else { return }
        guard let provider = SettingsStore.shared.settings.activeProvider else {
            errorMessage = "还没有配置服务商，请先到「设置」添加一个。"
            return
        }
        let apiKey = SettingsStore.shared.apiKey(for: provider)

        conversations[idx].messages.removeLast()
        let assistantID = UUID().uuidString
        conversations[idx].messages.append(ChatMessage(id: assistantID, role: .assistant, content: ""))
        conversations[idx].updatedAt = Date()
        scheduleSave()

        startStream(conversationID: conversationID, assistantID: assistantID, provider: provider, apiKey: apiKey)
    }

    private func buildPayload(provider: ProviderProfile, conversation: Conversation) -> ChatPayload {
        let effectiveSystem = conversation.systemPrompt.isEmpty
            ? SettingsStore.shared.settings.globalSystemPrompt
            : conversation.systemPrompt

        var messages: [ChatPayload.Message] = []
        if !effectiveSystem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(ChatPayload.Message(role: "system", content: effectiveSystem))
        }
        // 历史图片上限：只带最近 6 张图，更早的图片降级为文字占位，防止请求体持续膨胀
        let maxImages = 6
        var remainingImages = maxImages
        var payloadMessages: [ChatPayload.Message] = []
        for message in conversation.messages.reversed()
        where !message.isError && (!message.content.isEmpty || !message.attachments.isEmpty) {
            var msg = message
            if !msg.attachments.isEmpty {
                let keep = Array(msg.attachments.prefix(remainingImages))
                remainingImages -= keep.count
                let dropped = msg.attachments.count - keep.count
                msg.attachments = keep
                if dropped > 0 {
                    msg.content += "\n（另有 \(dropped) 张历史图片因数量上限未发送）"
                }
            }
            payloadMessages.insert(ChatPayload.Message(role: msg.role.rawValue, content: contentFor(msg)), at: 0)
        }
        messages.append(contentsOf: payloadMessages)
        let model = conversation.modelOverride?.isEmpty == false ? conversation.modelOverride! : provider.model
        return ChatPayload(
            model: model,
            messages: messages,
            temperature: SettingsStore.shared.settings.temperature
        )
    }

    private func contentFor(_ message: ChatMessage) -> Any {
        guard !message.attachments.isEmpty else { return message.content }
        var parts: [[String: Any]] = []
        if !message.content.isEmpty {
            parts.append(["type": "text", "text": message.content])
        }
        for attachment in message.attachments {
            if let data = cachedAttachmentData(attachment) {
               let base64 = data.base64EncodedString(options: [])
                let mime = attachment.mimeType.isEmpty ? "image/jpeg" : attachment.mimeType
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(mime);base64,\(base64)"]
                ])
            } else {
                parts.append(["type": "text", "text": "（一张图片读取失败）"])
            }
        }
        return parts
    }

    func activeModel(for conversationID: String) -> String {
        guard let provider = SettingsStore.shared.settings.activeProvider else { return "未配置" }
        if let conv = conversation(with: conversationID),
           let override = conv.modelOverride, !override.isEmpty {
            return override
        }
        return provider.model
    }

    func setSystemPrompt(_ text: String, for conversationID: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[idx].systemPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[idx].updatedAt = Date()
        scheduleSave()
    }

    /// 首条回复完成后，用模型生成简短会话标题
    private func generateAutoTitle(conversationID: String, provider: ProviderProfile, apiKey: String,
                                   provisionalTitle: String, userText: String, assistantText: String) {
        Task { [weak self] in
            guard let self else { return }
            guard let conv = self.conversation(with: conversationID), conv.title == provisionalTitle else { return }
            do {
                let url = try AIService.completionsURL(baseURL: provider.baseURL)
                let model = self.activeModel(for: conversationID)
                let title = try await AIService.generateTitle(url: url, apiKey: apiKey, model: model,
                                                              userText: userText, assistantText: assistantText)
                guard !title.isEmpty,
                      let idx = self.conversations.firstIndex(where: { $0.id == conversationID }),
                      self.conversations[idx].title == provisionalTitle else { return }
                self.conversations[idx].title = String(title.prefix(20))
                self.scheduleSave()
            } catch {
                // 生成失败时保留临时标题
            }
        }
    }

    func setModel(_ model: String?, for conversationID: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[idx].modelOverride = (trimmed?.isEmpty == false) ? trimmed : nil
        scheduleSave()
    }

    private func updateMessage(_ conversationID: String, _ messageID: String, _ mutate: (inout ChatMessage) -> Void) {
        guard let cIdx = conversations.firstIndex(where: { $0.id == conversationID }),
              let mIdx = conversations[cIdx].messages.firstIndex(where: { $0.id == messageID }) else { return }
        mutate(&conversations[cIdx].messages[mIdx])
        conversations[cIdx].updatedAt = Date()
    }
}


