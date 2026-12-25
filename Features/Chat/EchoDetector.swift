import Foundation
import AVFoundation

/// 一帧音频包络（默认 10ms 一帧，存 RMS）
struct EnvelopeFrame {
    let time: TimeInterval
    let rms: Float
}

/// 包络环形缓冲：音频线程写入，主线程读取。
/// 麦克风 tap 和扬声器输出各存一份，用来做「麦克风听到的是不是扬声器正在播的内容」判定。
final class EnvelopeRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [EnvelopeFrame] = []
    private let capacity: Int
    private let frameDuration: TimeInterval = 0.01

    init(capacity: Int = 250) {
        self.capacity = capacity
    }

    /// 时间基准：hostTime（硬件时钟）或 Date（回退）。两端基准必须一致，
    /// 混用时相关性的绝对时间对齐无意义（v54 任务书 P1-1）
    private(set) var timeBaseIsHostTime = false
    private var baseLocked = false
    /// v57（任务书 P1）：会话 generation——reset() 递增；携带旧
    /// generation 的 append 整体丢弃，旧会话数据不污染新会话
    private var generation = 0
    var currentGeneration: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    /// 从 PCM buffer 计算包络并写入（音频线程调用，不拷贝整段数据）。
    /// time：本段「起始时刻」（秒）——统一以 buffer 起始时间为基准，
    /// 帧时间 = start + i/sr。nil 表示 hostTime 无效，退回 Date() 并
    /// 以 (Date() - 时长) 换算起始时刻；与已锁定的基准不一致时丢弃该段，
    /// 绝不混合两种基准的数据
    func append(buffer: AVAudioPCMBuffer, time: TimeInterval? = nil, sessionGeneration: Int? = nil) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        let sr = buffer.format.sampleRate
        guard n > 0, sr > 0 else { return }
        let useHost = time != nil
        lock.lock()
        if let sg = sessionGeneration, sg != generation {
            lock.unlock()
            return  // v57：旧会话回调，整体丢弃
        }
        if !baseLocked {
            baseLocked = true
            timeBaseIsHostTime = useHost
        } else if timeBaseIsHostTime != useHost {
            lock.unlock()
            return  // 基准混用：丢弃，保证环内数据同一时间基准
        }
        lock.unlock()
        let perFrame = max(1, Int(sr * frameDuration))
        let start = time ?? (Date().timeIntervalSinceReferenceDate - Double(n) / sr)
        var i = 0
        while i < n {
            let end = min(i + perFrame, n)
            var sum: Float = 0
            for k in i..<end {
                let v = ch[k]
                sum += v * v
            }
            let rms = (sum / Float(end - i)).squareRoot()
            let t = start + Double(i) / sr
            lock.lock()
            if let sg = sessionGeneration, sg != generation {
                lock.unlock()
                return  // v57：处理中途发生 reset，本段剩余帧丢弃
            }
            frames.append(EnvelopeFrame(time: t, rms: rms))
            if frames.count > capacity {
                frames.removeFirst(frames.count - capacity)
            }
            lock.unlock()
            i = end
        }
    }

    func snapshot() -> [EnvelopeFrame] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    func clear() {
        lock.lock()
        frames.removeAll()
        lock.unlock()
    }

    /// P0-3（v55 任务书）：完整重置——帧、时间基准锁全部清空，
    /// 音频会话重建/路由切换后旧会话数据与基准状态不污染新会话
    func reset() {
        lock.lock()
        frames.removeAll()
        baseLocked = false
        timeBaseIsHostTime = false
        generation &+= 1  // v57：旧会话回调凭 generation 失配被丢弃
        lock.unlock()
    }
}

/// 声学回声检测：比较麦克风包络与扬声器输出包络的相关性。
/// 不依赖识别文字——朗读回声哪怕被识别成乱码（"的东京"），
/// 只要麦克风信号跟着扬声器包络走，相关度就会很高，直接判定为回声。
enum EchoDetector {
    /// 返回 0...1 的最大相关系数；越高越说明麦克风听到的是扬声器在播的内容。
    static func correlation(mic: [EnvelopeFrame],
                            output: [EnvelopeFrame],
                            window: TimeInterval = 0.9,
                            maxDelay: TimeInterval = 0.35) -> Double {
        guard mic.count >= 8, output.count >= 8 else { return 0 }
        guard let micEnd = mic.last?.time else { return 0 }

        // 能量门槛：两边都得有声音，否则相关度没有意义
        let micTail = Array(mic.suffix(30))
        let outTail = Array(output.suffix(30))
        let micMean = micTail.reduce(Float(0)) { $0 + $1.rms } / Float(micTail.count)
        let outMean = outTail.reduce(Float(0)) { $0 + $1.rms } / Float(outTail.count)
        guard micMean > 0.004, outMean > 0.01 else { return 0 }

        let step = 0.01
        let start = micEnd - window
        var best = 0.0
        var delay = 0.0
        while delay <= maxDelay {
            var xs: [Float] = []
            var ys: [Float] = []
            var t = start
            while t <= micEnd {
                let m = value(at: t, in: mic)
                let o = value(at: t - delay, in: output)
                if m >= 0, o >= 0 {
                    xs.append(m)
                    ys.append(o)
                }
                t += step
            }
            if xs.count >= 10 {
                let r = pearson(xs, ys)
                if r > best { best = r }
            }
            delay += 0.01
        }
        return best
    }

