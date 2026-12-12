import Foundation
import SwiftUI

@MainActor
final class ChatStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var streamingConversationID: String? = nil
    @Published var errorMessage: String? = nil

    private var streamTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    var isStreaming: Bool { streamingConversationID != nil }

    private var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AiBox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("chats.json")
    }

    init() {
        loadConversations()
        if conversations.isEmpty {
            conversations = [Conversation.fresh()]
            saveNow()
        }
    }

    // MARK: - 持久化

    private func loadConversations() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        if let decoded = try? JSONDecoder().decode([Conversation].self, from: data) {
            conversations = decoded.sorted { $0.updatedAt > $1.updatedAt }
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
        conversations[idx].messages = []
        conversations[idx].title = "新对话"
        conversations[idx].updatedAt = Date()
        scheduleSave()
    }

    func conversation(with id: String) -> Conversation? {
        conversations.first { $0.id == id }
    }

    // MARK: - 发送与流式生成

    func send(text: String, in conversationID: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isStreaming else { return }
        guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        guard let provider = SettingsStore.shared.settings.activeProvider else {
            errorMessage = "还没有配置服务商，请先到「设置」添加一个。"
            return
        }
        let apiKey = SettingsStore.shared.apiKey(for: provider)

        conversations[idx].messages.append(ChatMessage(role: .user, content: trimmed))
        if conversations[idx].title == "新对话" {
            conversations[idx].title = String(trimmed.prefix(24))
        }
        let assistantID = UUID().uuidString
        conversations[idx].messages.append(ChatMessage(id: assistantID, role: .assistant, content: ""))
        conversations[idx].updatedAt = Date()
        scheduleSave()

        startStream(conversationID: conversationID, assistantID: assistantID, provider: provider, apiKey: apiKey)
    }

    private func startStream(conversationID: String, assistantID: String, provider: ProviderProfile, apiKey: String) {
        guard let conv = conversation(with: conversationID) else { return }
        let payload = buildPayload(provider: provider, conversation: conv)

        streamTask?.cancel()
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
                let description = error.localizedDescription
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
            self.finishStreaming(conversationID)
            self.scheduleSave()
        }
    }

    private func finishStreaming(_ conversationID: String) {
        if streamingConversationID == conversationID {
            streamingConversationID = nil
        }
        if let idx = conversations.firstIndex(where: { $0.id == conversationID }) {
            conversations[idx].updatedAt = Date()
        }
        streamTask = nil
    }

    func stopStreaming() {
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
        for message in conversation.messages where !message.isError && !message.content.isEmpty {
            messages.append(ChatPayload.Message(role: message.role.rawValue, content: message.content))
        }
        return ChatPayload(
            model: provider.model,
            messages: messages,
            temperature: SettingsStore.shared.settings.temperature
        )
    }

    private func updateMessage(_ conversationID: String, _ messageID: String, _ mutate: (inout ChatMessage) -> Void) {
        guard let cIdx = conversations.firstIndex(where: { $0.id == conversationID }),
              let mIdx = conversations[cIdx].messages.firstIndex(where: { $0.id == messageID }) else { return }
        mutate(&conversations[cIdx].messages[mIdx])
        conversations[cIdx].updatedAt = Date()
    }
}

