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

    /// 流式合成：服务端按句返回 {"wav":"<base64 WAV>"} JSON 行，
    /// 每收到一句就回调 onChunk（首句通常几秒内到达，可边收边播）。
    /// 取消：外层 Task 取消即断开连接，服务端在句子边界停止。
    static func synthesizeStream(text: String, serverURL: String, voice: String,
                                 onChunk: @escaping (Data) -> Void) async throws {
        let base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard !base.isEmpty, let url = URL(string: base + "/v1/audio/speech/stream") else {
            throw CosyVoiceError.badURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        let payload: [String: Any] = [
            "model": "cosyvoice2",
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
    private var buffer = Data()

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            statusCode = http.statusCode
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let b64 = obj["wav"] as? String,
                  let wav = Data(base64Encoded: b64), wav.count > 44 else { continue }
            onChunk?(wav)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        onFinish?(error)
    }
}
