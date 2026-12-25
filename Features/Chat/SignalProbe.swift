import Foundation
import AVFoundation

/// 测量真正到达输出的声音信号是否非零（闩锁式探针）。
/// AVAudioEngine「已渲染」不等于「有声音」：探针挂在混音器输出上直接测幅度，
/// 用于判定引擎路径到底有没有出声，杜绝"渲染了但静音"的盲区。
import Darwin

/// 硬件时钟（秒）：mach_absolute_time 与 AVAudioTime.hostTime 同一时钟源，
/// 单调且麦克风扇/扬声器 tap 共用——两端 PCM/包络时间对齐的基础。
/// 注：AVAudioTime 在 iOS 端没有 hostTime/hostTimeScale 成员（build 55 CI 实证），
/// 故直接用 mach 时钟；buffer 起始时刻 = 回调时刻 - 本段时长
private let machTimebase: (numer: Double, denom: Double) = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return (Double(tb.numer), Double(tb.denom))
}()

func hostClockSeconds() -> TimeInterval {
    let t = mach_absolute_time()
    return Double(t) * machTimebase.numer / machTimebase.denom / 1_000_000_000
}

/// buffer 起始时刻（秒，硬件时钟基准）：回调时刻 ≈ 本段末尾，
/// 起始 = now - frameLength/sampleRate（v54 任务书 P1-1 的「起始时刻」语义）
func bufferStartSeconds(_ buffer: AVAudioPCMBuffer) -> TimeInterval {
    let sr = buffer.format.sampleRate
    guard sr > 0 else { return hostClockSeconds() }
    return hostClockSeconds() - Double(buffer.frameLength) / sr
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
    /// 只清数据，不触碰任何音频引擎；仅在输出引擎重建/探针重初始化/
    /// 真实路由切换时调用，普通 TTS 句间停顿不得调用（回声参考仍在使用）
    func reset() {
        envelope.reset()
        pcm.reset()
        lock.lock()
        _hadSignal = false
        lock.unlock()
    }

    func feed(_ buffer: AVAudioPCMBuffer, avTime: AVAudioTime? = nil) {
        // 硬件时钟基准的 buffer 起始时刻（avTime 参数保留以兼容调用点）
        let t = bufferStartSeconds(buffer)
        envelope.append(buffer: buffer, time: t)
        pcm.append(buffer: buffer, time: t)
        if let ch = buffer.floatChannelData?[0] {
            let n = Int(buffer.frameLength)
            var i = 0
            while i < n {
                let v = ch[i]
                if v > 0.001 || v < -0.001 {
                    lock.lock(); _hadSignal = true; lock.unlock()
                    return
                }
                i += 1
            }
            return
        }
        if let ch = buffer.int16ChannelData?[0] {
            let n = Int(buffer.frameLength)
            var i = 0
            while i < n {
                let v = Int(ch[i])
                if v > 30 || v < -30 {
                    lock.lock(); _hadSignal = true; lock.unlock()
                    return
                }
                i += 1
            }
        }
    }
}
