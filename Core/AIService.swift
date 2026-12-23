import Foundation

enum AIServiceError: LocalizedError {
    case invalidURL(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "接口地址无效：\(raw)"
        case .http(let code, let message):
            return message.isEmpty ? "服务器返回 HTTP \(code)" : "HTTP \(code)：\(message)"
        }
    }
}

struct ChatPayload {
    struct Message {
        let role: String
        let content: Any
    }
    let model: String
    let messages: [Message]
    let temperature: Double
}

/// OpenAI 兼容协议的聊天补全客户端，支持 SSE 流式输出。
/// 覆盖 OpenAI、DeepSeek、Kimi、智谱、SiliconFlow、OpenRouter、Ollama 等。
enum AIService {

    static func completionsURL(baseURL: String) throws -> URL {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty,
              let url = URL(string: base + "/chat/completions"),
              url.scheme != nil else {
            throw AIServiceError.invalidURL(baseURL)
        }
        return url
    }

    static func streamChat(url: URL, apiKey: String, payload: ChatPayload) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 120
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }

            let body: [String: Any] = [
                "model": payload.model,
                "messages": payload.messages.map { ["role": $0.role, "content": $0.content] },
                "temperature": payload.temperature,
                "stream": true
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)

            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw AIServiceError.http(0, "无效的服务器响应")
                    }
                    if http.statusCode != 200 {
                        var bodyText = ""
                        for try await line in bytes.lines {
                            bodyText += line
                            if bodyText.count > 600 { break }
                        }
                        throw AIServiceError.http(http.statusCode, errorMessage(from: bodyText))
                    }
                    var yieldedContent = false
                    var sawReasoning = false
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        // whitespacesAndNewlines：兼容 \r\n 行尾，避免 [DONE] 判断失败
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard trimmed.hasPrefix("data:") else { continue }
                        let json = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if json == "[DONE]" { break }
                        if let part = extractDelta(from: json) {
                            if !part.content.isEmpty {
                                yieldedContent = true
                                continuation.yield(part.content)
                            } else if !part.reasoning.isEmpty {
                                sawReasoning = true
                            }
                        }
                    }
                    // 推理模型只输出 reasoning_content 时给提示，而不是误报「空回复」
                    if !yieldedContent && sawReasoning {
                        continuation.yield("\n（该模型只返回了推理内容，没有正文回复；可在「模型」中选择非推理模型）")
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 非流式请求（用于标题生成、连通性测试）

    static func chatOnce(url: URL, apiKey: String, payload: ChatPayload) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "model": payload.model,
            "messages": payload.messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": payload.temperature,
            "stream": false
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIServiceError.http(0, "无效的服务器响应")
        }
        if http.statusCode != 200 {
            throw AIServiceError.http(http.statusCode, errorMessage(from: String(data: data, encoding: .utf8) ?? ""))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AIServiceError.http(200, "响应格式不支持")
        }
        return content
    }

    /// 根据对话首条消息生成简短会话标题
    static func generateTitle(url: URL, apiKey: String, model: String, userText: String, assistantText: String) async throws -> String {
        let system = "根据对话内容生成一个不超过12个字的标题。只输出标题本身，不要引号、标点、编号或解释。"
        var excerpt = userText.isEmpty ? "（用户发送了一张图片）" : String(userText.prefix(500))
        if !assistantText.isEmpty {
            excerpt += "\n助手回复摘要：" + String(assistantText.prefix(300))
        }
        let payload = ChatPayload(
            model: model,
            messages: [
                ChatPayload.Message(role: "system", content: system),
                ChatPayload.Message(role: "user", content: excerpt)
            ],
            temperature: 0.3
        )
        let raw = try await chatOnce(url: url, apiKey: apiKey, payload: payload)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'「」『』#*·.。：:、"))
    }

    // MARK: - 获取模型列表

    static func fetchModels(baseURL: String, apiKey: String) async throws -> [String] {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty,
              let url = URL(string: base + "/models"),
              url.scheme != nil else {
            throw AIServiceError.invalidURL(baseURL)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIServiceError.http(0, "无效的服务器响应")
        }
        if http.statusCode != 200 {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw AIServiceError.http(http.statusCode, errorMessage(from: body))
        }

        let names = parseModelNames(data)
        if names.isEmpty {
            throw AIServiceError.http(200, "模型列表为空或格式不支持")
        }
        return names.sorted()
    }

    private static func parseModelNames(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }

        var items: [Any] = []
        if let dict = json as? [String: Any] {
            if let list = dict["data"] as? [Any] {
                items = list
            } else if let list = dict["models"] as? [Any] {
                items = list
            }
        } else if let list = json as? [Any] {
            items = list
        }

        var names: [String] = []
        for item in items {
            if let value = item as? String {
                names.append(value)
            } else if let dict = item as? [String: Any] {
                if let id = dict["id"] as? String {
                    names.append(id)
                } else if let name = dict["name"] as? String {
                    names.append(name)
                } else if let model = dict["model"] as? String {
                    names.append(model)
                }
            }
        }
        return Array(Set(names)).sorted()
    }

    private static func extractDelta(from json: String) -> (content: String, reasoning: String)? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first,
              let delta = first["delta"] as? [String: Any] else {
            return nil
        }
        let content = delta["content"] as? String ?? ""
        // 推理模型（R1 等）把思考过程放在 reasoning_content
        let reasoning = delta["reasoning_content"] as? String ?? ""
        guard !content.isEmpty || !reasoning.isEmpty else { return nil }
        return (content, reasoning)
    }

    private static func errorMessage(from body: String) -> String {
        if let data = body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return message
        }
        return String(body.prefix(200))
    }
}


