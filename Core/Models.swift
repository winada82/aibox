import Foundation

// MARK: - 聊天数据模型

enum MessageRole: String, Codable {
    case system
    case user
    case assistant
}

struct ChatAttachment: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var fileName: String
    var mimeType: String = "image/jpeg"

    var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AiBox", isDirectory: true)
            .appendingPathComponent("images", isDirectory: true)
        return dir.appendingPathComponent(fileName)
    }
}

struct ChatMessage: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var role: MessageRole
    var content: String
    var attachments: [ChatAttachment] = []
    var createdAt: Date = Date()
    var isError: Bool = false

    private enum CodingKeys: String, CodingKey {
        case id, role, content, attachments, createdAt, isError
    }

    init(id: String = UUID().uuidString,
         role: MessageRole,
         content: String,
         attachments: [ChatAttachment] = [],
         createdAt: Date = Date(),
         isError: Bool = false) {
        self.id = id
        self.role = role
        self.content = content
        self.attachments = attachments
        self.createdAt = createdAt
        self.isError = isError
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        role = try container.decode(MessageRole.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        attachments = try container.decodeIfPresent([ChatAttachment].self, forKey: .attachments) ?? []
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
    }
}

struct Conversation: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var title: String = "新对话"
    var messages: [ChatMessage] = []
    var systemPrompt: String = ""
    var createdAt: Date = Date()
    var modelOverride: String? = nil
    var updatedAt: Date = Date()

    private enum CodingKeys: String, CodingKey {
        case id, title, messages, systemPrompt, createdAt, modelOverride, updatedAt
    }

    /// 容错解码：缺字段用默认值补齐，避免一条旧数据缺字段导致整个历史文件解不出来
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "新对话"
        messages = try c.decodeIfPresent([ChatMessage].self, forKey: .messages) ?? []
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        modelOverride = try c.decodeIfPresent(String.self, forKey: .modelOverride)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    /// 显式无参构造：声明自定义 init(from:) 后编译器不再生成成员构造
    init() {}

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
    /// 从「获取模型」多选添加的模型库，聊天时可在「模型」选择中快速使用
    var availableModels: [String] = []

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, availableModels
    }

    init(id: String = UUID().uuidString,
         name: String,
         baseURL: String,
         model: String,
         availableModels: [String] = []) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.availableModels = availableModels
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        model = try container.decode(String.self, forKey: .model)
        availableModels = try container.decodeIfPresent([String].self, forKey: .availableModels) ?? []
    }
}

/// 提示词模板（角色卡）：保存常用提示词，聊天页一键插入
struct PromptTemplate: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var content: String
}

/// 用户自定义的朗读音色服务器（设置里可添加多个，自动保存）
struct TTSServerEntry: Codable, Hashable, Identifiable {
    var id: String = UUID().uuidString
    var name: String
    var url: String
}

struct AppSettings: Codable {
    var providers: [ProviderProfile]
    var activeProviderID: String
    var temperature: Double = 0.7
    var globalSystemPrompt: String = ""
    var promptTemplates: [PromptTemplate] = []
    var ttsEngine: String = "edge"
    var ttsVoice: String = "zh-CN-XiaoxiaoNeural"
    /// 自部署 CosyVoice2 服务地址（OpenAI 兼容 /v1/audio/speech）
    var ttsServerURL: String = ""
    /// 用户手动添加的朗读音色服务器列表
    var customTTSServers: [TTSServerEntry] = []
    /// 数据结构版本：一次性迁移用版本门槛，避免每次 decode 重复执行
    var schemaVersion: Int = 2

    private enum CodingKeys: String, CodingKey {
        case providers, activeProviderID, temperature, globalSystemPrompt, promptTemplates, ttsEngine, ttsVoice, ttsServerURL, customTTSServers, schemaVersion
    }

    init(providers: [ProviderProfile],
         activeProviderID: String,
         temperature: Double = 0.7,
         globalSystemPrompt: String = "",
         promptTemplates: [PromptTemplate] = [],
         ttsEngine: String = "edge",
         ttsVoice: String = "zh-CN-XiaoxiaoNeural",
         ttsServerURL: String = "",
         customTTSServers: [TTSServerEntry] = []) {
        self.providers = providers
        self.activeProviderID = activeProviderID
        self.temperature = temperature
        self.globalSystemPrompt = globalSystemPrompt
        self.promptTemplates = promptTemplates
        self.ttsEngine = ttsEngine
        self.ttsVoice = ttsVoice
        self.ttsServerURL = ttsServerURL
        self.customTTSServers = customTTSServers
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        providers = try container.decode([ProviderProfile].self, forKey: .providers)
        activeProviderID = try container.decode(String.self, forKey: .activeProviderID)
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.7
        globalSystemPrompt = try container.decodeIfPresent(String.self, forKey: .globalSystemPrompt) ?? ""
        promptTemplates = try container.decodeIfPresent([PromptTemplate].self, forKey: .promptTemplates) ?? []
        ttsEngine = try container.decodeIfPresent(String.self, forKey: .ttsEngine) ?? "edge"
        ttsVoice = try container.decodeIfPresent(String.self, forKey: .ttsVoice) ?? "zh-CN-XiaoxiaoNeural"
        ttsServerURL = try container.decodeIfPresent(String.self, forKey: .ttsServerURL) ?? ""
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        // 已下线端口迁移（9103/9104 已停用）：只在旧版本数据上执行一次
        if schemaVersion < 2, ttsServerURL.contains(":9103") || ttsServerURL.contains(":9104") {
            ttsServerURL = ""
        }
        schemaVersion = max(schemaVersion, 2)
        customTTSServers = try container.decodeIfPresent([TTSServerEntry].self, forKey: .customTTSServers) ?? []
        // 已下线的引擎（qwen3 等）回退到 Edge 神经网络音色
        if ttsEngine != "edge", ttsEngine != "system", ttsEngine != "cosyvoice" {
            ttsEngine = "edge"
        }
        if ttsEngine == "edge",
           !EdgeTTS.voiceOptions.contains(where: { $0.id == ttsVoice }) {
            ttsVoice = "zh-CN-XiaoxiaoNeural"
        }
        // 服务端音色可动态增加，这里不做重置（空值时才回退默认音色）
        if ttsEngine == "cosyvoice", ttsVoice.isEmpty {
            ttsVoice = "zh_natural"
        }
    }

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
