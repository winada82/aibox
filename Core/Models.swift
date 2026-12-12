import Foundation

// MARK: - 聊天数据模型

enum MessageRole: String, Codable {
    case system
    case user
    case assistant
}

struct ChatMessage: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var role: MessageRole
    var content: String
    var createdAt: Date = Date()
    var isError: Bool = false
}

struct Conversation: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var title: String = "新对话"
    var messages: [ChatMessage] = []
    var systemPrompt: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    static func fresh() -> Conversation {
        Conversation()
    }
}

// MARK: - 服务商与设置

struct ProviderProfile: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var baseURL: String
    var model: String
}

struct AppSettings: Codable {
    var providers: [ProviderProfile]
    var activeProviderID: String
    var temperature: Double = 0.7
    var globalSystemPrompt: String = ""

    static func makeDefault() -> AppSettings {
        let deepseek = ProviderProfile(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat")
        let openai = ProviderProfile(name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini")
        let zhipu = ProviderProfile(name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-4-flash")
        return AppSettings(providers: [deepseek, openai, zhipu], activeProviderID: deepseek.id)
    }

    var activeProvider: ProviderProfile? {
        providers.first { $0.id == activeProviderID }
    }
}

// MARK: - 新建服务商时的一键预设

struct ProviderPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let baseURL: String
    let model: String
}

let providerPresets: [ProviderPreset] = [
    ProviderPreset(id: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini"),
    ProviderPreset(id: "deepseek", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
    ProviderPreset(id: "kimi", name: "月之暗面 Kimi", baseURL: "https://api.moonshot.cn/v1", model: "moonshot-v1-8k"),
    ProviderPreset(id: "glm", name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-4-flash"),
    ProviderPreset(id: "siliconflow", name: "SiliconFlow", baseURL: "https://api.siliconflow.cn/v1", model: "deepseek-ai/DeepSeek-V3"),
    ProviderPreset(id: "openrouter", name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", model: "openai/gpt-4o-mini"),
    ProviderPreset(id: "custom", name: "自定义", baseURL: "", model: "")
]
