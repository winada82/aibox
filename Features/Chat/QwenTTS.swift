import Foundation

/// 自部署 Qwen3-TTS 服务（OpenAI 兼容 /v1/audio/speech 接口）。
/// Qwen3-TTS-12Hz-0.6B-CustomVoice 内置 9 个音色，通义千问团队出品。
/// 请求协议与 CosyVoiceTTS 完全一致，复用其网络层。
enum QwenTTS {
    /// 默认服务地址：自建服务器上的 Qwen3-TTS（nginx 反代 9103 → 9003）
    static let defaultServerURL = "https://fuxina.com:9103"

    struct VoiceOption: Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// 模型内置音色（与服务端 /v1/voices 对应）
    static let voiceOptions: [VoiceOption] = [
        VoiceOption(id: "serena", name: "温柔女声"),
        VoiceOption(id: "vivian", name: "明亮女声"),
        VoiceOption(id: "uncle_fu", name: "低沉大叔"),
        VoiceOption(id: "dylan", name: "北京男声"),
        VoiceOption(id: "eric", name: "四川男声"),
        VoiceOption(id: "ryan", name: "英文男声·动感"),
        VoiceOption(id: "aiden", name: "美式男声"),
        VoiceOption(id: "ono_anna", name: "日文女声"),
        VoiceOption(id: "sohee", name: "韩文女声")
    ]

    /// 合成语音，返回 WAV 数据
    static func synthesize(text: String, serverURL: String, voice: String,
                           onTask: ((URLSessionTask) -> Void)? = nil) async throws -> Data {
        try await CosyVoiceTTS.synthesize(text: text, serverURL: serverURL,
                                          voice: voice, model: "qwen3-tts",
                                          onTask: onTask)
    }

    /// 流式合成：服务端按句返回 {"wav":"<base64 WAV>"} JSON 行
    static func synthesizeStream(text: String, serverURL: String, voice: String,
                                 onChunk: @escaping (Data) -> Void) async throws {
        try await CosyVoiceTTS.synthesizeStream(text: text, serverURL: serverURL,
                                                voice: voice, model: "qwen3-tts",
                                                onChunk: onChunk)
    }
}
