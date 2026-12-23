import Foundation
import AVFoundation

/// 测量真正到达输出的声音信号是否非零（闩锁式探针）。
/// AVAudioEngine「已渲染」不等于「有声音」：探针挂在混音器输出上直接测幅度，
/// 用于判定引擎路径到底有没有出声，杜绝"渲染了但静音"的盲区。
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

    func feed(_ buffer: AVAudioPCMBuffer) {
        envelope.append(buffer: buffer)
        pcm.append(buffer: buffer)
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
