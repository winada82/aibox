import Foundation
import AVFoundation

/// 回复朗读：支持三种引擎——微软 Edge 神经网络音色（免费）、
/// 自部署 CosyVoice2 服务（音质接近豆包）、系统语音（离线）；
/// 音频统一走外放（扬声器）。
@MainActor
final class SpeechPlayer: NSObject, ObservableObject {
    static let shared = SpeechPlayer()

    @Published var speakingMessageID: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var playbackGeneration = 0
    private var ttsTask: Task<Void, Never>?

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

        configureAudioSessionForPlayback()

        let engine = SettingsStore.shared.settings.ttsEngine
        let voice = SettingsStore.shared.settings.ttsVoice

        if engine == "edge" {
            let generation = playbackGeneration
            speakingMessageID = messageID
            Task { [weak self] in
                do {
                    let data = try await EdgeTTS.synthesize(text: cleaned, voice: voice)
                    guard let self, self.playbackGeneration == generation else { return }
                    self.playAudioData(data, messageID: messageID, fallbackText: cleaned)
                } catch {
                    guard let self, self.playbackGeneration == generation else { return }
                    self.speakWithSystem(cleaned, messageID: messageID)
                }
            }
        } else if engine == "cosyvoice" {
            let saved = SettingsStore.shared.settings.ttsServerURL
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let serverURL = saved.isEmpty ? CosyVoiceTTS.defaultServerURL : saved
            let cosyVoice = SettingsStore.shared.settings.ttsVoice
            let generation = playbackGeneration
            speakingMessageID = messageID
            ttsTask = Task { [weak self] in
                do {
                    let data = try await CosyVoiceTTS.synthesize(
                        text: cleaned, serverURL: serverURL, voice: cosyVoice)
                    guard let self, self.playbackGeneration == generation else { return }
                    self.playAudioData(data, messageID: messageID, fallbackText: cleaned)
                } catch {
                    guard let self, self.playbackGeneration == generation else { return }
                    if Task.isCancelled { return }
                    self.speakWithSystem(cleaned, messageID: messageID)
                }
            }
        } else {
            speakWithSystem(cleaned, messageID: messageID)
        }
    }

    func stop() {
        playbackGeneration += 1
        ttsTask?.cancel()
        ttsTask = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        audioPlayer?.stop()
        audioPlayer = nil
        speakingMessageID = nil
    }

    private func playAudioData(_ data: Data, messageID: String, fallbackText: String) {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            audioPlayer = player
            guard speakingMessageID == messageID else { return }
            player.play()
        } catch {
            speakWithSystem(fallbackText, messageID: messageID)
        }
    }

    private func speakWithSystem(_ text: String, messageID: String) {
        let utterance = AVSpeechUtterance(string: text)
        if let voice = AVSpeechSynthesisVoice(language: "zh-CN") {
            utterance.voice = voice
        }
        utterance.rate = 0.48
        speakingMessageID = messageID
        synthesizer.speak(utterance)
    }

    /// 统一走外放（扬声器），而不是听筒
    private func configureAudioSessionForPlayback() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try? session.setActive(true)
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

extension SpeechPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.speakingMessageID = nil
        }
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
