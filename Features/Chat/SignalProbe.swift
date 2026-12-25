import Foundation
import AVFoundation

/// 测量真正到达输出的声音信号是否非零（闩锁式探针）。
/// AVAudioEngine「已渲染」不等于「有声音」：探针挂在混音器输出上直接测幅度，
/// 用于判定引擎路径到底有没有出声，杜绝"渲染了但静音"的盲区。
import Darwin

/// v57（任务书 P0）：buffer 起始时刻（秒，hostTime 硬件时钟基准）。
/// 使用 installTap 回调提供的 AVAudioTime：hostTime 与 mach_absolute_time
/// 同一时钟源，是音频 buffer 进入/被调度到音频线程的硬件时刻，而不是回调
/// 代码的执行时刻。起始时刻 = hostTime - 本段时长（统一「buffer 起始时间」
/// 语义），输入 tap 与输出 tap 必须使用同一转换。
/// hostTime 无效时返回 nil——不得把估算时间冒充有效 hostTime；环形缓冲
/// 收到 nil 会退回 Date 基准并显式标记，该端数据不得用于跨输入/输出的
/// 相关性判定。
/// 注意：AVAudioTime 有 hostTime/isHostTimeValid 成员（iOS 标准 API）；
/// 不存在的是 hostTimeScale，不得使用。
func bufferStartSeconds(_ buffer: AVAudioPCMBuffer, avTime: AVAudioTime?) -> TimeInterval? {
    guard let avTime, avTime.isHostTimeValid else { return nil }
    let sr = buffer.format.sampleRate
    guard sr > 0 else { return nil }
    let hostTime = AVAudioTime.seconds(forHostTime: avTime.hostTime)
    return hostTime - Double(buffer.frameLength) / sr
}

final class SignalProbe: @unchecked Sendable {
    /// 音频线程写、主线程读：加锁保护（任务书 §10）
    private let lock = NSLock()
    private var _hadSignal = false
    var hadSignal: Bool {
        lock.lock(); defer { lock.unlock() }
        return _hadSignal
    }
    /// 输出包络（回声检测对比用）
    let envelope = EnvelopeRingBuffer()
    /// 输出 PCM（8kHz 降采样）：波形级回声判定用
    let pcm = PCMRingBuffer()

    /// P0（v56 任务书）：完整重置——包络、PCM、信号闩全部清空，
    /// 时间基准锁随之复位（下次 append 重新建立基准）。
    /// P1（v57 任务书）：包络/PCM 的 reset() 会递增各自的会话 generation，
    /// feed() 入口快照该 generation 并传给环形缓冲——reset 期间或之后
    /// 到达的旧会话回调会被缓冲整体丢弃，envelope/pcm/hadSignal 三者
    /// 始终属于同一探针会话。只清数据，不触碰任何音频引擎；仅在输出
    /// 引擎重建/探针重初始化/真实路由切换时调用，普通 TTS 句间停顿
    /// 不得调用（回声参考仍在使用）
    func reset() {
        lock.lock()
        _hadSignal = false
        lock.unlock()
        envelope.reset()
        pcm.reset()
    }

    func feed(_ buffer: AVAudioPCMBuffer, avTime: AVAudioTime?) {
        // v57（任务书 P1）：入口快照会话 generation；reset() 递增后旧
        // 会话回调携带的 generation 与缓冲不匹配，数据被丢弃
        let gen = envelope.currentGeneration
        // v57（任务书 P0）：时间戳用回调提供的 AVAudioTime hostTime；
        // 无效时为 nil，缓冲退回 Date 基准并标记，不冒充 hostTime
        let t = bufferStartSeconds(buffer, avTime: avTime)
        envelope.append(buffer: buffer, time: t, sessionGeneration: gen)
        pcm.append(buffer: buffer, time: t, sessionGeneration: gen)
        // 信号扫描不持锁（实时音频线程），只在确认会话未切换后写闩
        var found = false
        if let ch = buffer.floatChannelData?[0] {
            let n = Int(buffer.frameLength)
            var i = 0
            while i < n {
                let v = ch[i]
                if v > 0.001 || v < -0.001 { found = true; break }
                i += 1
            }
        } else if let ch = buffer.int16ChannelData?[0] {
            let n = Int(buffer.frameLength)
            var i = 0
            while i < n {
                let v = Int(ch[i])
                if v > 30 || v < -30 { found = true; break }
                i += 1
            }
        }
        if found, envelope.currentGeneration == gen {
            lock.lock(); _hadSignal = true; lock.unlock()
        }
    }
}
