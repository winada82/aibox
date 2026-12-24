import Foundation

/// 自部署 CosyVoice2 语音合成服务（OpenAI 兼容 /v1/audio/speech 接口）。
/// 服务端把文本合成为 WAV 返回，音质接近豆包，支持内置中英文音色。
enum CosyVoiceTTS {
    /// 默认服务地址：留空（不预置任何服务器信息），用户在设置里自行添加
    static let defaultServerURL = ""

    struct VoiceOption: Identifiable, Hashable {
        let id: String
        let name: String
    }

    /// 自部署服务注册的音色（与服务端 /v1/voices 对应）
    /// 预设语音服务地址：设置里一键切换，切换后自动拉取该服务的音色列表
    struct ServerPreset: Identifiable, Hashable {
        let id: String
        let name: String
        let url: String
    }

    static let serverPresets: [ServerPreset] = []

    static let voiceOptions: [VoiceOption] = [
        VoiceOption(id: "zh_natural", name: "自然女声"),
        VoiceOption(id: "zh_gangtai", name: "港台腔"),
        VoiceOption(id: "zh_sweet", name: "甜美女声"),
        VoiceOption(id: "zh_classic", name: "古风女声"),
    ]

    enum CosyVoiceError: LocalizedError {
        case badURL
        case badResponse(Int)
        case noAudio
        /// 服务端流内明确报错（{"error":...}）：合成失败，不是正常结束（任务书 P1-1）
        case server(String)

        var errorDescription: String? {
            switch self {
            case .badURL:
                return "语音服务地址无效，请检查设置里的服务地址"
            case .badResponse(let code):
                return "语音服务返回错误（HTTP \(code)）"
            case .noAudio:
                return "语音服务没有返回音频"
            case .server(let msg):
                return "语音服务合成失败：\(msg)"
            }
        }
    }

    /// 规范化服务地址：去掉空白、中文标点等非法字符；
    /// 解析失败时退回默认地址，避免整条朗读链路直接报错
    static func normalizeServerURL(_ raw: String) -> String {
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        base = base.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/?#[]@!$&'()*+,;=%")
        base = base.unicodeScalars.filter { allowed.contains($0) }.reduce(into: "") { $0.unicodeScalars.append($1) }
        if base.isEmpty { return defaultServerURL }
        if URL(string: base) == nil { return defaultServerURL }
        return base
    }

    /// 服务端模型信息（/v1/model）
    struct ModelInfo: Decodable {
        let model: String?
        let voices: Int?
        let ready: Bool?
    }

    /// 拉取服务端音色列表（/v1/voices）：
    /// 服务端新增音色（如换模型、加重音色）后，App 打开设置自动同步，无需升级安装包
    static func fetchVoices(serverURL: String) async throws -> [VoiceOption] {
        let target = normalizeServerURL(serverURL)
        guard let url = URL(string: target + "/v1/voices") else {
            throw CosyVoiceError.badURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CosyVoiceError.noAudio
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CosyVoiceError.badResponse(http.statusCode)
        }
        struct Payload: Decodable {
            struct Item: Decodable {
                let id: String
                let name: String
            }
            let data: [Item]
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let list = payload.data.map { VoiceOption(id: $0.id, name: $0.name) }
        guard !list.isEmpty else { throw CosyVoiceError.noAudio }
        return list
    }

    /// 拉取服务端模型信息（/v1/model）
    static func fetchModelInfo(serverURL: String) async throws -> ModelInfo {
        let target = normalizeServerURL(serverURL)
        guard let url = URL(string: target + "/v1/model") else {
            throw CosyVoiceError.badURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw CosyVoiceError.badResponse(0)
        }
        return try JSONDecoder().decode(ModelInfo.self, from: data)
    }

    /// 合成语音，返回 WAV 数据
    /// - Parameter onTask: 回调底层 URLSessionTask，供调用方取消（取消后服务端
    ///   会在句子边界提前停止，释放合成队列）
    static func synthesize(text: String, serverURL: String, voice: String,
                           model: String = "cosyvoice2",
                           onTask: ((URLSessionTask) -> Void)? = nil) async throws -> Data {
        let base = normalizeServerURL(serverURL)
        guard let url = URL(string: base + "/v1/audio/speech"), url.host != nil else {
            throw CosyVoiceError.badURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        let payload: [String: Any] = [
            "model": model,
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

    /// 流式合成：服务端按句返回 {"wav":"<base64 WAV>"} JSON 行，
    /// 每收到一句就回调 onChunk（首句通常几秒内到达，可边收边播）。
    /// 取消：外层 Task 取消即断开连接，服务端在句子边界停止。
    static func synthesizeStream(text: String, serverURL: String, voice: String,
                                 model: String = "cosyvoice2",
                                 onChunk: @escaping (Data) -> Void) async throws {
        let base = normalizeServerURL(serverURL)
        guard let url = URL(string: base + "/v1/audio/speech/stream"), url.host != nil else {
            throw CosyVoiceError.badURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        let payload: [String: Any] = [
            "model": model,
            "input": text,
            "voice": voice,
            "response_format": "wav"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let delegate = TTSStreamDelegate()
        delegate.onChunk = onChunk
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                var resumed = false
                delegate.onFinish = { error in
                    session.finishTasksAndInvalidate()
                    if resumed { return }
                    resumed = true
                    if let error { cont.resume(throwing: error); return }
                    if delegate.statusCode < 200 || delegate.statusCode >= 300 {
                        cont.resume(throwing: CosyVoiceError.badResponse(delegate.statusCode))
                    } else if let se = delegate.streamError {
                        // 流内错误行：明确失败，已收到的音频块保留（任务书 P1-1）
                        cont.resume(throwing: CosyVoiceError.server(se))
                    } else {
                        cont.resume(returning: ())
                    }
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// 流式 TTS 的 URLSession 代理：按行解析 {"wav":"<base64 WAV>"} JSON 协议，
/// 每收到完整一行（一句音频）就回调 onChunk。
final class TTSStreamDelegate: NSObject, URLSessionDataDelegate {
    var onChunk: ((Data) -> Void)?
    var onFinish: ((Error?) -> Void)?
    var statusCode = 200
    /// 服务端流内错误行（只记第一条）；didComplete 冲刷后由 onFinish 消费
    var streamError: String?
    private var buffer = Data()

    /// 解析一行 NDJSON：{"wav":...} 是音频块；{"error":...} 记录为流错误
    private func parseLine(_ line: Data) {
        guard !line.isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if let err = obj["error"] as? String {
            if streamError == nil { streamError = err }
            return
        }
        guard let b64 = obj["wav"] as? String,
              let wav = Data(base64Encoded: b64), wav.count > 44 else { return }
        onChunk?(wav)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            statusCode = http.statusCode
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            parseLine(line)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        // 服务端最后一行可能不带换行符：结束前冲刷残留 buffer，否则丢最后一句音频
        if !buffer.isEmpty {
            let line = buffer
            buffer.removeAll()
            parseLine(line)
        }
        onFinish?(error)
    }
}
