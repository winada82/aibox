import Foundation
import AVFoundation

/// TTS 流式有序事件：块按服务端顺序到达，流结束/失败事件一定排在全部音频块之后。
/// 旧实现每块音频各自包一层非结构化 Task { @MainActor } 入队，"流已结束"的
/// continuation 可能抢在最后一块入队之前执行，丢掉最后一句（任务书 §8.1）。
/// 用无界缓冲 AsyncStream 桥接：yield 严格保序，消费端在 MainActor 串行处理。
private enum TTSStreamEvent {
    case chunk(Data)
    case finished
    case failed(String)
}

/// 回复朗读：支持三种引擎——微软 Edge 神经网络音色（免费）、
/// 自部署 CosyVoice2 服务（音质接近豆包）、系统语音（离线）；
/// 音频统一走外放（扬声器）。
/// 流式音频使用 AVAudioEngine + AVAudioPlayerNode 无缝衔接播放，
/// 避免逐块 AVAudioPlayer 造成的块间停顿（“碟片卡顿”）。
@MainActor
final class SpeechPlayer: NSObject, ObservableObject {
    static let shared = SpeechPlayer()

    @Published var speakingMessageID: String?
    /// 最近一次朗读/自检的诊断信息，显示在设置页，便于远程定位问题
    @Published var lastDiag = ""

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var playbackGeneration = 0
    private var ttsTask: Task<Void, Never>?

    // 流式播放状态：句块入队、串行播放
    private var streamActive = false
    private var streamGotAudio = false
    private var pendingChunks: [Data] = []

    // 无缝流式播放：缓冲攒够后启动引擎，逐块排期，块间零间隙
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var pendingBuffers: [(data: Data, buf: AVAudioPCMBuffer)] = []
    private var scheduledUnplayed = 0
    private var bufferedSeconds: Double = 0
    private let startThresholdSeconds: Double = 0.5
    private var diagChunks = 0
    private var diagSeconds: Double = 0
    private var diagAnyAudio = false

