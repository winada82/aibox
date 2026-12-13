import Foundation
import AVFoundation

/// 回复朗读：支持四种引擎——微软 Edge 神经网络音色（免费）、
/// 自部署 CosyVoice2 服务（音质接近豆包）、自部署 Qwen3-TTS 服务、系统语音（离线）；
/// 音频统一走外放（扬声器）。
@MainActor
final class SpeechPlayer: NSObject, ObservableObject {
    static let shared = SpeechPlayer()

    @Published var speakingMessageID: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var playbackGeneration = 0
    private var ttsTask: Task<Void, Never>?

    // 流式播放状态：句块入队、串行播放
    private var streamActive = false
    private var streamGotAudio = false
    private var pendingChunks: [Data] = []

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
        } else if engine == "cosyvoice" || engine == "qwen3" {
            let isQwen = engine == "qwen3"
            let saved = (isQwen
                         ? SettingsStore.shared.settings.ttsServerURLQwen
                         : SettingsStore.shared.settings.ttsServerURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let serverURL = saved.isEmpty
                ? (isQwen ? QwenTTS.defaultServerURL : CosyVoiceTTS.defaultServerURL)
                : saved
            let cosyVoice = SettingsStore.shared.settings.ttsVoice
            let generation = playbackGeneration
            speakingMessageID = messageID
            streamActive = true
            streamGotAudio = false
            pendingChunks.removeAll()
            ttsTask = Task { [weak self] in
                do {
                    let chunkHandler: (Data) -> Void = { [weak self] data in
                        Task { @MainActor in
                            self?.enqueueChunk(data, generation: generation)
                        }
                    }
                    if isQwen {
                        try await QwenTTS.synthesizeStream(
                            text: cleaned, serverURL: serverURL, voice: cosyVoice,
                            onChunk: chunkHandler)
                    } else {
                        try await CosyVoiceTTS.synthesizeStream(
                            text: cleaned, serverURL: serverURL, voice: cosyVoice,
                            onChunk: chunkHandler)
                    }
                    guard let self, self.playbackGeneration == generation else { return }
                    self.streamActive = false
                    self.playbackIdleIfDone()
                } catch {
                    guard let self, self.playbackGeneration == generation else { return }
                    self.streamActive = false
                    if Task.isCancelled { return }
                    if self.streamGotAudio {
                        self.playbackIdleIfDone()  // 已播出一部分后中断：就此停止
                    } else {
                        self.speakWithSystem(cleaned, messageID: messageID)
                    }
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
        streamActive = false
        streamGotAudio = false
        pendingChunks.removeAll()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        audioPlayer?.stop()
        audioPlayer = nil
        speakingMessageID = nil
    }

    /// 流式：收到一句音频入队，空闲时立即播放
    private func enqueueChunk(_ data: Data, generation: Int) {
        guard playbackGeneration == generation else { return }
        streamGotAudio = true
        pendingChunks.append(data)
        playNextChunk()
    }

    private func playNextChunk() {
        guard audioPlayer == nil, !pendingChunks.isEmpty else { return }
        let data = pendingChunks.removeFirst()
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            audioPlayer = player
            player.play()
        } catch {
            playbackIdleIfDone()
        }
    }

    /// 流已结束且全部播完 → 清除朗读状态
    private func playbackIdleIfDone() {
        guard !streamActive, pendingChunks.isEmpty, audioPlayer == nil else { return }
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
            if self.pendingChunks.isEmpty {
                self.playbackIdleIfDone()
            } else {
                self.playNextChunk()
            }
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