    /// 查找时刻 t 附近的包络帧（容差 25ms），找不到返回 -1
    private static func value(at time: TimeInterval, in frames: [EnvelopeFrame]) -> Float {
        guard !frames.isEmpty else { return -1 }
        var lo = 0
        var hi = frames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].time < time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var best: Float = -1
        var bestDist = 0.025
        for idx in [lo, lo - 1] where idx >= 0 && idx < frames.count {
            let d = abs(frames[idx].time - time)
            if d < bestDist {
                bestDist = d
                best = frames[idx].rms
            }
        }
        return best
    }

    private static func pearson(_ x: [Float], _ y: [Float]) -> Double {
        let n = x.count
        guard n > 1 else { return 0 }
        var mx: Float = 0
        var my: Float = 0
        for i in 0..<n { mx += x[i]; my += y[i] }
        mx /= Float(n)
        my /= Float(n)
        var num = 0.0
        var dx = 0.0
        var dy = 0.0
        for i in 0..<n {
            let a = Double(x[i] - mx)
            let b = Double(y[i] - my)
            num += a * b
            dx += a * a
            dy += b * b
        }
        guard dx > 1e-12, dy > 1e-12 else { return 0 }
        return num / (dx * dy).squareRoot()
    }
}


/// 8kHz 下采样的 PCM 环形缓冲：用于波形级声学回声判定。
/// 包络相关性分不清「真人说话叠在回声上」和「纯回声」；波形互相关能区分：
/// 回声是播放的同一段波形，相关度高；不同说话人的声音近似不相关（≈0）。
final class PCMRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var endTime: TimeInterval = 0
    private let capacity: Int
    private let targetRate: Double = 8000

    init(capacity: Int = 16000) {
        self.capacity = capacity
    }

    /// 时间基准：hostTime（硬件时钟）或 Date（回退），环内禁止混用
    private(set) var timeBaseIsHostTime = false
    private var baseLocked = false
    /// v57（任务书 P1）：会话 generation——reset() 递增；旧 generation
    /// 的 append 整体丢弃
    private var generation = 0
    var currentGeneration: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    /// time：本段「起始时刻」（秒）——统一以 buffer 起始时间为基准；
    /// nil 时退回 Date() 并换算起始时刻；与已锁定基准不一致时丢弃该段
    func append(buffer: AVAudioPCMBuffer, time: TimeInterval? = nil, sessionGeneration: Int? = nil) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        let sr = buffer.format.sampleRate
        guard n > 0, sr > 0 else { return }
        let useHost = time != nil
        lock.lock()
        if let sg = sessionGeneration, sg != generation {
            lock.unlock()
            return  // v57：旧会话回调，整体丢弃
        }
        if !baseLocked {
            baseLocked = true
            timeBaseIsHostTime = useHost
        } else if timeBaseIsHostTime != useHost {
            lock.unlock()
            return
        }
        lock.unlock()
        let step = max(1, Int(sr / targetRate))
        let outCount = n / step
        guard outCount > 0 else { return }
        var decimated = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            var sum: Float = 0
            let base = i * step
            for k in 0..<step { sum += ch[base + k] }
            decimated[i] = sum / Float(step)
        }
        // 本段实际时长（8kHz 降采样后帧数 / 目标采样率）
        let outRate = sr / Double(step)
        let start = time ?? (Date().timeIntervalSinceReferenceDate - Double(n) / sr)
        lock.lock()
        if let sg = sessionGeneration, sg != generation {
            lock.unlock()
            return  // v57：降采样期间发生 reset，本段丢弃
        }
        samples.append(contentsOf: decimated)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
        endTime = start + Double(outCount) / outRate
        lock.unlock()
    }

    func snapshot() -> (samples: [Float], endTime: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        return (samples, endTime)
    }

    /// P0-3（v55 任务书）：完整重置——采样、endTime、时间基准锁全部清空
    func reset() {
        lock.lock()
        samples.removeAll()
        endTime = 0
        baseLocked = false
        timeBaseIsHostTime = false
        generation &+= 1  // v57：旧会话回调凭 generation 失配被丢弃
        lock.unlock()
    }
}

extension EchoDetector {
    /// 前置条件（v55 任务书 P0-2）：mic 与 output 必须来自同一时间基准
    /// （两端 timeBaseIsHostTime 一致），否则时间对齐无意义、不得据此
    /// 计算相关性并把结果当真人插话依据——调用方（ConversationView 看门狗）
    /// 负责校验基准一致性。
    /// 波形互相关：麦克风 PCM 与扬声器输出 PCM 的最大归一化互相关（0...1）。
    /// 返回 ≥0.35 基本可以确定麦克风听到的是扬声器正在播的内容（回声）；
    /// 真人说话时回声被稀释，相关度通常很低。
    static func waveCorrelation(mic: (samples: [Float], endTime: TimeInterval),
                                out: (samples: [Float], endTime: TimeInterval),
                                window: TimeInterval = 0.28,
                                maxDelay: TimeInterval = 0.35,
                                rate: Double = 8000) -> Double {
        let win = Int(window * rate)
        let maxD = Int(maxDelay * rate)
        let m = mic.samples
        let o = out.samples
        guard m.count > win, o.count > win + maxD else { return 0 }
        let micStart = m.count - win
        // 对齐：mic 最后一个采样时刻 = mic.endTime，out 最后一个采样时刻 = out.endTime
        let base = o.count - 1 - Int((out.endTime - mic.endTime) * rate) - (m.count - 1 - micStart)
        var best = 0.0
        var d = 0
        let stepD = 16   // 2ms 步进
        while d <= maxD {
            let oStart = base - d
            if oStart >= 0, oStart + win <= o.count {
                var dot = 0.0
                var na = 0.0
                var nb = 0.0
                for k in 0..<win {
                    let a = Double(m[micStart + k])
                    let b = Double(o[oStart + k])
                    dot += a * b
                    na += a * a
                    nb += b * b
                }
                if na > 1e-12, nb > 1e-12 {
                    let c = dot / (na * nb).squareRoot()
                    if c > best { best = c }
                }
            }
            d += stepD
        }
        return best
    }
}
