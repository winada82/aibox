import SwiftUI

/// 按钮按压回弹样式：按下时明显缩小 + 轻微透明，松开弹回
struct BouncyButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.86
    var pressedOpacity: Double = 0.72

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.55), value: configuration.isPressed)
    }
}

/// ChatGPT 风格的三点跳动（思考 / 生成中）
struct TypingDotsView: View {
    var color: Color = .secondary
    var dotSize: CGFloat = 7
    @State private var animating = false

    var body: some View {
        HStack(spacing: dotSize * 0.6) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(color)
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(animating ? 1.0 : 0.55)
                    .offset(y: animating ? -3 : 2)
                    .opacity(animating ? 1.0 : 0.45)
                    .animation(
                        .easeInOut(duration: 0.5)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.15),
                        value: animating
                    )
            }
        }
        .onAppear { animating = true }
        .onDisappear { animating = false }
        .accessibilityLabel("思考中")
    }
}

enum VoiceOrbMode: Equatable {
    case idle
    case listening
    case thinking
    case speaking

    var tint: Color {
        switch self {
        case .speaking: return .orange
        case .thinking: return .purple
        default: return .accentColor
        }
    }
}

/// ChatGPT 语音模式风格的动态光球：
/// 外圈扩散波纹 + 呼吸底光 + 内部实时声波条（思考时显示三点跳动）
struct VoiceOrbView: View {
    let mode: VoiceOrbMode
    @State private var breathe = false
    @State private var ripple = false

    private var tint: Color { mode.tint }

    var body: some View {
        ZStack {
            // 扩散波纹（两圈错相位）
            ForEach(0..<2, id: \.self) { ring in
                Circle()
                    .stroke(tint.opacity(0.32), lineWidth: 2)
                    .frame(width: 86, height: 86)
                    .scaleEffect(ripple ? 1.42 : 0.98)
                    .opacity(ripple ? 0 : 0.75)
                    .animation(
                        .easeOut(duration: 1.8)
                            .repeatForever(autoreverses: false)
                            .delay(Double(ring) * 0.9),
                        value: ripple
                    )
            }

            // 呼吸底光
            Circle()
                .fill(
                    RadialGradient(
                        colors: [tint.opacity(0.30), tint.opacity(0.08)],
                        center: .center,
                        startRadius: 6,
                        endRadius: 52
                    )
                )
                .frame(width: 106, height: 106)
                .scaleEffect(breathe ? 1.12 : 0.94)
                .animation(
                    .easeInOut(duration: 1.4).repeatForever(autoreverses: true),
                    value: breathe
                )

            // 球体
            Circle()
                .fill(tint.opacity(0.16))
                .frame(width: 80, height: 80)
                .overlay(Circle().strokeBorder(tint.opacity(0.35), lineWidth: 1))

            if mode == .thinking {
                TypingDotsView(color: tint, dotSize: 8)
            } else if mode == .idle {
                Image(systemName: "mic.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(tint)
            } else {
                TimelineView(.animation) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    HStack(spacing: 5) {
                        ForEach(0..<5, id: \.self) { index in
                            Capsule()
                                .fill(tint)
                                .frame(width: 5, height: barHeight(index: index, time: t))
                        }
                    }
                }
            }
        }
        .frame(width: 112, height: 112)
        .contentShape(Circle())
        .onAppear {
            breathe = true
            ripple = true
        }
        .animation(.easeInOut(duration: 0.3), value: mode)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        switch mode {
        case .listening: return "正在聆听"
        case .thinking: return "正在思考"
        case .speaking: return "正在说话"
        case .idle: return "按住说话"
        }
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        let speaking = mode == .speaking
        let speed: Double = speaking ? 8.0 : 4.5
        let phase = Double(index) * 0.9
        let wave = 0.5 + 0.5 * sin(time * speed + phase)
        let wave2 = 0.5 + 0.5 * sin(time * speed * 0.63 + phase * 1.7)
        let amplitude: CGFloat = speaking ? 30 : 18
        let minimum: CGFloat = speaking ? 7 : 5
        return minimum + amplitude * CGFloat(0.6 * wave + 0.4 * wave2)
    }
}
