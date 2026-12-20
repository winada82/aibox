import Foundation

/// 设备端诊断上报：把朗读/自检的关键状态 POST 到服务器日志，
/// 开发者无需用户转述即可在服务器端看到手机侧到底发生了什么。
enum DiagReport {
    /// 附带 app 构建号：服务器端日志可直接区分手机装的是哪个版本
    private static var version: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    }

    static func send(_ text: String) {
        guard let url = URL(string: "https://fuxina.com:9102/diag") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("[v\(version)] \(text)".utf8)
        request.timeoutInterval = 10
        URLSession.shared.dataTask(with: request).resume()
    }
}
