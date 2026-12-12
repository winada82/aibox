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
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var onTranscript: ((String) -> Void)?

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

    /// 开始录音转写；onTranscript 收到累计识别文本
    func start(onTranscript: @escaping (String) -> Void) {
        errorMessage = nil
        stopRecognition()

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
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            errorMessage = "录音启动失败：\(error.localizedDescription)"
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let self, let result else { return }
            let text = result.bestTranscription.formattedString
            Task { @MainActor in
                self.onTranscript?(text)
            }
        }
        isRecording = true
    }

    /// 停止录音
    func stop() {
        stopRecognition()
        isRecording = false
        errorMessage = nil
    }

    private func stopRecognition() {
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        speechRecognizer = nil
    }
}