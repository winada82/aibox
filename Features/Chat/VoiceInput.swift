import Foundation
import SwiftUI
import Speech
import AVFoundation

/// 语音输入：SFSpeechRecognizer 实时转写，结果回调给聊天输入框
@MainActor
final class VoiceInputManager: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var errorMessage: String?

    private let audioEngine = AVAudioEngine()
    private var tapInstalled = false
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var onTranscript: ((String) -> Void)?
    private var onTaskFinished: ((String) -> Void)?
    private var stoppedIntentionally = false
    private var finalText = ""
    private var finalContinuation: CheckedContinuation<Void, Never>?
    /// 识别任务代号：每次 start/stop 递增；旧任务的迟到回调（取消/结束后才到达）
    /// 一律丢弃，避免污染新会话（连环误重启会让麦克风形同虚设）
    private var taskGeneration = 0

    /// 申请麦克风与语音识别权限
    func requestPermission() async -> Bool {
        let micGranted = await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        guard micGranted else {
            errorMessage = "麦克风权限被拒绝，请在 设置 → 隐私与安全性 → 麦克风 中开启。"
            return false
        }

        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        switch speechStatus {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
            if !granted {
                errorMessage = "语音识别权限被拒绝，请在 设置 → 隐私与安全性 → 语音识别 中开启。"
            }
            return granted
        default:
            errorMessage = "语音识别权限被拒绝，请在 设置 → 隐私与安全性 → 语音识别 中开启。"
            return false
        }
    }

    /// 开始录音转写；onTranscript 收到累计识别文本；
    /// 说完话停顿一段时间后触发 onSilence（语音对话模式用于自动发送）；
    /// 识别任务自然结束（超时/出错/识别器判定语句完结）时触发 onTaskFinished，
    /// 自动对话模式据此重启监听，实现免按键持续对话
    func start(onTranscript: @escaping (String) -> Void,
               onSilence: (() -> Void)? = nil,
               onTaskFinished: ((String) -> Void)? = nil,
               onLevel: ((Float) -> Void)? = nil) {
        errorMessage = nil
        stopRecognition()
        stoppedIntentionally = false
        taskGeneration += 1
        let taskGen = taskGeneration
        self.onTaskFinished = onTaskFinished

        // 录音通道：麦克风 + 外放（不走听筒）
        let recordSession = AVAudioSession.sharedInstance()
        try? recordSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
        try? recordSession.setActive(true)

        let locale = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer(locale: Locale.current)
        guard let recognizer = locale, recognizer.isAvailable else {
            errorMessage = "当前设备不支持语音识别。"
            return
        }
        speechRecognizer = recognizer
        self.onTranscript = onTranscript

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        // 录音路由可能尚未就绪（例如刚结束朗读、会话正在切换），此时
        // outputFormat 会返回全 0 的格式，installTap 遇到非法格式会直接抛
        // OC 异常闪退。先校验，非法时重新激活会话再试一次。
        var recordingFormat = inputNode.outputFormat(forBus: 0)
        if recordingFormat.sampleRate <= 0 || recordingFormat.channelCount <= 0 {
            try? recordSession.setActive(false)
            try? recordSession.setActive(true)
            recordingFormat = inputNode.outputFormat(forBus: 0)
        }
        guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
            errorMessage = "麦克风初始化失败，请稍后再试。"
            return
        }
        let detector = SilenceDetector()
        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        var lastLevelReport = Date().timeIntervalSince1970
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            request.append(buffer)
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            var sum: Float = 0
            for index in 0..<frameLength {
                sum += abs(channelData[index])
            }
            let averageAmplitude = sum / Float(frameLength)
            if let onSilence, detector.feed(averageAmplitude: averageAmplitude) {
                DispatchQueue.main.async {
                    onSilence()
                }
            }
            if let onLevel {
                // 电平节流上报（0.5 秒一次，音频线程 → 主线程）：
                // 远程诊断「麦克风到底有没有在收声」的关键数据
                let now = Date().timeIntervalSince1970
                if now - lastLevelReport >= 0.5 {
                    lastLevelReport = now
                    let level = averageAmplitude
                    DispatchQueue.main.async {
                        onLevel(level)
                    }
                }
            }
        }
        tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            if tapInstalled {
                inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            errorMessage = "录音启动失败：\(error.localizedDescription)"
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let self else { return }
            guard taskGen == self.taskGeneration else { return }
            guard let result else {
                // 任务意外结束（超时/出错）：非主动停止时通知外部（自动对话用于重启监听）
                Task { @MainActor in
                    if !self.stoppedIntentionally {
                        self.onTaskFinished?("")
                    }
                }
                return
            }
            let text = result.bestTranscription.formattedString
            let isFinal = result.isFinal
            Task { @MainActor in
                self.onTranscript?(text)
                if isFinal {
                    self.finalText = text
                    if let continuation = self.finalContinuation {
                        self.finalContinuation = nil
                        continuation.resume()
                    }
                    if !self.stoppedIntentionally {
                        self.onTaskFinished?(text)
                    }
                }
            }
        }
        isRecording = true
    }

    /// 停止录音
    func stop() {
        stopRecognition()
        isRecording = false
        errorMessage = nil

        // 恢复播放通道，保证随后朗读走外放
        let playbackSession = AVAudioSession.sharedInstance()
        try? playbackSession.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try? playbackSession.setActive(true)
    }

    /// 停止录音并短暂等待最终识别结果（按住说话松开发送用）
    func stopAndWaitFinal(timeout: TimeInterval = 1.2) async -> String {
        finalText = ""
        stoppedIntentionally = true
        recognitionRequest?.endAudio()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            finalContinuation = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                Task { @MainActor in
                    guard let self, let pending = self.finalContinuation else { return }
                    self.finalContinuation = nil
                    pending.resume()
                }
            }
        }
        finalContinuation = nil
        let text = finalText
        stopRecognition()
        isRecording = false
        errorMessage = nil
        return text
    }

    private func stopRecognition() {
        taskGeneration += 1
        stoppedIntentionally = true
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        speechRecognizer = nil
    }
}

/// 检测「说完话后的持续静音」：先说过话、再安静超过阈值时触发一次
final class SilenceDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSpeechDate = Date.distantPast
    private var hasSpeech = false
    private var fired = false
    private let silenceThreshold: TimeInterval = 1.2
    /// 平均绝对振幅阈值：语音约 0.02-0.1，环境噪声约 0.001-0.005；
    /// 用平均值而非最大值，避免单个噪声尖峰一直重置静音计时
    private let amplitudeThreshold: Float = 0.01

    func feed(averageAmplitude: Float) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        if averageAmplitude > amplitudeThreshold {
            hasSpeech = true
            lastSpeechDate = Date()
            return false
        }
        guard hasSpeech else { return false }
        if Date().timeIntervalSince(lastSpeechDate) >= silenceThreshold {
            fired = true
            return true
        }
        return false
    }
}
