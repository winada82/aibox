import Foundation
import AVFoundation

/// 回复朗读：AVSpeechSynthesizer，中文语音优先
@MainActor
final class SpeechPlayer: NSObject, ObservableObject {
    static let shared = SpeechPlayer()

    @Published var speakingMessageID: String?

    private let synthesizer = AVSpeechSynthesizer()

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// 朗读某条消息；再点同一条则停止
    func toggleSpeak(_ text: String, messageID: String) {
        if speakingMessageID == messageID {
            stop()
            return
        }
        stop()
        let cleaned = Self.cleanForSpeech(text)
        guard !cleaned.isEmpty else { return }

        let utterance = AVSpeechUtterance(string: cleaned)
        if let voice = AVSpeechSynthesisVoice(language: "zh-CN") {
            utterance.voice = voice
        }
        utterance.rate = 0.48
        speakingMessageID = messageID
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        speakingMessageID = nil
    }

    /// 去掉 Markdown 标记，让朗读更自然
    static func cleanForSpeech(_ text: String) -> String {
        var result = text
        // 代码块整体跳过，读作提示
        if let regex = try? NSRegularExpression(pattern: "```[\\s\\S]*?```") {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: " （代码块） ")
        }
        // 行内代码、加粗、斜体、标题、列表、链接
        let patterns = [
            "`([^`]+)`": "$1",
            "\\*\\*([^*]+)\\*\\*": "$1",
            "\\*([^*]+)\\*": "$1",
            "^#+\\s*": "",
            "^\\s*[-*+]\\s+": "",
            "\\[([^\\]]+)\\]\\([^)]*\\)": "$1",
            "^>\\s?": ""
        ]
        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) {
                result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
            }
        }
        // 多余空行压缩
        if let regex = try? NSRegularExpression(pattern: "\\n{2,}") {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "\n")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension SpeechPlayer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.speakingMessageID = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.speakingMessageID = nil
        }
    }
}