import Foundation
import SwiftUI
import Speech
import AVFoundation

/// 语音输入：SFSpeechRecognizer 实时转写，结果回调给聊天输入框
@MainActor
final class VoiceInputManager: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var errorMessage: String?
    /// 最近拾音电平（tap 线程写入）；供诊断日志捎带，判断麦克风是否真的在收声
    let micProbe = MicLevelProbe()
    /// 麦克风包络（声学回声检测用）：与扬声器输出包络做相关性比对
    let micEnvelope = EnvelopeRingBuffer()
    /// 最近拾音包络快照
    var micEnvelopeFrames: [EnvelopeFrame] { micEnvelope.snapshot() }
    /// P1（v56 任务书）：真实路由切换回调——ConversationView 借此同步重置
    /// 输出侧回声参考缓冲，保证输入/输出两侧成对重建
    var onAudioRouteChanged: (() -> Void)?
    /// 麦克风包络的时间基准是否 hostTime（v54 任务书 P1-2：outputPresent 判断用）
    var micEnvelopeTimeBaseIsHost: Bool { micEnvelope.timeBaseIsHostTime }
    /// 麦克风 PCM（8kHz 降采样）：波形级回声判定用
    let micPCM = PCMRingBuffer()
    func micPCMSnapshot() -> (samples: [Float], endTime: TimeInterval) { micPCM.snapshot() }

    private var audioEngine = AVAudioEngine()
    /// 上一次会话是否启用过 VPIO（语音处理）。VPIO 会话结束后输入节点格式
    /// 会长期无效，必须重建引擎才能恢复正常拾音
    private var engineUsedVoiceProcessing = false
    private var tapInstalled = false
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var onTranscript: ((String) -> Void)?
    private var onTaskFinished: ((String) -> Void)?
    /// 当前会话的静音回调：VPIO 重配置后 tap 要按新格式重装，重装时需复用
    private var onSilenceHandler: (() -> Void)?
    private var stoppedIntentionally = false
    private var finalText = ""
    private var finalContinuation: CheckedContinuation<Void, Never>?
    /// 识别任务代号：每次 start/stop 递增；旧任务的迟到回调（取消/结束后才到达）
    /// 一律丢弃，避免污染新会话（连环误重启会让麦克风形同虚设）
    private var taskGeneration = 0
    /// P0-1（v54 任务书）：start() 生命周期代号——async start 挂起期间
    /// 若发生 stop/退出语音模式/新一轮 start，旧代号失效，旧任务不得
    /// 再安装 tap、启动引擎、创建识别任务或写 isRecording
    private var startGeneration = 0
    /// 当前会话回声消除（VPIO）是否生效；诊断上报用
    private(set) var echoCancellationActive = false
    /// VPIO 重配置把引擎拉起来后的通知：引擎重启会停掉挂载的播放节点，
    /// 朗读方需要重新 play()（openclaw 实证）
    var onEngineRestarted: (() -> Void)?
    /// 识别请求的线程安全容器：tap（音频线程）经容器追写，
    /// 轻量重启可换入新请求而无需重建 tap
    private let requestBox = RecognitionRequestBox()
    /// VPIO 的 I/O 重配置可能让引擎自行停止，需要监听并拉起
    private var engineRestartObserver: NSObjectProtocol?
    /// 系统音频事件观察者（任务书 §12）：电话/Siri 中断、耳机插拔等路由变化、
    /// 媒体服务重置。缺了这些恢复逻辑，事件之后麦克风会静默失效
    private var sessionInterruptionObserver: NSObjectProtocol?
    private var sessionRouteObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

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
               echoCancellation: Bool = false) async {
        errorMessage = nil
        stopRecognition()
        // P0-3（v55 任务书）：新会话重置麦克风包络/PCM 环形缓冲，
        // 旧会话数据不污染新一轮回声判定
        micEnvelope.reset()
        micPCM.reset()
        // P1-2（任务书）：先使旧会话状态失效——stopRecognition 不清 isRecording，
        // 旧录音残留 true 时新启动失败会留下假状态
        isRecording = false
        stoppedIntentionally = false
        taskGeneration += 1
        let taskGen = taskGeneration
        startGeneration += 1
        let startGen = startGeneration
        self.onTaskFinished = onTaskFinished

        // 录音通道：麦克风 + 外放（不走听筒）
        let recordSession = AVAudioSession.sharedInstance()
        // 切换 .voiceChat / .default 必须在会话停激活状态下改：激活状态下
        // setCategory 可能被系统忽略——VPIO 开在 .default 下会把输入压到近静音
        // （朗读中无法拾音），切回普通时又退不回 .default（输入格式无效 →
        // 麦克风初始化失败），还可能残留听筒路由（朗读免提没了）
        let comingFromVPIO = !echoCancellation
            && (engineUsedVoiceProcessing || recordSession.mode == .voiceChat)
        if comingFromVPIO {
            try? recordSession.setActive(false)
            // 先把会话切到普通拾音模式并激活，再重建引擎：否则新引擎的输入节点
            // 会绑定到旧的 voiceChat/未激活状态，格式缓存成 sr=0 ch=2
            // （v46 日志 mic-init-fail 就发生在这里）
            try? recordSession.setCategory(.playAndRecord, mode: .default,
                                           options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
            try? recordSession.setActive(true)
            try? recordSession.overrideOutputAudioPort(.speaker)
            rebuildAudioEngine()
            DiagReport.send("engine-rebuilt after-vpio")
        }
        let inputNode = audioEngine.inputNode
        if echoCancellation {
            // 全双工朗读打断会话（openclaw 全双工同款方案）：.voiceChat 模式让
            // iOS 语音处理（VPIO/AEC）在通信上下文里工作。.default 模式下处理
            // 单元对不齐参考信号，会把整个输入通路压到近静音（build 21/22 实测
            // 电平掉到 2e-6，识别器只收到乱码）。overrideOutputAudioPort(.speaker)
            // 强制扬声器输出，避免 build 12「通话通道」的听筒/静音问题
            if recordSession.mode != .voiceChat {
                try? recordSession.setActive(false)
            }
            try? recordSession.setCategory(.playAndRecord, mode: .voiceChat,
                                           options: [.defaultToSpeaker, .allowBluetooth])
            try? recordSession.setPreferredSampleRate(48000)
            try? recordSession.setPreferredIOBufferDuration(0.02)
            try? recordSession.setActive(true)
            try? recordSession.overrideOutputAudioPort(.speaker)
            let outs = recordSession.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: "+")
            DiagReport.send("vp-session mode=\(recordSession.mode.rawValue) out=\(outs) sr=\(Int(recordSession.sampleRate))")
        } else {
            if !comingFromVPIO {
                try? recordSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
                try? recordSession.setActive(true)
                try? recordSession.overrideOutputAudioPort(.speaker)
            }
            if inputNode.isVoiceProcessingEnabled {
                // 上一次朗读会话的残留：关掉语音处理，普通拾音回到干净状态
                try? inputNode.setVoiceProcessingEnabled(false)
            }
        }

        // 回声消除（VPIO，ChatGPT 语音同款技术）：朗读时麦克风拾到的主信号是扬声器
        // 回声，人声被埋在回声里——文字层过滤无法挽救。语音处理把播放参考信号从
        // 麦克风信号中减掉，识别器只听到人声。必须在引擎启动前开启；失败则退回
        // 原文字过滤方案。注意：回声消除只认同引擎渲染的播放，朗读必须经
        // playbackEngine() 在本引擎上播放才有参考信号
        if echoCancellation || inputNode.isVoiceProcessingEnabled {
            do {
                if !inputNode.isVoiceProcessingEnabled {
                    try inputNode.setVoiceProcessingEnabled(true)
                }
                // 预创建输出链路：随后朗读节点会加入本引擎渲染
                _ = audioEngine.mainMixerNode
            } catch {
                // VPIO 不可用：继续用原方案
            }
        }
        echoCancellationActive = inputNode.isVoiceProcessingEnabled
        engineUsedVoiceProcessing = echoCancellationActive
        if echoCancellationActive {
            installEngineRestartObserver()
        }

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
        requestBox.setRequest(request)

        // 录音路由可能尚未就绪：刚装完 App 第一次开麦时权限刚授予、输入路由
        // 还没建立（outputFormat 返回全 0），或刚结束朗读正在切换会话。
        // installInputTap 内部会等待路由就绪、并始终按当前格式安装，避免
        // 用过期格式装 tap（那会直接抛 OC 异常闪退）。
        onSilenceHandler = onSilence
        guard await installInputTapAsync() else {
            guard startGeneration == startGen else { return }  // P0-1：旧会话静默退出
            let bad = inputNode.outputFormat(forBus: 0)
            DiagReport.send("mic-init-fail reason=format sr=\(Int(bad.sampleRate)) ch=\(bad.channelCount) mode=\(recordSession.mode.rawValue) aec=\(echoCancellationActive)")
            // P1-2：失败路径清理已创建的识别请求，避免残留引用
            requestBox.setRequest(nil)
            recognitionRequest = nil
            errorMessage = "麦克风初始化失败，请稍后再试。"
            return
        }
        let installedFormat = inputNode.outputFormat(forBus: 0)
        DiagReport.send("mic-tap sr=\(Int(installedFormat.sampleRate)) ch=\(installedFormat.channelCount) aec=\(echoCancellationActive)")

        // P0-1（v55 任务书）：prepare/start 前都校验会话代号；
        // 旧任务失效后不得再启动引擎
        guard startGeneration == startGen else { return }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            // 引擎启动偶发失败（会话刚切换/路由未就绪）：重新激活会话后重试一次
            DiagReport.send("mic-start-fail attempt=1 err=\(error.localizedDescription)")
            // P0-1：清理旧任务资源前必须确认归属——会话已失效时 tap/引擎
            // 属于新一轮录音，绝不能误删
            guard startGeneration == startGen else { return }
            if tapInstalled {
                inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            try? recordSession.setActive(false)
            try? recordSession.setActive(true)
            guard await installInputTapAsync() else {
                guard startGeneration == startGen else { return }  // P0-1：旧会话静默退出
                DiagReport.send("mic-init-fail reason=retry-format")
                requestBox.setRequest(nil)
                recognitionRequest = nil
                errorMessage = "麦克风初始化失败，请稍后再试。"
                return
            }
            // P0-1：await 返回后再校验代号，失效则不 prepare/start
            guard startGeneration == startGen else { return }
            audioEngine.prepare()
            do {
                try audioEngine.start()
            } catch {
                // P0-1：同样确认资源归属后才清理
                guard startGeneration == startGen else { return }
                if tapInstalled {
                    inputNode.removeTap(onBus: 0)
                    tapInstalled = false
                }
                DiagReport.send("mic-start-fail attempt=2 err=\(error.localizedDescription)")
                requestBox.setRequest(nil)
                recognitionRequest = nil
                errorMessage = "录音启动失败：\(error.localizedDescription)"
                return
            }
        }

        // P0-1：await 挂起期间会话可能已失效——不再创建识别任务、不置 isRecording
        guard startGeneration == startGen else {
            DiagReport.send("mic-start-stale gen=\(startGen) cur=\(startGeneration)")
            return
        }
        recognitionTask = makeRecognitionTask(taskGen: taskGen)
        installSessionEventObservers()
        isRecording = true
    }

    /// 创建识别任务；旧一代任务的回调一律丢弃（见 taskGeneration）
    private func makeRecognitionTask(taskGen: Int) -> SFSpeechRecognitionTask? {
        guard let recognizer = speechRecognizer, let request = recognitionRequest else { return nil }
        return recognizer.recognitionTask(with: request) { [weak self] result, _ in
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
    }

    /// 轻量重启：只重建识别请求与任务，不动引擎/tap/音频会话。
    /// 用于朗读中途识别器失聪——此时朗读音频可能正在本引擎上渲染，
    /// 停引擎会把朗读一起打断
    func restartRecognitionTask() {
        guard isRecording, speechRecognizer != nil else { return }
        taskGeneration += 1
        let taskGen = taskGeneration
        if let old = requestBox.swapOut() {
            old.endAudio()
        }
        recognitionTask?.cancel()
        recognitionTask = nil
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        recognitionRequest = request
        requestBox.setRequest(request)
        recognitionTask = makeRecognitionTask(taskGen: taskGen)
    }

    /// 回声消除生效时，朗读必须经本引擎渲染：VPIO 只把同引擎的播放当作
    /// 回声消除的参考信号，独立引擎的播放拿不到参考。未生效时返回 nil，
    /// 调用方自建引擎
    func playbackEngine() -> AVAudioEngine? {
        guard echoCancellationActive else { return nil }
        _ = audioEngine.mainMixerNode
        return audioEngine
    }

    /// 异步等待录音路由就绪：不阻塞主线程（任务书 P1-1）。
    /// start() 首次开麦与恢复路径（中断/路由/引擎重启）共用；Task.sleep 可被取消
    private func waitForRecordingFormatAsync(_ inputNode: AVAudioInputNode,
                                             session: AVAudioSession,
                                             mode: AVAudioSession.Mode) async -> AVAudioFormat? {
        for attempt in 0..<10 {
            if Task.isCancelled { return nil }
            let format = inputNode.outputFormat(forBus: 0)
            if format.sampleRate > 0, format.channelCount > 0 {
                return format
            }
            if attempt == 1 || attempt == 5 {
                try? session.setActive(false)
                try? session.setCategory(.playAndRecord, mode: mode,
                                         options: [.defaultToSpeaker, .allowBluetooth])
                try? session.setActive(true)
                try? session.overrideOutputAudioPort(.speaker)
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return nil
    }

    /// 安装/重装输入 tap：一律按输入节点「当前」输出格式安装。
    /// VPIO 开启后系统会重配置 I/O 单元，输入节点输出格式随之改变
    /// （采样率/通道数/布局都可能变）；按旧格式装的 tap 会用过期布局解读
    /// 新音频——到达识别器的是近静音乱码，人声完全听不到（build 21 实测
    /// 电平掉到 2e-6）。配置变化后必须用本方法重装。
    /// 全异步实现（任务书 P1-1）：无主线程 Thread.sleep，等待可被取消
    private func installInputTapAsync() async -> Bool {
        // P0-1：等待期间会话代号变了（stop/新一轮 start），等待结果作废
        let startGen = startGeneration
        let mode: AVAudioSession.Mode = echoCancellationActive ? .voiceChat : .default
        let session = AVAudioSession.sharedInstance()
        var format = await waitForRecordingFormatAsync(audioEngine.inputNode, session: session, mode: mode)
        if format == nil, !echoCancellationActive, startGeneration == startGen {
            DiagReport.send("mic-rebuild-retry-async mode=\(mode.rawValue)")
            rebuildAudioEngine()
            format = await waitForRecordingFormatAsync(audioEngine.inputNode, session: session, mode: mode)
        }
        guard startGeneration == startGen else { return false }
        guard let format else {
            return tapInstalled
        }
        let inputNode = audioEngine.inputNode
        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        let box = requestBox
        let probe = micProbe
        let envelope = micEnvelope
        let pcm = micPCM
        let detector = SilenceDetector()
        let onSilence = onSilenceHandler
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, avTime in
            // v57（任务书 P0）：用回调提供的 AVAudioTime hostTime（硬件采样
            // 时刻），不再用回调执行时刻估算；与输出 tap 同一转换方法，
            // 波形互相关才对齐。hostTime 无效时为 nil——环形缓冲退回 Date
            // 基准并标记，不冒充 hostTime
            let hostTime = bufferStartSeconds(buffer, avTime: avTime)
            box.append(buffer)
            // P1-1（v54 任务书）：麦克风包络与 PCM 都用 hostTime，
            // 与扬声器端同一时间基准（buffer 起始时刻语义）
            envelope.append(buffer: buffer, time: hostTime)
            pcm.append(buffer: buffer, time: hostTime)
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            var sum: Float = 0
            for index in 0..<frameLength {
                sum += abs(channelData[index])
            }
            let averageAmplitude = sum / Float(frameLength)
            probe.level = averageAmplitude
            probe.note(averageAmplitude)
            if let onSilence, detector.feed(averageAmplitude: averageAmplitude) {
                DispatchQueue.main.async {
                    onSilence()
                }
            }
        }
        tapInstalled = true
        return true
    }

    /// VPIO 开启后系统会在引擎启动后不久重配置 I/O 单元：输入节点输出格式
    /// 改变，引擎也可能自行停止。配置变化时：1) 按新格式重装 tap（否则 tap
    /// 按旧格式解读音频，得到近静音乱码）；2) 引擎停了就拉起来
    /// 系统音频事件：中断（电话/Siri）、路由变化（蓝牙耳机/扬声器）、媒体服务重置
    private func installSessionEventObservers() {
        removeSessionEventObservers()
        let center = NotificationCenter.default
        sessionInterruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self, self.isRecording, !self.stoppedIntentionally else { return }
                let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
                guard let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    DiagReport.send("audio-interruption began")
                } else {
                    DiagReport.send("audio-interruption ended")
                    self.recoverAudioSession()
                }
            }
        }
        sessionRouteObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self, self.isRecording, !self.stoppedIntentionally else { return }
                let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
                guard let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                      [ .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange ].contains(reason) else { return }
                DiagReport.send("audio-route-changed reason=\(raw)")
                // P0-3/P1（v55/v56 任务书）：真实路由切换后重置输入侧
                // 包络/PCM（时间基准锁随之复位，重装 tap 后重新建立基准）；
                // 只清缓冲，不中断正在运行的共享音频引擎；输出侧经回调同步重置
                self.micEnvelope.reset()
                self.micPCM.reset()
                self.onAudioRouteChanged?()
                await self.reinstallInputTapAsync()
            }
        }
        mediaResetObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording, !self.stoppedIntentionally else { return }
                DiagReport.send("media-services-reset")
                // P0-3（v55 任务书）：媒体服务重置 = 会话重建，重置环形缓冲
                self.micEnvelope.reset()
                self.micPCM.reset()
                self.rebuildAudioEngine()
                if self.echoCancellationActive {
                    // 引擎重建丢了 VPIO 配置：重新开启语音处理
                    try? self.audioEngine.inputNode.setVoiceProcessingEnabled(true)
                    self.echoCancellationActive = self.audioEngine.inputNode.isVoiceProcessingEnabled
                }
                await self.reinstallInputTapAsync()
                if !self.audioEngine.isRunning {
                    self.audioEngine.prepare()
                    do {
                        try self.audioEngine.start()
                        self.onEngineRestarted?()
                    } catch {
                        self.errorMessage = "录音引擎恢复失败：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func removeSessionEventObservers() {
        for observer in [sessionInterruptionObserver, sessionRouteObserver, mediaResetObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        sessionInterruptionObserver = nil
        sessionRouteObserver = nil
        mediaResetObserver = nil
    }

    /// 中断结束后的会话恢复：按当前模式（VPIO 会话 = voiceChat）重设类别并激活
    private func recoverAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if echoCancellationActive {
            try? session.setCategory(.playAndRecord, mode: .voiceChat,
                                     options: [.defaultToSpeaker, .allowBluetooth])
            try? session.setPreferredSampleRate(48000)
            try? session.setPreferredIOBufferDuration(0.02)
        } else {
            try? session.setCategory(.playAndRecord, mode: .default,
                                     options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
        }
        try? session.setActive(true)
        try? session.overrideOutputAudioPort(.speaker)
        Task { @MainActor in await self.reinstallInputTapAsync() }
        let fmt = audioEngine.inputNode.outputFormat(forBus: 0)
        DiagReport.send("audio-session-recovered mode=\(session.mode.rawValue) sr=\(Int(fmt.sampleRate)) running=\(audioEngine.isRunning)")
        if !audioEngine.isRunning {
            audioEngine.prepare()
            do {
                try audioEngine.start()
                onEngineRestarted?()
            } catch {
                errorMessage = "音频中断后恢复失败：\(error.localizedDescription)"
            }
        }
    }

    /// 路由变化后按新格式重装 tap 并保证引擎在跑
    private func reinstallInputTapAsync() async {
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        guard await installInputTapAsync() else {
            errorMessage = "音频路由变化后麦克风重连失败，请重试"
            return
        }
        if !audioEngine.isRunning {
            audioEngine.prepare()
            do {
                try audioEngine.start()
                onEngineRestarted?()
            } catch {
                errorMessage = "录音引擎重启失败：\(error.localizedDescription)"
            }
        }
        let fmt = audioEngine.inputNode.outputFormat(forBus: 0)
        DiagReport.send("mic-tap-reinstalled sr=\(Int(fmt.sampleRate)) ch=\(fmt.channelCount) aec=\(echoCancellationActive)")
    }

    private func installEngineRestartObserver() {
        removeEngineRestartObserver()
        engineRestartObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.tapInstalled else { return }
                // reinstallInputTapAsync 内部：按新格式重装 tap + 引擎停了就拉起
                await self.reinstallInputTapAsync()
            }
        }
    }

    private func removeEngineRestartObserver() {
        if let observer = engineRestartObserver {
            NotificationCenter.default.removeObserver(observer)
            engineRestartObserver = nil
        }
    }

    /// 停止录音
    func stop() {
        removeSessionEventObservers()
        stopRecognition()
        startGeneration += 1  // P0-1：挂起中的旧 start 流程作废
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
        startGeneration += 1  // P0-1：挂起中的旧 start 流程作废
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
        removeSessionEventObservers()
        stopRecognition()
        isRecording = false
        errorMessage = nil
        return text
    }

    /// 重建音频引擎：VPIO 会话（voiceChat + 语音处理）结束后，复用旧引擎
    /// 会让输入节点 outputFormat 长时间返回 0，普通拾音一直开不起来。
    /// 拆掉旧引擎换新的，输入/输出节点都回到干净状态
    private func rebuildAudioEngine() {
        removeEngineRestartObserver()
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        // 旧引擎上的 VPIO 若不解绑，系统语音处理不会释放，新引擎输入格式
        // 仍可能是 sr=0 ch=2（build 45 现场 mic-init-fail）
        if audioEngine.inputNode.isVoiceProcessingEnabled {
            try? audioEngine.inputNode.setVoiceProcessingEnabled(false)
        }
        audioEngine = AVAudioEngine()
        engineUsedVoiceProcessing = false
    }

    private func stopRecognition() {
        taskGeneration += 1
        stoppedIntentionally = true
        onSilenceHandler = nil
        requestBox.setRequest(nil)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        removeEngineRestartObserver()
        echoCancellationActive = false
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

/// 识别请求的线程安全容器：tap 回调（音频线程）读取当前请求并追写；
/// 轻量重启时经 swapOut/setRequest 换入新请求，tap 自动跟随，无需重建 tap/引擎
final class RecognitionRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SFSpeechAudioBufferRecognitionRequest?

    func setRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        stored = request
        lock.unlock()
    }

    @discardableResult
    func swapOut() -> SFSpeechAudioBufferRecognitionRequest? {
        lock.lock()
        defer { lock.unlock() }
        let old = stored
        stored = nil
        return old
    }

    /// P1-4 评估：锁内只有一次指针 append（纳秒级），audio 回调不会因此可感知地
    /// 阻塞；若改为「锁外 append」，setRequest/swapOut 与 append 并发时可能把音频
    /// 写进已 endAudio 的 request（use-after-endAudio 崩溃）。保持锁内 append 最安全
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        stored?.append(buffer)
        lock.unlock()
    }
}