    // 看门狗：引擎启动后若迟迟无声（lastRenderTime 为 nil），退回逐块 AVAudioPlayer
    private var scheduledItems: [(data: Data, buf: AVAudioPCMBuffer)] = []
    private var engineBroken = false
    private var fallbackCheckTask: Task<Void, Never>?
    /// 混音器输出振幅探针：判定引擎是否真正出声（渲染≠有声）
    private var signalProbe: SignalProbe?
    /// 语音输入端提供的朗读引擎（回声消除生效时）：VPIO 只认同引擎的播放
    /// 作为回声消除参考信号，朗读必须经它渲染
    private var sharedEngine: AVAudioEngine?
    /// P0-3（任务书）：系统语音 utterance 身份标识——旧 utterance 的
    /// didFinish/didCancel 回调不得清除新一轮朗读状态
    private var systemSpeechGen = 0
    private var systemUtteranceGen: [ObjectIdentifier: Int] = [:]
    private var usingSharedEngine = false
    /// 共享引擎启动失败重试计数（AEC 会话不静默降级，先重试一次）
    private var engineStartAttempts = 0
    /// 流式朗读的原文与消息 ID：共享引擎彻底起不来时转系统语音用

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// 朗读某条消息；再点同一条则停止。
    /// keepAudioSession=true：不切换音频会话（打断监听期间在拾音会话下直接播放，保持扬声器输出）
    func toggleSpeak(_ text: String, messageID: String, keepAudioSession: Bool = false,
                     sharedEngine: AVAudioEngine? = nil) {
        if speakingMessageID == messageID {
            stop()
            return
        }
        stop()
        self.sharedEngine = sharedEngine
        let cleaned = Self.cleanForSpeech(text)
        guard !cleaned.isEmpty else { return }

        if !keepAudioSession {
            configureAudioSessionForPlayback()
        } else {
            // 拾音会话（playAndRecord + VPIO）下朗读：显式把输出钉在扬声器，
            // 防止 voiceChat 模式被系统路由回听筒（朗读默认外放）
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
        }

        let engine = SettingsStore.shared.settings.ttsEngine
        let voice = SettingsStore.shared.settings.ttsVoice

        if engine == "edge" {
            let generation = playbackGeneration
            speakingMessageID = messageID
            // 存入 ttsTask：stop() 可以取消合成中的网络请求
            ttsTask = Task { [weak self] in
                do {
                    let data = try await EdgeTTS.synthesize(text: cleaned, voice: voice)
                    guard let self, self.playbackGeneration == generation else { return }
                    self.playAudioData(data, messageID: messageID, fallbackText: cleaned)
                } catch {
                    guard let self, self.playbackGeneration == generation else { return }
                    if Task.isCancelled { return }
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
            streamActive = true
            streamGotAudio = false
            engineStartAttempts = 0
            pendingChunks.removeAll()
            diagChunks = 0
            diagSeconds = 0
            diagAnyAudio = false
            lastDiag = "开始朗读：\(engine) 音色\(cosyVoice) 服务\(serverURL)"
            DiagReport.send("tts-start engine=\(engine) voice=\(cosyVoice) chars=\(cleaned.count)")
            ttsTask = Task { [weak self] in
                guard let self else { return }
                let (events, cont) = AsyncStream<TTSStreamEvent>.makeStream(bufferingPolicy: .unbounded)
                // P1-3（v54 任务书）：消费与网络接收并行——收到一块立即
                // yield 并立即被下方消费循环处理播放，不再等全流结束才播。
                // AsyncStream 严格 FIFO，音频块顺序不变；网络结束发 finished、
                // 失败发 failed；async let 子任务继承 ttsTask 取消，stop()
                // 取消时网络任务与消费循环一起停止；最后一块由 delegate 在
                // didComplete 前冲刷，不丢失
                async let consumption: Void = self.consumeTTSStream(
                    events, generation: generation, cleaned: cleaned,
                    messageID: messageID, cosyVoice: cosyVoice)
                do {
                    try await CosyVoiceTTS.synthesizeStream(
                        text: cleaned, serverURL: serverURL, voice: cosyVoice,
                        onChunk: { data in cont.yield(.chunk(data)) })
                    cont.yield(.finished)
                } catch {
                    cont.yield(.failed(error.localizedDescription))
                }
                cont.finish()
                _ = await consumption
            }
        } else {
            speakWithSystem(cleaned, messageID: messageID)
        }
    }

    /// P1-3（v54 任务书）：TTS 流消费循环——与网络接收并行运行，
    /// 逐块入队播放；generation 不符立即退出
    private func consumeTTSStream(_ events: AsyncStream<TTSStreamEvent>,
                                  generation: Int, cleaned: String,
                                  messageID: String, cosyVoice: String) async {
        for await event in events {
            guard playbackGeneration == generation else { return }
            switch event {
            case .chunk(let data):
                enqueueChunk(data, generation: generation)
            case .finished:
                streamActive = false
                if diagAnyAudio {
                    DiagReport.send("tts-stream-done chunks=\(diagChunks)")
                    checkStreamFinish()
                } else {
                    // HTTP 成功但一块音频都没收到：上报
                    DiagReport.send("tts-no-chunks voice=\(cosyVoice)")
                    if sharedEngine != nil {
                        // P0-2：AEC 模式不得切系统语音（无 VPIO 参考信号）
                        terminateAECSpeech("TTS 未返回任何音频")
                    } else {
                        speakWithSystem(cleaned, messageID: messageID)
                    }
                }
            case .failed(let message):
                streamActive = false
                if Task.isCancelled { return }
                if streamGotAudio {
                    // 已播出一部分后中断（含服务端流内报错）：保留已收音频，就此停止
                    lastDiag += "｜朗读中断（部分音频已播）"
                    DiagReport.send("tts-partial-fail \(message)")
                    checkStreamFinish()
                } else {
                    DiagReport.send("tts-error \(message)")
                    lastDiag = "朗读失败：\(message)"
                    if sharedEngine != nil {
                        // P0-2：AEC 模式不补播、不绕过共享引擎
                        terminateAECSpeech(message)
                    } else {
                        speakWithSystem(cleaned, messageID: messageID)
                    }
                }
            }
        }
    }

    /// 最近实际播放出去的音频包络（声学回声检测用）
    func outputEnvelopeFrames() -> [EnvelopeFrame] {
        signalProbe?.envelope.snapshot() ?? []
    }

    /// 输出包络的时间基准是否 hostTime（v54 任务书 P1-2 判断用）
    var outputEnvelopeTimeBaseIsHost: Bool { signalProbe?.envelope.timeBaseIsHostTime ?? false }

    /// P0/P1（v56 任务书）：真实音频路由切换时重置输出侧回声参考缓冲
    /// （包络/PCM/信号闩/时间基准）。只清数据——正在运行的共享音频引擎
    /// 不停止、不拆节点，麦克风会话不受影响；普通句间停顿不得调用
    func resetOutputEchoBuffers() {
        guard let probe = signalProbe else { return }
        probe.reset()
        DiagReport.send("output-echo-buffers-reset route-switch")
    }

    /// 最近实际播放出去的 PCM（8kHz，波形级回声判定用）
    func outputPCMSnapshot() -> (samples: [Float], endTime: TimeInterval) {
        signalProbe?.pcm.snapshot() ?? ([], 0)
    }

    /// 引擎重启会停掉挂载的节点（openclaw 实证）：VPIO 重配置把引擎拉起来
    /// 之后需要重新 play()，否则朗读无声
    func resumeEnginePlayback() {
        guard usingSharedEngine, let node = playerNode, let engine = audioEngine, engine.isRunning else { return }
        node.play()
    }

    func stop() {
        playbackGeneration += 1
        ttsTask?.cancel()
        ttsTask = nil
        streamActive = false
        streamGotAudio = false
        pendingChunks.removeAll()
        pendingBuffers.removeAll()
        scheduledItems.removeAll()
        scheduledUnplayed = 0
        bufferedSeconds = 0
        engineBroken = false
        fallbackCheckTask?.cancel()
        fallbackCheckTask = nil
        if let node = playerNode { node.stop() }
        if let engine = audioEngine {
            // 共享引擎属于语音输入会话（麦克风可能仍在使用）：只拆节点，不停引擎
            if !usingSharedEngine {
                engine.stop()
            }
            if let node = playerNode { engine.detach(node) }
            if signalProbe != nil { engine.mainMixerNode.removeTap(onBus: 0) }
        }
        playerNode = nil
        audioEngine = nil
        signalProbe = nil
        usingSharedEngine = false
        sharedEngine = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        audioPlayer?.stop()
        audioPlayer = nil
        // P0-3：使全部旧 utterance 身份失效，其回调不会污染新状态
        systemSpeechGen += 1
        systemUtteranceGen.removeAll()
        speakingMessageID = nil
    }

    /// 流式：收到一块音频入队；攒够阈值后启动无缝播放
    private func enqueueChunk(_ data: Data, generation: Int) {
        guard playbackGeneration == generation else { return }
        streamGotAudio = true
        diagAnyAudio = true
        DiagReport.send("tts-chunk n=\(diagChunks + 1) bytes=\(data.count)")
        if engineBroken {
            if sharedEngine != nil {
                // P0-2：AEC 模式引擎已坏，不得走逐块 AVAudioPlayer
                terminateAECSpeech("音频引擎不可用")
                return
            }
            // 引擎已确认无声：继续逐块 AVAudioPlayer 播放
            pendingChunks.append(data)
            playNextChunk()
            return
        }
        if let buf = Self.pcmBuffer(fromWav: data) {
            diagChunks += 1
            diagSeconds += Double(buf.frameLength) / buf.format.sampleRate
            lastDiag = "已收到音频 \(diagChunks) 块 / \(String(format: "%.1f", diagSeconds)) 秒"
            pendingBuffers.append((data, buf))
            bufferedSeconds += Double(buf.frameLength) / buf.format.sampleRate
            if audioEngine == nil && bufferedSeconds >= startThresholdSeconds {
                if !startStreamEngine() {
                    if sharedEngine != nil {
                        // AEC 会话（自动对话/朗读打断）：禁止静默退回逐块 AVAudioPlayer——
                        // 那会绕开共享 VPIO 引擎，系统失去播放参考，回声消除失效
                        // （任务书 §8.5）。先重试一次，仍失败则显式报错转系统语音
                        if engineStartAttempts < 1 {
                            engineStartAttempts += 1
                            DiagReport.send("tts-engine-retry shared=1 attempt=\(engineStartAttempts)")
                            return
                        }
                        DiagReport.send("tts-engine-fail shared=1 giveup")
                        // P0-2：AEC 模式禁止转系统语音（拿不到 VPIO 参考信号），
                        // 明确报错并安全终止本次朗读
                        terminateAECSpeech("回声消除音频引擎无法启动")
                        return
                    }
                    // 普通手动朗读：保留原有逐块 AVAudioPlayer 兜底
                    for item in pendingBuffers { pendingChunks.append(item.data) }
                    pendingBuffers.removeAll()
                    bufferedSeconds = 0
                    engineBroken = true
                    lastDiag += "｜引擎启动失败→逐块播放"
                    DiagReport.send("tts-engine-fail")
                    playNextChunk()
                    return
                }
                lastDiag += "｜引擎已启动"
                DiagReport.send("tts-engine-started")
            }
            drainPendingBuffers()
            startFallbackWatchdogIfNeeded()
        } else {
            if sharedEngine != nil {
                // P0-2：AEC 模式解析失败不得转逐块 AVAudioPlayer（绕开共享引擎）；
                // 记录错误并安全终止
                terminateAECSpeech("音频数据解析失败")
                return
            }
            // 解析失败：已缓冲的音频全部转入逐块路径，拆掉引擎（若有）
            for item in pendingBuffers { pendingChunks.append(item.data) }
            pendingBuffers.removeAll()
            bufferedSeconds = 0
            if audioEngine != nil || playerNode != nil {
                fallbackToAVAudioPlayer()
            }
            engineBroken = true
            pendingChunks.append(data)
            playNextChunk()
        }
    }

    private func startStreamEngine() -> Bool {
        let engine: AVAudioEngine
        let node = AVAudioPlayerNode()
        if let shared = sharedEngine {
            // 回声消除会话：朗读经语音输入引擎渲染，VPIO 才能拿到回声消除参考
            engine = shared
            usingSharedEngine = true
        } else {
            engine = AVAudioEngine()
            usingSharedEngine = false
        }
        engine.attach(node)
        guard let fmt = pendingBuffers.first?.buf.format else {
            engine.detach(node)
            usingSharedEngine = false
            return false
        }
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        // P0（v56 任务书）：每轮流朗读新建 SignalProbe 实例并显式 reset()，
        // 双重保证旧会话的包络/PCM/信号闩/时间基准不会带入本轮
        let probe = SignalProbe()
        probe.reset()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, avTime in
            probe.feed(buffer, avTime: avTime)
        }
        do {
            if !engine.isRunning {
                try engine.start()
            }
            // 必须调用 play()，否则节点永远不渲染——此前版本漏了这行，引擎
            // 始终「无声」，全部退回逐块 AVAudioPlayer，是朗读卡顿、句子
            // 间断流的根因
            node.play()
            audioEngine = engine
            playerNode = node
            signalProbe = probe
            return true
        } catch {
            engine.mainMixerNode.removeTap(onBus: 0)
            engine.detach(node)
            usingSharedEngine = false
            return false
        }
    }

    private func drainPendingBuffers() {
        guard let node = playerNode, let engine = audioEngine, engine.isRunning else { return }
        while !pendingBuffers.isEmpty {
            let item = pendingBuffers.removeFirst()
            scheduledItems.append(item)
            scheduledUnplayed += 1
            node.scheduleBuffer(item.buf, at: nil, options: [], completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.audioEngine === engine else { return }
                    self.scheduledUnplayed = max(0, self.scheduledUnplayed - 1)
                    if let idx = self.scheduledItems.firstIndex(where: { $0.buf === item.buf }) {
                        self.scheduledItems.remove(at: idx)
                    }
                    self.checkStreamFinish()
                }
            })
        }
    }

    /// 引擎启动 2 秒后检查：节点从未渲染（lastRenderTime 为 nil）且仍有待播音频
    /// → 判定引擎无声，把已排期/待播的块退回逐块 AVAudioPlayer 播放
    private func startFallbackWatchdogIfNeeded() {
        guard fallbackCheckTask == nil else { return }
        fallbackCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            guard let node = self.playerNode else { return }
            // 探针没测到任何信号 = 引擎没出声（无论渲染与否）→ 转兜底
            if self.signalProbe?.hadSignal != true,
               self.scheduledUnplayed > 0 || !self.pendingBuffers.isEmpty {
                if self.sharedEngine != nil {
                    // P0-2：AEC 模式禁止转逐块 AVAudioPlayer；明确报错终止
                    self.terminateAECSpeech("共享引擎 2 秒无输出")
                    return
                }
                self.fallbackToAVAudioPlayer()
                self.lastDiag += "｜引擎无声→已转逐块播放"
                DiagReport.send("tts-engine-silent-fallback")
            }
        }
    }

    /// 拆除引擎，把未播完的音频全部转交旧的逐块 AVAudioPlayer 路径
    private func fallbackToAVAudioPlayer() {
        if let engine = audioEngine, let node = playerNode {
            node.stop()
            if !usingSharedEngine {
                engine.stop()
            }
            engine.detach(node)
            if signalProbe != nil { engine.mainMixerNode.removeTap(onBus: 0) }
        }
        playerNode = nil
        audioEngine = nil
        signalProbe = nil
        usingSharedEngine = false
        engineBroken = true
        for item in scheduledItems { pendingChunks.append(item.data) }
        scheduledItems.removeAll()
        for item in pendingBuffers { pendingChunks.append(item.data) }
        pendingBuffers.removeAll()
        scheduledUnplayed = 0
        bufferedSeconds = 0
        playNextChunk()
    }

    /// 旧路径（解析失败的块 / 兜底）：逐块 AVAudioPlayer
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
            checkStreamFinish()
        }
    }

    /// 流已结束且全部播完 → 拆除引擎、清除朗读状态
    private func checkStreamFinish() {
        guard !streamActive else { return }
        // 流已结束但引擎从未启动（音频太短未达阈值）：冲刷为逐块播放
        if audioEngine == nil && playerNode == nil && !pendingBuffers.isEmpty {
            if sharedEngine != nil {
                // AEC 会话：缓冲音频不得从逐块播放后门溜走，也不得转系统语音
                DiagReport.send("tts-engine-fail shared=1 flush-blocked")
                terminateAECSpeech("缓冲音频无法播放")
                return
            }
            for item in pendingBuffers { pendingChunks.append(item.data) }
            pendingBuffers.removeAll()
            bufferedSeconds = 0
            playNextChunk()
            return
        }
        guard pendingBuffers.isEmpty, pendingChunks.isEmpty,
              scheduledUnplayed <= 0, audioPlayer == nil else { return }
        finishStreamPlayback()
    }

    private func playbackIdleIfDone() {
        checkStreamFinish()
    }

    private func finishStreamPlayback() {
        if let node = playerNode, let engine = audioEngine {
            node.stop()
            if !usingSharedEngine {
                engine.stop()
            }
            engine.detach(node)
            if signalProbe != nil { engine.mainMixerNode.removeTap(onBus: 0) }
        }
        playerNode = nil
        audioEngine = nil
        signalProbe = nil
        usingSharedEngine = false
        sharedEngine = nil
        scheduledItems.removeAll()
        scheduledUnplayed = 0
        bufferedSeconds = 0
        engineBroken = false
        fallbackCheckTask?.cancel()
        fallbackCheckTask = nil
        speakingMessageID = nil
    }

    // MARK: - 扬声器自检

    /// 扬声器自检：先用 AVAudioEngine 播一声（无缝路径），再用 AVAudioPlayer
    /// 播一声（兜底路径），结果写入 lastDiag；是否真的听到靠人耳确认。
    func runSpeakerSelfTest() {
        stop()
        configureAudioSessionForPlayback()
        lastDiag = "自检：播放引擎提示音（第一声）…"
        Task { @MainActor in
            let engineStatus = await self.playEngineBeep()
            self.lastDiag = "自检：引擎提示音[\(engineStatus)]；播放播放器提示音（第二声）…"
            try? await Task.sleep(nanoseconds: 500_000_000)
            let playerOk = self.playPlayerBeep()
            self.lastDiag = "自检完成：引擎[\(engineStatus)] 播放器\(playerOk ? "✓" : "✗")。听到几声？"
            DiagReport.send("selftest engine=\(engineStatus) player=\(playerOk ? "ok" : "fail")")
        }
    }

    /// 返回状态字符串：ok（有信号）/ silent（渲染了但探针无信号）/ norender（未渲染）/ fail（异常）
    private func playEngineBeep() async -> String {
        do {
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                          sampleRate: 24000, channels: 1, interleaved: true)
            else { return "fail" }
            engine.connect(node, to: engine.mainMixerNode, format: fmt)
            let probe = SignalProbe()
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, avTime in
                probe.feed(buffer, avTime: avTime)
            }
            try engine.start()
            node.scheduleBuffer(Self.toneBuffer(freq: 440, rate: 24000, seconds: 0.6),
                                at: nil, options: [], completionHandler: nil)
            node.play()
            try? await Task.sleep(nanoseconds: 800_000_000)
            let rendered = node.lastRenderTime != nil
            let status: String
            if probe.hadSignal {
                status = "ok"
            } else {
                status = rendered ? "silent" : "norender"
            }
            node.stop()
            engine.mainMixerNode.removeTap(onBus: 0)
            engine.stop()
            return status
        } catch {
            return "fail"
        }
    }

    private func playPlayerBeep() -> Bool {
        do {
            let player = try AVAudioPlayer(data: Self.toneWav(freq: 660, rate: 24000, seconds: 0.6))
            player.prepareToPlay()
            audioPlayer = player
            return player.play()
        } catch {
            lastDiag += "｜播放器错误：\(error.localizedDescription)"
            return false
        }
    }

    private static func toneBuffer(freq: Double, rate: Double, seconds: Double) -> AVAudioPCMBuffer {
        let frames = Int(rate * seconds)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                sampleRate: rate, channels: 1, interleaved: true)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        if let ch = buf.int16ChannelData {
            let dst = ch.pointee
            for i in 0..<frames {
                let fadeIn = min(1.0, Double(i) / (rate * 0.02))
                let fadeOut = min(1.0, Double(frames - i) / (rate * 0.05))
                let sample = sin(2 * .pi * freq * Double(i) / rate) * fadeIn * fadeOut
                dst[i] = Int16(sample * 12000)
            }
        }
        return buf
    }

    private static func toneWav(freq: Double, rate: Double, seconds: Double) -> Data {
        let frames = Int(rate * seconds)
        var pcm = [UInt8]()
        pcm.reserveCapacity(frames * 2)
        for i in 0..<frames {
            let fadeIn = min(1.0, Double(i) / (rate * 0.02))
            let fadeOut = min(1.0, Double(frames - i) / (rate * 0.05))
            let sample = sin(2 * .pi * freq * Double(i) / rate) * fadeIn * fadeOut
            let v = Int16(sample * 12000)
            pcm.append(UInt8(truncatingIfNeeded: v & 0xFF))
            pcm.append(UInt8(truncatingIfNeeded: (v >> 8) & 0xFF))
        }
        var hdr = [UInt8]()
        hdr += Array("RIFF".utf8)
        appendLE32(&hdr, UInt32(36 + frames * 2))
        hdr += Array("WAVE".utf8)
        hdr += Array("fmt ".utf8)
        appendLE32(&hdr, 16)
        appendLE16(&hdr, 1)
        appendLE16(&hdr, 1)
        appendLE32(&hdr, UInt32(rate))
        appendLE32(&hdr, UInt32(rate * 2))
        appendLE16(&hdr, 2)
        appendLE16(&hdr, 16)
        hdr += Array("data".utf8)
        appendLE32(&hdr, UInt32(frames * 2))
        return Data(hdr + pcm)
    }

    private static func appendLE32(_ a: inout [UInt8], _ v: UInt32) {
        a.append(UInt8(truncatingIfNeeded: v))
        a.append(UInt8(truncatingIfNeeded: v >> 8))
        a.append(UInt8(truncatingIfNeeded: v >> 16))
        a.append(UInt8(truncatingIfNeeded: v >> 24))
    }

    private static func appendLE16(_ a: inout [UInt8], _ v: UInt16) {
        a.append(UInt8(truncatingIfNeeded: v))
        a.append(UInt8(truncatingIfNeeded: v >> 8))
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
        // P0-3：每条 utterance 一个 generation，回调只认当前代
        systemSpeechGen += 1
        systemUtteranceGen[ObjectIdentifier(utterance)] = systemSpeechGen
        speakingMessageID = messageID
        synthesizer.speak(utterance)
    }

    /// P0-2：AEC 模式安全终止朗读——绝不回退独立 AVAudioPlayer/系统语音
    /// （会绕开共享 VPIO 引擎、丢失播放参考信号使回声消除失效）。
    /// 共享引擎属于语音输入会话（麦克风可能仍在用）：只拆播放节点，不停引擎
    private func terminateAECSpeech(_ message: String) {
        DiagReport.send("tts-aec-terminate reason=\(message)")
        lastDiag = "朗读终止：\(message)"
        // P0-2（v54 任务书）：使本轮播放会话彻底失效并取消 TTS 网络任务；
        // 后续到达的音频块全部被 playbackGeneration 检查丢弃，不会再
        // 重建播放节点或恢复朗读。共享引擎属于麦克风会话，这里绝不停止
        playbackGeneration += 1
        ttsTask?.cancel()
        ttsTask = nil
        streamActive = false
        pendingChunks.removeAll()
        pendingBuffers.removeAll()
        scheduledItems.removeAll()
        scheduledUnplayed = 0
        bufferedSeconds = 0
        if let node = playerNode { node.stop() }
        if let engine = audioEngine {
            if let node = playerNode { engine.detach(node) }
            if signalProbe != nil { engine.mainMixerNode.removeTap(onBus: 0) }
        }
        playerNode = nil
        audioEngine = nil
        signalProbe = nil
        usingSharedEngine = false
        fallbackCheckTask?.cancel()
        fallbackCheckTask = nil
        speakingMessageID = nil
    }

    /// 统一走外放（扬声器），而不是听筒
    private func configureAudioSessionForPlayback() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try? session.setActive(true)
    }

    /// 从 WAV 字节流解析出 PCMBuffer（16-bit PCM，任意采样率/声道数）
    static func pcmBuffer(fromWav data: Data) -> AVAudioPCMBuffer? {
        let bytes = [UInt8](data)
        // P1-3/P1-4（任务书）：校验 RIFF/WAVE 文件标识
        guard bytes.count > 44,
              bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,  // "RIFF"
              bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45  // "WAVE"
        else { return nil }
        // RIFF 声明长度：声明比实际数据大 = 不完整 WAV，拒绝（不静默截断）
        let riffSize = Int(bytes[4]) | (Int(bytes[5]) << 8)
            | (Int(bytes[6]) << 16) | (Int(bytes[7]) << 24)
        guard riffSize >= 36, riffSize + 8 <= bytes.count else { return nil }
        // P1-1（v55 任务书）：riffSize + 8 为有效解析边界，
        // 每个 chunk 必须完整位于该边界内，越界/不完整一律拒绝
        let riffEnd = riffSize + 8
        var i = 12
        var sampleRate = 0
        var channels = 0
        var bitsPerSample = 0
        var blockAlign = 0
        var byteRate = 0
        var dataBytes: [UInt8] = []
        while i + 8 <= riffEnd {
            let id = String(bytes: bytes[i..<i + 4], encoding: .ascii) ?? ""
            let raw = Int(bytes[i + 4]) | (Int(bytes[i + 5]) << 8)
                | (Int(bytes[i + 6]) << 16) | (Int(bytes[i + 7]) << 24)
            guard raw >= 0 else { return nil }  // 拒绝负长度
            let size = raw
            // chunk（头 + 数据）必须完整位于 RIFF 有效范围内
            guard i + 8 + size <= riffEnd else { return nil }
            // P1（v56 任务书）：奇数长度 chunk 的 padding byte 也必须在
            // RIFF 有效范围内，下一个 chunk 起始位置不得越界；否则拒绝
            let nextStart = i + 8 + size + (size % 2)
            guard nextStart <= riffEnd else { return nil }
            if id == "fmt " {
                guard size >= 16, i + 24 <= riffEnd else { return nil }
                // fmt 载荷偏移（chunk 数据区从 i+8 开始）：
                // audioFormat@0 channels@2 sampleRate@4 byteRate@8 blockAlign@12 bits@14
                let audioFormat = Int(bytes[i + 8]) | (Int(bytes[i + 9]) << 8)
                // 修正 v53 的偏移错误：audioFormat 在 i+8（此前误读 i+20 的
                // blockAlign，单声道时恒为 2，会把所有合法 WAV 拒掉）
                guard audioFormat == 1 else { return nil }  // 仅接受 PCM 编码
                channels = Int(bytes[i + 10]) | (Int(bytes[i + 11]) << 8)
                sampleRate = Int(bytes[i + 12]) | (Int(bytes[i + 13]) << 8)
                    | (Int(bytes[i + 14]) << 16) | (Int(bytes[i + 15]) << 24)
                byteRate = Int(bytes[i + 16]) | (Int(bytes[i + 17]) << 8)
                    | (Int(bytes[i + 18]) << 16) | (Int(bytes[i + 19]) << 24)
                blockAlign = Int(bytes[i + 20]) | (Int(bytes[i + 21]) << 8)
                bitsPerSample = Int(bytes[i + 22]) | (Int(bytes[i + 23]) << 8)
            } else if id == "data" {
                // data 声明长度超出 RIFF 边界/实际数据 = 不完整 WAV，拒绝；
                // 不静默截断后播放
                guard size > 0, i + 8 + size <= riffEnd else { return nil }
                dataBytes = Array(bytes[(i + 8)..<(i + 8 + size)])
                break
            }
            i += 8 + size + (size % 2)
        }
        // 采样率范围（服务端固定 24kHz；容忍 8k~96k）、blockAlign/byteRate 一致性校验
        guard sampleRate >= 8000, sampleRate <= 96000, channels > 0, channels <= 2, bitsPerSample == 16,
              blockAlign == 2 * channels,
              byteRate == sampleRate * blockAlign,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: Double(sampleRate),
                                         channels: AVAudioChannelCount(channels),
                                         interleaved: true)
        else { return nil }
        // P1-4：帧对齐——数据长度必须是整帧（2 字节 × 声道数）
        let frameCount = dataBytes.count / (2 * channels)
        guard frameCount > 0, dataBytes.count % (2 * channels) == 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format,
                                         frameCapacity: AVAudioFrameCount(frameCount))
        else { return nil }
        buf.frameLength = AVAudioFrameCount(frameCount)
        if let channelPtr = buf.int16ChannelData {
            let dst = channelPtr.pointee  // 单声道：通道 0 即整段数据
            dataBytes.withUnsafeBufferPointer { src in
                memcpy(dst, src.baseAddress, dataBytes.count)
            }
        }
        return buf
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
                self.checkStreamFinish()
            } else {
                self.playNextChunk()
            }
        }
    }
}

extension SpeechPlayer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            // P0-3：旧 utterance 的迟到回调不得清除新一轮状态
            let oid = ObjectIdentifier(utterance)
            guard let gen = self.systemUtteranceGen[oid], gen == self.systemSpeechGen else { return }
            self.systemUtteranceGen.removeValue(forKey: oid)
            self.speakingMessageID = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            let oid = ObjectIdentifier(utterance)
            guard let gen = self.systemUtteranceGen[oid], gen == self.systemSpeechGen else { return }
            self.systemUtteranceGen.removeValue(forKey: oid)
            self.speakingMessageID = nil
        }
    }
}
