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

    /// 从 PCM buffer 计算包络并写入（音频线程调用，不拷贝整段数据）
    func append(buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        let sr = buffer.format.sampleRate
        guard n > 0, sr > 0 else { return }
        let perFrame = max(1, Int(sr * frameDuration))
        let now = Date().timeIntervalSinceReferenceDate
        var i = 0
        while i < n {
            let end = min(i + perFrame, n)
            var sum: Float = 0
            for k in i..<end {
                let v = ch[k]
                sum += v * v
            }
            let rms = (sum / Float(end - i)).squareRoot()
            let t = now - Double(n - i) / sr
            lock.lock()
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