/// 麦克风电平探针：tap 线程写入最新平均振幅，外部随时读取。
/// 电平不单独上报（闭包链路不可靠），而是捎带进 barge-echo / barge-stall-restart 等
/// 已验证能编译进二进制的诊断日志里
final class MicLevelProbe: @unchecked Sendable {
    /// P1-3（任务书）：tap 音频线程写、主线程读，加锁保护；回调里只做赋值，无耗时操作
    private let levelLock = NSLock()
    private var _level: Float = 0
    var level: Float {
        get { levelLock.lock(); defer { levelLock.unlock() }; return _level }
        set { levelLock.lock(); _level = newValue; levelLock.unlock() }
    }
    /// 最近约 0.6 秒的峰值电平（音频线程写入，主线程读取）：
    /// 用来区分「真人在说话」和「识别器从极轻回响里编出来的文字」
    private let lock = NSLock()
    private var peak: Float = 0
    private var peakAt: Date = .distantPast

    func note(_ value: Float) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if now.timeIntervalSince(peakAt) > 0.6 {
            peak = value
            peakAt = now
        } else if value > peak {
            peak = value
            peakAt = now
        }
    }

    var recentPeak: Float {
        lock.lock()
        defer { lock.unlock() }
        if Date().timeIntervalSince(peakAt) > 0.6 { return 0 }
        return peak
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
