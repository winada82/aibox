import Foundation

/// 自部署 CosyVoice2 语音合成服务（OpenAI 兼容 /v1/audio/speech 接口）。
/// 服务端把文本合成为 WAV 返回，音质接近豆包，支持内置中英文音色。
enum CosyVoiceTTS {
    /// 默认服务地址：自建服务器上的 CosyVoice2（nginx 反代 8097 → 9002）
    static let defaultServerURL = "https://fuxina.com:9102"

    struct VoiceOption: Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// 自部署服务注册的音色（与服务端 /v1/voices 对应）
    static let voiceOptions: [VoiceOption] = [
        VoiceOption(id: "zh_playful", name: "俏皮女声"),
        VoiceOption(id: "zh_chatter", name: "唠嗑女声"),
        VoiceOption(id: "zh_classic", name: "古风女声"),
        VoiceOption(id: "zh_sweet", name: "甜美女声"),
        VoiceOption(id: "zh_tsundere", name: "傲娇女声"),
        VoiceOption(id: "zh_meme", name: "梗味男声"),
        VoiceOption(id: "en_male", name: "英文男声")
    ]

    enum CosyVoiceError: Error {
        case badURL
        case badResponse(Int)
        case noAudio
    }

    /// 合成语音，返回 WAV 数据
    /// - Parameter onTask: 回调底层 URLSessionTask，供调用方取消（取消后服务端
    ///   会在句子边界提前停止，释放合成队列）
    static func synthesize(text: String, serverURL: String, voice: String,
                           onTask: ((URLSessionTask) -> Void)? = nil) async throws -> Data {
        let base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard !base.isEmpty, let url = URL(string: base + "/v1/audio/speech") else {
            throw CosyVoiceError.badURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        let payload: [String: Any] = [
            "model": "cosyvoice2",
            "input": text,
            "voice": voice,
            "response_format": "wav"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        final class TaskBox: @unchecked Sendable { var task: URLSessionTask? }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                let task = URLSession.shared.dataTask(with: request) { data, response, error in
                    if let error { cont.resume(throwing: error); return }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(throwing: CosyVoiceError.noAudio); return
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        cont.resume(throwing: CosyVoiceError.badResponse(http.statusCode)); return
                    }
                    guard let data, data.count > 1000 else {
                        cont.resume(throwing: CosyVoiceError.noAudio); return
                    }
                    cont.resume(returning: data)
                }
                box.task = task
                onTask?(task)
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }
}
