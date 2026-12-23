import Foundation

/// 设备端诊断上报：把朗读/自检的关键状态 POST 到服务器日志，
/// 开发者无需用户转述即可在服务器端看到手机侧到底发生了什么。
enum DiagReport {
    /// 附带 app 构建号：服务器端日志可直接区分手机装的是哪个版本
    private static var version: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    }

    /// 高频诊断前缀：同类 5 秒最多上报 1 条（barge-tick 每 2 秒一条，不再刷屏）；
    /// 其余关键事件（打断/合成/错误）不受限制
    private static let throttledPrefixes = ["barge-tick", "barge-user", "barge-echo-", "barge-vad-"]
    private static var lastSent: [String: Date] = [:]
    private static let throttleLock = NSLock()

    static func send(_ text: String, force: Bool = false) {
        if !force {
            let throttled = throttledPrefixes.contains { text.hasPrefix($0) }
            if throttled {
                let key = String(text.prefix(16))
                let now = Date()
                throttleLock.lock()
                if let last = lastSent[key], now.timeIntervalSince(last) < 5 {
                    throttleLock.unlock()
                    return
                }
                lastSent[key] = now
                throttleLock.unlock()
            }
        }
        // 跟着当前朗读音色服务器地址走（用户在设置里配置的自部署 TTS 服务）
        Task { @MainActor in
            let base = CosyVoiceTTS.normalizeServerURL(SettingsStore.shared.settings.ttsServerURL)
            guard !base.isEmpty, let url = URL(string: base + "/diag"),
                  url.scheme != nil, url.host != nil else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("[v\(version)] \(text)".utf8)
            request.timeoutInterval = 10
            URLSession.shared.dataTask(with: request).resume()
        }
    }
}
